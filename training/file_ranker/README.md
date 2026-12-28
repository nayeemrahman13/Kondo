# Kondo file-ranker training

This directory contains a reproducible CPU-only experiment for the audit's first small-model opportunity: replacing the per-candidate d1-2B relevance judgments in `macos-app/Sources/KondoCore/CandidateReranker.swift` with a compact cross-encoder.

It uses only synthetic people, companies, documents, snippets, and requests. It does not read real user files. The committed ONNX artifact is a fine-tuned derivative of Apache-2.0 `cross-encoder/ms-marco-MiniLM-L6-v2`; its license and notice are beside the model file.

## Layout

- `generate_data.py` — deterministic synthetic case generator. Each case has one user request and six candidate files with Kondo-shaped metadata and a 420-character-style snippet. Labels use the same five relevance levels as the app: irrelevant, weak, partial, strong, exact.
- `train.py` — fine-tunes `cross-encoder/ms-marco-MiniLM-L6-v2` over query/candidate pairs, optionally adding a weighted within-case pairwise margin loss for positive files versus close negative lookalikes.
- `export_onnx.py` — exports the trained model to ONNX and applies dynamic int8 quantization.
- `evaluate.py` — measures held-out ranking quality and warm inference latency for the trained int8 ONNX model, the MS MARCO MiniLM baseline (including its quantized ONNX form), and `BAAI/bge-reranker-base`.
- `evaluate_d1.py` — downloads the exact pinned public `d1-2B-Q4_K_M.gguf` and upstream Linux llama.cpp b13656 binary, starts loopback `llama-server`, and evaluates the same batched `/v1/systemone` payload shape used by Kondo today.
- `benchmark_onnx.py` — interleaves selected ONNX models over repeated rounds so their warm latency comparison is not dominated by process-order noise.
- `summarize.py` — combines the original evaluations into `artifacts/REPORT.md` and `artifacts/report.json`.
- `summarize_lookalike.py` — compares the retrained lookalike model with the prior small model, d1, and existing rerankers on unseen close-lookalike cases.
- `run_all.sh` — end-to-end reproduction of the original experiment.
- `run_lookalike.sh` — end-to-end reproduction of the close-lookalike retraining experiment.

## Reproduce on a CPU Linux machine

```sh
python3 -m venv .venv-ranker
. .venv-ranker/bin/activate
pip install --upgrade pip
pip install --extra-index-url https://download.pytorch.org/whl/cpu -r training/file_ranker/requirements.txt
PYTHON=.venv-ranker/bin/python training/file_ranker/run_all.sh
```

For the close-lookalike retraining experiment, run `PYTHON=.venv-ranker/bin/python training/file_ranker/run_lookalike.sh` instead.

The full run downloads about 1.2 GB for d1 plus roughly 0.4 GB of cross-encoder weights. Training and evaluation take under a few hours on an 8-vCPU boat.dev `large` sandbox. Outputs are written under `training/file_ranker/artifacts/`; cached public models are under `training/file_ranker/.cache/` and must not be committed.

## Interpreting the result

The generated standard and close-lookalike test sets are synthetic stress tests, not telemetry. Lookalike train/test splits use disjoint people, companies, airlines, and request templates, with zero exact query/candidate-pair overlap measured in the report. It is useful for comparing input shape, latency, memory/size, and whether a compact model can learn Kondo-specific metadata constraints. It cannot establish production accuracy on real file names or OCR. Any app integration should first run shadow-mode on opt-in, non-sensitive fixtures and keep d1 as fallback for low-confidence cases.
