"""Unit tests for interactive onboarding helpers and `dm init --non-interactive`."""

from __future__ import annotations

from pathlib import Path

from typer.testing import CliRunner

from downloads_manager.cli import app
from downloads_manager.config import DEFAULT_FOLDERS, load_manager_config
from downloads_manager.onboarding import (
    DOCS_AND_IMAGES_RENAME_IDS,
    apply_rename_selection,
    build_config_from_onboarding,
    parse_toggle_selection,
)


def test_parse_toggle_selection_indices_ids_and_keywords() -> None:
    assert parse_toggle_selection("none", DEFAULT_FOLDERS) == set()
    assert parse_toggle_selection("default", DEFAULT_FOLDERS) == set(DOCS_AND_IMAGES_RENAME_IDS)

    all_ids = parse_toggle_selection("all", DEFAULT_FOLDERS)
    assert "other" not in all_ids
    assert "resumes" in all_ids and "dev_config" in all_ids

    mixed = parse_toggle_selection("1, photos, Receipts & Bills", DEFAULT_FOLDERS)
    assert mixed == {"resumes", "photos", "receipts"}


def test_apply_rename_selection_and_presets() -> None:
    cfg_none = build_config_from_onboarding(mode="tags", rename_preset="none")
    assert cfg_none.mode == "tags"
    assert all(not f.allow_rename for f in cfg_none.folders)

    cfg_default = build_config_from_onboarding(mode="both", rename_preset="docs_and_images")
    assert cfg_default.mode == "both"
    assert {f.id for f in cfg_default.folders if f.allow_rename} == set(DOCS_AND_IMAGES_RENAME_IDS)

    updated = apply_rename_selection(DEFAULT_FOLDERS, {"resumes", "other"})
    assert {f.id for f in updated if f.allow_rename} == {"resumes"}


def test_cli_init_non_interactive_writes_reloadable_toml(tmp_path: Path) -> None:
    runner = CliRunner()
    out_toml = tmp_path / "folders.toml"

    res = runner.invoke(
        app,
        [
            "init",
            str(tmp_path),
            "--non-interactive",
            "--mode",
            "both",
            "--rename-preset",
            "custom",
            "--rename-ids",
            "resumes,photos",
            "--config",
            str(out_toml),
        ],
    )
    assert res.exit_code == 0, res.output
    assert out_toml.is_file()

    loaded = load_manager_config(out_toml)
    assert loaded.mode == "both"
    assert {f.id for f in loaded.folders if f.allow_rename} == {"resumes", "photos"}
    assert loaded.folder_by_id("dev_config").allow_rename is False
