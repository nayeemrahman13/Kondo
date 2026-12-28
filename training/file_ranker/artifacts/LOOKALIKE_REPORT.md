# Kondo close-lookalike retraining report

## Verdict

Retraining helped on the unseen close-lookalike test: wrong-first fell from 21 to 0 of 192, while MRR rose by 0.055; strict exact-file top-1 changed by -0.016. These cases are synthetic, so shadow validation is still required before replacing d1.

## Quality on unseen close-lookalike cases

Top-1 is strict exact-file correctness. MRR/MAP count strong (label 3) and exact (label 4) files as acceptable. Wrong-first means the first file is irrelevant, weak, or partial (labels 0-2).

| Model | Top-1 | MRR | nDCG | MAP | Exact first | Strong first | Wrong first | Median ms/query | Size |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| trained-lookalike-minilm-int8-onnx | 0.870 | 1.000 | 0.980 | 0.996 | 167/192 | 25/192 | 0/192 | 37 | 24 MB |
| trained-lookalike-minilm-fp32-onnx | 0.870 | 1.000 | 0.980 | 0.996 | 167/192 | 25/192 | 0/192 | 20 | 92 MB |
| trained-lookalike-minilm-pytorch | 0.870 | 1.000 | 0.980 | 0.996 | 167/192 | 25/192 | 0/192 | 30 | 92 MB |
| cross-encoder/ms-marco-MiniLM-L6-v2 | 0.724 | 0.893 | 0.931 | 0.872 | 139/192 | 12/192 | 41/192 | 30 | 91 MB |
| previous-kondo-minilm-int8-onnx | 0.885 | 0.945 | 0.961 | 0.893 | 170/192 | 1/192 | 21/192 | 36 | 24 MB |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx | 0.719 | 0.893 | 0.931 | 0.874 | 138/192 | 13/192 | 41/192 | 37 | 24 MB |
| BAAI/bge-reranker-base | 0.688 | 0.859 | 0.917 | 0.841 | 132/192 | 6/192 | 54/192 | 194 | 1112 MB |
| d1-2B-Q4_K_M-systemone-current-app | 0.880 | 0.995 | 0.978 | 0.993 | 169/192 | 21/192 | 2/192 | 2001 | 1100 MB |

Exact-or-strong first was 192/192 for the retrained model, 171/192 for the prior small model, and 190/192 for d1. The small strict-top-1 decrease is therefore ordering between positive near-duplicates, not wrong files first.

## Wrong-first by close-lookalike scenario

| Scenario | New wrong | Previous wrong | Best existing wrong | d1 wrong | New top-1 | Previous top-1 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| boarding_pass_close_itinerary | 0/24 | 0/24 | 0/24 | 0/24 | 1.000 | 1.000 |
| lease_close_signed_contract | 0/24 | 11/24 | 0/24 | 0/24 | 1.000 | 0.500 |
| medical_bill_close_eob | 0/24 | 0/24 | 0/24 | 0/24 | 1.000 | 1.000 |
| paid_invoice_close_unpaid | 0/24 | 7/24 | 9/24 | 0/24 | 0.583 | 0.708 |
| receipt_close_paid_invoice | 0/24 | 0/24 | 0/24 | 1/24 | 1.000 | 1.000 |
| signed_contract_close_lease | 0/24 | 0/24 | 12/24 | 0/24 | 1.000 | 1.000 |
| signed_contract_close_unsigned | 0/24 | 0/24 | 12/24 | 1/24 | 1.000 | 1.000 |
| unpaid_invoice_close_paid | 0/24 | 3/24 | 8/24 | 0/24 | 0.375 | 0.875 |

## Residual wrong-first examples for the retrained model

None in the held-out close-lookalike set.

## Original-distribution regression check

| Model | Top-1 | MRR | nDCG | Wrong first |
| --- | ---: | ---: | ---: | ---: |
| trained-lookalike-minilm-int8-onnx | 0.917 | 1.000 | 0.987 | 0/192 |
| trained-lookalike-minilm-fp32-onnx | 0.932 | 1.000 | 0.990 | 0/192 |
| trained-lookalike-minilm-pytorch | 0.932 | 1.000 | 0.990 | 0/192 |
| cross-encoder/ms-marco-MiniLM-L6-v2 | 0.859 | 0.964 | 0.971 | 14/192 |
| previous-kondo-minilm-int8-onnx | 0.953 | 0.990 | 0.988 | 4/192 |
| cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx | 0.844 | 0.961 | 0.968 | 15/192 |
| BAAI/bge-reranker-base | 0.859 | 0.971 | 0.970 | 11/192 |

## Data separation and training

- The lookalike test uses the disjoint test people/company/airline vocabularies and test-only request templates. Exact query/candidate pair overlap with lookalike training data: 0.
- Training combined the original synthetic distribution with contrastive close-lookalike cases and a weighted positive-vs-negative pairwise margin loss. Validation cases were held out from training.
- The comparison above scores every model on exactly the same held-out cases. d1 uses the exact pinned GGUF and the same batched `/v1/systemone` payload shape as Kondo's current `CandidateReranker.swift` path.
- Boat usage for this follow-up: 1.89 default-size hours (6795 normalized seconds).
