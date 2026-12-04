"""Two-pass decision planner using d1-2B schema questions and deterministic naming."""

from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from downloads_manager.config import INSTALLER_EXTENSIONS, ManagerConfig
from downloads_manager.engine import DecisionEngine
from downloads_manager.extractors import FileSignals, extract_signals


_GENERIC_STEM_RE = re.compile(
    r"^(img|dsc|pxl|photo|image|screenshot|screen_shot|download|document|doc|file|scan|untitled|final|copy)[_-]?\d*",
    re.IGNORECASE,
)


@dataclass
class FileDecision:
    """Complete routing, labeling, and renaming decision for a single downloaded file."""

    source_path: Path
    action: str  # "move" | "tag" | "review" | "skip"
    folder_id: str
    folder_dir_name: str
    confidence: float
    probabilities: dict[str, float]
    keep_original_name: bool
    is_sensitive: bool
    proposed_filename: str
    target_path: Path
    extracted_fields: dict[str, Any] = field(default_factory=dict)
    reason: str = ""
    source: str = "d1-2B"
    latency_ms: float = 0.0
    mode: str = "folders"
    tags: list[str] = field(default_factory=list)
    tag_probabilities: dict[str, float] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "source_path": str(self.source_path),
            "action": self.action,
            "mode": self.mode,
            "folder_id": self.folder_id,
            "folder_dir_name": self.folder_dir_name,
            "confidence": round(self.confidence, 4),
            "probabilities": {k: round(v, 4) for k, v in self.probabilities.items()},
            "tags": list(self.tags),
            "tag_probabilities": {
                k: round(v, 4) for k, v in self.tag_probabilities.items()
            },
            "keep_original_name": self.keep_original_name,
            "is_sensitive": self.is_sensitive,
            "proposed_filename": self.proposed_filename,
            "target_path": str(self.target_path),
            "extracted_fields": self.extracted_fields,
            "reason": self.reason,
            "source": self.source,
            "latency_ms": round(self.latency_ms, 1),
        }


def sanitize_filename_stem(raw: str, max_len: int = 80) -> str:
    """Normalize and sanitize a filename stem, stripping traversal and unsafe chars."""
    normalized = unicodedata.normalize("NFKC", str(raw or ""))
    # Strip control characters and null bytes
    cleaned = "".join(ch for ch in normalized if ord(ch) >= 32 and ch != "\x7f")
    # Remove explicit traversal tokens and path separators
    cleaned = re.sub(r"\.{2,}", " ", cleaned)
    cleaned = re.sub(r"[\\/:*?\"<>|]+", " ", cleaned)
    # Collapse non-alphanumeric runs (keeping hyphens and single dots) into underscores
    cleaned = re.sub(r"[^A-Za-z0-9.\-]+", "_", cleaned)
    cleaned = re.sub(r"\.{2,}", "_", cleaned)
    cleaned = re.sub(r"_+", "_", cleaned)
    cleaned = re.sub(r"_\.", ".", cleaned).strip("_.-")
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].rstrip("_.-")
    return cleaned or "download"


def resolve_collision(
    dest_path: Path, existing_targets: set[Path] | None = None
) -> Path:
    """Return a non-colliding path by appending _2, _3, ... without overwriting."""
    reserved = existing_targets if existing_targets is not None else set()
    candidate = dest_path
    counter = 2
    while candidate.exists() or candidate in reserved:
        candidate = dest_path.with_name(
            f"{dest_path.stem}_{counter}{dest_path.suffix}"
        )
        counter += 1
    reserved.add(candidate)
    return candidate


def preserve_original_filename(filename: str) -> str:
    """Keep an original filename verbatim (spaces/case/dots) while blocking traversal/separators."""
    normalized = unicodedata.normalize("NFKC", str(filename or ""))
    cleaned = "".join(ch for ch in normalized if ord(ch) >= 32 and ch != "\x7f")
    cleaned = cleaned.replace("/", " ").replace("\\", " ")
    cleaned = re.sub(r"\.{2,}", ".", cleaned).strip()
    if cleaned in {"", ".", ".."}:
        return "download"
    return cleaned


_METADATA_LEAK_RE = re.compile(
    r"^(file\s+metadata|filename|extension|mime\s+type|notes|content)\s*:\s*",
    re.IGNORECASE,
)


def _clean_extracted_text(
    raw: str | None, *, max_words: int = 5, max_chars: int = 45
) -> str | None:
    """Trim extracted text spans to one concise line without metadata header bleed."""
    if not raw:
        return None
    # Pick the first non-empty line that is not purely a metadata header marker
    chosen_line: str | None = None
    for line in str(raw).splitlines():
        candidate = line.strip()
        if not candidate:
            continue
        candidate = _METADATA_LEAK_RE.sub("", candidate).strip()
        if not candidate:
            continue
        chosen_line = candidate
        break
    if not chosen_line:
        return None

    # Truncate if inline metadata markers leaked into the same line
    for marker in ("Content:", "Notes:", "File Metadata", "Filename:"):
        idx = chosen_line.find(marker)
        if idx > 0:
            chosen_line = chosen_line[:idx].strip()

    words = chosen_line.split()
    if len(words) > max_words:
        chosen_line = " ".join(words[:max_words])
    if len(chosen_line) > max_chars:
        chosen_line = chosen_line[:max_chars].rstrip(" _.-,;")
    return chosen_line or None


def _extract_value(ans: dict[str, Any] | None, key: str) -> Any:
    if not ans:
        return None
    found = ans.get("found")
    if found is not None and float(found) < 0.5:
        return None
    val = ans.get(key)
    if val is None:
        return None
    if isinstance(val, str):
        stripped = val.strip()
        if not stripped or stripped.lower() == "not found":
            return None
        if key == "text":
            return _clean_extracted_text(stripped)
        return stripped
    return val


def _format_yyyy_mm(date_str: str | None, fallback_date: str) -> str:
    candidate = date_str or fallback_date
    if len(candidate) >= 7 and candidate[4] == "-":
        return candidate[:7]
    return fallback_date[:7]


def _format_yyyy_mm_dd(date_str: str | None, fallback_date: str) -> str:
    candidate = date_str or fallback_date
    if len(candidate) >= 10 and candidate[4] == "-" and candidate[7] == "-":
        return candidate[:10]
    return fallback_date[:10]


def _pass2_questions_for_folder(folder_id: str) -> dict[str, Any]:
    if folder_id == "resumes":
        return {
            "person_name": {
                "type": "text",
                "instructions": "Full name of the candidate or person on this resume or CV.",
            },
            "doc_subtype": {
                "type": "choice",
                "instructions": "What type of job application document is this?",
                "criteria": {
                    "resume": "Resume or curriculum vitae",
                    "cover_letter": "Cover letter",
                    "portfolio": "Work portfolio or bio",
                },
            },
            "doc_date": {
                "type": "date",
                "instructions": "Document date or most recent year/date mentioned, if explicitly stated.",
            },
        }
    if folder_id == "receipts":
        return {
            "vendor": {
                "type": "text",
                "instructions": "Name of the merchant, company, or vendor that issued this receipt or invoice.",
            },
            "doc_date": {
                "type": "date",
                "instructions": "Invoice, billing, or purchase date.",
            },
            "doc_subtype": {
                "type": "choice",
                "instructions": "What kind of purchase record is this?",
                "criteria": {
                    "receipt": "Payment receipt or order confirmation",
                    "invoice": "Invoice or bill",
                    "ticket": "Event, flight, or transit ticket",
                },
            },
        }
    if folder_id == "finance_tax":
        return {
            "institution": {
                "type": "text",
                "instructions": "Bank, employer, tax agency, or financial institution name.",
            },
            "doc_date": {
                "type": "date",
                "instructions": "Statement date, issue date, or tax period date.",
            },
            "doc_subtype": {
                "type": "choice",
                "instructions": "Which financial or tax document type is this?",
                "criteria": {
                    "tax_form": "Tax form such as W-2, 1099, 1040, or tax return",
                    "bank_statement": "Bank or credit card statement",
                    "pay_stub": "Pay stub or earnings statement",
                    "insurance": "Insurance policy or claim document",
                    "financial_doc": "Other financial document",
                },
            },
        }
    if folder_id == "photos":
        return {
            "subject": {
                "type": "choice",
                "instructions": "What is the main subject of this image?",
                "criteria": {
                    "portrait": "A person or selfie",
                    "group": "Multiple people",
                    "pet": "An animal or pet",
                    "nature": "Landscape, sky, mountains, beach, or nature",
                    "city": "Buildings, streets, or urban scenery",
                    "food": "Food or drink",
                    "product": "An object, gadget, or product",
                    "document_photo": "Photo of a paper document, whiteboard, or sign",
                    "photo": "General photo not matching the above",
                },
            }
        }
    if folder_id == "screenshots":
        return {
            "topic": {
                "type": "choice",
                "instructions": "What does this screenshot primarily show?",
                "criteria": {
                    "code": "Terminal, IDE, code editor, or developer logs",
                    "error": "Error dialog, crash, or stack trace",
                    "web": "Web browser page or article",
                    "chat": "Messaging or email conversation",
                    "settings": "System settings or configuration panel",
                    "design": "UI mockup, chart, or diagram",
                    "social": "Social media post",
                    "screenshot": "General screen capture",
                },
            },
            "app_or_site": {
                "type": "text",
                "instructions": "Name of the application, window title, or website visible in the state or screenshot.",
            },
        }
    if folder_id == "books_papers":
        return {
            "title": {
                "type": "text",
                "instructions": "Book or research paper title.",
            },
            "author": {
                "type": "text",
                "instructions": "Primary author name(s), if present.",
            },
        }
    if folder_id == "design_assets":
        return {
            "asset_name": {
                "type": "text",
                "instructions": "Short descriptive name for the icon, logo, diagram, or asset.",
            },
            "asset_type": {
                "type": "choice",
                "instructions": "What kind of design asset is this?",
                "criteria": {
                    "icon": "UI icon or app symbol",
                    "logo": "Brand or project logo",
                    "diagram": "Architecture diagram, flowchart, or map",
                    "illustration": "Illustration or artwork",
                    "font": "Font or typeface",
                    "asset": "General design asset",
                },
            },
        }
    if folder_id == "media_recordings":
        return {
            "topic_or_source": {
                "type": "text",
                "instructions": "Meeting topic, video title, or recording source.",
            },
            "doc_date": {
                "type": "date",
                "instructions": "Recording or meeting date, if stated.",
            },
            "media_type": {
                "type": "choice",
                "instructions": "What kind of media file is this?",
                "criteria": {
                    "recording": "Meeting or screen recording",
                    "video": "Video clip or movie",
                    "audio": "Audio file or voice memo",
                    "transcript": "Subtitle or transcript file",
                },
            },
        }
    if folder_id == "dev_config":
        return {
            "service_or_app": {
                "type": "text",
                "instructions": "Service, platform, or app name (e.g. Google OAuth, Vercel, Apple).",
            },
            "config_type": {
                "type": "choice",
                "instructions": "What kind of developer config or credential file is this?",
                "criteria": {
                    "oauth_config": "OAuth or API client configuration",
                    "provisioning_profile": "Apple provisioning profile or entitlement",
                    "recovery_key": "Recovery key or backup codes",
                    "certificate": "SSL/signing certificate or key",
                    "env_config": "Environment or app configuration file",
                    "config": "General developer config",
                },
            },
        }
    if folder_id == "dev_docs":
        return {
            "project_or_topic": {
                "type": "text",
                "instructions": "Project, library, API, or spec name.",
            },
            "doc_type": {
                "type": "choice",
                "instructions": "What kind of technical documentation is this?",
                "criteria": {
                    "api_docs": "API reference or llms.txt/llms-full.md documentation",
                    "spec": "Technical specification or RFC",
                    "skill": "AI agent skill definition (SKILL.md)",
                    "guide": "Developer guide or README",
                    "docs": "General technical documentation",
                },
            },
        }
    if folder_id == "data_datasets":
        return {
            "dataset_name": {
                "type": "text",
                "instructions": "Short dataset, table, or export name.",
            },
            "doc_date": {
                "type": "date",
                "instructions": "Export or dataset date, if stated.",
            },
        }
    if folder_id == "calendar_travel":
        return {
            "event_summary": {
                "type": "text",
                "instructions": "Event title, flight route, or appointment summary.",
            },
            "event_date": {
                "type": "date",
                "instructions": "Start date of the event, appointment, or trip.",
            },
        }
    if folder_id == "documents":
        return {
            "title_or_org": {
                "type": "text",
                "instructions": "Short document title, subject, or issuing organization.",
            },
            "doc_date": {
                "type": "date",
                "instructions": "Document date or publication date, if stated.",
            },
            "doc_subtype": {
                "type": "choice",
                "instructions": "What kind of document is this?",
                "criteria": {
                    "paper": "Research paper or technical article",
                    "report": "Report or whitepaper",
                    "contract": "Contract, lease, or legal agreement",
                    "manual": "User guide or manual",
                    "slides": "Presentation slides",
                    "form": "Application or administrative form",
                    "document": "General document",
                },
            },
        }
    return {}


def _build_stem_from_pass2(
    folder_id: str, signals: FileSignals, answers: dict[str, Any]
) -> tuple[str, dict[str, Any]]:
    """Assemble deterministic filename stem from Pass 2 typed answers."""
    extracted: dict[str, Any] = {}
    fallback_date = signals.exif.get("date_taken") or signals.modified_date

    if folder_id == "resumes":
        person = _extract_value(answers.get("person_name"), "text")
        subtype = (answers.get("doc_subtype") or {}).get("choice") or "resume"
        doc_date = _extract_value(answers.get("doc_date"), "date")
        extracted = {"person_name": person, "doc_subtype": subtype, "doc_date": doc_date}
        ym = _format_yyyy_mm(doc_date, fallback_date)
        parts = [ym, person, subtype] if person else [ym, signals.stem, subtype]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "receipts":
        vendor = _extract_value(answers.get("vendor"), "text")
        doc_date = _extract_value(answers.get("doc_date"), "date")
        subtype = (answers.get("doc_subtype") or {}).get("choice") or "receipt"
        extracted = {"vendor": vendor, "doc_date": doc_date, "doc_subtype": subtype}
        ymd = _format_yyyy_mm_dd(doc_date, fallback_date)
        parts = [ymd, vendor or signals.stem, subtype]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "finance_tax":
        inst = _extract_value(answers.get("institution"), "text")
        doc_date = _extract_value(answers.get("doc_date"), "date")
        subtype = (answers.get("doc_subtype") or {}).get("choice") or "financial_doc"
        extracted = {"institution": inst, "doc_date": doc_date, "doc_subtype": subtype}
        ymd = _format_yyyy_mm_dd(doc_date, fallback_date)
        parts = [ymd, inst or signals.stem, subtype]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "photos":
        subject = (answers.get("subject") or {}).get("choice") or "photo"
        extracted = {"subject": subject, "date_taken": signals.exif.get("date_taken")}
        ymd = _format_yyyy_mm_dd(signals.exif.get("date_taken"), fallback_date)
        return sanitize_filename_stem(f"{ymd}_{subject}"), extracted

    if folder_id == "screenshots":
        topic = (answers.get("topic") or {}).get("choice") or "screenshot"
        app = _extract_value(answers.get("app_or_site"), "text")
        extracted = {"topic": topic, "app_or_site": app}
        ymd = _format_yyyy_mm_dd(None, fallback_date)
        parts = [ymd, app, topic, "screenshot"] if app else [ymd, topic, "screenshot"]
        return sanitize_filename_stem("_".join(parts)), extracted

    if folder_id == "documents":
        title = _extract_value(answers.get("title_or_org"), "text")
        doc_date = _extract_value(answers.get("doc_date"), "date")
        subtype = (answers.get("doc_subtype") or {}).get("choice") or "document"
        extracted = {"title_or_org": title, "doc_date": doc_date, "doc_subtype": subtype}
        ymd = _format_yyyy_mm_dd(doc_date, fallback_date)
        parts = [ymd, title or signals.stem, subtype]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "books_papers":
        title = _extract_value(answers.get("title"), "text")
        author = _extract_value(answers.get("author"), "text")
        extracted = {"title": title, "author": author}
        if author and title:
            return sanitize_filename_stem(f"{author}_{title}"), extracted
        if title:
            return sanitize_filename_stem(title), extracted
        return sanitize_filename_stem(signals.stem), extracted

    if folder_id == "design_assets":
        asset_name = _extract_value(answers.get("asset_name"), "text")
        asset_type = (answers.get("asset_type") or {}).get("choice") or "asset"
        extracted = {"asset_name": asset_name, "asset_type": asset_type}
        parts = [asset_name or signals.stem, asset_type]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "media_recordings":
        topic = _extract_value(answers.get("topic_or_source"), "text")
        doc_date = _extract_value(answers.get("doc_date"), "date")
        media_type = (answers.get("media_type") or {}).get("choice") or "recording"
        extracted = {"topic_or_source": topic, "doc_date": doc_date, "media_type": media_type}
        ymd = _format_yyyy_mm_dd(doc_date, fallback_date)
        parts = [ymd, topic or signals.stem, media_type]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "dev_config":
        service = _extract_value(answers.get("service_or_app"), "text")
        cfg_type = (answers.get("config_type") or {}).get("choice") or "config"
        extracted = {"service_or_app": service, "config_type": cfg_type}
        ymd = _format_yyyy_mm_dd(None, fallback_date)
        parts = [ymd, service or signals.stem, cfg_type]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "dev_docs":
        topic = _extract_value(answers.get("project_or_topic"), "text")
        doc_type = (answers.get("doc_type") or {}).get("choice") or "docs"
        extracted = {"project_or_topic": topic, "doc_type": doc_type}
        parts = [topic or signals.stem, doc_type]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "data_datasets":
        dataset = _extract_value(answers.get("dataset_name"), "text")
        doc_date = _extract_value(answers.get("doc_date"), "date")
        extracted = {"dataset_name": dataset, "doc_date": doc_date}
        ymd = _format_yyyy_mm_dd(doc_date, fallback_date)
        parts = [ymd, dataset or signals.stem]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id == "calendar_travel":
        summary = _extract_value(answers.get("event_summary"), "text")
        event_date = _extract_value(answers.get("event_date"), "date")
        extracted = {"event_summary": summary, "event_date": event_date}
        ymd = _format_yyyy_mm_dd(event_date, fallback_date)
        parts = [ymd, summary or signals.stem]
        return sanitize_filename_stem("_".join(p for p in parts if p)), extracted

    if folder_id in {"archives", "code_archives"}:
        stem = sanitize_filename_stem(signals.stem)
        if _GENERIC_STEM_RE.match(signals.stem):
            stem = sanitize_filename_stem(f"{fallback_date}_{stem}")
        return stem, {}

    return sanitize_filename_stem(signals.stem), {}


class DownloadsPlanner:
    """Plans safe subfolder placement and renaming using a two-pass decision model."""

    def __init__(
        self, engine: DecisionEngine, config: ManagerConfig | None = None
    ) -> None:
        self.engine = engine
        self.config = config or ManagerConfig()

    def _ensure_within_base(self, base_dir: Path, target_path: Path) -> Path:
        base_resolved = base_dir.resolve()
        target_resolved = target_path.resolve()
        if not target_resolved.is_relative_to(base_resolved):
            raise ValueError(
                f"Unsafe target path outside base directory: {target_resolved}"
            )
        return target_path

    def _select_tags(
        self,
        *,
        folder_id: str,
        confidence: float,
        is_sensitive: bool,
        labels_ans: dict[str, Any] | None,
    ) -> tuple[list[str], dict[str, float]]:
        """Build deduplicated human-readable Finder tags from Pass 1 outputs."""
        tag_probs: dict[str, float] = {}
        selected_ids: list[str] = []

        if confidence >= self.config.confidence_threshold and folder_id != "other":
            selected_ids.append(folder_id)

        if isinstance(labels_ans, dict):
            raw_probs = labels_ans.get("probabilities") or {}
            tag_probs = {str(k): float(v) for k, v in raw_probs.items()}
            ranked = sorted(
                (
                    (lbl_id, prob)
                    for lbl_id, prob in tag_probs.items()
                    if lbl_id != "other" and prob >= self.config.tag_threshold
                ),
                key=lambda item: item[1],
                reverse=True,
            )
            for lbl_id, _ in ranked:
                if lbl_id not in selected_ids:
                    selected_ids.append(lbl_id)
            for lbl_id in labels_ans.get("choices") or []:
                lbl_str = str(lbl_id)
                if (
                    lbl_str != "other"
                    and lbl_str not in selected_ids
                    and tag_probs.get(lbl_str, 1.0) >= self.config.tag_threshold
                ):
                    selected_ids.append(lbl_str)

        selected_ids = selected_ids[: max(1, self.config.max_tags)]
        tags: list[str] = []
        for lbl_id in selected_ids:
            dir_name = self.config.folder_by_id(lbl_id).dir_name
            if dir_name not in tags:
                tags.append(dir_name)

        if is_sensitive and self.config.tag_sensitive and tags and "Sensitive" not in tags:
            tags.append("Sensitive")

        return tags, tag_probs

    def plan_file(
        self,
        path: Path,
        base_dir: Path,
        reserved_targets: set[Path] | None = None,
    ) -> FileDecision:
        """Compute a FileDecision for path relative to base_dir."""
        signals = extract_signals(path, self.config)
        ext = signals.extension
        mode = self.config.mode

        # Tier 0: deterministic installer rule
        if ext in INSTALLER_EXTENSIONS:
            folder_spec = self.config.folder_by_id("installers")
            if mode == "tags":
                return FileDecision(
                    source_path=path,
                    action="tag",
                    folder_id=folder_spec.id,
                    folder_dir_name=folder_spec.dir_name,
                    confidence=1.0,
                    probabilities={folder_spec.id: 1.0},
                    keep_original_name=True,
                    is_sensitive=False,
                    proposed_filename=path.name,
                    target_path=path,
                    reason=f"Deterministic installer rule for {ext}",
                    source="rule",
                    latency_ms=0.0,
                    mode=mode,
                    tags=[folder_spec.dir_name],
                    tag_probabilities={folder_spec.id: 1.0},
                )

            dest_dir = base_dir / folder_spec.dir_name
            raw_target = dest_dir / preserve_original_filename(path.name)
            self._ensure_within_base(base_dir, raw_target)
            target = resolve_collision(raw_target, reserved_targets)
            return FileDecision(
                source_path=path,
                action="move",
                folder_id=folder_spec.id,
                folder_dir_name=folder_spec.dir_name,
                confidence=1.0,
                probabilities={folder_spec.id: 1.0},
                keep_original_name=True,
                is_sensitive=False,
                proposed_filename=target.name,
                target_path=target,
                reason=f"Deterministic installer rule for {ext}",
                source="rule",
                latency_ms=0.0,
                mode=mode,
                tags=[folder_spec.dir_name] if mode == "both" else [],
                tag_probabilities={folder_spec.id: 1.0} if mode == "both" else {},
            )

        # Pass 1: Folder routing + optional multi-label + filename quality + sensitivity check
        state_text = signals.to_state_text()
        pass1_questions: dict[str, Any] = {
            "folder": {
                "type": "choice",
                "instructions": "Which destination folder best fits this downloaded file?",
                "criteria": self.config.folder_criteria(),
            },
            "filename_already_good": {
                "type": "noul",
                "instructions": (
                    "Is the current filename already descriptive and human-readable "
                    "(NOT a random ID, UUID, download_123, final_v2_98123, IMG_1234, "
                    "doc_0042, or generic timestamp screenshot name)?"
                ),
            },
            "is_sensitive": {
                "type": "noul",
                "instructions": (
                    "Does this file contain sensitive personal, financial, tax, "
                    "identity, or medical information?"
                ),
            },
        }
        if mode in {"tags", "both"}:
            pass1_questions["labels"] = {
                "type": "choice",
                "multiple": True,
                "instructions": "Select all category labels that accurately apply to this downloaded file.",
                "criteria": self.config.label_criteria(),
            }

        media = signals.media_images or None
        p1 = self.engine.decide(state_text, pass1_questions, media=media)
        p1_answers = p1["answers"]
        total_latency_ms = float(p1.get("latency_ms", 0.0))

        folder_ans = p1_answers["folder"]
        folder_id = str(folder_ans["choice"])
        confidence = float(folder_ans["confidence"])
        probabilities = {
            str(k): float(v) for k, v in (folder_ans.get("probabilities") or {}).items()
        }
        keep_prob = float(p1_answers["filename_already_good"]["noul"])
        sens_prob = float(p1_answers["is_sensitive"]["noul"])
        keep_original = keep_prob >= self.config.keep_name_threshold
        is_sensitive = sens_prob >= self.config.sensitive_threshold

        selected_tags: list[str] = []
        tag_probs: dict[str, float] = {}
        if mode in {"tags", "both"}:
            selected_tags, tag_probs = self._select_tags(
                folder_id=folder_id,
                confidence=confidence,
                is_sensitive=is_sensitive,
                labels_ans=p1_answers.get("labels"),
            )

        # Label-only mode: attach Finder Tags without moving into subfolders
        if mode == "tags":
            if not selected_tags:
                review_spec = self.config.folder_by_id("other")
                reason = (
                    f"Low confidence ({confidence:.2f} < {self.config.confidence_threshold:.2f}) for '{folder_id}'"
                    if folder_id != "other"
                    else "Classified as 'other' needing human review"
                )
                return FileDecision(
                    source_path=path,
                    action="review",
                    folder_id=folder_id,
                    folder_dir_name=review_spec.dir_name,
                    confidence=confidence,
                    probabilities=probabilities,
                    keep_original_name=True,
                    is_sensitive=is_sensitive,
                    proposed_filename=path.name,
                    target_path=path,
                    reason=reason,
                    source="d1-2B",
                    latency_ms=total_latency_ms,
                    mode=mode,
                    tags=[],
                    tag_probabilities=tag_probs,
                )

            primary_id = (
                folder_id
                if (confidence >= self.config.confidence_threshold and folder_id != "other")
                else max(
                    (k for k in tag_probs if k != "other"),
                    key=lambda k: tag_probs[k],
                    default=folder_id,
                )
            )
            primary_spec = self.config.folder_by_id(primary_id)
            effective_conf = max(confidence, max(tag_probs.values(), default=0.0))

            extracted_fields: dict[str, Any] = {}
            target = path
            if self.config.rename_in_tag_mode and primary_spec.allow_rename and not keep_original:
                p2_questions = _pass2_questions_for_folder(primary_spec.id)
                if p2_questions:
                    p2 = self.engine.decide(state_text, p2_questions, media=media)
                    total_latency_ms += float(p2.get("latency_ms", 0.0))
                    stem, extracted_fields = _build_stem_from_pass2(
                        primary_spec.id, signals, p2["answers"]
                    )
                    if ext and stem.lower().endswith(ext.lower()) and len(stem) > len(ext):
                        stem = stem[: -len(ext)].rstrip("_.-") or stem
                    raw_target = base_dir / f"{stem}{ext}"
                    self._ensure_within_base(base_dir, raw_target)
                    target = resolve_collision(raw_target, reserved_targets)

            return FileDecision(
                source_path=path,
                action="tag",
                folder_id=primary_spec.id,
                folder_dir_name=primary_spec.dir_name,
                confidence=effective_conf,
                probabilities=probabilities,
                keep_original_name=target == path,
                is_sensitive=is_sensitive,
                proposed_filename=target.name,
                target_path=target,
                extracted_fields=extracted_fields,
                reason=f"Labeled [{', '.join(selected_tags)}]",
                source="d1-2B",
                latency_ms=total_latency_ms,
                mode=mode,
                tags=selected_tags,
                tag_probabilities=tag_probs,
            )

        # Confidence & fallback gate (folders / both modes)
        if confidence < self.config.confidence_threshold or folder_id == "other":
            review_spec = self.config.folder_by_id("other")
            if self.config.move_review:
                raw_target = base_dir / review_spec.dir_name / path.name
                self._ensure_within_base(base_dir, raw_target)
                target = resolve_collision(raw_target, reserved_targets)
            else:
                target = path
            reason = (
                f"Low confidence ({confidence:.2f} < {self.config.confidence_threshold:.2f}) for '{folder_id}'"
                if folder_id != "other"
                else "Classified as 'other' needing human review"
            )
            return FileDecision(
                source_path=path,
                action="review",
                folder_id=folder_id,
                folder_dir_name=review_spec.dir_name,
                confidence=confidence,
                probabilities=probabilities,
                keep_original_name=True,
                is_sensitive=is_sensitive,
                proposed_filename=target.name,
                target_path=target,
                reason=reason,
                source="d1-2B",
                latency_ms=total_latency_ms,
                mode=mode,
                tags=[],
                tag_probabilities=tag_probs,
            )

        folder_spec = self.config.folder_by_id(folder_id)

        # Pass 2: Folder-specific field extraction for renaming (only for rename-eligible ambiguous files)
        extracted_fields = {}
        should_rename = folder_spec.allow_rename and (not keep_original)
        if not should_rename:
            final_filename = preserve_original_filename(path.name)
            keep_original = True
            if not folder_spec.allow_rename:
                reason = f"Classified as {folder_spec.dir_name}; kept original name (category preserves names)"
            else:
                reason = f"Classified as {folder_spec.dir_name}; kept descriptive original name"
        else:
            p2_questions = _pass2_questions_for_folder(folder_id)
            if p2_questions:
                p2 = self.engine.decide(state_text, p2_questions, media=media)
                total_latency_ms += float(p2.get("latency_ms", 0.0))
                stem, extracted_fields = _build_stem_from_pass2(
                    folder_id, signals, p2["answers"]
                )
                if ext and stem.lower().endswith(ext.lower()) and len(stem) > len(ext):
                    stem = stem[: -len(ext)].rstrip("_.-") or stem
                reason = f"Classified as {folder_spec.dir_name}; renamed from extracted fields"
            else:
                stem, extracted_fields = _build_stem_from_pass2(folder_id, signals, {})
                reason = f"Classified as {folder_spec.dir_name}"
            final_filename = f"{stem}{ext}"

        raw_target = base_dir / folder_spec.dir_name / final_filename
        self._ensure_within_base(base_dir, raw_target)
        target = resolve_collision(raw_target, reserved_targets)

        return FileDecision(
            source_path=path,
            action="move",
            folder_id=folder_spec.id,
            folder_dir_name=folder_spec.dir_name,
            confidence=confidence,
            probabilities=probabilities,
            keep_original_name=keep_original,
            is_sensitive=is_sensitive,
            proposed_filename=target.name,
            target_path=target,
            extracted_fields=extracted_fields,
            reason=reason,
            source="d1-2B",
            latency_ms=total_latency_ms,
            mode=mode,
            tags=selected_tags,
            tag_probabilities=tag_probs,
        )
