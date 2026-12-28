"""Measure Kondo's current d1-2B candidate reranker on synthetic held-out cases.

This downloads the exact pinned public GGUF and upstream Linux llama.cpp b13656
binary when they are absent, starts a loopback llama-server, and sends the same
batched /v1/systemone payload shape as CandidateReranker.swift.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import socket
import subprocess
import tarfile
import time
from urllib.error import URLError
from urllib.request import Request, urlopen

from common import d1_state_and_questions, load_cases, normalized_d1_score, percentile, ranking_metrics

MODEL_URL = "https://huggingface.co/LiquidAI/d1-2B-GGUF/resolve/4a181094d1b6addfaa3a0956f78e7ab2aa406a0c/d1-2B-Q4_K_M.gguf"
MODEL_BYTES = 1_099_629_888
MODEL_SHA256 = "adca5789ad30ae6027e8e936749bb9f19673097492ab26fa1c5b69643ca50b4b"
LLAMA_URL = "https://github.com/ggml-org/llama.cpp/releases/download/b13656/llama-b13656-bin-ubuntu-x64.tar.gz"


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def download(url: str, dest: Path, expected_bytes: int | None = None, expected_sha: str | None = None) -> None:
    if dest.exists() and (expected_bytes is None or dest.stat().st_size == expected_bytes):
        if expected_sha is None or sha256(dest) == expected_sha:
            return
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    print(f"downloading {url}", flush=True)
    with urlopen(url, timeout=120) as response, tmp.open("wb") as out:
        shutil.copyfileobj(response, out, length=1024 * 1024)
    if expected_bytes is not None and tmp.stat().st_size != expected_bytes:
        raise RuntimeError(f"bad size for {dest}: {tmp.stat().st_size}")
    if expected_sha is not None and sha256(tmp) != expected_sha:
        raise RuntimeError(f"bad sha256 for {dest}")
    tmp.replace(dest)


def ensure_runtime(cache: Path) -> tuple[Path, Path]:
    model = cache / "models" / "d1-2B-Q4_K_M.gguf"
    download(MODEL_URL, model, MODEL_BYTES, MODEL_SHA256)
    archive = cache / "llama-b13656-bin-ubuntu-x64.tar.gz"
    download(LLAMA_URL, archive)
    extract_dir = cache / "llama-b13656"
    if not (extract_dir / "llama-b13656" / "llama-server").exists():
        extract_dir.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as tar:
            tar.extractall(extract_dir, filter="data")
    candidates = list(extract_dir.rglob("llama-server"))
    if not candidates:
        raise FileNotFoundError("llama-server missing from archive")
    bundled = [path for path in candidates if (path.parent / "libllama-server-impl.so").exists() or (path.parent / "libllama-server-impl.so.1.2.0").exists()]
    server = bundled[0] if bundled else max(candidates, key=lambda path: len(path.parts))
    server.chmod(0o755)
    return server, model


def post_json(endpoint: str, payload: dict, timeout=180) -> tuple[dict, float]:
    request = Request(endpoint + "/v1/systemone", json.dumps(payload, sort_keys=True).encode(),
                      {"Content-Type": "application/json"})
    started = time.perf_counter()
    with urlopen(request, timeout=timeout) as response:
        data = json.load(response)
    return data, (time.perf_counter() - started) * 1000


def wait_ready(endpoint: str, process: subprocess.Popen, seconds=180) -> float:
    started = time.monotonic()
    deadline = started + seconds
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"llama-server exited early with status {process.returncode}")
        try:
            with urlopen(endpoint + "/health", timeout=2):
                return time.monotonic() - started
        except (URLError, TimeoutError):
            time.sleep(0.5)
    raise TimeoutError("llama-server did not become healthy")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("training/file_ranker/data/test.jsonl"))
    parser.add_argument("--output", type=Path, default=Path("training/file_ranker/artifacts/evaluation-d1.json"))
    parser.add_argument("--cache", type=Path, default=Path("training/file_ranker/.cache"))
    parser.add_argument("--max-cases", type=int, default=48)
    args = parser.parse_args()

    cases = load_cases(args.data)
    if args.max_cases:
        cases = cases[:args.max_cases]
    server, model = ensure_runtime(args.cache)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    endpoint = f"http://127.0.0.1:{port}"
    command = [str(server), "-m", str(model), "--host", "127.0.0.1", "--port", str(port),
               "-np", "1", "-c", "8192", "-b", "8192", "-ub", "8192"]
    print("starting " + " ".join(command), flush=True)
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    try:
        startup_seconds = wait_ready(endpoint, process)
        print(f"server ready in {startup_seconds:.1f}s", flush=True)
        scores = {}
        raw = {}
        latencies = []
        warmup_count = min(2, len(cases))
        for case in cases[:warmup_count]:
            state, questions = d1_state_and_questions(case)
            post_json(endpoint, {"state": state, "questions": questions})
        for index, case in enumerate(cases, 1):
            state, questions = d1_state_and_questions(case)
            response, elapsed_ms = post_json(endpoint, {"state": state, "questions": questions})
            values = []
            missing = []
            for candidate_index in range(min(6, len(case["candidates"]))):
                answer = response.get("answers", {}).get(f"cand_{candidate_index}", {})
                score = normalized_d1_score(answer)
                if score is None:
                    missing.append(candidate_index)
                    score = 0.0
                values.append(score)
            scores[case["case_id"]] = values
            raw[case["case_id"]] = {"latency_ms": elapsed_ms, "missing": missing}
            latencies.append(elapsed_ms)
            print(f"d1 {index}/{len(cases)} {elapsed_ms:.0f} ms missing={len(missing)}", flush=True)
        metrics = ranking_metrics(cases, scores)
        metrics.update({
            "model": "d1-2B-Q4_K_M-systemone-current-app",
            "median_ms_per_query": percentile(latencies, 0.5),
            "p95_ms_per_query": percentile(latencies, 0.95),
            "median_ms_per_candidate": percentile(latencies, 0.5) / 6.0,
            "model_bytes": MODEL_BYTES,
            "startup_seconds": startup_seconds,
            "cases": len(cases),
        })
        output = {"metrics": metrics, "scores": scores, "raw": raw}
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(output, indent=2, sort_keys=True), encoding="utf-8")
        print(json.dumps(metrics, indent=2, sort_keys=True), flush=True)
    finally:
        process.terminate()
        try:
            process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            process.kill()


if __name__ == "__main__":
    main()
