# Kondo file-ranker training report

All cases are synthetic held-out file/search/upload examples generated with disjoint test names, vendors, and request phrasings. Latency is warm inference for one batch of six candidates on the boat.dev large CPU sandbox (8 vCPU, 16 GB RAM); the trained int8 and quantized MS MARCO rows use interleaved repeated measurements.

## Verdict

Training was worth it as a prototype: the 24 MB trained int8 model reached 0.953 top-1 vs 0.844 for the strongest quantized existing baseline at the same warm latency, and 0.875 vs 0.729 for d1 on the exact comparison subset while running about 65× faster. It did not beat d1 on MRR or MAP. These synthetic cases cannot establish production accuracy; validate in shadow mode before replacing d1.

## Quality on the exact d1 comparison subset

| Model | Top-1 | MRR | nDCG | MAP |
| --- | ---: | ---: | ---: | ---: |
| trained-kondo-minilm-int8-onnx | 0.875 | 0.969 | 0.975 | 0.960 |
| trained-kondo-minilm-fp32-onnx | 0.917 | 0.979 | 0.982 | 0.965 |
| trained-kondo-minilm-pytorch | 0.917 | 0.979 | 0.982 | 0.965 |
| cross-encoder/ms-marco-MiniLM-L6-v2 | 0.896 | 0.979 | 0.978 | 0.965 |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx | 0.875 | 0.969 | 0.973 | 0.955 |
| BAAI/bge-reranker-base | 0.917 | 0.990 | 0.980 | 0.967 |
| d1-2B-Q4_K_M-systemone-current-app | 0.729 | 1.000 | 0.960 | 1.000 |

## First-file outcome on the exact d1 comparison subset

Top-1 is strict: the first file must be the synthetic exact target (label 4). MRR and MAP treat strong (label 3) and exact (label 4) files as acceptable; because every case includes a strong near-duplicate, MRR can be 1.000 even when the exact target is not first. Wrong-first here means the first file is irrelevant, weak, or partial (labels 0-2).

| Model | Exact first | Strong first | Wrong first |
| --- | ---: | ---: | ---: |
| trained-kondo-minilm-int8-onnx | 42/48 (0.875) | 3/48 (0.062) | 3/48 (0.062) |
| trained-kondo-minilm-fp32-onnx | 44/48 (0.917) | 2/48 (0.042) | 2/48 (0.042) |
| trained-kondo-minilm-pytorch | 44/48 (0.917) | 2/48 (0.042) | 2/48 (0.042) |
| cross-encoder/ms-marco-MiniLM-L6-v2 | 43/48 (0.896) | 3/48 (0.062) | 2/48 (0.042) |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx | 42/48 (0.875) | 3/48 (0.062) | 3/48 (0.062) |
| BAAI/bge-reranker-base | 44/48 (0.917) | 3/48 (0.062) | 1/48 (0.021) |
| d1-2B-Q4_K_M-systemone-current-app | 35/48 (0.729) | 13/48 (0.271) | 0/48 (0.000) |

## Full 192-case quality and warm speed

| Model | Top-1 | MRR | nDCG | Median ms/query (6 candidates) | p95 ms/query | Size |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| trained-kondo-minilm-int8-onnx | 0.953 | 0.990 | 0.988 | 37 | 49 | 24 MB |
| trained-kondo-minilm-fp32-onnx | 0.969 | 0.992 | 0.991 | 23 | 33 | 92 MB |
| trained-kondo-minilm-pytorch | 0.969 | 0.992 | 0.991 | 41 | 57 | 92 MB |
| cross-encoder/ms-marco-MiniLM-L6-v2 | 0.859 | 0.964 | 0.971 | 44 | 67 | 91 MB |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx | 0.844 | 0.961 | 0.968 | 36 | 49 | 24 MB |
| BAAI/bge-reranker-base | 0.859 | 0.971 | 0.970 | 257 | 358 | 1112 MB |
| d1-2B-Q4_K_M-systemone-current-app | — | — | — | 2371 | 2724 | 1100 MB |

## Training

- Base model: `cross-encoder/ms-marco-MiniLM-L6-v2`; 4800 pairs from 800 synthetic train cases; 600 optimizer steps in 5.3 minutes on the boat machine.
- Validation: top-1 0.961, MRR 0.992, nDCG 0.991.
- Boat usage for this ticket: 2.08 default-size hours across two labeled `large` boat.dev sandboxes (7484 normalized seconds; both were stopped after use).

## Full-test top-1 by scenario

| Scenario | Trained int8 | MS MARCO MiniLM | BGE reranker base |
| --- | ---: | ---: | ---: |
| bank_statement | 1.000 | 1.000 | 1.000 |
| boarding_pass | 1.000 | 0.833 | 1.000 |
| event_ticket | 1.000 | 0.917 | 1.000 |
| hotel_receipt | 1.000 | 0.917 | 0.500 |
| insurance_card | 1.000 | 1.000 | 0.833 |
| lease | 0.833 | 1.000 | 1.000 |
| medical_bill | 1.000 | 1.000 | 1.000 |
| photo | 1.000 | 1.000 | 1.000 |
| reimbursement_receipt | 1.000 | 0.917 | 0.750 |
| research_paper | 1.000 | 0.750 | 1.000 |
| resume | 1.000 | 0.833 | 0.917 |
| screenshot_error | 1.000 | 1.000 | 0.917 |
| signed_contract | 1.000 | 0.250 | 0.083 |
| tax_year | 0.917 | 0.750 | 0.750 |
| transcript | 1.000 | 1.000 | 1.000 |
| unpaid_invoice | 0.500 | 0.583 | 1.000 |

## Top-1 head-to-head against the trained int8 model

| Comparison | Trained only correct | Other only correct | Cases |
| --- | ---: | ---: | ---: |
| trained-kondo-minilm-fp32-onnx (full test) | 1 | 4 | 192 |
| trained-kondo-minilm-pytorch (full test) | 1 | 4 | 192 |
| cross-encoder/ms-marco-MiniLM-L6-v2 (full test) | 24 | 6 | 192 |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx (full test) | 27 | 6 | 192 |
| BAAI/bge-reranker-base (full test) | 27 | 9 | 192 |
| d1-2B-Q4_K_M-systemone-current-app (d1 subset) | 13 | 6 | 48 |


The d1 row uses the exact pinned `d1-2B-Q4_K_M.gguf` and upstream Linux llama.cpp b13656, with the same batched `/v1/systemone` payload shape as `CandidateReranker.swift`. d1 quality is measured on a 48-case subset because CPU prompt evaluation is slow; the first table scores every model on exactly those same 48 held-out cases. The second table uses all 192 cases for the smaller models.
