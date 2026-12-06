"""Upload-button context predictor and local file ranker."""

from __future__ import annotations

import json
import re
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from downloads_manager.config import TEMP_EXTENSIONS, ManagerConfig
from downloads_manager.engine import D1MlxEngine, DecisionEngine
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger
from downloads_manager.tags import read_finder_tags


@dataclass(frozen=True)
class UploadContext:
    """Context captured around an upload button click or NSOpenPanel trigger."""

    button_label: str = ""
    window_title: str = ""
    app_name: str = ""
    nearby_text: str = ""
    page_url: str = ""
    allowed_extensions: list[str] = field(default_factory=list)


@dataclass(frozen=True)
class MatchedFile:
    """A candidate local file ranked for an upload dialog."""

    path: str
    name: str
    tags: list[str]
    modified_ts: float
    match_score: float

    def to_dict(self) -> dict[str, Any]:
        return {
            "path": self.path,
            "name": self.name,
            "tags": list(self.tags),
            "modified_ts": round(self.modified_ts, 3),
            "match_score": round(self.match_score, 4),
        }


@dataclass(frozen=True)
class UploadPrediction:
    """Predicted category labels and top matching local files for an upload action."""

    folder_ids: list[str]
    tags: list[str]
    confidence: float
    source: str
    matched_files: list[MatchedFile]
    latency_ms: float = 0.0

    def to_dict(self) -> dict[str, Any]:
        return {
            "folder_ids": list(self.folder_ids),
            "tags": list(self.tags),
            "confidence": round(self.confidence, 4),
            "source": self.source,
            "latency_ms": round(self.latency_ms, 1),
            "matched_files": [m.to_dict() for m in self.matched_files],
        }


_TIER0_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    (
        "resumes",
        re.compile(
            r"(\b(resume|resumes|cv|curriculum vitae|cover letter|job application|portfolio|work history|greenhouse|lever\.co|ashbyhq|myworkdayjobs|workday|smartrecruiters|icims|jobvite|wellfound|careers)\b|linkedin\.com/jobs|indeed\.com|/careers\b|/apply\b)",
            re.IGNORECASE,
        ),
    ),
    (
        "receipts",
        re.compile(
            r"\b(receipt|receipts|invoice|invoices|expense|reimbursement|bill|bills|order confirmation)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "finance_tax",
        re.compile(
            r"\b(w-?2|w-?9|1099|1040|tax form|tax return|bank statement|pay stub|payslip|insurance card|policy|contract|agreement|wire details)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "photos",
        re.compile(
            r"\b(photo|photos|avatar|headshot|profile picture|selfie|portrait|camera roll|image)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "screenshots",
        re.compile(
            r"\b(screenshot|screenshots|screen capture|bug report|error capture|screengrab)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "design_assets",
        re.compile(
            r"\b(logo|icon|svg|vector|mockup|design asset|brand asset|diagram|font)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "media_recordings",
        re.compile(
            r"\b(video|audio|recording|screen recording|transcript|subtitles|vtt|srt|podcast|voice memo)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "data_datasets",
        re.compile(
            r"\b(csv|json|jsonl|dataset|spreadsheet|tsv|tabular|import data|data export)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "calendar_travel",
        re.compile(
            r"\b(boarding pass|itinerary|flight|calendar|ics|ticket|travel confirmation)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "dev_config",
        re.compile(
            r"\b(provisionprofile|provisioning profile|plist|certificate|pem|crt|kubeconfig|env file|recovery key|oauth)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "books_papers",
        re.compile(
            r"\b(ebook|epub|manuscript|research paper|preprint|arxiv|book)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "documents",
        re.compile(
            r"\b(document|documents|pdf|report|slide deck|presentation|memo|form)\b",
            re.IGNORECASE,
        ),
    ),
)


def _match_patterns(text: str, valid_ids: set[str]) -> list[str]:
    if not text.strip():
        return []
    matched: list[str] = []
    for folder_id, pattern in _TIER0_PATTERNS:
        if folder_id in valid_ids and pattern.search(text) and folder_id not in matched:
            matched.append(folder_id)
    return matched


def _predict_tier0(
    ctx: UploadContext, config: ManagerConfig
) -> tuple[list[str], float]:
    """Fast deterministic keyword predictor over button/nearby/window text."""
    valid_ids = {f.id for f in config.folders if f.id != "other"}

    primary_text = " ".join(
        p for p in (ctx.button_label, ctx.nearby_text) if p and p.strip()
    )
    primary_matches = _match_patterns(primary_text, valid_ids)
    if primary_matches:
        return primary_matches[: config.max_tags], 0.92

    url_matches = _match_patterns(ctx.page_url, valid_ids)
    if url_matches:
        return url_matches[: config.max_tags], 0.88

    secondary_text = " ".join(
        p for p in (ctx.window_title, ctx.app_name) if p and p.strip()
    )
    secondary_matches = _match_patterns(secondary_text, valid_ids)
    if secondary_matches:
        return secondary_matches[: config.max_tags], 0.84

    ext_set = {e.lower().lstrip(".") for e in ctx.allowed_extensions if e.strip()}
    if ext_set:
        if ext_set <= {"csv", "tsv", "json", "jsonl", "xlsx"} and "data_datasets" in valid_ids:
            return ["data_datasets"], 0.80
        if ext_set <= {"jpg", "jpeg", "png", "heic", "webp"} and "photos" in valid_ids:
            return ["photos"], 0.76
        if ext_set <= {"mp4", "mov", "mp3", "m4a", "wav", "vtt", "srt"} and "media_recordings" in valid_ids:
            return ["media_recordings"], 0.80

    return [], 0.0


def _normalize_extensions(allowed_extensions: list[str] | None) -> set[str]:
    if not allowed_extensions:
        return set()
    normalized: set[str] = set()
    for ext in allowed_extensions:
        cleaned = ext.strip().lower()
        if not cleaned:
            continue
        if not cleaned.startswith("."):
            cleaned = f".{cleaned}"
        normalized.add(cleaned)
    return normalized


def find_matching_files(
    watch_dir: Path,
    predicted_tags: list[str],
    *,
    allowed_extensions: list[str] | None = None,
    limit: int = 8,
) -> list[MatchedFile]:
    """Find and rank local files in watch_dir (Finder tags, subfolders, and ledger)."""
    resolved_dir = watch_dir.expanduser().resolve()
    if not resolved_dir.is_dir():
        return []

    wanted_lower = {t.strip().lower() for t in predicted_tags if t.strip()}
    ext_filter = _normalize_extensions(allowed_extensions)

    # Map resolved path -> (Path, list[str] tags)
    candidates: dict[Path, list[str]] = {}

    def _add_candidate(path: Path, extra_tags: list[str] | None = None) -> None:
        if not path.is_file():
            return
        name = path.name
        if not name or name.startswith("."):
            return
        if path.suffix.lower() in TEMP_EXTENSIONS:
            return
        if ext_filter and path.suffix.lower() not in ext_filter:
            return
        resolved = path.resolve()
        tags = candidates.setdefault(resolved, [])
        for t in read_finder_tags(resolved):
            if t not in tags:
                tags.append(t)
        for t in extra_tags or []:
            if t and t not in tags:
                tags.append(t)

    # 1. Direct children of watch_dir (label-mode files live here)
    try:
        for entry in resolved_dir.iterdir():
            if entry.is_file():
                _add_candidate(entry)
    except OSError:
        pass

    # 2. Matching managed subfolders (folder-mode / both-mode files)
    try:
        for entry in resolved_dir.iterdir():
            if (
                entry.is_dir()
                and not entry.name.startswith(".")
                and (not wanted_lower or entry.name.lower() in wanted_lower)
            ):
                for sub in entry.iterdir():
                    if sub.is_file():
                        _add_candidate(sub, extra_tags=[entry.name])
    except OSError:
        pass

    # 3. Applied ledger records (e.g. if tags/folder metadata is recorded in SQLite)
    db_path = resolved_dir / DEFAULT_DB_NAME
    if db_path.exists():
        ledger = Ledger(db_path)
        for op in ledger.list_operations(limit=250, include_undone=False):
            dest = Path(op.dest_path)
            if not dest.exists():
                continue
            extra: list[str] = []
            try:
                dec_data = json.loads(op.decision_json)
                extra.extend(str(t) for t in dec_data.get("tags") or [])
                dir_name = dec_data.get("folder_dir_name")
                if dir_name:
                    extra.append(str(dir_name))
            except (ValueError, TypeError):
                pass
            _add_candidate(dest, extra_tags=extra)

    ranked: list[MatchedFile] = []
    for path, tags in candidates.items():
        try:
            mtime = path.stat().st_mtime
        except OSError:
            continue
        tags_lower = {t.lower() for t in tags}
        overlap = len(wanted_lower & tags_lower)
        if wanted_lower and overlap == 0:
            continue
        score = float(overlap) + (mtime / 1e12)
        ranked.append(
            MatchedFile(
                path=str(path),
                name=path.name,
                tags=tags,
                modified_ts=mtime,
                match_score=score,
            )
        )

    ranked.sort(key=lambda m: (m.match_score, m.modified_ts), reverse=True)
    return ranked[:limit]


def predict_upload(
    ctx: UploadContext,
    watch_dir: Path,
    config: ManagerConfig | None = None,
    *,
    engine: DecisionEngine | None = None,
    use_model: bool = True,
    limit: int = 8,
) -> UploadPrediction:
    """Predict what label(s) the user wants to upload and return ranked matching files."""
    cfg = config or ManagerConfig()
    t0 = time.perf_counter()

    tier0_ids, tier0_conf = _predict_tier0(ctx, cfg)
    if tier0_ids and (tier0_conf >= 0.75 or not use_model):
        tags = [cfg.folder_by_id(fid).dir_name for fid in tier0_ids]
        matched = find_matching_files(
            watch_dir,
            tags,
            allowed_extensions=ctx.allowed_extensions,
            limit=limit,
        )
        return UploadPrediction(
            folder_ids=tier0_ids,
            tags=tags,
            confidence=tier0_conf,
            source="rule",
            matched_files=matched,
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )

    if not use_model:
        return UploadPrediction(
            folder_ids=[],
            tags=[],
            confidence=0.0,
            source="none",
            matched_files=[],
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )

    active_engine = engine or D1MlxEngine(model_id=cfg.model_id)
    state_lines = [
        "Upload Dialog Context",
        f"Application: {ctx.app_name or '(unknown)'}",
        f"Window Title: {ctx.window_title or '(unknown)'}",
        f"Page URL: {ctx.page_url or '(unknown)'}",
        f"Clicked Button: {ctx.button_label or '(unknown)'}",
        f"Nearby Text: {ctx.nearby_text or '(none)'}",
        f"Allowed Extensions: {', '.join(ctx.allowed_extensions) if ctx.allowed_extensions else '(any)'}",
    ]
    questions = {
        "folder": {
            "type": "choice",
            "instructions": "Which download category is the user most likely trying to upload?",
            "criteria": cfg.folder_criteria(),
        },
        "labels": {
            "type": "choice",
            "multiple": True,
            "instructions": "Select all download labels that match what the user wants to upload.",
            "criteria": cfg.label_criteria(),
        },
    }
    res = active_engine.decide("\n".join(state_lines), questions)
    answers = res["answers"]
    folder_ans = answers["folder"]
    primary_id = str(folder_ans["choice"])
    primary_conf = float(folder_ans["confidence"])

    selected_ids: list[str] = []
    if primary_id != "other" and primary_conf >= 0.45:
        selected_ids.append(primary_id)

    labels_ans = answers.get("labels") or {}
    label_probs = {
        str(k): float(v) for k, v in (labels_ans.get("probabilities") or {}).items()
    }
    for lbl_id, prob in sorted(label_probs.items(), key=lambda x: x[1], reverse=True):
        if lbl_id != "other" and prob >= cfg.tag_threshold and lbl_id not in selected_ids:
            selected_ids.append(lbl_id)

    selected_ids = selected_ids[: cfg.max_tags]
    tags = [cfg.folder_by_id(fid).dir_name for fid in selected_ids]
    matched = find_matching_files(
        watch_dir,
        tags,
        allowed_extensions=ctx.allowed_extensions,
        limit=limit,
    )
    return UploadPrediction(
        folder_ids=selected_ids,
        tags=tags,
        confidence=max(primary_conf, max(label_probs.values(), default=0.0)),
        source="d1-2B",
        matched_files=matched,
        latency_ms=(time.perf_counter() - t0) * 1000.0,
    )
