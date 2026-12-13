"""Paired, local evaluation of auxiliary questions in Kondo's full organizer prompt."""
import json
import math
from statistics import median
import subprocess
import time
from urllib.request import Request, urlopen

from holdout import POSITIVE, NEGATIVE
from payments import TRAIN, VALIDATION, fit, metrics, probability


def classify(endpoint, payload, extras):
    questions = dict(payload["questions"])
    for i, text in enumerate(extras):
        questions[f"side{i}"] = {"type": "noul", "instructions": text}
    request = Request(endpoint + "/v1/systemone", json.dumps(
        {**payload, "questions": questions}, sort_keys=True).encode(), {"Content-Type": "application/json"})
    start = time.perf_counter()
    with urlopen(request, timeout=60) as response:
        answers = json.load(response)["answers"]
    ms = (time.perf_counter() - start) * 1000
    scores = [answers[key]["noul"] for key in ["paid", *(f"side{i}" for i in range(len(extras)))]]
    if not all(0 <= v <= 1 for v in scores):
        raise ValueError("Invalid probability")
    return dict(ms=ms, scores=scores, category=answers["category"]["choice"],
                document_type=answers["document_type"]["choice"],
                sensitive=answers["is_sensitive"]["noul"] >= 0.5)


def summarize(rows):
    train, validation, test = ([r for r in rows if r["split"] == s] for s in ("train", "validation", "test"))
    weights = fit([{"expected": r["expected"], "features": r["extra"]["scores"]} for r in train])
    primary = lambda r: r["base"]["scores"][0]
    combined = lambda r: probability(weights, r["extra"]["scores"])

    def choose(score):
        def loss(t):
            errors = sum((score(r) >= t) != r["expected"] for r in validation)
            return errors, abs(t - 0.5), t
        return min([i / 20 for i in range(1, 20)], key=loss)

    base_t, side_t = choose(primary), choose(combined)
    def correct(r, score, t):
        return (score(r) >= t) == r["expected"]

    fixed = [r["id"] for r in test if correct(r, combined, side_t) and not correct(r, primary, base_t)]
    lost = [r["id"] for r in test if correct(r, primary, base_t) and not correct(r, combined, side_t)]
    timing = {}
    for key in ("base", "extra"):
        times = sorted(r[key]["ms"] for r in test)
        timing[key] = dict(median=median(times), p95=times[math.ceil(len(times)*0.95)-1])
    return dict(current=metrics(test, primary, 0.7), tuned=metrics(test, primary, base_t),
                combined=metrics(test, combined, side_t), fixed=fixed, lost=lost, ms=timing,
                other_decision_changes={k: sum(r["base"][k] != r["extra"][k] for r in test)
                                        for k in ("category", "document_type", "sensitive")},
                weights=weights)


def run(endpoint, exporter, extras):
    cases = []
    for split, texts in (("train", TRAIN), ("validation", VALIDATION), ("test", POSITIVE + NEGATIVE)):
        assert len(texts) % 2 == 0
        cases.extend((split, i, text, i < len(texts)//2) for i, text in enumerate(texts))
    assert len(POSITIVE) == len(NEGATIVE)
    assert len({text for _, _, text, _ in cases}) == len(cases)
    output = subprocess.check_output([exporter.resolve()], input=json.dumps([c[2] for c in cases]), text=True)
    payloads = [json.loads(line) for line in output.splitlines()]
    for extra in ([], extras):
        classify(endpoint, payloads[0], extra)
    rows = []
    for (split, idx, _, expected), payload in zip(cases, payloads, strict=True):
        row = dict(split=split, id=idx, expected=expected)
        for key in (("base", "extra") if idx % 2 else ("extra", "base")):
            row[key] = classify(endpoint, payload, extras if key == "extra" else [])
        rows.append(row)
    return dict(summary=summarize(rows), questions=payloads[0]["questions"], extras=extras, observations=rows)
