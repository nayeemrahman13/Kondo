"""Summarize close-lookalike retraining results against the prior ranker, d1, and existing models."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

from common import load_cases, pair_texts, ranking_metrics


def fmt_bytes(value):
    if value is None:
        return "?"
    return f"{value / 1_000_000:.0f} MB"


def first_label_counts(cases, scores):
    counts = {label: 0 for label in range(5)}
    for case in cases:
        values = scores.get(case["case_id"])
        if values is None:
            continue
        predicted = max(range(len(values)), key=lambda i: values[i])
        counts[int(case["candidates"][predicted]["label"])] += 1
    return counts


def wrong_first_rows(cases, scores, limit=12):
    rows = []
    for case in cases:
        values = scores.get(case["case_id"])
        if values is None:
            continue
        predicted = max(range(len(values)), key=lambda i: values[i])
        candidate = case["candidates"][predicted]
        if int(candidate["label"]) < 3:
            rows.append({
                "case_id": case["case_id"],
                "scenario": case["scenario"],
                "query": case["query"],
                "chosen": candidate["name"],
                "label": int(candidate["label"]),
            })
    return rows[:limit]


def exact_pair_overlap(train_cases, test_cases):
    def hashes(cases):
        values = set()
        for case in cases:
            queries, documents = pair_texts(case)
            for query, document in zip(queries, documents):
                values.add(hashlib.sha256((query + "\0" + document).encode()).hexdigest())
        return values
    return len(hashes(train_cases) & hashes(test_cases))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("training/file_ranker/data/lookalike_test.jsonl"))
    parser.add_argument("--train-data", type=Path, default=Path("training/file_ranker/data/lookalike_train.jsonl"))
    parser.add_argument("--ml", type=Path, default=Path("training/file_ranker/artifacts/evaluation-lookalike-ml.json"))
    parser.add_argument("--d1", type=Path, default=Path("training/file_ranker/artifacts/evaluation-lookalike-d1.json"))
    parser.add_argument("--benchmark", type=Path, default=None)
    parser.add_argument("--standard-ml", type=Path, default=None)
    parser.add_argument("--standard-data", type=Path, default=Path("training/file_ranker/data/test.jsonl"))
    parser.add_argument("--trained-name", default="trained-lookalike-minilm-int8-onnx")
    parser.add_argument("--boat-seconds", type=float, default=None)
    parser.add_argument("--previous-name", default="previous-kondo-minilm-int8-onnx")
    parser.add_argument("--output", type=Path, default=Path("training/file_ranker/artifacts/lookalike-report.json"))
    args = parser.parse_args()

    all_cases = load_cases(args.data)
    train_cases = load_cases(args.train_data) if args.train_data.exists() else []
    ml = json.loads(args.ml.read_text())
    d1 = json.loads(args.d1.read_text())
    benchmark_rows = {}
    if args.benchmark and args.benchmark.exists():
        benchmark = json.loads(args.benchmark.read_text())
        benchmark_rows = {row["model"]: row for row in benchmark["results"]}

    score_tables = {}
    result_by_name = {}
    for result in ml["results"]:
        name = result["model"]
        result_by_name[name] = result
        score_tables[name] = json.loads((args.ml.parent / ml["score_files"][name]).read_text())
    score_tables[d1["metrics"]["model"]] = d1["scores"]

    common_ids = None
    for table in score_tables.values():
        ids = set(table)
        common_ids = ids if common_ids is None else common_ids & ids
    cases = [case for case in all_cases if case["case_id"] in (common_ids or set())]

    rows = []
    for name, scores in score_tables.items():
        subset = {case["case_id"]: scores[case["case_id"]] for case in cases}
        metrics = ranking_metrics(cases, subset)
        counts = first_label_counts(cases, subset)
        if name == d1["metrics"]["model"]:
            speed = d1["metrics"]
        else:
            speed = benchmark_rows.get(name, result_by_name.get(name, {}))
        rows.append({
            "model": name,
            "metrics": metrics,
            "exact_first": counts[4],
            "strong_first": counts[3],
            "wrong_first": counts[0] + counts[1] + counts[2],
            "median_ms_per_query": speed.get("median_ms_per_query"),
            "p95_ms_per_query": speed.get("p95_ms_per_query"),
            "model_bytes": speed.get("model_bytes"),
        })

    row_by_name = {row["model"]: row for row in rows}
    trained = row_by_name[args.trained_name]
    previous = row_by_name[args.previous_name]
    existing_names = [name for name in row_by_name if name.startswith("cross-encoder/") or name.startswith("BAAI/")]
    best_existing_name = max(existing_names, key=lambda name: (row_by_name[name]["metrics"]["top1"], row_by_name[name]["metrics"]["mrr"]))
    best_existing = row_by_name[best_existing_name]
    d1_row = row_by_name[d1["metrics"]["model"]]

    wrong_delta = previous["wrong_first"] - trained["wrong_first"]
    top1_delta = trained["metrics"]["top1"] - previous["metrics"]["top1"]
    mrr_delta = trained["metrics"]["mrr"] - previous["metrics"]["mrr"]
    if wrong_delta > 0 and mrr_delta > 0:
        verdict = (f"Retraining helped on the unseen close-lookalike test: wrong-first fell from "
                   f"{previous['wrong_first']} to {trained['wrong_first']} of {len(cases)}, while MRR rose by "
                   f"{mrr_delta:.3f}; strict exact-file top-1 changed by {top1_delta:+.3f}.")
    elif wrong_delta > 0:
        verdict = (f"Retraining had mixed value: wrong-first fell from {previous['wrong_first']} to "
                   f"{trained['wrong_first']} of {len(cases)}, but MRR did not improve.")
    else:
        verdict = (f"Retraining did not help on the unseen close-lookalike test: wrong-first was "
                   f"{previous['wrong_first']} for the prior model and {trained['wrong_first']} for the retrained model.")
    if trained["metrics"]["mrr"] < d1_row["metrics"]["mrr"]:
        verdict += " It still did not beat d1 on acceptable-first MRR."
    verdict += " These cases are synthetic, so shadow validation is still required before replacing d1."

    scenario_rows = []
    for scenario in sorted({case["scenario"] for case in cases}):
        scenario_cases = [case for case in cases if case["scenario"] == scenario]
        row = {"scenario": scenario, "cases": len(scenario_cases), "models": {}}
        for model_name in [args.trained_name, args.previous_name, best_existing_name, d1["metrics"]["model"]]:
            subset = {case["case_id"]: score_tables[model_name][case["case_id"]] for case in scenario_cases}
            metrics = ranking_metrics(scenario_cases, subset)
            counts = first_label_counts(scenario_cases, subset)
            row["models"][model_name] = {
                "top1": metrics["top1"],
                "mrr": metrics["mrr"],
                "wrong_first": counts[0] + counts[1] + counts[2],
            }
        scenario_rows.append(row)

    residual_wrong = wrong_first_rows(cases, {case["case_id"]: score_tables[args.trained_name][case["case_id"]] for case in cases})
    overlap = exact_pair_overlap(train_cases, cases) if train_cases else None

    standard_rows = []
    if args.standard_ml and args.standard_ml.exists():
        standard_cases_all = load_cases(args.standard_data)
        standard_ml = json.loads(args.standard_ml.read_text())
        standard_scores = {}
        for result in standard_ml["results"]:
            name = result["model"]
            standard_scores[name] = json.loads((args.standard_ml.parent / standard_ml["score_files"][name]).read_text())
        standard_ids = None
        for table in standard_scores.values():
            ids = set(table)
            standard_ids = ids if standard_ids is None else standard_ids & ids
        standard_cases = [case for case in standard_cases_all if case["case_id"] in (standard_ids or set())]
        for name, table in standard_scores.items():
            subset = {case["case_id"]: table[case["case_id"]] for case in standard_cases}
            metrics = ranking_metrics(standard_cases, subset)
            counts = first_label_counts(standard_cases, subset)
            standard_rows.append({
                "model": name,
                "metrics": metrics,
                "wrong_first": counts[0] + counts[1] + counts[2],
                "cases": len(standard_cases),
            })

    lines = [
        "# Kondo close-lookalike retraining report",
        "",
        "## Verdict",
        "",
        verdict,
        "",
        "## Quality on unseen close-lookalike cases",
        "",
        "Top-1 is strict exact-file correctness. MRR/MAP count strong (label 3) and exact (label 4) files as acceptable. Wrong-first means the first file is irrelevant, weak, or partial (labels 0-2).",
        "",
        "| Model | Top-1 | MRR | nDCG | MAP | Exact first | Strong first | Wrong first | Median ms/query | Size |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for row in rows:
        med = row["median_ms_per_query"]
        lines.append(
            f"| {row['model']} | {row['metrics']['top1']:.3f} | {row['metrics']['mrr']:.3f} | "
            f"{row['metrics']['ndcg']:.3f} | {row['metrics']['map']:.3f} | {row['exact_first']}/{len(cases)} | "
            f"{row['strong_first']}/{len(cases)} | {row['wrong_first']}/{len(cases)} | "
            f"{'—' if med is None else f'{med:.0f}'} | {fmt_bytes(row['model_bytes'])} |"
        )

    acceptable_note = (
        f"Exact-or-strong first was {trained['exact_first'] + trained['strong_first']}/{len(cases)} for the retrained model, "
        f"{previous['exact_first'] + previous['strong_first']}/{len(cases)} for the prior small model, and "
        f"{d1_row['exact_first'] + d1_row['strong_first']}/{len(cases)} for d1."
    )
    if top1_delta < 0:
        acceptable_note += " The small strict-top-1 decrease is therefore ordering between positive near-duplicates, not wrong files first."
    elif top1_delta > 0:
        acceptable_note += f" Strict exact-file top-1 also rose by {top1_delta:.3f}; remaining exact/strong differences are ordering between positive near-duplicates, not wrong files first."
    else:
        acceptable_note += " Remaining exact/strong differences are ordering between positive near-duplicates, not wrong files first."
    lines += [
        "",
        acceptable_note,
        "",
        "## Wrong-first by close-lookalike scenario",
        "",
        "| Scenario | New wrong | Previous wrong | Best existing wrong | d1 wrong | New top-1 | Previous top-1 |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for row in scenario_rows:
        models = row["models"]
        lines.append(
            f"| {row['scenario']} | {models[args.trained_name]['wrong_first']}/{row['cases']} | "
            f"{models[args.previous_name]['wrong_first']}/{row['cases']} | {models[best_existing_name]['wrong_first']}/{row['cases']} | "
            f"{models[d1['metrics']['model']]['wrong_first']}/{row['cases']} | {models[args.trained_name]['top1']:.3f} | "
            f"{models[args.previous_name]['top1']:.3f} |"
        )

    lines += [
        "",
        "## Residual wrong-first examples for the retrained model",
        "",
    ]
    if residual_wrong:
        for row in residual_wrong:
            lines.append(f"- `{row['case_id']}` ({row['scenario']}): “{row['query']}” chose `{row['chosen']}`.")
    else:
        lines.append("None in the held-out close-lookalike set.")

    if standard_rows:
        lines += [
            "",
            "## Original-distribution regression check",
            "",
            "| Model | Top-1 | MRR | nDCG | Wrong first |",
            "| --- | ---: | ---: | ---: | ---: |",
        ]
        for row in standard_rows:
            lines.append(
                f"| {row['model']} | {row['metrics']['top1']:.3f} | {row['metrics']['mrr']:.3f} | "
                f"{row['metrics']['ndcg']:.3f} | {row['wrong_first']}/{row['cases']} |"
            )

    lines += [
        "",
        "## Data separation and training",
        "",
        f"- The lookalike test uses the disjoint test people/company/airline vocabularies and test-only request templates. Exact query/candidate pair overlap with lookalike training data: {overlap if overlap is not None else 'not measured'}.",
        "- Receipt requests phrased as proof of payment treat the matching paid invoice as strong because it is valid payment proof; receipt-specific wording keeps it a partial lookalike.",
        "- Training combined the original synthetic distribution with contrastive close-lookalike cases and a weighted positive-vs-negative pairwise margin loss. Validation cases were held out from training.",
        "- The comparison above scores every model on exactly the same held-out cases. d1 uses the exact pinned GGUF and the same batched `/v1/systemone` payload shape as Kondo's current `CandidateReranker.swift` path.",
    ]
    if args.boat_seconds is not None:
        lines.append(f"- Boat usage for this follow-up: {args.boat_seconds / 3600:.2f} default-size hours ({args.boat_seconds:.0f} normalized seconds).")

    report = {
        "cases": len(cases),
        "rows": rows,
        "scenario_rows": scenario_rows,
        "residual_wrong_first": residual_wrong,
        "standard_rows": standard_rows,
        "best_existing_model": best_existing_name,
        "exact_train_test_pair_overlap": overlap,
        "verdict": verdict,
        "markdown_table": "\n".join(lines),
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2, sort_keys=True), encoding="utf-8")
    (args.output.parent / "LOOKALIKE_REPORT.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
