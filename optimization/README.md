# D1-2B decision optimization

This development benchmark measures the cost and output of adding four yes/no questions to a single payment-evidence decision. It uses eight synthetic text snippets and a local System One endpoint. It reads no user documents and downloads no models.

Run from the repository root with Python 3.12+, a System One compatible llama-server, and the Kondo GGUF files already installed.

```sh
mkdir -p build
python3 optimization/benchmark.py > build/side-questions.json
```

Use `--server /path/to/llama-server` to test a specific Kondo build and `--models /path/to/models` to override the model directory. Server logs go to stderr. The script starts its own loopback server, warms both configurations, alternates request order, and stops the server on exit.

## Reading the results

The JSON records elapsed milliseconds and raw yes probabilities in question order. The summary thresholds the first answer at 0.5 in both conditions. The fixture treats a merchant receipt or paid invoice as sufficient evidence and a statement entry alone as insufficient.

The initial local run with Kondo 0.2.0 measured 375 ms for one question and 1,000 ms for five (warm medians). Both misclassified the statement. This checks the inference path only. No DSPy optimization or fitted weights are involved.

For a learned combiner, keep these cases for development. Use separate labeled training, validation, and test documents grouped by source and template. Compare against a tuned single-question threshold and report false positives, missed matches, and latency on held-out data before changing the app.

## Runtime profiles

Use the same packaged helper for all three runs. The baseline preserves the original backend discovery behavior. A Homebrew installation may already find Metal.

```sh
helper=macos-app/dist/Kondo.app/Contents/Helpers/llama-server
for profile in baseline metal optimized; do
  python3 optimization/benchmark.py --server "$helper" --profile "$profile" > "build/$profile.json"
done
```

The benchmark reports health-check startup separately from warm request latency. The optimized profile represents text inference before the first image. The app restarts the server once with the vision projector on the first image request, then keeps vision available until the server unloads. This saves memory on text workloads at the cost of that first switch.

| Bundled helper on M5 Pro, 24 GiB | 1 question | 5 questions |
| --- | ---: | ---: |
| Original launch | 381 ms | 1,004 ms |
| Explicit Metal | 32 ms | 53 ms |
| Explicit Metal, one slot, 8,192 context, text only | 33 ms | 55 ms |

All 48 answers agreed at a 0.5 threshold. The two Metal profiles had identical scores. The largest change from CPU to Metal was 0.0401 or less. The bank statement still triggered a false positive.

During a separate profile sweep, the warm single-slot helper used about 1,224 MiB resident for text and 1,489 MiB with vision loaded. Resident size includes file-backed pages. These observations exclude the GUI, extraction, and OCR. Physical batches of 512 and 1,024 failed on a 1,172-token input. The app retains an 8,192-token physical batch.

## Runtime verification

To exercise the Swift engine with the installed model and a packaged helper, run from the repository root.

```sh
export KONDO_TEST_SERVER="$PWD/macos-app/dist/Kondo.app/Contents/Helpers/llama-server"
cd macos-app
swift test -c release
```

The opt-in test uses concurrent synthetic requests and the app icon. It simulates a memory pressure notification through the handler and uses a shortened idle timeout. Normal idle timeouts are 30 seconds through 8 GiB, 120 seconds through 16 GiB, and 300 seconds above 16 GiB.

The release target is an 8 GiB base M1 MacBook Air. Repeat the profiles and lifecycle test there with a typical browser workload. Check physical footprint, memory pressure, swap growth, and time to the first image when switching from text. The M5 results do not establish M1 performance.

## Payment evidence experiment

Run `python3 optimization/benchmark.py --payments --server "$helper" > build/payments.json` for a local logistic regression experiment with four fixed side questions. The weights train on 24 synthetic snippets. Another 12 select the two thresholds independently. The last 12 evaluate them. No real user documents, cloud services or DSPy reflection calls are involved.

On the M5 Pro both approaches selected a threshold of 0.70 and made one false negative and no false positives on the test split. The Brier score went from 0.062 to 0.047 with the extra questions, while median latency rose from 31 ms to 51 ms. These small synthetic splits cannot establish a general improvement. The fitted weights are experimental and stay outside the app.

## Side questions in the full organizer request

This experiment uses Kondo's Swift file extractor and default organizer questions. A recording engine captures the request for each synthetic text file before any Finder changes. Python sends paired requests to the local D1 server, alternating order after warmup. The second request adds the four fixed yes/no questions from the payment experiment. This tests a hand-authored side-question set and a fitted logistic regression. It does not run DSPy reflection or contact a hosted model.

Run from the repository root with the packaged helper and local models available.

```sh
mkdir -p build
(cd macos-app && swift build)
bin=$(cd macos-app && swift build --show-bin-path)
swiftc -parse-as-library -target arm64-apple-macosx15.0 -I "$bin" -L "$bin" \
  -lKondoCore -lsqlite3 optimization/ExportRequests.swift -o build/export-requests
python3 optimization/benchmark.py --organizer build/export-requests \
  --server macos-app/dist/Kondo.app/Contents/Helpers/llama-server > build/organizer-study.json
```

The experiment uses the original 24 training and 12 validation snippets. The 48 separate cases in `holdout.py` contain 24 positives followed by 24 negatives. Each positive requires merchant confirmation of a completed purchase. Bank statements, expense claims and reversals are negatives. The thresholds for the baseline and regression each minimize validation errors, with ties favoring the value closest to 0.5. The current Kondo payment threshold is also reported separately.

| Payment decision on 48 synthetic examples | Threshold | Correct | False positives | False negatives | Brier score | Median / p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Current | 0.70 | 42 | 3 | 3 | 0.104 | 199 / 222 ms |
| Baseline tuned on validation | 0.75 | 42 | 3 | 3 | 0.104 | 199 / 222 ms |
| Four additional questions and regression | 0.80 | 37 | 1 | 10 | 0.089 | 232 / 246 ms |

On an M5 Pro with the bundled D1-2B Q4 model, both bank statements moved below the threshold, but seven additional valid payments were missed. The lower Brier score reflects better average probability error on this sample. It did not translate into better classification at the validation-selected threshold. Raw category choices changed on four examples, document type choices on four, and the sensitivity flag on one. Those changes were not independently labeled for correctness.

Keep the original decision for now. This is a small text-only stress test of the payment signal, not an end-to-end retrieval score. Latency covers only the warm inference request. Collect new holdout data before optimizing against these cases.
