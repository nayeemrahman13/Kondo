"""Parity tests ensuring Python and Swift share one categories.json source of truth."""

from __future__ import annotations

import json
from pathlib import Path

from downloads_manager.config import DEFAULT_FOLDERS
from downloads_manager.tags import TAG_COLOR_INDEX

REPO_ROOT = Path(__file__).resolve().parents[1]
CATEGORIES_JSON = REPO_ROOT / "macos-app" / "Sources" / "KondoCore" / "Resources" / "categories.json"
SWIFT_CONFIG = REPO_ROOT / "macos-app" / "Sources" / "KondoCore" / "Config.swift"
SWIFT_PACKAGE = REPO_ROOT / "macos-app" / "Package.swift"
PYTHON_CONFIG = REPO_ROOT / "src" / "downloads_manager" / "config.py"


def test_shared_categories_json_matches_python_defaults() -> None:
    assert CATEGORIES_JSON.is_file(), f"Missing shared taxonomy file: {CATEGORIES_JSON}"
    raw = json.loads(CATEGORIES_JSON.read_text(encoding="utf-8"))

    assert isinstance(raw, list)
    assert len(raw) == 16
    assert len(DEFAULT_FOLDERS) == len(raw)

    ids = [entry["id"] for entry in raw]
    assert len(ids) == len(set(ids)), "Duplicate category IDs in categories.json"
    assert "other" in ids

    for spec, entry in zip(DEFAULT_FOLDERS, raw, strict=True):
        assert spec.id == entry["id"]
        assert spec.dir_name == entry["dir_name"]
        assert spec.description == entry["description"]
        assert spec.tag_color == entry["tag_color"]
        assert spec.tag_color in TAG_COLOR_INDEX
        assert spec.allow_rename is bool(entry["allow_rename"])


def test_swift_and_python_load_shared_categories_without_duplicating_descriptions() -> None:
    raw = json.loads(CATEGORIES_JSON.read_text(encoding="utf-8"))
    swift_src = SWIFT_CONFIG.read_text(encoding="utf-8")
    python_src = PYTHON_CONFIG.read_text(encoding="utf-8")
    package_src = SWIFT_PACKAGE.read_text(encoding="utf-8")

    assert 'forResource: "categories"' in swift_src
    assert "Bundle.module" in swift_src
    assert "Resources/categories.json" in package_src

    for entry in raw:
        desc = entry["description"]
        assert desc not in swift_src, f"Duplicated category description in Config.swift: {entry['id']}"
        assert desc not in python_src, f"Duplicated category description in config.py: {entry['id']}"
