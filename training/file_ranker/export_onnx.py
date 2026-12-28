"""Export the fine-tuned cross-encoder to ONNX and dynamically quantize it to int8."""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
from pathlib import Path

import numpy as np
import onnxruntime as ort
import torch
from onnxruntime.quantization import QuantType, quantize_dynamic
from transformers import AutoModelForSequenceClassification, AutoTokenizer


class RegressionWrapper(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, input_ids, attention_mask, token_type_ids):
        return self.model(input_ids=input_ids, attention_mask=attention_mask,
                          token_type_ids=token_type_ids).logits


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", default="training/file_ranker/artifacts/trained")
    parser.add_argument("--output", type=Path, default=Path("training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8"))
    parser.add_argument("--fp32-output", type=Path, default=Path("training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-fp32"))
    parser.add_argument("--per-channel", action="store_true", help="use per-channel weight quantization")
    args = parser.parse_args()

    input_path = Path(args.input)
    input_ref = input_path if input_path.exists() else args.input
    tokenizer = AutoTokenizer.from_pretrained(input_ref)
    model = AutoModelForSequenceClassification.from_pretrained(input_ref)
    model.eval()
    encoded = tokenizer(["upload your resume"], ["Name: resume.pdf\nSnippet: resume"], return_tensors="pt")
    wrapper = RegressionWrapper(model)

    args.output.mkdir(parents=True, exist_ok=True)
    args.fp32_output.mkdir(parents=True, exist_ok=True)
    fp32_path = args.fp32_output / f"{args.fp32_output.name}.onnx"
    int8_path = args.output / f"{args.output.name}.onnx"
    with torch.no_grad():
        torch.onnx.export(
            wrapper,
            (encoded["input_ids"], encoded["attention_mask"], encoded["token_type_ids"]),
            fp32_path,
            input_names=["input_ids", "attention_mask", "token_type_ids"],
            output_names=["logits"],
            dynamic_axes={
                "input_ids": {0: "batch", 1: "sequence"},
                "attention_mask": {0: "batch", 1: "sequence"},
                "token_type_ids": {0: "batch", 1: "sequence"},
                "logits": {0: "batch"},
            },
            opset_version=17,
            do_constant_folding=True,
        )
    quantize_dynamic(str(fp32_path), str(int8_path), weight_type=QuantType.QInt8, per_channel=args.per_channel)

    session = ort.InferenceSession(str(int8_path), providers=["CPUExecutionProvider"])
    onnx_inputs = {key: value.numpy().astype(np.int64) for key, value in encoded.items()}
    onnx_score = float(session.run(["logits"], onnx_inputs)[0].reshape(-1)[0])
    with torch.no_grad():
        torch_score = float(model(**encoded).logits.reshape(-1)[0])

    metrics_path = input_path / "training_metrics.json"
    training_metrics = json.loads(metrics_path.read_text()) if metrics_path.exists() else {}
    for target_dir in [args.output, args.fp32_output]:
        tokenizer.save_pretrained(target_dir)
        if metrics_path.exists():
            shutil.copy2(metrics_path, target_dir / "training_metrics.json")
    manifest = {
        "format": "onnx-int8-dynamic-quantized",
        "per_channel": args.per_channel,
        "base_model": training_metrics.get("base_model", args.input),
        "onnx_file": int8_path.name,
        "onnx_bytes": int8_path.stat().st_size,
        "onnx_sha256": hashlib.sha256(int8_path.read_bytes()).hexdigest(),
        "fp32_onnx_bytes": fp32_path.stat().st_size,
        "tokenizer_files": sorted(p.name for p in args.output.glob("*token*")) + (["vocab.txt"] if (args.output / "vocab.txt").exists() else []),
        "single_example_parity": {"torch": torch_score, "onnx": onnx_score, "absolute_delta": abs(torch_score - onnx_score)},
    }
    (args.output / "model-manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True), encoding="utf-8")
    print(json.dumps(manifest, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
