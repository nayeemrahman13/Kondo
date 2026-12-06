"""Unit tests for DownloadsPlanner using FakeDecisionEngine."""

from __future__ import annotations

from pathlib import Path

from downloads_manager.config import ManagerConfig
from downloads_manager.engine import FakeDecisionEngine
from downloads_manager.planner import (
    DownloadsPlanner,
    resolve_collision,
    sanitize_filename_stem,
)


def test_tier0_installer_skips_model(tmp_path: Path) -> None:
    dmg = tmp_path / "Slack-4.40.dmg"
    dmg.write_bytes(b"dmg-content")

    engine = FakeDecisionEngine(lambda s, q, m: {})
    planner = DownloadsPlanner(engine, ManagerConfig())
    dec = planner.plan_file(dmg, tmp_path)

    assert dec.action == "move"
    assert dec.folder_id == "installers"
    assert dec.source == "rule"
    assert dec.target_path == tmp_path / "Installers" / "Slack-4.40.dmg"
    assert engine.calls == []


def test_pass1_low_confidence_routes_to_review(tmp_path: Path) -> None:
    f = tmp_path / "blob.txt"
    f.write_text("ambiguous")

    def responder(state, questions, media):
        return {
            "answers": {
                "folder": {
                    "choice": "documents",
                    "confidence": 0.42,
                    "probabilities": {"documents": 0.42, "other": 0.35},
                },
                "filename_already_good": {"noul": 0.1},
                "is_sensitive": {"noul": 0.1},
            }
        }

    engine = FakeDecisionEngine(responder)
    planner = DownloadsPlanner(engine, ManagerConfig(confidence_threshold=0.75))
    dec = planner.plan_file(f, tmp_path)

    assert dec.action == "review"
    assert dec.target_path == f
    assert len(engine.calls) == 1


def test_keep_original_name_skips_pass2(tmp_path: Path) -> None:
    f = tmp_path / "Acme_Q3_Financial_Report.txt"
    f.write_text("Quarterly report details")

    def responder(state, questions, media):
        return {
            "answers": {
                "folder": {
                    "choice": "documents",
                    "confidence": 0.92,
                    "probabilities": {"documents": 0.92},
                },
                "filename_already_good": {"noul": 0.90},
                "is_sensitive": {"noul": 0.2},
            }
        }

    engine = FakeDecisionEngine(responder)
    planner = DownloadsPlanner(engine, ManagerConfig())
    dec = planner.plan_file(f, tmp_path)

    assert dec.action == "move"
    assert dec.keep_original_name is True
    assert dec.target_path == tmp_path / "Documents" / "Acme_Q3_Financial_Report.txt"
    assert len(engine.calls) == 1


def test_pass2_prompt_injection_sanitized_and_stays_in_base(tmp_path: Path) -> None:
    f = tmp_path / "download_999.txt"
    f.write_text("Resume content")

    call_idx = 0

    def responder(state, questions, media):
        nonlocal call_idx
        call_idx += 1
        if call_idx == 1:
            return {
                "answers": {
                    "folder": {
                        "choice": "resumes",
                        "confidence": 0.96,
                        "probabilities": {"resumes": 0.96},
                    },
                    "filename_already_good": {"noul": 0.05},
                    "is_sensitive": {"noul": 0.85},
                }
            }
        return {
            "answers": {
                "person_name": {"text": "../../.zshrc; rm -rf /", "found": 0.99},
                "doc_subtype": {"choice": "resume", "confidence": 0.95},
                "doc_date": {"date": "2026-11-01", "found": 0.99},
            }
        }

    engine = FakeDecisionEngine(responder)
    planner = DownloadsPlanner(engine, ManagerConfig())
    dec = planner.plan_file(f, tmp_path)

    assert dec.action == "move"
    assert dec.is_sensitive is True
    assert dec.target_path.parent == tmp_path / "Resumes"
    assert dec.target_path.suffix == ".txt"
    assert ".." not in dec.target_path.name
    assert "/" not in dec.target_path.name
    assert dec.target_path.resolve().is_relative_to(tmp_path.resolve())


def test_batch_collision_resolution_and_sanitize() -> None:
    assert sanitize_filename_stem("..//foo:bar*baz?.pdf") == "foo_bar_baz.pdf"
    assert sanitize_filename_stem("DockerDesktop-4.35") == "DockerDesktop-4.35"
    assert sanitize_filename_stem("..hidden...name..") == "hidden_name"
    reserved: set[Path] = set()
    p1 = resolve_collision(Path("/tmp/nonexistent_dir_xyz/file.pdf"), reserved)
    p2 = resolve_collision(Path("/tmp/nonexistent_dir_xyz/file.pdf"), reserved)
    p3 = resolve_collision(Path("/tmp/nonexistent_dir_xyz/file.pdf"), reserved)
    assert p1.name == "file.pdf"
    assert p2.name == "file_2.pdf"
    assert p3.name == "file_3.pdf"


def test_load_manager_config_toml_and_render(tmp_path: Path) -> None:
    from downloads_manager.config import load_manager_config, render_default_config_toml

    toml_path = tmp_path / "folders.toml"
    toml_path.write_text(
        render_default_config_toml().replace(
            "confidence_threshold = 0.75", "confidence_threshold = 0.82"
        ),
        encoding="utf-8",
    )
    cfg = load_manager_config(toml_path)
    assert len(cfg.folders) == 16
    assert cfg.confidence_threshold == 0.82
    assert cfg.folder_by_id("resumes").allow_rename is True
    assert cfg.folder_by_id("photos").allow_rename is True
    assert cfg.folder_by_id("dev_config").allow_rename is False
    assert cfg.folder_by_id("dev_docs").allow_rename is False
    cfg_over = load_manager_config(toml_path, confidence_threshold=0.6)
    assert cfg_over.confidence_threshold == 0.6


def test_non_rename_categories_preserve_original_name_and_skip_pass2(tmp_path: Path) -> None:
    cases = [
        ("dev_config", "Dev & Config", "Doe.provisionprofile"),
        ("dev_config", "Dev & Config", "Google OAuth client ID.plist"),
        ("dev_docs", "Dev Docs & Specs", "llms-full.md"),
        ("calendar_travel", "Calendar & Travel", "FlightSchedule.ics"),
        ("data_datasets", "Data & Datasets", "fixtures.jsonl"),
    ]

    for folder_id, dir_name, fname in cases:
        f = tmp_path / fname
        f.write_text("dummy content")

        def responder(state, questions, media, _fid=folder_id):
            return {
                "answers": {
                    "folder": {"choice": _fid, "confidence": 0.96, "probabilities": {_fid: 0.96}},
                    "filename_already_good": {"noul": 0.05},
                    "is_sensitive": {"noul": 0.1},
                }
            }

        engine = FakeDecisionEngine(responder)
        dec = DownloadsPlanner(engine, ManagerConfig()).plan_file(f, tmp_path)
        assert dec.action == "move"
        assert dec.keep_original_name is True
        assert dec.target_path == tmp_path / dir_name / fname
        assert len(engine.calls) == 1


def test_pass2_naming_and_text_span_cleaning(tmp_path: Path) -> None:
    from downloads_manager.planner import (
        _clean_extracted_text,
        preserve_original_filename,
    )

    assert preserve_original_filename("Google OAuth client ID.plist") == "Google OAuth client ID.plist"
    assert preserve_original_filename("../../bad/name.txt") == ". . bad name.txt"
    assert _clean_extracted_text("Notes: Apple provisioning profile\nContent:\nName: Doe") == "Apple provisioning profile"
    assert (
        _clean_extracted_text(
            "TinyFish Fieldcamp Onboarding and enablement for everyone at TinyFish"
        )
        == "TinyFish Fieldcamp Onboarding and enablement"
    )

    # Rename-eligible category (books_papers) with ambiguous name invokes Pass 2
    f = tmp_path / "book_1.epub"
    f.write_text("dummy content")
    call_idx = 0

    def responder(state, questions, media):
        nonlocal call_idx
        call_idx += 1
        if call_idx == 1:
            return {
                "answers": {
                    "folder": {"choice": "books_papers", "confidence": 0.94, "probabilities": {"books_papers": 0.94}},
                    "filename_already_good": {"noul": 0.05},
                    "is_sensitive": {"noul": 0.1},
                }
            }
        return {
            "answers": {
                "title": {"text": "Architecture Patterns\nContent:\nChapter 1", "found": 0.99},
                "author": {"text": "Harry Percival", "found": 0.99},
            }
        }

    engine = FakeDecisionEngine(responder)
    dec = DownloadsPlanner(engine, ManagerConfig()).plan_file(f, tmp_path)
    assert dec.action == "move"
    assert dec.target_path == tmp_path / "Books & Papers" / "Harry_Percival_Architecture_Patterns.epub"
    assert len(engine.calls) == 2
