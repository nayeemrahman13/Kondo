"""Configuration, 16-category folder taxonomy, and TOML config loader."""

from __future__ import annotations

import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class FolderSpec:
    """Definition of a managed destination subfolder / Finder label."""

    id: str
    dir_name: str
    description: str
    tag_color: str = "none"
    allow_rename: bool = False


DEFAULT_FOLDERS: tuple[FolderSpec, ...] = (
    FolderSpec(
        id="resumes",
        dir_name="Resumes",
        description="Resumes, CVs, cover letters, job descriptions, and interview presentations or portfolios",
        tag_color="blue",
        allow_rename=True,
    ),
    FolderSpec(
        id="books_papers",
        dir_name="Books & Papers",
        description="Ebooks (.epub, .azw3, .mobi), novels, textbooks, and academic research papers",
        tag_color="blue",
        allow_rename=True,
    ),
    FolderSpec(
        id="photos",
        dir_name="Photos",
        description="Camera photos, JPEG/HEIC pictures, portraits, pets, landscapes, travel, or food (not screenshots or ID/insurance cards)",
        tag_color="purple",
        allow_rename=True,
    ),
    FolderSpec(
        id="screenshots",
        dir_name="Screenshots",
        description="OS screenshots, screen captures, terminal/IDE/browser/app UI captures",
        tag_color="gray",
        allow_rename=True,
    ),
    FolderSpec(
        id="design_assets",
        dir_name="Design & Assets",
        description="Vector graphics (.svg), icons, logos, diagrams, UI design assets, and fonts",
        tag_color="purple",
        allow_rename=False,
    ),
    FolderSpec(
        id="media_recordings",
        dir_name="Media & Recordings",
        description="Video files (.mp4, .mov), audio recordings (.m4a, .mp3, .wav), Zoom/Loom recordings, and subtitle/transcript files (.vtt, .srt)",
        tag_color="orange",
        allow_rename=False,
    ),
    FolderSpec(
        id="receipts",
        dir_name="Receipts & Bills",
        description="Purchase receipts, invoices, utility bills, order confirmations, and payment summaries",
        tag_color="green",
        allow_rename=True,
    ),
    FolderSpec(
        id="finance_tax",
        dir_name="Finance & Legal",
        description="Tax forms (W-2, W-9, 1099), bank or wire details, pay stubs, contracts, legal agreements, and health or auto insurance cards/policies",
        tag_color="red",
        allow_rename=True,
    ),
    FolderSpec(
        id="dev_config",
        dir_name="Dev & Config",
        description="Credentials, OAuth/API client configs (.plist), Apple provisioning profiles (.provisionprofile), recovery keys/codes, certificates, and .env config files",
        tag_color="orange",
        allow_rename=False,
    ),
    FolderSpec(
        id="dev_docs",
        dir_name="Dev Docs & Specs",
        description="Technical documentation, Markdown docs/specs (.md), AI skill files (SKILL.md), llms.txt/llms-full.md, and saved API docs (.html)",
        tag_color="blue",
        allow_rename=False,
    ),
    FolderSpec(
        id="data_datasets",
        dir_name="Data & Datasets",
        description="Structured data files: CSV spreadsheets, JSON/JSONL datasets, evaluation logs, fixtures, and tabular exports",
        tag_color="green",
        allow_rename=False,
    ),
    FolderSpec(
        id="calendar_travel",
        dir_name="Calendar & Travel",
        description="Calendar invites (.ics), appointment files, flight schedules, itineraries, and boarding passes",
        tag_color="yellow",
        allow_rename=False,
    ),
    FolderSpec(
        id="documents",
        dir_name="Documents",
        description="General business documents, slide decks, strategy presentations, memos, manuals, and administrative forms not matching specific categories above",
        tag_color="gray",
        allow_rename=True,
    ),
    FolderSpec(
        id="archives",
        dir_name="Archives",
        description="Compressed archives (.zip, .tar, .gz, .7z), source repo zips, and data export bundles",
        tag_color="gray",
        allow_rename=False,
    ),
    FolderSpec(
        id="installers",
        dir_name="Installers",
        description="Application installers, macOS disk images (.dmg, .pkg), ISO disk images (.iso), and executables (.exe, .msi)",
        tag_color="none",
        allow_rename=False,
    ),
    FolderSpec(
        id="other",
        dir_name="Review",
        description="Unclassifiable or miscellaneous files that do not fit any specific category above",
        tag_color="yellow",
        allow_rename=False,
    ),
)

TEMP_EXTENSIONS: frozenset[str] = frozenset(
    {".crdownload", ".part", ".download", ".tmp", ".opdownload", ".filepart"}
)
INSTALLER_EXTENSIONS: frozenset[str] = frozenset(
    {".dmg", ".pkg", ".msi", ".exe", ".appimage", ".iso"}
)
IMAGE_EXTENSIONS: frozenset[str] = frozenset(
    {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif", ".gif", ".bmp", ".tiff"}
)
TEXT_EXTENSIONS: frozenset[str] = frozenset(
    {
        ".txt",
        ".md",
        ".csv",
        ".json",
        ".jsonl",
        ".yaml",
        ".yml",
        ".xml",
        ".html",
        ".log",
        ".py",
        ".js",
        ".ts",
        ".sh",
        ".sql",
        ".ics",
        ".vtt",
        ".srt",
        ".svg",
        ".toml",
        ".ini",
        ".cfg",
        ".env",
        ".plist",
    }
)
ARCHIVE_EXTENSIONS: frozenset[str] = frozenset({".zip", ".tar", ".gz", ".tgz", ".bz2", ".xz", ".7z"})
EBOOK_EXTENSIONS: frozenset[str] = frozenset({".epub", ".azw3", ".mobi"})
MEDIA_EXTENSIONS: frozenset[str] = frozenset(
    {".mp4", ".mov", ".mkv", ".webm", ".m4a", ".mp3", ".wav", ".aac", ".flac"}
)
PROVISION_EXTENSIONS: frozenset[str] = frozenset({".provisionprofile", ".mobileprovision"})

DEFAULT_CONFIG_PATH = Path.home() / ".config" / "downloads-manager" / "folders.toml"


VALID_MODES: frozenset[str] = frozenset({"folders", "tags", "both"})


@dataclass
class ManagerConfig:
    """Runtime settings for classification, naming, safety gating, and watching."""

    model_id: str = "LiquidAI/d1-2B-MLX-8bit"
    mode: str = "folders"  # "folders" | "tags" | "both"
    confidence_threshold: float = 0.75
    tag_threshold: float = 0.55
    max_tags: int = 3
    rename_in_tag_mode: bool = False
    tag_sensitive: bool = True
    keep_name_threshold: float = 0.65
    sensitive_threshold: float = 0.70
    grace_period_seconds: float = 15.0
    stabilize_seconds: float = 2.0
    max_text_chars: int = 3500
    max_image_edge: int = 768
    move_review: bool = False
    folders: tuple[FolderSpec, ...] = field(default_factory=lambda: DEFAULT_FOLDERS)

    def __post_init__(self) -> None:
        if self.mode not in VALID_MODES:
            raise ValueError(f"Invalid mode {self.mode!r}; expected one of {sorted(VALID_MODES)}")

    def folder_by_id(self, folder_id: str) -> FolderSpec:
        for folder in self.folders:
            if folder.id == folder_id:
                return folder
        return self.folder_by_id("other") if folder_id != "other" else self.folders[-1]

    def managed_dir_names(self) -> set[str]:
        return {folder.dir_name for folder in self.folders}

    def folder_criteria(self) -> dict[str, str]:
        return {folder.id: folder.description for folder in self.folders}

    def label_criteria(self) -> dict[str, str]:
        return {
            folder.id: folder.description
            for folder in self.folders
            if folder.id != "other"
        }

    def tag_colors_map(self) -> dict[str, str]:
        colors = {
            folder.dir_name: folder.tag_color
            for folder in self.folders
            if folder.tag_color and folder.tag_color != "none"
        }
        colors.setdefault("Sensitive", "red")
        return colors


def _toml_quote(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def render_default_config_toml(config: ManagerConfig | None = None) -> str:
    """Render a commented TOML configuration file from the given ManagerConfig."""
    cfg = config or ManagerConfig()
    lines = [
        "# Downloads Manager configuration and folder/label taxonomy.",
        "# Edit [settings] or add/remove [[folders]] entries as needed.",
        "",
        "[settings]",
        f"model_id = {_toml_quote(cfg.model_id)}",
        f"mode = {_toml_quote(cfg.mode)}  # \"folders\", \"tags\", or \"both\"",
        f"confidence_threshold = {cfg.confidence_threshold}",
        f"tag_threshold = {cfg.tag_threshold}",
        f"max_tags = {cfg.max_tags}",
        f"rename_in_tag_mode = {'true' if cfg.rename_in_tag_mode else 'false'}",
        f"tag_sensitive = {'true' if cfg.tag_sensitive else 'false'}",
        f"keep_name_threshold = {cfg.keep_name_threshold}",
        f"sensitive_threshold = {cfg.sensitive_threshold}",
        f"grace_period_seconds = {cfg.grace_period_seconds}",
        f"stabilize_seconds = {cfg.stabilize_seconds}",
        f"move_review = {'true' if cfg.move_review else 'false'}",
        "",
    ]
    for folder in cfg.folders:
        lines.extend(
            [
                "[[folders]]",
                f"id = {_toml_quote(folder.id)}",
                f"dir_name = {_toml_quote(folder.dir_name)}",
                f"description = {_toml_quote(folder.description)}",
                f"tag_color = {_toml_quote(folder.tag_color)}",
                f"allow_rename = {'true' if folder.allow_rename else 'false'}",
                "",
            ]
        )
    return "\n".join(lines)


def load_manager_config(
    config_path: Path | None = None, **overrides: Any
) -> ManagerConfig:
    """Load ManagerConfig from a TOML file (or defaults) and apply non-None overrides."""
    cfg = ManagerConfig()

    resolved_path: Path | None = None
    if config_path is not None:
        resolved_path = config_path.expanduser().resolve()
        if not resolved_path.is_file():
            raise FileNotFoundError(f"Config file not found: {resolved_path}")
    elif DEFAULT_CONFIG_PATH.is_file():
        resolved_path = DEFAULT_CONFIG_PATH

    if resolved_path is not None:
        data = tomllib.loads(resolved_path.read_text(encoding="utf-8"))
        settings = data.get("settings") or {}
        for key in (
            "model_id",
            "mode",
            "confidence_threshold",
            "tag_threshold",
            "max_tags",
            "rename_in_tag_mode",
            "tag_sensitive",
            "keep_name_threshold",
            "sensitive_threshold",
            "grace_period_seconds",
            "stabilize_seconds",
            "max_text_chars",
            "max_image_edge",
            "move_review",
        ):
            if key in settings and settings[key] is not None:
                setattr(cfg, key, settings[key])

        raw_folders = data.get("folders")
        if isinstance(raw_folders, list) and raw_folders:
            parsed_folders = [
                FolderSpec(
                    id=str(item["id"]).strip(),
                    dir_name=str(item["dir_name"]).strip(),
                    description=str(item["description"]).strip(),
                    tag_color=str(item.get("tag_color", "none")).strip() or "none",
                    allow_rename=bool(item.get("allow_rename", False)),
                )
                for item in raw_folders
            ]
            if not any(f.id == "other" for f in parsed_folders):
                parsed_folders.append(
                    FolderSpec(
                        id="other",
                        dir_name="Review",
                        description="Unclassifiable or miscellaneous files that do not fit any specific category above",
                        tag_color="yellow",
                    )
                )
            cfg.folders = tuple(parsed_folders)

    for key, val in overrides.items():
        if val is not None and hasattr(cfg, key):
            setattr(cfg, key, val)

    if cfg.mode not in VALID_MODES:
        raise ValueError(f"Invalid mode {cfg.mode!r}; expected one of {sorted(VALID_MODES)}")

    return cfg
