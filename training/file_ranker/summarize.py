"""Combine ML and d1 evaluations into a compact report."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

from common import load_cases, ranking_metrics


def fmt_bytes(value):
    if value is None:
        return "?"
    return f"{value / 1_000_000:.0f} MB"


def quality_keys(metrics):
    return {key: metrics[key] for key in ["cases", "top1", "mrr", "ndcg", "map"]}


def correct_ids(cases, scores, only_ids=None):
    correct = set()
    for case in cases:
        if only_ids is not None and case["case_id"] not in only_ids:
            continue
        if case["case_id"] not in scores:
            continue
        labels = [int(c["label"]) for c in case["candidates"]]
        best_label = max(labels)
        best_indices = {i for i, label in enumerate(labels) if label == best_label}
        values = scores[case["case_id"]]
        predicted = max(range(len(values)), key=lambda i: values[i])
        if predicted in best_indices:
            correct.add(case["case_id"])
    return correct


def first_label_counts(cases, scores):
    counts = {label: 0 for label in range(5)}
    total = 0
    for case in cases:
        values = scores.get(case["case_id"])
        if values is None:
            continue
        predicted = max(range(len(values)), key=lambda i: values[i])
        counts[int(case["candidates"][predicted]["label"])] += 1
        total += 1
    return counts, total


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("training/file_ranker/data/test.jsonl"))
    parser.add_argument("--ml", type=Path, default=Path("training/file_ranker/artifacts/evaluation-ml.json"))
    parser.add_argument("--d1", type=Path, default=Path("training/file_ranker/artifacts/evaluation-d1.json"))
    parser.add_argument("--benchmark", type=Path, default=None)
    parser.add_argument("--output", type=Path, default=Path("training/file_ranker/artifacts/report.json"))
    args = parser.parse_args()

    benchmark_rows = {}
    if args.benchmark and args.benchmark.exists():
        benchmark = json.loads(args.benchmark.read_text())
        benchmark_rows = {row["model"]: row for row in benchmark["results"]}

    all_cases = load_cases(args.data)
    ml = json.loads(args.ml.read_text())
    d1 = json.loads(args.d1.read_text())
    d1_ids = set(d1["scores"])

    ml_score_tables = {}
    for result in ml["results"]:
        name = result["model"]
        score_file = args.ml.parent / ml["score_files"][name]
        ml_score_tables[name] = json.loads(score_file.read_text())
    common_ml_ids = None
    for table in ml_score_tables.values():
        ids = set(table)
        common_ml_ids = ids if common_ml_ids is None else common_ml_ids & ids
    comparison_ids = d1_ids & (common_ml_ids or set())
    d1_cases = [case for case in all_cases if case["case_id"] in comparison_ids]

    rows = []
    for result in ml["results"]:
        name = result["model"]
        full_scores = ml_score_tables[name]
        subset_scores = {case["case_id"]: full_scores[case["case_id"]] for case in d1_cases}
        subset = ranking_metrics(d1_cases, subset_scores)
        full_test = {key: result.get(key) for key in ["cases", "top1", "mrr", "ndcg", "map", "median_ms_per_query", "p95_ms_per_query", "model_bytes"]}
        if name in benchmark_rows:
            for key in ["median_ms_per_query", "p95_ms_per_query", "model_bytes"]:
                full_test[key] = benchmark_rows[name][key]
        subset_first_labels, subset_first_total = first_label_counts(d1_cases, full_scores)
        full_first_labels, full_first_total = first_label_counts(all_cases, full_scores)
        rows.append({
            "model": name,
            "full_test": full_test,
            "d1_subset": quality_keys(subset),
            "d1_subset_first_labels": subset_first_labels,
            "d1_subset_first_total": subset_first_total,
            "full_first_labels": full_first_labels,
            "full_first_total": full_first_total,
        })
    d1_subset_metrics = ranking_metrics(d1_cases, d1["scores"])
    d1_first_labels, d1_first_total = first_label_counts(d1_cases, d1["scores"])
    rows.append({
        "model": d1["metrics"]["model"],
        "full_test": None,
        "d1_subset": quality_keys(d1_subset_metrics),
        "d1_subset_first_labels": d1_first_labels,
        "d1_subset_first_total": d1_first_total,
        "speed": {key: d1["metrics"][key] for key in ["median_ms_per_query", "p95_ms_per_query", "model_bytes", "startup_seconds"]},
    })

    trained_name = "trained-kondo-minilm-int8-onnx"
    comparisons = []
    trained_scores = ml_score_tables.get(trained_name)
    if trained_scores:
        for result in ml["results"]:
            name = result["model"]
            if name == trained_name:
                continue
            other_scores = ml_score_tables[name]
            shared_full_ids = set(trained_scores) & set(other_scores)
            shared_subset_ids = shared_full_ids & comparison_ids
            trained_correct = correct_ids(all_cases, trained_scores, shared_full_ids)
            other_correct = correct_ids(all_cases, other_scores, shared_full_ids)
            trained_correct_subset = correct_ids(d1_cases, trained_scores, shared_subset_ids)
            other_correct_subset = correct_ids(d1_cases, other_scores, shared_subset_ids)
            comparisons.append({
                "against": name,
                "trained_only_full": len(trained_correct - other_correct),
                "other_only_full": len(other_correct - trained_correct),
                "trained_only_d1_subset": len(trained_correct_subset - other_correct_subset),
                "other_only_d1_subset": len(other_correct_subset - trained_correct_subset),
                "full_cases": len(shared_full_ids),
            })
        shared_d1_ids = set(trained_scores) & set(d1["scores"]) & comparison_ids
        trained_correct_d1_subset = correct_ids(d1_cases, trained_scores, shared_d1_ids)
        d1_correct_subset = correct_ids(d1_cases, d1["scores"], shared_d1_ids)
        comparisons.append({
            "against": d1["metrics"]["model"],
            "trained_only_full": None,
            "other_only_full": None,
            "trained_only_d1_subset": len(trained_correct_d1_subset - d1_correct_subset),
            "other_only_d1_subset": len(d1_correct_subset - trained_correct_d1_subset),
        })

    scenario_rows = []
    score_tables = {
        name: table for name, table in ml_score_tables.items()
        if name in {"trained-kondo-minilm-int8-onnx", "cross-encoder/ms-marco-MiniLM-L6-v2", "BAAI/bge-reranker-base"}
    }
    for scenario in sorted({case["scenario"] for case in all_cases}):
        subset_cases = [case for case in all_cases if case["scenario"] == scenario]
        row = {"scenario": scenario, "cases": len(subset_cases)}
        for name, table in score_tables.items():
            scored_cases = [case for case in subset_cases if case["case_id"] in table]
            subset_scores = {case["case_id"]: table[case["case_id"]] for case in scored_cases}
            row[name] = ranking_metrics(scored_cases, subset_scores)["top1"] if scored_cases else None
        scenario_rows.append(row)

    training_metrics = {}
    training_metrics_path = args.ml.parent / "kondo-file-ranker-minilm-l6-int8" / "training_metrics.json"
    if training_metrics_path.exists():
        training_metrics = json.loads(training_metrics_path.read_text())

    row_by_name = {row["model"]: row for row in rows}
    trained = row_by_name.get("trained-kondo-minilm-int8-onnx")
    baseline = row_by_name.get("cross-encoder/ms-marco-MiniLM-L6-v2-int8-perchannel-onnx")
    d1_row = row_by_name.get(d1["metrics"]["model"])

    lines = [
        "# Kondo file-ranker training report",
        "",
        "All cases are synthetic held-out file/search/upload examples generated with disjoint test names, vendors, and request phrasings. Latency is warm inference for one batch of six candidates on the boat.dev large CPU sandbox (8 vCPU, 16 GB RAM); the trained int8 and quantized MS MARCO rows use interleaved repeated measurements.",
    ]
    if trained and baseline and d1_row:
        speedup = d1_row["speed"]["median_ms_per_query"] / trained["full_test"]["median_ms_per_query"]
        baseline_delta = trained["full_test"]["top1"] - baseline["full_test"]["top1"]
        beat_baseline = baseline_delta > 0
        beat_d1_top1 = trained["d1_subset"]["top1"] > d1_row["d1_subset"]["top1"]
        comparison = (
            f"the 24 MB trained int8 model reached {trained['full_test']['top1']:.3f} top-1 vs {baseline['full_test']['top1']:.3f} "
            f"for the strongest quantized existing baseline at the same warm latency, and {trained['d1_subset']['top1']:.3f} vs "
            f"{d1_row['d1_subset']['top1']:.3f} for d1 on the exact comparison subset while running about {speedup:.0f}× faster"
        )
        if beat_baseline and beat_d1_top1:
            verdict = "Training was worth it as a prototype: " + comparison + ". "
        elif beat_baseline:
            verdict = "Training had mixed value as a prototype: " + comparison + ", but it did not beat d1 top-1. "
        else:
            verdict = "Training was not worth it on these synthetic cases: " + comparison + ". "
        if trained["d1_subset"]["mrr"] < d1_row["d1_subset"]["mrr"] or trained["d1_subset"]["map"] < d1_row["d1_subset"]["map"]:
            verdict += "It did not beat d1 on MRR or MAP. "
        verdict += "These synthetic cases cannot establish production accuracy; validate in shadow mode before replacing d1."
        lines += [
            "",
            "## Verdict",
            "",
            verdict,
        ]
    lines += [
        "",
        "## Quality on the exact d1 comparison subset",
        "",
        "| Model | Top-1 | MRR | nDCG | MAP |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for row in rows:
        subset = row["d1_subset"]
        lines.append("| {model} | {top1:.3f} | {mrr:.3f} | {ndcg:.3f} | {mapv:.3f} |".format(
            model=row["model"], top1=subset["top1"], mrr=subset["mrr"], ndcg=subset["ndcg"], mapv=subset["map"]))

    lines += [
        "",
        "## First-file outcome on the exact d1 comparison subset",
        "",
        "Top-1 is strict: the first file must be the synthetic exact target (label 4). MRR and MAP treat strong (label 3) and exact (label 4) files as acceptable; because every case includes a strong near-duplicate, MRR can be 1.000 even when the exact target is not first. Wrong-first here means the first file is irrelevant, weak, or partial (labels 0-2).",
        "",
        "| Model | Exact first | Strong first | Wrong first |",
        "| --- | ---: | ---: | ---: |",
    ]
    for row in rows:
        counts = row["d1_subset_first_labels"]
        total = row["d1_subset_first_total"]
        exact = counts[4]
        strong = counts[3]
        wrong = counts[0] + counts[1] + counts[2]
        lines.append(f"| {row['model']} | {exact}/{total} ({exact / total:.3f}) | {strong}/{total} ({strong / total:.3f}) | {wrong}/{total} ({wrong / total:.3f}) |")

    lines += [
        "",
        "## Full 192-case quality and warm speed",
        "",
        "| Model | Top-1 | MRR | nDCG | Median ms/query (6 candidates) | p95 ms/query | Size |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for row in rows:
        if row["model"].startswith("d1-"):
            speed = row["speed"]
            lines.append("| {model} | — | — | — | {med:.0f} | {p95:.0f} | {size} |".format(
                model=row["model"], med=speed["median_ms_per_query"], p95=speed["p95_ms_per_query"], size=fmt_bytes(speed.get("model_bytes"))))
        else:
            full = row["full_test"]
            lines.append("| {model} | {top1:.3f} | {mrr:.3f} | {ndcg:.3f} | {med:.0f} | {p95:.0f} | {size} |".format(
                model=row["model"], top1=full["top1"], mrr=full["mrr"], ndcg=full["ndcg"],
                med=full["median_ms_per_query"], p95=full["p95_ms_per_query"], size=fmt_bytes(full.get("model_bytes"))))
    if training_metrics:
        lines += [
            "",
            "## Training",
            "",
            f"- Base model: `{training_metrics.get('base_model')}`; {training_metrics.get('train_pairs')} pairs from {training_metrics.get('train_cases')} synthetic train cases; {training_metrics.get('optimizer_steps')} optimizer steps in {training_metrics.get('train_seconds', 0) / 60:.1f} minutes on the boat machine.",
            f"- Validation: top-1 {training_metrics.get('validation', {}).get('top1', 0):.3f}, MRR {training_metrics.get('validation', {}).get('mrr', 0):.3f}, nDCG {training_metrics.get('validation', {}).get('ndcg', 0):.3f}.",
        ]

    if scenario_rows:
        lines += [
            "",
            "## Full-test top-1 by scenario",
            "",
            "| Scenario | Trained int8 | MS MARCO MiniLM | BGE reranker base |",
            "| --- | ---: | ---: | ---: |",
        ]
        def metric_text(value):
            return "—" if value is None else f"{value:.3f}"

        for row in scenario_rows:
            lines.append("| {scenario} | {trained} | {ms} | {bge} |".format(
                scenario=row["scenario"], trained=metric_text(row.get("trained-kondo-minilm-int8-onnx")),
                ms=metric_text(row.get("cross-encoder/ms-marco-MiniLM-L6-v2")), bge=metric_text(row.get("BAAI/bge-reranker-base"))))

    if comparisons:
        lines += [
            "",
            "## Top-1 head-to-head against the trained int8 model",
            "",
            "| Comparison | Trained only correct | Other only correct | Cases |",
            "| --- | ---: | ---: | ---: |",
        ]
        for comparison in comparisons:
            if comparison["trained_only_full"] is None:
                cases = len(d1_cases)
                trained_only = comparison["trained_only_d1_subset"]
                other_only = comparison["other_only_d1_subset"]
                label = comparison["against"] + " (d1 subset)"
            else:
                cases = comparison.get("full_cases", len(all_cases))
                trained_only = comparison["trained_only_full"]
                other_only = comparison["other_only_full"]
                label = comparison["against"] + " (full test)"
            lines.append(f"| {label} | {trained_only} | {other_only} | {cases} |")
        lines.append("")

    lines += [
        "",
        "The d1 row uses the exact pinned `d1-2B-Q4_K_M.gguf` and upstream Linux llama.cpp b13656, with the same batched `/v1/systemone` payload shape as `CandidateReranker.swift`. d1 quality is measured on a 48-case subset because CPU prompt evaluation is slow; the first table scores every model on exactly those same 48 held-out cases. The second table uses all 192 cases for the smaller models.",
    ]
    report = {"rows": rows, "top1_comparisons": comparisons, "scenario_rows": scenario_rows, "training_metrics": training_metrics, "markdown_table": "\n".join(lines)}
    args.output.write_text(json.dumps(report, indent=2, sort_keys=True), encoding="utf-8")
    (args.output.parent / "REPORT.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
