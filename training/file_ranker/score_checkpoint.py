"""Score a PyTorch checkpoint on generated cases before spending time on ONNX export."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import torch
from transformers import AutoModelForSequenceClassification, AutoTokenizer

from common import load_cases, ranking_metrics
from train import predict_torch


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, required=True)
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--threads", type=int, default=0)
    args = parser.parse_args()

    if args.threads:
        torch.set_num_threads(args.threads)
    cases = load_cases(args.data)
    tokenizer = AutoTokenizer.from_pretrained(args.checkpoint)
    model = AutoModelForSequenceClassification.from_pretrained(args.checkpoint)
    scores = predict_torch(model, tokenizer, cases)

    scenario_rows = []
    for scenario in sorted({case["scenario"] for case in cases}):
        subset = [case for case in cases if case["scenario"] == scenario]
        scenario_rows.append({"scenario": scenario, **ranking_metrics(subset, scores)})

    wrong_first = []
    for case in cases:
        values = scores[case["case_id"]]
        predicted = max(range(len(values)), key=lambda i: values[i])
        candidate = case["candidates"][predicted]
        if int(candidate["label"]) < 3:
            wrong_first.append({
                "case_id": case["case_id"],
                "scenario": case["scenario"],
                "query": case["query"],
                "chosen": candidate["name"],
                "label": int(candidate["label"]),
            })

    output = {
        "checkpoint": str(args.checkpoint),
        "metrics": ranking_metrics(cases, scores),
        "scenario_rows": scenario_rows,
        "wrong_first": wrong_first,
        "scores": scores,
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(output, indent=2, sort_keys=True), encoding="utf-8")
    print(json.dumps({key: output[key] for key in ["metrics", "scenario_rows"]}, indent=2, sort_keys=True))
    print(f"wrong_first={len(wrong_first)}")


if __name__ == "__main__":
    main()
