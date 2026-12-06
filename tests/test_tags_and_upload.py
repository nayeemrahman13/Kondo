"""Unit tests for Finder Tags, Smart Folders, label mode, upload predictor, and Swift picker."""

from __future__ import annotations

import os
import plistlib
import subprocess
import sys
from pathlib import Path

import pytest

from downloads_manager.config import DEFAULT_FOLDERS, ManagerConfig
from downloads_manager.engine import FakeDecisionEngine
from downloads_manager.executor import apply_decision, undo_operations
from downloads_manager.incremental import process_new_downloads
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger
from downloads_manager.picker import (
    PICKER_BUNDLE_ID,
    build_picker_app_bundle,
    build_picker_launchagent_plist,
    compile_picker_helper,
    parse_codesign_identities,
)
from downloads_manager.planner import DownloadsPlanner
from downloads_manager.tags import (
    create_smart_folders,
    read_finder_tags,
    read_raw_finder_tags,
    restore_raw_finder_tags,
    write_finder_tags,
)
from downloads_manager.upload_predictor import UploadContext, predict_upload


@pytest.mark.skipif(sys.platform != "darwin", reason="requires macOS Finder xattrs")
def test_finder_tags_xattr_round_trip_merge_and_restore(tmp_path: Path) -> None:
    f = tmp_path / "sample.pdf"
    f.write_bytes(b"%PDF-1.4 sample")

    assert read_finder_tags(f) == []

    # Pre-existing manual Finder tag
    write_finder_tags(f, ["Personal"], colors={"Personal": "yellow"}, merge=False)
    assert read_finder_tags(f) == ["Personal"]
    prev_raw = read_raw_finder_tags(f)
    assert prev_raw == ["Personal\n5"]

    # Merge new tags (case-insensitive dedup)
    merged = write_finder_tags(
        f,
        ["personal", "Resumes", "Sensitive"],
        colors={"Resumes": "blue", "Sensitive": "red"},
        merge=True,
    )
    assert merged == ["Personal", "Resumes", "Sensitive"]
    assert read_finder_tags(f) == ["Personal", "Resumes", "Sensitive"]

    # Restore exact previous raw tags and full removal
    restore_raw_finder_tags(f, prev_raw)
    assert read_raw_finder_tags(f) == ["Personal\n5"]
    restore_raw_finder_tags(f, [])
    assert read_finder_tags(f) == []


def test_create_smart_folders_generates_valid_saved_search_plists(tmp_path: Path) -> None:
    watch_dir = tmp_path / "Downloads"
    watch_dir.mkdir()
    saved_dir = tmp_path / "SavedSearches"

    written = create_smart_folders(
        watch_dir,
        DEFAULT_FOLDERS,
        include_sensitive=True,
        output_dir=saved_dir,
        prefix="Downloads - ",
    )
    names = {p.name for p in written}
    assert "Downloads - Resumes.savedSearch" in names
    assert "Downloads - Sensitive.savedSearch" in names
    assert "Downloads - Review.savedSearch" not in names

    resume_plist = plistlib.loads((saved_dir / "Downloads - Resumes.savedSearch").read_bytes())
    assert resume_plist["RawQuery"] == '(kMDItemUserTags = "Resumes"cd)'
    assert resume_plist["RawQueryDict"]["SearchScopes"] == [str(watch_dir.resolve())]
    assert resume_plist["SearchCriteria"]["FXScopeArrayOfPaths"] == [str(watch_dir.resolve())]


@pytest.mark.skipif(sys.platform != "darwin", reason="requires macOS Finder xattrs")
def test_tag_mode_multi_label_apply_no_retrigger_and_undo(tmp_path: Path) -> None:
    f = tmp_path / "receipt_scan.png"
    f.write_bytes(b"\x89PNG\r\n\x1a\nfake")
    write_finder_tags(f, ["KeepMe"], merge=False)

    def responder(state, questions, media):
        assert "labels" in questions
        return {
            "answers": {
                "folder": {
                    "choice": "receipts",
                    "confidence": 0.88,
                    "probabilities": {"receipts": 0.88, "screenshots": 0.72},
                },
                "labels": {
                    "choices": ["receipts", "screenshots"],
                    "probabilities": {
                        "receipts": 0.88,
                        "screenshots": 0.74,
                        "photos": 0.05,
                    },
                },
                "filename_already_good": {"noul": 0.9},
                "is_sensitive": {"noul": 0.82},
            }
        }

    cfg = ManagerConfig(
        mode="tags",
        tag_threshold=0.55,
        grace_period_seconds=0.0,
        stabilize_seconds=0.0,
    )
    engine = FakeDecisionEngine(responder)
    planner = DownloadsPlanner(engine, cfg)
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)

    # First baseline a different pre-existing file
    old_file = tmp_path / "existing.txt"
    old_file.write_text("old")
    ledger.baseline_files([old_file])

    res = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res["status"] == "processed"
    assert res["tagged_count"] == 1
    assert len(engine.calls) == 1
    assert f.exists()  # stayed flat in tmp_path
    assert read_finder_tags(f) == ["KeepMe", "Receipts & Bills", "Screenshots", "Sensitive"]

    # Second run must exit immediately with no_changes and zero model calls
    res2 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res2["status"] == "no_changes"
    assert len(engine.calls) == 1

    # Undo restores exact prior tags and prevents immediate re-tagging
    undone = undo_operations(ledger, last=1)
    assert len(undone) == 1
    assert read_finder_tags(f) == ["KeepMe"]

    res3 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res3["status"] == "no_changes"
    assert len(engine.calls) == 1


@pytest.mark.skipif(sys.platform != "darwin", reason="requires macOS Finder xattrs")
def test_both_mode_moves_and_tags_and_undo_restores_both(tmp_path: Path) -> None:
    f = tmp_path / "Jordan_Resume.pdf"
    f.write_bytes(b"%PDF-1.4 Jordan Patel Resume")

    def responder(state, questions, media):
        return {
            "answers": {
                "folder": {"choice": "resumes", "confidence": 0.95, "probabilities": {"resumes": 0.95}},
                "labels": {"choices": ["resumes"], "probabilities": {"resumes": 0.95}},
                "filename_already_good": {"noul": 0.92},
                "is_sensitive": {"noul": 0.85},
            }
        }

    cfg = ManagerConfig(mode="both")
    planner = DownloadsPlanner(FakeDecisionEngine(responder), cfg)
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)

    dec = planner.plan_file(f, tmp_path)
    assert dec.action == "move"
    assert dec.tags == ["Resumes", "Sensitive"]

    out = apply_decision(dec, ledger, dry_run=False, tag_colors=cfg.tag_colors_map())
    assert out["status"] == "applied"
    dest = out["dest"]
    assert dest.parent == tmp_path / "Resumes"
    assert read_finder_tags(dest) == ["Resumes", "Sensitive"]

    undo_operations(ledger, last=1)
    assert f.exists()
    assert read_finder_tags(f) == []


@pytest.mark.skipif(sys.platform != "darwin", reason="requires macOS Finder xattrs")
def test_upload_predictor_tier0_and_model_fallback_ranking(tmp_path: Path) -> None:
    resume_old = tmp_path / "old_resume.pdf"
    resume_old.write_bytes(b"%PDF-1.4 old")
    write_finder_tags(resume_old, ["Resumes"])

    resume_new = tmp_path / "Jordan_Patel_Resume.pdf"
    resume_new.write_bytes(b"%PDF-1.4 new")
    write_finder_tags(resume_new, ["Resumes", "Sensitive"])
    now = resume_old.stat().st_mtime + 100.0
    os.utime(resume_new, (now, now))

    receipt_file = tmp_path / "acme_receipt.pdf"
    receipt_file.write_bytes(b"%PDF-1.4 receipt")
    write_finder_tags(receipt_file, ["Receipts & Bills"])

    notes_txt = tmp_path / "resume_notes.txt"
    notes_txt.write_text("notes")
    write_finder_tags(notes_txt, ["Resumes"])

    cfg = ManagerConfig(mode="tags")
    calls = 0

    def fail_if_called(state, questions, media):
        nonlocal calls
        calls += 1
        return {
            "answers": {
                "folder": {"choice": "receipts", "confidence": 0.91, "probabilities": {"receipts": 0.91}},
                "labels": {"choices": ["receipts"], "probabilities": {"receipts": 0.91}},
            }
        }

    engine = FakeDecisionEngine(fail_if_called)

    # Tier 0 handles "Upload Resume" with 0 model calls and filters by .pdf
    pred = predict_upload(
        UploadContext(
            button_label="Upload Resume",
            window_title="Apply — Greenhouse",
            allowed_extensions=[".pdf"],
        ),
        tmp_path,
        cfg,
        engine=engine,
    )
    assert pred.source == "rule"
    assert pred.tags == ["Resumes"]
    assert calls == 0
    assert [m.name for m in pred.matched_files] == ["Jordan_Patel_Resume.pdf", "old_resume.pdf"]

    # ATS job-board URL triggers Resumes rule even when button only says "Attach"
    pred_url = predict_upload(
        UploadContext(
            button_label="Attach",
            window_title="Application Form",
            page_url="https://boards.greenhouse.io/acme/jobs/42",
            allowed_extensions=[".pdf"],
        ),
        tmp_path,
        cfg,
        engine=engine,
    )
    assert pred_url.source == "rule"
    assert pred_url.tags == ["Resumes"]
    assert calls == 0
    assert [m.name for m in pred_url.matched_files] == ["Jordan_Patel_Resume.pdf", "old_resume.pdf"]

    # Ambiguous button + window falls back to engine
    pred2 = predict_upload(
        UploadContext(button_label="Attach file", window_title="Acme Workspace — Submission"),
        tmp_path,
        cfg,
        engine=engine,
    )
    assert pred2.source == "d1-2B"
    assert pred2.tags == ["Receipts & Bills"]
    assert calls == 1
    assert [m.name for m in pred2.matched_files] == ["acme_receipt.pdf"]


@pytest.mark.skipif(sys.platform != "darwin", reason="requires macOS swiftc and Cocoa/ApplicationServices")
def test_swift_upload_picker_helper_compiles_and_checks(tmp_path: Path) -> None:
    binary = compile_picker_helper(output_binary=tmp_path / "UploadPickerHelper")
    assert binary.is_file()
    res = subprocess.run(
        [str(binary), "--check-only"],
        check=False,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0
    assert res.stdout.strip() == "ok"


@pytest.mark.skipif(sys.platform != "darwin", reason="requires macOS swiftc and codesign")
def test_build_picker_app_bundle_signs_and_reports_status(tmp_path: Path) -> None:
    import json

    app_dir = tmp_path / "UploadPickerHelper.app"
    exec_path = build_picker_app_bundle(app_bundle=app_dir)
    assert exec_path.is_file()
    assert (app_dir / "Contents" / "Info.plist").is_file()

    verify = subprocess.run(
        ["codesign", "--verify", "--deep", "--strict", str(app_dir)],
        check=False,
        capture_output=True,
        text=True,
    )
    assert verify.returncode == 0, verify.stderr

    status_res = subprocess.run(
        [str(exec_path), "--status"],
        check=False,
        capture_output=True,
        text=True,
    )
    assert status_res.returncode == 0, status_res.stderr
    payload = json.loads(status_res.stdout)
    assert isinstance(payload["accessibility_trusted"], bool)
    assert payload["bundle_id"] == PICKER_BUNDLE_ID

    plist_default = build_picker_launchagent_plist(
        tmp_path, binary_path=exec_path, dm_executable=tmp_path / "dm"
    )
    assert "--menubar" not in plist_default["ProgramArguments"]

    plist_menubar = build_picker_launchagent_plist(
        tmp_path, binary_path=exec_path, dm_executable=tmp_path / "dm", menubar=True
    )
    assert "--menubar" in plist_menubar["ProgramArguments"]

    parsed_ids = parse_codesign_identities(
        '  1) 4B95EF4260C6D2E3FA4F8DA8565D5C4869F503B7 "Developer ID Application: Test User (TEAM123456)"\n'
        '     1 valid identities found\n'
    )
    assert parsed_ids == [
        ("4B95EF4260C6D2E3FA4F8DA8565D5C4869F503B7", "Developer ID Application: Test User (TEAM123456)")
    ]
