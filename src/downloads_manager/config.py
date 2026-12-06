"""Configuration, 16-category folder taxonomy, and TOML config loader."""

from __future__ import annotations

import json
import tomllib
from dataclasses import dataclass, field
from importlib import resources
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


_SHARED_CATEGORIES_REPO_PATH = (
    Path(__file__).resolve().parents[2]
    / "macos-app"
    / "Sources"
    / "KondoCore"
    / "Resources"
    / "categories.json"
)


def _read_shared_categories_json() -> str:
    pkg_resource = resources.files("downloads_manager").joinpath("categories.json")
    if pkg_resource.is_file():
        return pkg_resource.read_text(encoding="utf-8")
    if _SHARED_CATEGORIES_REPO_PATH.is_file():
        return _SHARED_CATEGORIES_REPO_PATH.read_text(encoding="utf-8")
    raise FileNotFoundError(
        "Could not locate shared categories.json in package resources or "
        f"{_SHARED_CATEGORIES_REPO_PATH}"
    )


def _load_default_folders() -> tuple[FolderSpec, ...]:
    raw_items = json.loads(_read_shared_categories_json())
    return tuple(
        FolderSpec(
            id=str(item["id"]),
            dir_name=str(item["dir_name"]),
            description=str(item["description"]),
            tag_color=str(item.get("tag_color", "none")),
            allow_rename=bool(item.get("allow_rename", False)),
        )
        for item in raw_items
    )


DEFAULT_FOLDERS: tuple[FolderSpec, ...] = _load_default_folders()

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
                default_other = next(f for f in DEFAULT_FOLDERS if f.id == "other")
                parsed_folders.append(default_other)
            cfg.folders = tuple(parsed_folders)

    for key, val in overrides.items():
        if val is not None and hasattr(cfg, key):
            setattr(cfg, key, val)

    if cfg.mode not in VALID_MODES:
        raise ValueError(f"Invalid mode {cfg.mode!r}; expected one of {sorted(VALID_MODES)}")

    return cfg
