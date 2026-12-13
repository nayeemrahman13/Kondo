"""Measure local D1-2B responses to synthetic reimbursement evidence."""

import argparse
import json
import os
from pathlib import Path
import shutil
import socket
from statistics import median
import subprocess
import time
from urllib.error import URLError
from urllib.request import Request, urlopen


CASES = [
    ("receipt", True, "Receipt #651. Acme, 12 Jan. Web hosting $45. Paid via Visa ending 0101. Balance $0."),
    ("invoice", False, "Invoice 776. Acme Web hosting $45. Net 30. Amount due $45. Please remit by 31 January."),
    ("quote", False, "Quote for hosting. Estimated cost $45. This is not an invoice."),
    ("pending", False, "Thank you for your order. Payment pending. We will charge your card when your order ships."),
    ("confirmation", True, "Payment successful. $40.00 received for order 51. Transaction ID A122."),
    ("statement", False, "Monthly account statement. Opening balance $900. Card purchase Acme $45. Closing balance $855."),
    ("paid_invoice", True, "INVOICE #1977. Consulting $150. Paid in full on Feb 12. Balance due $0."),
    ("refund", False, "Refund issued. We credited $40 to your original method of payment."),
]

QUESTIONS = [
    "Is this proof of a completed purchase payment for an expense reimbursement?",
    "Does this explicitly confirm that money was received for a purchase?",
    "Does this require the customer to make a future payment?",
    "Does the document identify a specific transaction amount?",
    "Is this a refund or a reversal?",
]


def ask(endpoint, state, count):
    payload = {
        "state": state,
        "questions": {
            f"q{i}": {"type": "noul", "instructions": question}
            for i, question in enumerate(QUESTIONS[:count])
        },
    }
    request = Request(endpoint + "/v1/systemone", json.dumps(payload).encode(),
                      {"Content-Type": "application/json"})
    start = time.perf_counter()
    with urlopen(request, timeout=60) as response:
        answers = json.load(response)["answers"]
    elapsed = (time.perf_counter() - start) * 1000
    scores = [answers[f"q{i}"]["noul"] for i in range(count)]
    if not all(0 <= score <= 1 for score in scores):
        raise ValueError("Invalid D1 probability")
    return {"ms": round(elapsed, 2), "scores": scores}


def evaluate(endpoint):
    counts = (1, len(QUESTIONS))
    for count in counts:
        ask(endpoint, "Warmup", count)
    rows = []
    for i, (name, expected, text) in enumerate(CASES, 1):
        state = f"File: scan-{i}.pdf\nDocument text: {text}"
        for count in counts if i % 2 else reversed(counts):
            rows.append({"case": name, "expected": expected, "questions": count,
                         **ask(endpoint, state, count)})
    summary = {}
    for count in counts:
        batch = [row for row in rows if row["questions"] == count]
        summary[count] = {
            "median_ms": median(row["ms"] for row in batch),
            "primary_errors": [row["case"] for row in batch
                               if (row["scores"][0] >= 0.5) != row["expected"]],
        }
    return {"summary": summary, "questions": QUESTIONS, "observations": rows}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=("baseline", "metal", "optimized"), default="optimized",
                        help="Original launch, original with explicit Metal, or optimized text runtime")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--organizer", type=Path, help="Path to the Swift request exporter for the full organizer study")
    modes.add_argument("--payments", action="store_true", help="Fit and evaluate a synthetic payment classifier")
    parser.add_argument("--server", type=Path, default=shutil.which("llama-server"))
    parser.add_argument("--models", type=Path,
                        default=Path.home() / "Library/Application Support/Kondo/models")
    args = parser.parse_args()
    model = args.models / "d1-2B-Q4_K_M.gguf"
    vision = args.models / "mmproj-d1-2B-Q8_0.gguf"
    if not args.server or not all(p.is_file() for p in (args.server, model, vision)):
        parser.error("Provide an existing --server and --models directory with both Kondo GGUF files.")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    endpoint = f"http://127.0.0.1:{port}"
    command = [args.server, "-m", model, "--mmproj", vision, "--host", "127.0.0.1",
               "--port", str(port), "-b", "8192", "-ub", "8192"]
    env = dict(os.environ, GGML_BACKEND_DIR=str(args.server.resolve().parent))
    env.pop("GGML_BACKEND_PATH", None)
    if args.profile != "baseline":
        plugin = args.server.resolve().parent / "libggml-metal.so"
        if plugin.is_file():
            env["GGML_BACKEND_PATH"] = str(plugin)
    if args.profile == "optimized":
        command = [args.server, "-m", model, "--host", "127.0.0.1", "--port", str(port),
                   "-np", "1", "-c", "8192", "-b", "8192", "-ub", "8192"]
    started = time.monotonic()
    with subprocess.Popen(command, env=env, stdout=subprocess.DEVNULL) as server:
        try:
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline:
                if server.poll() is not None:
                    raise RuntimeError("Local llama-server exited during startup")
                try:
                    with urlopen(endpoint + "/health", timeout=1):
                        break
                except (URLError, TimeoutError):
                    time.sleep(0.25)
            else:
                raise TimeoutError("Local llama-server did not become ready")
            startup_ms = round(1000 * (time.monotonic() - started))
            if args.organizer:
                from organizer_study import run
                results = run(endpoint, args.organizer, QUESTIONS[1:])
            elif args.payments:
                from payments import experiment
                results = experiment(ask, endpoint)
                results["questions"] = QUESTIONS
            else:
                results = evaluate(endpoint)
            results.update(profile=args.profile, startup_ms=startup_ms,
                           explicit_metal="GGML_BACKEND_PATH" in env)
            print(json.dumps(results, indent=2))
        finally:
            server.terminate()
            try:
                server.wait(timeout=8)
            except subprocess.TimeoutExpired:
                server.kill()


if __name__ == "__main__":
    main()
