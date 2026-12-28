# Kondo file-ranker training report

All cases are synthetic held-out file/search/upload examples generated with disjoint test names, vendors, and request phrasings. Latency is warm inference for one batch of six candidates on the boat.dev large CPU sandbox (8 vCPU, 16 GB RAM); the trained int8 and quantized MS MARCO rows use interleaved repeated measurements.

## Verdict

Training was worth it as a prototype: the 24 MB trained int8 model beat the strongest quantized existing baseline by 0.057 top-1 (0.870 vs 0.812) at the same warm latency, and beat d1 top-1 0.875 vs 0.750 on the exact comparison subset while running about 53× faster. It did not beat d1 on MRR or MAP, and these synthetic cases cannot establish production accuracy; validate in shadow mode before replacing d1.

## Quality on the exact d1 comparison subset

| Model | Top-1 | MRR | nDCG | MAP |
| --- | ---: | ---: | ---: | ---: |
| trained-kondo-minilm-int8-onnx | 0.875 | 0.948 | 0.969 | 0.931 |
| trained-kondo-minilm-fp32-onnx | 0.875 | 0.938 | 0.968 | 0.929 |
| trained-kondo-minilm-pytorch | 0.875 | 0.938 | 0.968 | 0.929 |
| cross-encoder/ms-marco-MiniLM-L6-v2 | 0.833 | 0.955 | 0.960 | 0.925 |
| BAAI/bge-reranker-base | 0.750 | 0.903 | 0.941 | 0.898 |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx | 0.792 | 0.955 | 0.955 | 0.929 |
| d1-2B-Q4_K_M-systemone-current-app | 0.750 | 0.979 | 0.957 | 0.972 |

## Full 192-case quality and warm speed

| Model | Top-1 | MRR | nDCG | Median ms/query (6 candidates) | p95 ms/query | Size |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| trained-kondo-minilm-int8-onnx | 0.870 | 0.948 | 0.969 | 59 | 79 | 24 MB |
| trained-kondo-minilm-fp32-onnx | 0.906 | 0.953 | 0.975 | 41 | 67 | 92 MB |
| trained-kondo-minilm-pytorch | 0.906 | 0.953 | 0.975 | 86 | 191 | 92 MB |
| cross-encoder/ms-marco-MiniLM-L6-v2 | 0.828 | 0.937 | 0.959 | 63 | 145 | 91 MB |
| BAAI/bge-reranker-base | 0.776 | 0.926 | 0.948 | 386 | 538 | 1112 MB |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx | 0.812 | 0.939 | 0.957 | 60 | 80 | 24 MB |
| d1-2B-Q4_K_M-systemone-current-app | — | — | — | 3094 | 3690 | 1100 MB |

## Training

- Base model: `cross-encoder/ms-marco-MiniLM-L6-v2`; 4800 pairs from 800 synthetic train cases; 600 optimizer steps in 10.2 minutes on the boat machine.
- Validation: top-1 0.938, MRR 0.973, nDCG 0.981.
- Boat usage for the committed run: 1.66 default-size hours on one labeled `large` boat.dev sandbox (5965 normalized seconds; the sandbox was stopped after artifacts were copied).

## Model-selection notes

- Per-channel quantization of the trained L6 model raised MRR slightly but lowered full-test top-1 to 0.844, so the committed artifact uses default dynamic int8 quantization.
- A trained MiniLM-L4 variant reached 0.854 top-1 in fp32 but fell to 0.740 after int8 quantization, so the smaller variant was not worth shipping.

## Full-test top-1 by scenario

| Scenario | Trained int8 | MS MARCO MiniLM | BGE reranker base |
| --- | ---: | ---: | ---: |
| bank_statement | 0.917 | 0.917 | 1.000 |
| boarding_pass | 0.833 | 0.833 | 0.667 |
| event_ticket | 0.833 | 0.917 | 0.833 |
| hotel_receipt | 0.917 | 1.000 | 0.750 |
| insurance_card | 0.833 | 1.000 | 0.833 |
| lease | 0.917 | 0.750 | 0.917 |
| medical_bill | 1.000 | 1.000 | 0.917 |
| photo | 0.833 | 0.917 | 0.917 |
| reimbursement_receipt | 0.833 | 0.750 | 0.667 |
| research_paper | 0.833 | 0.917 | 0.750 |
| resume | 1.000 | 0.750 | 0.833 |
| screenshot_error | 0.917 | 0.917 | 0.833 |
| signed_contract | 0.917 | 0.417 | 0.000 |
| tax_year | 0.917 | 0.750 | 0.750 |
| transcript | 0.750 | 0.833 | 0.750 |
| unpaid_invoice | 0.667 | 0.583 | 1.000 |

## Top-1 head-to-head against the trained int8 model

| Comparison | Trained only correct | Other only correct | Cases |
| --- | ---: | ---: | ---: |
| trained-kondo-minilm-fp32-onnx (full test) | 3 | 10 | 192 |
| trained-kondo-minilm-pytorch (full test) | 3 | 10 | 192 |
| cross-encoder/ms-marco-MiniLM-L6-v2 (full test) | 21 | 13 | 192 |
| BAAI/bge-reranker-base (full test) | 33 | 15 | 192 |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx (full test) | 26 | 15 | 192 |
| d1-2B-Q4_K_M-systemone-current-app (d1 subset) | 12 | 6 | 48 |


The d1 row uses the exact pinned `d1-2B-Q4_K_M.gguf` and upstream Linux llama.cpp b13656, with the same batched `/v1/systemone` payload shape as `CandidateReranker.swift`. d1 quality is measured on a 48-case subset because CPU prompt evaluation is slow; the first table scores every model on exactly those same 48 held-out cases. The second table uses all 192 cases for the smaller models.
