#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
PYTHON="${PYTHON:-python3}"

$PYTHON training/file_ranker/generate_data.py \
  --out training/file_ranker/data \
  --lookalike-train-cases 1024 \
  --lookalike-validation-cases 96 \
  --lookalike-test-cases 192
$PYTHON training/file_ranker/train.py \
  --data training/file_ranker/data \
  --output training/file_ranker/artifacts/trained-lookalike \
  --extra-train training/file_ranker/data/lookalike_train.jsonl \
  --extra-validation training/file_ranker/data/lookalike_validation.jsonl \
  --ranking-weight 1 \
  --case-batch-size 4 \
  --select-metric mrr \
  --positive-pair-weight 1 \
  --pair-margin 0.5 \
  --hard-pair-weight 8 \
  --epochs 2
$PYTHON training/file_ranker/export_onnx.py \
  --input training/file_ranker/artifacts/trained-lookalike \
  --output training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-int8 \
  --fp32-output training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-fp32 \
  --per-channel
cp training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8/LICENSE training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-int8/LICENSE
cp training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8/NOTICE.md training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-int8/NOTICE.md
$PYTHON training/file_ranker/export_onnx.py \
  --input cross-encoder/ms-marco-MiniLM-L6-v2 \
  --output training/file_ranker/artifacts/baseline-msmarco-minilm-l6-int8 \
  --fp32-output training/file_ranker/artifacts/baseline-msmarco-minilm-l6-fp32 \
  --per-channel
$PYTHON training/file_ranker/evaluate.py \
  --data training/file_ranker/data/lookalike_test.jsonl \
  --trained training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-int8 \
  --trained-name trained-lookalike-minilm-int8-onnx \
  --fp32 training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-fp32 \
  --pytorch training/file_ranker/artifacts/trained-lookalike \
  --output training/file_ranker/artifacts/evaluation-lookalike-ml.json \
  --extra-onnx previous-kondo-minilm-int8-onnx=training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8 \
  --extra-onnx cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx=training/file_ranker/artifacts/baseline-msmarco-minilm-l6-int8
$PYTHON training/file_ranker/evaluate.py \
  --data training/file_ranker/data/test.jsonl \
  --trained training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-int8 \
  --trained-name trained-lookalike-minilm-int8-onnx \
  --fp32 training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-fp32 \
  --pytorch training/file_ranker/artifacts/trained-lookalike \
  --output training/file_ranker/artifacts/evaluation-standard-lookalike-ml.json \
  --extra-onnx previous-kondo-minilm-int8-onnx=training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8 \
  --extra-onnx cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx=training/file_ranker/artifacts/baseline-msmarco-minilm-l6-int8
$PYTHON training/file_ranker/evaluate_d1.py \
  --data training/file_ranker/data/lookalike_test.jsonl \
  --output training/file_ranker/artifacts/evaluation-lookalike-d1.json \
  --cache training/file_ranker/.cache \
  --max-cases 0
$PYTHON training/file_ranker/benchmark_onnx.py \
  --data training/file_ranker/data/lookalike_test.jsonl \
  --output training/file_ranker/artifacts/benchmark-lookalike-onnx.json \
  --rounds 1 \
  --model trained-lookalike-minilm-int8-onnx=training/file_ranker/artifacts/kondo-file-ranker-lookalike-minilm-l6-int8 \
  --model previous-kondo-minilm-int8-onnx=training/file_ranker/artifacts/kondo-file-ranker-minilm-l6-int8 \
  --model cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx=training/file_ranker/artifacts/baseline-msmarco-minilm-l6-int8
$PYTHON training/file_ranker/summarize_lookalike.py \
  --data training/file_ranker/data/lookalike_test.jsonl \
  --train-data training/file_ranker/data/lookalike_train.jsonl \
  --ml training/file_ranker/artifacts/evaluation-lookalike-ml.json \
  --d1 training/file_ranker/artifacts/evaluation-lookalike-d1.json \
  --benchmark training/file_ranker/artifacts/benchmark-lookalike-onnx.json \
  --standard-ml training/file_ranker/artifacts/evaluation-standard-lookalike-ml.json \
  --standard-data training/file_ranker/data/test.jsonl \
  --output training/file_ranker/artifacts/lookalike-report.json
