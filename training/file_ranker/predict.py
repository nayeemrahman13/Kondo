"""Score one query against Kondo-shaped candidate JSON with the trained ONNX ranker."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np
import onnxruntime as ort
from transformers import AutoTokenizer

from common import candidate_text


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, default=Path("training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8"))
    parser.add_argument("--query", required=True)
    parser.add_argument("--candidates", type=Path, required=True, help="JSON list of candidate objects")
    args = parser.parse_args()

    candidates = json.loads(args.candidates.read_text(encoding="utf-8"))
    tokenizer = AutoTokenizer.from_pretrained(args.model)
    onnx_file = next(args.model.glob("*.onnx"))
    session = ort.InferenceSession(str(onnx_file), providers=["CPUExecutionProvider"])
    encoded = tokenizer([args.query] * len(candidates), [candidate_text(c) for c in candidates],
                        padding=True, truncation=True, max_length=160, return_tensors="np")
    inputs = {key: value.astype(np.int64) for key, value in encoded.items()
              if key in {"input_ids", "attention_mask", "token_type_ids"}}
    scores = session.run(["logits"], inputs)[0].reshape(-1)
    print(json.dumps([
        {"name": candidate.get("name"), "score": float(score)}
        for candidate, score in sorted(zip(candidates, scores), key=lambda item: item[1], reverse=True)
    ], indent=2))


if __name__ == "__main__":
    main()
