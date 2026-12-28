"""Generate synthetic Kondo file-search/upload reranking cases.

The data is fully synthetic: people, companies, document contents, and requests are
invented templates. No real user files or public private data are read.
"""

from __future__ import annotations

import argparse
import copy
import json
import random
import re
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any


@dataclass
class Candidate:
    name: str
    folder: str
    modified: str
    tags: list[str]
    category: str
    type: str | None
    actions: list[str]
    payment_confirmed: bool
    snippet: str
    label: int
    kind: str
    entity: str
    year: int


@dataclass
class Case:
    case_id: str
    scenario: str
    query: str
    candidates: list[Candidate]


VOCABS = {
    "train": {
        "people": ["Alex Chen", "Maya Patel", "Jordan Lee", "Sam Rivera", "Priya Shah", "Chris Kim"],
        "companies": ["Acme Cloud", "Northwind Traders", "Blue Oak Studio", "Pioneer Analytics", "Cedar Health", "Metro Utilities"],
        "airlines": ["Delta", "United", "JetBlue", "Alaska Air"],
        "universities": ["Hudson University", "Lakeview College", "Northgate Institute"],
        "events": ["Synthwave Live", "City Jazz Fest", "Open Source Summit"],
    },
    "test": {
        "people": ["Riley Morgan", "Aisha Khan", "Ben Cohen", "Sofia Garcia", "Noah Williams", "Elena Petrova"],
        "companies": ["Globex Hosting", "Cascade Design", "Summit Dental", "Orbit Systems", "Harbor Bank", "Lumen Analytics"],
        "airlines": ["Southwest", "American Airlines", "Air Canada", "British Airways"],
        "universities": ["Riverton University", "Prairie State College", "Cascade Conservatory"],
        "events": ["Neon Nights", "Winter Film Festival", "Maker Expo"],
    },
}

ARTICLE = {
    "resume": "a", "tax_form": "a", "receipt": "a", "unpaid_invoice": "an",
    "paid_invoice": "a", "signed_contract": "a", "unsigned_contract": "an",
    "boarding_pass": "a", "itinerary": "an", "bank_statement": "a",
    "medical_bill": "a", "insurance_explanation": "an", "insurance_card": "an",
    "transcript": "a", "event_ticket": "an", "research_paper": "a", "lease": "a",
    "screenshot_error": "a", "photo": "a", "manual": "a", "hotel_receipt": "a",
}

PHRASES = {
    "resume": ["resume", "CV", "résumé PDF"],
    "tax_form": ["tax form", "W-2", "tax document"],
    "receipt": ["receipt", "proof of payment", "payment receipt"],
    "unpaid_invoice": ["unpaid invoice", "invoice I still need to pay", "outstanding invoice"],
    "paid_invoice": ["paid invoice", "settled invoice"],
    "signed_contract": ["signed contract", "countersigned agreement", "signed contract PDF"],
    "unsigned_contract": ["unsigned contract", "contract needing signature"],
    "boarding_pass": ["boarding pass", "flight boarding pass"],
    "itinerary": ["flight itinerary", "travel itinerary"],
    "bank_statement": ["bank statement", "monthly account statement"],
    "medical_bill": ["medical bill", "doctor bill"],
    "insurance_explanation": ["insurance explanation of benefits", "EOB"],
    "insurance_card": ["insurance card", "health insurance card"],
    "transcript": ["transcript", "college transcript"],
    "event_ticket": ["event ticket", "concert ticket"],
    "research_paper": ["research paper", "paper PDF"],
    "lease": ["signed lease", "apartment lease"],
    "screenshot_error": ["screenshot of the error", "error screenshot"],
    "photo": ["photo", "picture"],
    "manual": ["product manual", "user manual"],
    "hotel_receipt": ["hotel receipt", "hotel folio"],
}

UPLOAD_TRAIN = [
    "Upload your {phrase}",
    "Attach {article} {phrase}",
    "Please attach {article} {phrase}",
    "Choose {article} {phrase} to upload",
]
UPLOAD_TEST = [
    "Please upload the {phrase}",
    "I need to attach my {phrase}",
    "Select the {phrase} for upload",
    "We require your {phrase}",
]
SEARCH_TRAIN = [
    "find my {phrase}",
    "show me the {phrase}",
    "locate {article} {phrase}",
]
SEARCH_TEST = [
    "search for the {phrase}",
    "pull up my {phrase}",
    "where is the {phrase}",
]


def slug(text: str) -> str:
    return "".join(ch if ch.isalnum() else "-" for ch in text).strip("-").strip("-").replace("--", "-")


def iso_days_ago(rng: random.Random, low: int = 2, high: int = 500) -> str:
    dt = datetime(2026, 12, 20, tzinfo=timezone.utc) - timedelta(days=rng.randint(low, high), hours=rng.randint(0, 20))
    return dt.isoformat().replace("+00:00", "Z")


def iso_in_year(rng: random.Random, year: int) -> str:
    start = datetime(year, 1, 1, tzinfo=timezone.utc)
    end = datetime(year, 12, 20, tzinfo=timezone.utc) if year == 2026 else datetime(year, 12, 28, tzinfo=timezone.utc)
    span = max(1, int((end - start).total_seconds()))
    return (start + timedelta(seconds=rng.randrange(span))).isoformat().replace("+00:00", "Z")


def instantiate(kind: str, rng: random.Random, vocab: dict[str, list[str]], *, entity: str | None = None,
                year: int | None = None, generic: bool = False, person_name: str | None = None,
                company_name: str | None = None, airline_name: str | None = None) -> Candidate:
    person = person_name or rng.choice(vocab["people"])
    company = company_name or entity or rng.choice(vocab["companies"])
    airline = airline_name or rng.choice(vocab["airlines"])
    university = rng.choice(vocab["universities"])
    event = rng.choice(vocab["events"])
    year = year or rng.choice([2024, 2025, 2026])
    month = rng.randint(1, 12)
    day = rng.randint(1, 28)
    amount = round(rng.uniform(18, 900), 2)
    modified = iso_days_ago(rng)
    base = {
        "folder": rng.choice(["Downloads", "Desktop", "Documents", "inbox", "scans"]),
        "modified": modified,
        "tags": [],
        "category": "other",
        "type": None,
        "actions": [],
        "payment_confirmed": False,
        "entity": company,
        "year": year,
    }
    pslug = slug(person)
    cslug = slug(company)

    if kind == "resume":
        field = rng.choice(["iOS Engineer", "Data Scientist", "Product Designer", "Operations Manager"])
        obj = dict(name=f"{pslug}-Resume-{year}.pdf", tags=["work"], category="work", type="Resume", entity=person,
                   snippet=(f"{person} — {field}. Experience building customer workflows, analysis, and communication. "
                            f"Skills include Swift, Python, SQL, project leadership, and cross-functional execution."))
    elif kind == "tax_form":
        obj = dict(name=f"{year}-W2-{cslug}.pdf", tags=["tax", "finance"], category="finance", type="Tax Document",
                   snippet=(f"Form W-2 Wage and Tax Statement {year}. Employer {company}. Wages, tips, and other compensation. "
                            "Employee identification masked. Copy B for federal tax return."))
    elif kind in {"receipt", "hotel_receipt"}:
        merchant = rng.choice(["Harbor Hotel", "City Center Inn", "Airport Suites"]) if kind == "hotel_receipt" else company
        obj = dict(name=f"receipt-{slug(merchant)}-{year}-{month:02d}.pdf", tags=["receipts", "expenses"], category="finance",
                   type="Hotel Receipt" if kind == "hotel_receipt" else "Receipt", actions=["reimburse"], payment_confirmed=True,
                   entity=merchant,
                   snippet=(f"Receipt from {merchant}. Total ${amount:.2f}. Payment approved by card. Balance due $0.00. "
                            "Thank you for your purchase. Transaction complete."))
    elif kind == "unpaid_invoice":
        obj = dict(name=f"invoice-{cslug}-{rng.randint(100, 999)}.pdf", tags=["invoices", "bills"], category="finance", type="Invoice",
                   actions=["pay"], snippet=(f"Invoice {rng.randint(1000, 9999)} from {company}. Amount due ${amount:.2f}. "
                                             f"Payment terms net 30. Please remit payment by {year}-{month:02d}-{day:02d}."))
    elif kind == "paid_invoice":
        obj = dict(name=f"invoice-paid-{cslug}-{rng.randint(100, 999)}.pdf", tags=["invoices", "receipts"], category="finance", type="Invoice",
                   actions=["reimburse"], payment_confirmed=True,
                   snippet=(f"Invoice from {company}. Total ${amount:.2f}. Paid in full on {year}-{month:02d}-{day:02d}. "
                            "Remaining balance $0.00."))
    elif kind == "signed_contract":
        obj = dict(name=f"{cslug}-services-agreement-signed.pdf", tags=["contracts", "legal"], category="legal", type="Contract",
                   snippet=(f"Services agreement between {person} and {company}. Signed by both parties on {year}-{month:02d}-{day:02d}. "
                            "This fully executed contract includes scope, payment terms, and signatures."))
    elif kind == "unsigned_contract":
        obj = dict(name=f"{cslug}-contract-needs-signature.pdf", tags=["contracts", "legal"], category="legal", type="Contract",
                   actions=["sign"], snippet=(f"Draft services agreement with {company}. Signature required from recipient. "
                                              "Please review, sign, and return before the start date."))
    elif kind == "boarding_pass":
        route = rng.choice(["JFK to SFO", "BOS to LAX", "SEA to ORD", "ATL to JFK"])
        obj = dict(name=f"boarding-pass-{slug(airline)}-{year}-{month:02d}.pdf", tags=["travel"], category="travel", type="Boarding Pass",
                   entity=airline, snippet=(f"{airline} boarding pass. Passenger {person}. Flight {rng.randint(100, 1800)}. "
                                            f"{route}. Departure {year}-{month:02d}-{day:02d}. Boarding group B."))
    elif kind == "itinerary":
        obj = dict(name=f"itinerary-{slug(airline)}-confirmation.pdf", tags=["travel"], category="travel", type="Itinerary",
                   entity=airline, snippet=(f"{airline} trip confirmation and itinerary for {person}. Reservation details, fare summary, "
                                            "and flight times. This is not a boarding pass."))
    elif kind == "bank_statement":
        obj = dict(name=f"{company.replace(' ', '-')}-statement-{year}-{month:02d}.pdf", tags=["banking", "finance"], category="finance",
                   type="Bank Statement", snippet=(f"Monthly account statement from {company}. Opening balance, posted transactions, "
                                                   f"service charges, and closing balance for statement period ending {year}-{month:02d}-{day:02d}."))
    elif kind == "medical_bill":
        obj = dict(name=f"medical-bill-{cslug}-{year}.pdf", tags=["medical", "bills"], category="medical", type="Medical Bill",
                   actions=["pay"], snippet=(f"Patient statement from {company}. Amount due ${amount:.2f}. Service date {year}-{month:02d}-{day:02d}. "
                                             "Please pay the remaining patient responsibility."))
    elif kind == "insurance_explanation":
        obj = dict(name=f"insurance-eob-{year}-{month:02d}.pdf", tags=["medical", "insurance"], category="medical",
                   type="Insurance Explanation", snippet=("Explanation of benefits. This is not a bill. Plan payment, patient responsibility, "
                                                          "deductible, and claim processing details."))
    elif kind == "insurance_card":
        obj = dict(name=f"health-insurance-card-scan.jpg", tags=["medical", "insurance"], category="medical", type="Insurance Card", entity=person,
                   snippet=(f"Insurance ID card for {person}. Member ID, group number, provider network, customer service phone, "
                            "and prescription benefit information."))
    elif kind == "transcript":
        obj = dict(name=f"official-transcript-{slug(university)}.pdf", tags=["school"], category="education", type="Transcript",
                   entity=university, snippet=(f"Official academic transcript for {person}. {university}. Courses, grades, GPA, "
                                               "degree progress, and registrar seal."))
    elif kind == "event_ticket":
        obj = dict(name=f"ticket-{slug(event)}-{year}.pdf", tags=["tickets", "events"], category="personal", type="Event Ticket",
                   entity=event, snippet=(f"Admission ticket for {event}. Gate, row, seat, event date, barcode, and attendee name {person}."))
    elif kind == "research_paper":
        topic = rng.choice(["efficient retrieval", "local inference", "document layout", "neural ranking"])
        obj = dict(name=f"paper-{slug(topic)}-{year}.pdf", tags=["research", "papers"], category="research", type="Research Paper", entity=topic,
                   snippet=(f"Research paper on {topic}. Abstract, introduction, methods, experiments, results, and references. "
                            "PDF preprint formatted for archival publication."))
    elif kind == "lease":
        obj = dict(name=f"apartment-lease-signed-{year}.pdf", tags=["housing", "legal"], category="legal", type="Lease", entity=person,
                   snippet=(f"Residential lease agreement signed by tenant {person} and landlord. Rent, deposit, term, utilities, "
                            "signatures, and move-in date."))
    elif kind == "screenshot_error":
        app = rng.choice(["browser", "backup", "expense", "chat"])
        obj = dict(name=f"Screenshot {year}-{month:02d}-{day:02d} at {rng.randint(1, 12)}.{rng.choice(['png', 'jpg'])}",
                   tags=["screenshots"], category="screenshots", type="Screenshot", entity=app,
                   snippet=(f"Screenshot showing {app} application error: operation failed with error code {rng.randint(100, 999)}. "
                            "Dialog includes retry and cancel buttons."))
    elif kind == "photo":
        subject = rng.choice(["family gathering", "dog in the park", "mountain landscape", "birthday dinner"])
        obj = dict(name=f"IMG_{rng.randint(1000, 9999)}.jpg", tags=["photos"], category="photos", type="Photo", entity=subject,
                   snippet=(f"Photo image. Visible scene: {subject}. No document text, payment details, forms, tickets, or contracts."))
    elif kind == "manual":
        product = rng.choice(["coffee maker", "router", "camera", "printer"])
        obj = dict(name=f"{slug(product)}-user-manual.pdf", tags=["manuals"], category="reference", type="Manual", entity=product,
                   snippet=(f"User manual for {product}. Safety instructions, setup, specifications, troubleshooting, and warranty information."))
    else:
        raise ValueError(kind)

    if generic:
        obj["snippet"] = obj["snippet"].split(".")[0] + "."
        stem = obj["name"].split(".")[0]
        ext = obj["name"].rsplit(".", 1)[-1]
        obj["name"] = f"{stem}-copy.{ext}"

    data = dict(base)
    data.update(obj)
    data["modified"] = iso_in_year(rng, year)
    return Candidate(label=0, kind=kind, **data)


SCENARIOS: list[tuple[str, str, list[str]]] = [
    ("resume", "resume", ["manual", "research_paper", "photo", "transcript"]),
    ("tax_year", "tax_form", ["bank_statement", "receipt", "unpaid_invoice", "manual"]),
    ("reimbursement_receipt", "receipt", ["unpaid_invoice", "bank_statement", "paid_invoice", "manual"]),
    ("unpaid_invoice", "unpaid_invoice", ["paid_invoice", "receipt", "bank_statement", "photo"]),
    ("signed_contract", "signed_contract", ["unsigned_contract", "lease", "research_paper", "manual"]),
    ("boarding_pass", "boarding_pass", ["itinerary", "event_ticket", "receipt", "photo"]),
    ("bank_statement", "bank_statement", ["receipt", "tax_form", "unpaid_invoice", "manual"]),
    ("medical_bill", "medical_bill", ["insurance_explanation", "insurance_card", "receipt", "photo"]),
    ("insurance_card", "insurance_card", ["medical_bill", "insurance_explanation", "screenshot_error", "photo"]),
    ("transcript", "transcript", ["resume", "research_paper", "manual", "photo"]),
    ("event_ticket", "event_ticket", ["boarding_pass", "receipt", "photo", "manual"]),
    ("research_paper", "research_paper", ["manual", "transcript", "resume", "photo"]),
    ("lease", "lease", ["signed_contract", "unsigned_contract", "manual", "bank_statement"]),
    ("screenshot_error", "screenshot_error", ["photo", "receipt", "manual", "research_paper"]),
    ("photo", "photo", ["screenshot_error", "insurance_card", "manual", "receipt"]),
    ("hotel_receipt", "hotel_receipt", ["receipt", "itinerary", "bank_statement", "manual"]),
]


LOOKALIKE_SCENARIOS: list[tuple[str, str, str]] = [
    ("unpaid_invoice_close_paid", "unpaid_invoice", "paid_invoice"),
    ("paid_invoice_close_unpaid", "paid_invoice", "unpaid_invoice"),
    ("lease_close_signed_contract", "lease", "signed_contract"),
    ("signed_contract_close_lease", "signed_contract", "lease"),
    ("signed_contract_close_unsigned", "signed_contract", "unsigned_contract"),
    ("boarding_pass_close_itinerary", "boarding_pass", "itinerary"),
    ("medical_bill_close_eob", "medical_bill", "insurance_explanation"),
    ("receipt_close_paid_invoice", "receipt", "paid_invoice"),
]


def phrase_for(kind: str, rng: random.Random) -> str:
    return rng.choice(PHRASES[kind])


def make_query(kind: str, rng: random.Random, split: str, upload: bool, phrases: list[str] | None = None) -> str:
    phrase = rng.choice(phrases) if phrases else phrase_for(kind, rng)
    if upload:
        template = rng.choice(UPLOAD_TRAIN if split == "train" else UPLOAD_TEST)
    else:
        template = rng.choice(SEARCH_TRAIN if split == "train" else SEARCH_TEST)
    return template.format(phrase=phrase, article=ARTICLE[kind])


def instantiate_distinct_entity(kind: str, rng: random.Random, vocab: dict[str, list[str]], *, excluded: str,
                                year: int) -> Candidate:
    for _ in range(64):
        candidate = instantiate(kind, rng, vocab, entity=rng.choice(vocab["companies"]), year=year)
        if candidate.entity != excluded:
            return candidate
    raise RuntimeError(f"could not generate a distinct {kind} entity")


def make_case(idx: int, scenario: str, target_kind: str, negative_kinds: list[str], rng: random.Random,
              vocab: dict[str, list[str]], split: str) -> Case:
    entity = rng.choice(vocab["companies"])
    year = rng.choice([2024, 2025, 2026])
    target = instantiate(target_kind, rng, vocab, entity=entity, year=year)
    target.label = 4

    strong = copy.deepcopy(target)
    stem, dot, ext = strong.name.rpartition(".")
    strong.name = f"{stem}-copy.{ext}" if dot else strong.name + "-copy"
    strong.snippet = strong.snippet.split(".")[0] + "."
    strong.label = 3

    wrong_year = max(2022, target.year - rng.choice([1, 2]))
    same_kind = instantiate_distinct_entity(target_kind, rng, vocab, excluded=target.entity, year=wrong_year)
    same_kind.label = 2

    adjacent = instantiate(negative_kinds[0], rng, vocab, entity=entity, year=year)
    adjacent.label = 2 if adjacent.category == target.category else 1

    weak = instantiate(negative_kinds[1], rng, vocab, entity=entity, year=year)
    weak.label = 1 if weak.category == target.category or weak.entity == target.entity else 0

    unrelated = instantiate(rng.choice(negative_kinds[2:]), rng, vocab)
    unrelated.label = 0

    candidates = [target, strong, same_kind, adjacent, weak, unrelated]
    rng.shuffle(candidates)
    query = make_query(target_kind, rng, split, upload=rng.random() < 0.55)
    if scenario == "tax_year":
        query = f"{query} from {target.year}" if rng.random() < 0.7 else f"{query} from {target.entity}"
    elif " " in target.entity and not target.entity.lower().startswith(("acme", "northwind", "blue", "pioneer", "cedar", "metro", "globex", "cascade", "summit", "orbit", "harbor", "lumen")):
        query = f"{query} for {target.entity}"
    else:
        query = f"{query} from {target.entity}"
    return Case(f"{split}-{idx:05d}", scenario, query, candidates)


def negative_kinds_for(target_kind: str) -> list[str]:
    for _, kind, negatives in SCENARIOS:
        if kind == target_kind:
            return negatives
    return ["manual", "photo", "research_paper", "receipt"]


INVOICE_STATUS_SNIPPETS = {
    "paid_invoice": [
        "Invoice {number} from {company}. Total ${amount}. Paid in full on {date}. Remaining balance $0.00.",
        "Invoice {number} from {company}. Total ${amount}. Payment received on {date}. Balance settled to $0.00.",
        "Invoice {number} from {company}. Total ${amount}. This invoice was settled on {date}. No balance remains.",
        "Invoice {number} from {company}. Total ${amount}. Paid on {date}. Account balance is clear.",
    ],
    "unpaid_invoice": [
        "Invoice {number} from {company}. Amount due ${amount}. Payment terms net 30. Please remit payment by {date}.",
        "Invoice {number} from {company}. Outstanding balance ${amount}. Payment due by {date}.",
        "Invoice {number} from {company}. Balance of ${amount} remains unpaid. Please pay by {date}.",
        "Invoice {number} from {company}. Open invoice total ${amount}. Payment is still due by {date}.",
    ],
}

LOOKALIKE_EXTRA_PHRASES = {
    "paid_invoice": ["invoice I already paid", "cleared invoice"],
    "unpaid_invoice": ["open invoice", "invoice with a balance due"],
}


def invoice_status_snippet(kind: str, number: str, company: str, amount: str, date: str, rng: random.Random) -> str:
    template = rng.choice(INVOICE_STATUS_SNIPPETS[kind])
    return template.format(number=number, company=company, amount=amount, date=date)


def make_lookalike_case(idx: int, scenario: str, target_kind: str, foil_kind: str, rng: random.Random,
                        vocab: dict[str, list[str]], split: str, prefix: str) -> Case:
    person = rng.choice(vocab["people"])
    company = rng.choice(vocab["companies"])
    airline = rng.choice(vocab["airlines"])
    year = rng.choice([2024, 2025, 2026])
    shared = {
        "person_name": person,
        "company_name": company,
        "airline_name": airline,
    }

    target = instantiate(target_kind, rng, vocab, year=year, **shared)
    target.label = 4

    strong = copy.deepcopy(target)
    stem, dot, ext = strong.name.rpartition(".")
    strong.name = f"{stem}-copy.{ext}" if dot else strong.name + "-copy"
    strong.snippet = strong.snippet.split(".")[0] + "."
    strong.label = 3

    foil = instantiate(foil_kind, rng, vocab, year=year, **shared)
    if {target.kind, foil.kind} == {"unpaid_invoice", "paid_invoice"}:
        number_match = re.search(r"-(\d+)\.pdf$", target.name)
        number = number_match.group(1) if number_match else str(rng.randint(100, 999))
        if target.kind == "unpaid_invoice":
            target.snippet = re.sub(r"Invoice \d+", f"Invoice {number}", target.snippet, count=1)
            strong.snippet = re.sub(r"Invoice \d+", f"Invoice {number}", strong.snippet, count=1)
        else:
            target.snippet = target.snippet.replace("Invoice from", f"Invoice {number} from", 1)
            strong.snippet = strong.snippet.replace("Invoice from", f"Invoice {number} from", 1)
        amount_match = re.search(r"\$(\d+(?:\.\d{2})?)", target.snippet)
        amount = amount_match.group(1) if amount_match else f"{rng.uniform(18, 900):.2f}"
        date_match = re.search(r"(20\d{2}-\d{2}-\d{2})", target.snippet)
        date = date_match.group(1) if date_match else f"{year}-{rng.randint(1, 12):02d}-{rng.randint(1, 28):02d}"
        target.snippet = invoice_status_snippet(target.kind, number, company, amount, date, rng)
        strong.snippet = target.snippet.split(".")[0] + "."
        if foil.kind == "paid_invoice":
            foil.name = f"invoice-paid-{slug(company)}-{number}.pdf"
        else:
            foil.name = f"invoice-{slug(company)}-{number}.pdf"
        foil.snippet = invoice_status_snippet(foil.kind, number, company, amount, date, rng)
    if foil.kind == "insurance_explanation":
        foil.snippet = (f"Explanation of benefits from {company} for {person}. This is not a bill. "
                        "Plan payment, patient responsibility, deductible, and claim processing details.")
    foil.label = 2

    wrong_year = max(2022, target.year - rng.choice([1, 2]))
    same_kind = instantiate_distinct_entity(target_kind, rng, vocab, excluded=target.entity, year=wrong_year)
    same_kind.label = 2

    negatives = [kind for kind in negative_kinds_for(target_kind) if kind != foil_kind]
    weak_kind = negatives[0] if negatives else "manual"
    weak = instantiate(weak_kind, rng, vocab, year=year, **shared)
    weak.label = 1 if weak.category == target.category or weak.entity == target.entity else 0

    unrelated_pool = negatives[1:] or ["photo", "manual"]
    unrelated = instantiate(rng.choice(unrelated_pool), rng, vocab)
    unrelated.label = 0

    candidates = [target, strong, foil, same_kind, weak, unrelated]
    rng.shuffle(candidates)
    phrases = PHRASES[target_kind] + (LOOKALIKE_EXTRA_PHRASES.get(target_kind, []) if split == "train" else [])
    query = make_query(target_kind, rng, split, upload=rng.random() < 0.55, phrases=phrases)
    if target_kind == "receipt" and foil.kind == "paid_invoice" and "proof of payment" in query:
        foil.label = 3
    if target_kind in {"resume", "lease", "insurance_card"}:
        query = f"{query} for {target.entity}"
    else:
        query = f"{query} from {target.entity}"
    return Case(f"{prefix}-{idx:05d}", scenario, query, candidates)


def generate_lookalikes(count: int, split: str, seed: int, prefix: str) -> list[Case]:
    rng = random.Random(seed)
    vocab = VOCABS["train" if split == "train" else "test"]
    cases = []
    for idx in range(count):
        scenario, target_kind, foil_kind = LOOKALIKE_SCENARIOS[idx % len(LOOKALIKE_SCENARIOS)]
        cases.append(make_lookalike_case(idx, scenario, target_kind, foil_kind, rng, vocab, split, prefix))
    rng.shuffle(cases)
    return cases


def generate(count: int, split: str, seed: int) -> list[Case]:
    rng = random.Random(seed)
    vocab = VOCABS["train" if split == "train" else "test"]
    cases = []
    for idx in range(count):
        scenario, target, negatives = SCENARIOS[idx % len(SCENARIOS)]
        cases.append(make_case(idx, scenario, target, negatives, rng, vocab, split))
    rng.shuffle(cases)
    return cases


def write_jsonl(cases: list[Case], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as fh:
        for case in cases:
            fh.write(json.dumps(asdict(case), ensure_ascii=False, sort_keys=True) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path("training/file_ranker/data"))
    parser.add_argument("--train-cases", type=int, default=800)
    parser.add_argument("--validation-cases", type=int, default=128)
    parser.add_argument("--test-cases", type=int, default=192)
    parser.add_argument("--lookalike-train-cases", type=int, default=0)
    parser.add_argument("--lookalike-validation-cases", type=int, default=0)
    parser.add_argument("--lookalike-test-cases", type=int, default=0)
    args = parser.parse_args()
    write_jsonl(generate(args.train_cases, "train", 20261227), args.out / "train.jsonl")
    write_jsonl(generate(args.validation_cases, "test", 20261228), args.out / "validation.jsonl")
    write_jsonl(generate(args.test_cases, "test", 20261229), args.out / "test.jsonl")
    if args.lookalike_train_cases:
        write_jsonl(generate_lookalikes(args.lookalike_train_cases, "train", 20261230, "lookalike-train"), args.out / "lookalike_train.jsonl")
    if args.lookalike_validation_cases:
        write_jsonl(generate_lookalikes(args.lookalike_validation_cases, "test", 20261231, "lookalike-validation"), args.out / "lookalike_validation.jsonl")
    if args.lookalike_test_cases:
        write_jsonl(generate_lookalikes(args.lookalike_test_cases, "test", 20261232, "lookalike-test"), args.out / "lookalike_test.jsonl")
    print(
        f"wrote {args.train_cases}/{args.validation_cases}/{args.test_cases} standard cases and "
        f"{args.lookalike_train_cases}/{args.lookalike_validation_cases}/{args.lookalike_test_cases} lookalike cases to {args.out}"
    )


if __name__ == "__main__":
    main()
