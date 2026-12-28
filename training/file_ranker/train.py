"""Fine-tune a MiniLM cross-encoder on synthetic Kondo file/request pairs."""

from __future__ import annotations

import argparse
import json
import math
import random
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F
from torch.nn.utils import clip_grad_norm_
from transformers import AutoModelForSequenceClassification, AutoTokenizer, get_linear_schedule_with_warmup

from common import load_cases, pair_texts, ranking_metrics


def flatten_case(case):
    rows = []
    queries, documents = pair_texts(case)
    for candidate, query, document in zip(case["candidates"], queries, documents):
        rows.append({
            "case_id": case["case_id"],
            "query": query,
            "document": document,
            "label": float(candidate["label"]) / 4.0,
        })
    return rows


def flatten(cases):
    rows = []
    for case in cases:
        rows.extend(flatten_case(case))
    return rows


def positive_negative_ranking_loss(logits, labels, spans, margin, hard_weight, positive_weight):
    losses = []
    for start, end in spans:
        case_logits = logits[start:end]
        case_labels = labels[start:end]
        for left in range(end - start):
            for right in range(left + 1, end - start):
                left_label = float(case_labels[left])
                right_label = float(case_labels[right])
                if left_label == right_label:
                    continue
                high = left if left_label > right_label else right
                low = right if high == left else left
                high_label = max(left_label, right_label)
                low_label = min(left_label, right_label)
                weight = abs(high_label - low_label)
                crossing_positive = (high_label >= 0.75) != (low_label >= 0.75)
                if crossing_positive:
                    weight *= hard_weight
                elif high_label >= 0.75:
                    weight *= positive_weight
                margin_violation = F.softplus(margin - (case_logits[high] - case_logits[low]))
                losses.append(weight * margin_violation)
    if not losses:
        return logits.sum() * 0.0
    return torch.stack(losses).mean()


def tokenize_batch(tokenizer, rows, max_length):
    encoded = tokenizer(
        [row["query"] for row in rows],
        [row["document"] for row in rows],
        padding=True,
        truncation=True,
        max_length=max_length,
        return_tensors="pt",
    )
    labels = torch.tensor([row["label"] for row in rows], dtype=torch.float32)
    return encoded, labels


@torch.no_grad()
def predict_torch(model, tokenizer, cases, batch_size=12, max_length=160):
    model.eval()
    rows = {}
    for case in cases:
        queries, documents = pair_texts(case)
        scores = []
        for start in range(0, len(queries), batch_size):
            encoded = tokenizer(
                queries[start:start + batch_size], documents[start:start + batch_size],
                padding=True, truncation=True, max_length=max_length, return_tensors="pt",
            )
            logits = model(**encoded).logits.squeeze(-1)
            scores.extend(float(x) for x in logits.cpu())
        rows[case["case_id"]] = scores
    return rows


def evaluate_rows(model, tokenizer, cases, max_length):
    scores = predict_torch(model, tokenizer, cases, max_length=max_length)
    return ranking_metrics(cases, scores)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("training/file_ranker/data"))
    parser.add_argument("--output", type=Path, default=Path("training/file_ranker/artifacts/trained"))
    parser.add_argument("--base-model", default="cross-encoder/ms-marco-MiniLM-L6-v2")
    parser.add_argument("--epochs", type=float, default=2.0)
    parser.add_argument("--batch-size", type=int, default=16)
    parser.add_argument("--max-length", type=int, default=160)
    parser.add_argument("--lr", type=float, default=2e-5)
    parser.add_argument("--seed", type=int, default=20261227)
    parser.add_argument("--max-train-cases", type=int, default=0)
    parser.add_argument("--extra-train", action="append", type=Path, default=[])
    parser.add_argument("--extra-validation", action="append", type=Path, default=[])
    parser.add_argument("--ranking-weight", type=float, default=0.0)
    parser.add_argument("--case-batch-size", type=int, default=4)
    parser.add_argument("--pair-margin", type=float, default=0.25)
    parser.add_argument("--hard-pair-weight", type=float, default=4.0)
    parser.add_argument("--positive-pair-weight", type=float, default=0.2)
    parser.add_argument("--select-metric", choices=["top1", "mrr", "ndcg", "map"], default="ndcg")
    args = parser.parse_args()

    random.seed(args.seed)
    np.random.seed(args.seed)
    torch.manual_seed(args.seed)

    train_cases = load_cases(args.data / "train.jsonl")
    if args.max_train_cases:
        train_cases = train_cases[:args.max_train_cases]
    for path in args.extra_train:
        train_cases.extend(load_cases(path))
    validation_cases = load_cases(args.data / "validation.jsonl")
    for path in args.extra_validation:
        validation_cases.extend(load_cases(path))
    train_rows = flatten(train_cases)

    tokenizer = AutoTokenizer.from_pretrained(args.base_model)
    model = AutoModelForSequenceClassification.from_pretrained(args.base_model, num_labels=1)
    model.train()

    use_ranking_loss = args.ranking_weight > 0
    steps_per_epoch = math.ceil(len(train_cases) / args.case_batch_size) if use_ranking_loss else math.ceil(len(train_rows) / args.batch_size)
    total_steps = max(1, int(steps_per_epoch * args.epochs))
    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=0.01)
    scheduler = get_linear_schedule_with_warmup(optimizer, int(total_steps * 0.08), total_steps)
    loss_fn = torch.nn.MSELoss()

    started = time.time()
    best_metric = (-1.0, -1.0)
    best_state = None
    history = []
    completed_steps = 0
    epoch = 0
    while completed_steps < total_steps:
        epoch += 1
        if use_ranking_loss:
            random.shuffle(train_cases)
            batches = []
            for case_start in range(0, len(train_cases), args.case_batch_size):
                rows = []
                spans = []
                for case in train_cases[case_start:case_start + args.case_batch_size]:
                    start_row = len(rows)
                    rows.extend(flatten_case(case))
                    spans.append((start_row, len(rows)))
                batches.append((rows, spans))
        else:
            random.shuffle(train_rows)
            batches = [(train_rows[start:start + args.batch_size], None) for start in range(0, len(train_rows), args.batch_size)]
        for batch, spans in batches:
            if completed_steps >= total_steps:
                break
            encoded, labels = tokenize_batch(tokenizer, batch, args.max_length)
            optimizer.zero_grad(set_to_none=True)
            logits = model(**encoded).logits.squeeze(-1)
            loss = loss_fn(logits, labels)
            if use_ranking_loss:
                ranking_loss = positive_negative_ranking_loss(
                    logits, labels, spans, args.pair_margin, args.hard_pair_weight, args.positive_pair_weight
                )
                loss = loss + args.ranking_weight * ranking_loss
            loss.backward()
            clip_grad_norm_(model.parameters(), 1.0)
            optimizer.step()
            scheduler.step()
            completed_steps += 1
            if completed_steps % 50 == 0 or completed_steps == total_steps:
                print(f"step {completed_steps}/{total_steps} loss={loss.item():.4f}", flush=True)

        metrics = evaluate_rows(model, tokenizer, validation_cases, args.max_length)
        record = {"epoch": epoch, "completed_steps": completed_steps, **metrics}
        history.append(record)
        print("validation " + json.dumps(record, sort_keys=True), flush=True)
        tie_breaker = metrics["top1"] if args.select_metric != "top1" else metrics["mrr"]
        metric_key = (metrics[args.select_metric], tie_breaker)
        if metric_key > best_metric:
            best_metric = metric_key
            best_state = {key: value.detach().cpu().clone() for key, value in model.state_dict().items()}
        model.train()

    if best_state is not None:
        model.load_state_dict(best_state)
    args.output.mkdir(parents=True, exist_ok=True)
    model.save_pretrained(args.output, safe_serialization=True)
    tokenizer.save_pretrained(args.output)
    elapsed = time.time() - started
    final_validation = evaluate_rows(model, tokenizer, validation_cases, args.max_length)
    metadata = {
        "base_model": args.base_model,
        "train_cases": len(train_cases),
        "train_pairs": len(train_rows),
        "validation_cases": len(validation_cases),
        "epochs_requested": args.epochs,
        "optimizer_steps": completed_steps,
        "batch_size": args.batch_size,
        "case_batch_size": args.case_batch_size,
        "ranking_weight": args.ranking_weight,
        "pair_margin": args.pair_margin,
        "hard_pair_weight": args.hard_pair_weight,
        "positive_pair_weight": args.positive_pair_weight,
        "select_metric": args.select_metric,
        "extra_train": [str(path) for path in args.extra_train],
        "extra_validation": [str(path) for path in args.extra_validation],
        "max_length": args.max_length,
        "learning_rate": args.lr,
        "seed": args.seed,
        "train_seconds": round(elapsed, 3),
        "validation": final_validation,
        "history": history,
    }
    (args.output / "training_metrics.json").write_text(json.dumps(metadata, indent=2, sort_keys=True), encoding="utf-8")
    print(json.dumps(metadata, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
