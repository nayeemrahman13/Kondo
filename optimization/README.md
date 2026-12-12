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
