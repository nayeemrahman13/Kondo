"""Evaluate trained and existing cross-encoders on held-out synthetic Kondo cases."""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import numpy as np
import onnxruntime as ort
import torch
from transformers import AutoModelForSequenceClassification, AutoTokenizer

from common import load_cases, pair_texts, percentile, ranking_metrics


def batch_inputs(tokenizer, queries, documents, max_length):
    return tokenizer(queries, documents, padding=True, truncation=True, max_length=max_length, return_tensors="pt")


class OnnxScorer:
    def __init__(self, model_dir, max_length=160):
        model_dir = Path(model_dir)
        onnx_files = sorted(model_dir.glob("*.onnx"))
        if not onnx_files:
            raise FileNotFoundError(f"no ONNX file in {model_dir}")
        self.tokenizer = AutoTokenizer.from_pretrained(model_dir)
        self.session = ort.InferenceSession(str(onnx_files[0]), providers=["CPUExecutionProvider"])
        self.max_length = max_length
        self.model_bytes = sum(p.stat().st_size for p in model_dir.iterdir() if p.is_file())

    def score_case(self, case):
        queries, documents = pair_texts(case)
        encoded = self.tokenizer(queries, documents, padding=True, truncation=True,
                                 max_length=self.max_length, return_tensors="np")
        inputs = {key: value.astype(np.int64) for key, value in encoded.items() if key in {"input_ids", "attention_mask", "token_type_ids"}}
        return [float(x) for x in self.session.run(["logits"], inputs)[0].reshape(-1)]


class TorchScorer:
    def __init__(self, model_name, max_length=160):
        self.tokenizer = AutoTokenizer.from_pretrained(model_name)
        self.model = AutoModelForSequenceClassification.from_pretrained(model_name)
        self.model.eval()
        self.max_length = max_length
        local_files = list(Path(model_name).iterdir()) if Path(model_name).exists() else []
        self.model_bytes = sum(p.stat().st_size for p in local_files if p.is_file()) if local_files else sum(p.numel() * p.element_size() for p in self.model.parameters())

    def score_case(self, case):
        queries, documents = pair_texts(case)
        encoded = batch_inputs(self.tokenizer, queries, documents, self.max_length)
        with torch.no_grad():
            logits = self.model(**encoded).logits.squeeze(-1)
        return [float(x) for x in logits.cpu()]


def evaluate_scorer(name, scorer, cases, warmup=6):
    scores = {}
    latencies = []
    for case in cases[:warmup]:
        scorer.score_case(case)
    for case in cases:
        started = time.perf_counter()
        values = scorer.score_case(case)
        elapsed_ms = (time.perf_counter() - started) * 1000
        scores[case["case_id"]] = values
        latencies.append(elapsed_ms)
    metrics = ranking_metrics(cases, scores)
    metrics.update({
        "model": name,
        "median_ms_per_query": percentile(latencies, 0.5),
        "p95_ms_per_query": percentile(latencies, 0.95),
        "median_ms_per_candidate": percentile(latencies, 0.5) / 6.0,
        "model_bytes": scorer.model_bytes,
    })
    return metrics, scores


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("training/file_ranker/data/test.jsonl"))
    parser.add_argument("--trained", type=Path, default=Path("training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8"))
    parser.add_argument("--trained-name", default="trained-kondo-minilm-int8-onnx")
    parser.add_argument("--fp32", type=Path, default=None)
    parser.add_argument("--pytorch", type=Path, default=None)
    parser.add_argument("--output", type=Path, default=Path("training/file_ranker/artifacts/evaluation-ml.json"))
    parser.add_argument("--max-cases", type=int, default=0)
    parser.add_argument("--extra-onnx", action="append", default=[], metavar="NAME=PATH")
    args = parser.parse_args()

    cases = load_cases(args.data)
    if args.max_cases:
        cases = cases[:args.max_cases]
    fp32_path = args.fp32 or args.trained.parent / "kondo-file-ranker-minilm-l6-fp32"
    pytorch_path = args.pytorch or args.trained.parent / "trained"
    scorers = [
        (args.trained_name, OnnxScorer(args.trained)),
        (args.trained_name.replace("int8", "fp32"), OnnxScorer(fp32_path)),
        (args.trained_name.replace("int8-onnx", "pytorch"), TorchScorer(pytorch_path)),
        ("cross-encoder/ms-marco-MiniLM-L6-v2", TorchScorer("cross-encoder/ms-marco-MiniLM-L6-v2")),
    ]
    for spec in args.extra_onnx:
        name, path = spec.split("=", 1)
        scorers.append((name, OnnxScorer(path)))
    scorers.append(("BAAI/bge-reranker-base", TorchScorer("BAAI/bge-reranker-base")))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    output = {"cases": len(cases), "results": [], "score_files": {}}
    for name, scorer in scorers:
        print(f"evaluating {name}", flush=True)
        metrics, scores = evaluate_scorer(name, scorer, cases)
        output["results"].append(metrics)
        safe = name.replace("/", "__").replace(" ", "_")
        score_path = args.output.parent / f"{args.output.stem}-scores-{safe}.json"
        score_path.write_text(json.dumps(scores, indent=2, sort_keys=True), encoding="utf-8")
        output["score_files"][name] = score_path.name
        print(json.dumps(metrics, sort_keys=True), flush=True)
    args.output.write_text(json.dumps(output, indent=2, sort_keys=True), encoding="utf-8")


if __name__ == "__main__":
    main()
