"""Interleaved warm-latency benchmark for selected ONNX rankers."""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

from common import load_cases, percentile
from evaluate import OnnxScorer


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("training/file_ranker/data/test.jsonl"))
    parser.add_argument("--model", action="append", required=True, metavar="NAME=PATH")
    parser.add_argument("--output", type=Path, default=Path("training/file_ranker/artifacts/benchmark-onnx.json"))
    parser.add_argument("--rounds", type=int, default=2)
    parser.add_argument("--max-cases", type=int, default=0)
    args = parser.parse_args()

    cases = load_cases(args.data)
    if args.max_cases:
        cases = cases[:args.max_cases]
    scorers = []
    for spec in args.model:
        name, path = spec.split("=", 1)
        scorers.append((name, OnnxScorer(path)))

    warmup_cases = cases[:8]
    for name, scorer in scorers:
        for case in warmup_cases:
            scorer.score_case(case)

    latencies = {name: [] for name, _ in scorers}
    for round_index in range(args.rounds):
        ordered = scorers if round_index % 2 == 0 else list(reversed(scorers))
        for case in cases:
            for name, scorer in ordered:
                started = time.perf_counter()
                scorer.score_case(case)
                latencies[name].append((time.perf_counter() - started) * 1000)

    results = []
    for name, scorer in scorers:
        values = latencies[name]
        results.append({
            "model": name,
            "measurements": len(values),
            "median_ms_per_query": percentile(values, 0.5),
            "p95_ms_per_query": percentile(values, 0.95),
            "mean_ms_per_query": sum(values) / len(values),
            "model_bytes": scorer.model_bytes,
        })
    output = {"cases": len(cases), "rounds": args.rounds, "results": results}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(output, indent=2, sort_keys=True), encoding="utf-8")
    print(json.dumps(output, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
