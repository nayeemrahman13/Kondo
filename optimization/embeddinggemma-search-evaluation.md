# EmbeddingGemma meaning-search prototype evaluation

Date: 2026-12-23

## What changed

Kondo now keeps its existing filename, metadata, Spotlight-content, intent, and d1 reranking pipeline, and adds a local EmbeddingGemma recall layer beside it:

- `embeddinggemma-300M-qat-Q4_0.gguf` is pinned by size and SHA-256 and served only on `127.0.0.1` by the bundled `llama-server` embedding endpoint. New installations download it during setup; existing installations fetch it once in the background.
- Documents use EmbeddingGemma's `title: <title> | text: <text>` prompt; queries use `task: search result | query: <query>`. Inputs too large for the 2,048-token context retry at halved length rather than being dropped.
- After d1 classifies a supported file, Kondo stores a normalized full-width 768-dimensional vector in the local document index. Existing v5 profiles remain valid and are backfilled with vectors rather than reclassified.
- Before d1 refinement, meaning-only matches are appended after matches produced by the current pipeline rather than replacing or reordering them. Date and file-type constraints remain hard filters. For the fixed six-candidate d1 rerank prompt, up to two slots are reserved for semantic-only candidates; d1 remains responsible for decisions and reranking and may reorder that mixed candidate set as it already does for current matches.
- Files classified as sensitive, and files in `dev_config`, never persist a semantic vector. This is the same boundary as Kondo's existing hashed term index. Such files cannot be recalled by meaning alone; that loss of recall is intentional.

## Retrieval comparison

The comparison uses the same 46 synthetic sample files and 28 queries as the earlier evaluation. The "before" rows are the earlier harness's Kondo-with-d1 rows. The "after" rows reproduce the conservative recall rule in Python: keep the before ordering unchanged, then append eligible semantic matches with cosine similarity at least 0.25. This isolates the recall layer before d1's mixed-candidate reranking.

| Method | Hit@1 | Hit@5 | MRR |
|---|---:|---:|---:|
| Kondo before (d1 pipeline) | 26/28 (92.9%) | 26/28 (92.9%) | 0.929 |
| Kondo + conservative EmbeddingGemma recall | 28/28 (100%) | 28/28 (100%) | 1.000 |
| Raw EmbeddingGemma cosine alone | 22/28 (78.6%) | 23/28 (82.1%) | 0.804 |

The perfect fused score is evidence that the prototype closes these synthetic semantic-recall gaps, not evidence of perfect real-world search. The corpus is small and synthetic. Raw embedding-only retrieval is noticeably noisier, which is why it is not replacing the current ranking.

Queries fixed by the recall layer:

| Query | Before | After |
|---|---|---|
| `machine learning paper about attention` | no result | `attention_paper` first, cosine 0.674 |
| `document proving where I live` | no result | `lease_signed` first, cosine 0.342 |
| `apartment stuff` | no result | `lease-scan.pdf` / `lease_signed` first, cosine 0.426; `lease_renewal` second, cosine 0.390 |

For the `apartment stuff` demonstration, the lease fixture does contain the word `Apartment` in `Apartment 4B`, but it does not contain `stuff` or the phrase `apartment stuff`. Kondo's current all-token matching returns no lease because `stuff` is absent; the embedding vector still recognizes the lease as meaningfully related.

## Sensitive-file handling

Eleven of the 46 fixture files were excluded from semantic indexing because the earlier d1 profiles marked them sensitive or `dev_config`:

`api_env`, `chase_statement`, `drivers_license`, `insurance_card`, `mortgage_statement`, `passport`, `paystub`, `tax1099`, `w2_acme`, `w2_globex`, `wire_details`

This directly addresses the earlier exposure concern: those files do not get a persisted meaning vector that could reveal their contents. The consequence is visible in the evaluation: `mortgage_statement` cannot be found by meaning for `document proving where I live`, while non-sensitive `lease_signed` can. In the saved fixture profile d1 did not mark `lease_signed` sensitive, which is why the demonstration works; if d1 marks a real lease sensitive, Kondo intentionally sacrifices that meaning recall. Embeddings are still derived content rather than encryption, and a file misclassified by d1 as non-sensitive can still be embedded; that is the same classification trust boundary as the existing term index. For non-sensitive files the index stores only a digest of the filename used for the vector, so a rename can refresh the title portion without persisting the raw filename.

## Cost

| Cost | Measured effect |
|---|---:|
| First-setup download | +277,852,192 bytes (278 MB / 265 MiB), a 25.3% increase over d1's 1,099,629,888 bytes |
| Total first-setup download | 1,377,482,080 bytes (1.38 GB / 1.28 GiB), excluding the deferred 203 MB vision adapter |
| Embedding server memory | about 389 MiB RSS on Linux CPU while loaded, rising to about 426 MiB after a 1,009-token stress input |
| Memory lifetime | transient: the embedding server exits after 30 seconds idle or under memory pressure; during bulk indexing it can coexist with the d1 server |
| Index storage | 3,072 bytes of raw float data per embedded document before plist overhead |
| Warm indexing inference | 2.79 seconds for 46 mostly short fixture documents, about 60.7 ms/file; one 1,009-token stress input took 1.10 seconds |
| Warm query inference | mean 15.1 ms/query |
| Cold local-server start plus first query | about 0.68 seconds on Linux CPU |

Indexing and query inference run locally after the one-time model download. File extraction, OCR, d1 classification, and existing search latency are additional and unchanged. The 300 ms search debounce means a warm embedding lookup should usually be hidden behind work the search already performs; a cold server start is the visible worst case.

## Validation and limits

Measured on Linux with llama.cpp b13656 and the exact pinned GGUF. `swiftc -parse` accepts every edited Swift file and the new test file. The full macOS app and Swift test suite could not be built or run in this Linux environment: the package depends on macOS-only Sparkle, CryptoKit, OSLog, AppKit, Vision, PDFKit, and Spotlight APIs.

Therefore these remain untested on a real Mac:

- Xcode compilation and the Swift unit tests.
- The actual SwiftUI search interaction and rendering order.
- Metal-backed llama.cpp behavior, memory use, and speed on Apple silicon.
- The real download/install progress path in Kondo.app.
- Interaction with real Spotlight results, Accessibility upload filtering, and real user libraries.
- Behavioral performance on large or non-synthetic document collections.

The retrieval harness is a Python reproduction of the ranking rule using the earlier evaluation's saved d1 baseline and the exact embedding prompts/model. It does not execute the new Swift `FileSearch` implementation or rerun d1 over the new mixed candidate set.
