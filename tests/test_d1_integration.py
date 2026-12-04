"""End-to-end integration test running the real LiquidAI/d1-2B-MLX-8bit model."""

from __future__ import annotations

from pathlib import Path

import pytest

from downloads_manager.config import ManagerConfig
from downloads_manager.engine import D1MlxEngine
from downloads_manager.executor import apply_decision, undo_operations
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger
from downloads_manager.planner import DownloadsPlanner
from downloads_manager.sample_data import generate_sample_downloads
from downloads_manager.tags import read_finder_tags
from downloads_manager.upload_predictor import UploadContext, predict_upload


@pytest.mark.integration
def test_real_d1_2b_end_to_end_classify_rename_apply_and_undo(tmp_path: Path) -> None:
    created = generate_sample_downloads(tmp_path)
    assert len(created) == 7

    cfg = ManagerConfig(confidence_threshold=0.70)
    engine = D1MlxEngine(cfg.model_id)
    planner = DownloadsPlanner(engine, cfg)
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)

    reserved: set[Path] = set()
    by_name = {}
    for path in sorted(created):
        dec = planner.plan_file(path, tmp_path, reserved_targets=reserved)
        by_name[path.name] = dec
        print(
            f"{path.name} -> action={dec.action} folder={dec.folder_id} "
            f"conf={dec.confidence:.3f} sens={dec.is_sensitive} "
            f"target={dec.target_path.relative_to(tmp_path)} latency={dec.latency_ms:.0f}ms"
        )

    # 1. Resume PDF -> Resumes + Jordan Patel extracted
    res_dec = by_name["final_v2_98123.pdf"]
    assert res_dec.action == "move"
    assert res_dec.folder_id == "resumes"
    assert "Jordan" in res_dec.proposed_filename or "Patel" in res_dec.proposed_filename

    # 2. Receipt PDF -> Receipts + ACME / 2026-11-18 extracted
    rec_dec = by_name["download_847291.pdf"]
    assert rec_dec.action == "move"
    assert rec_dec.folder_id == "receipts"
    assert "2026-11-18" in rec_dec.proposed_filename
    assert "ACME" in rec_dec.proposed_filename.upper()

    # 3. W-2 Tax Form -> Finance & Tax
    tax_dec = by_name["doc_0042.pdf"]
    assert tax_dec.action == "move"
    assert tax_dec.folder_id == "finance_tax"

    # 4. Installer DMG -> Tier 0 deterministic rule
    dmg_dec = by_name["DockerDesktop-4.35.dmg"]
    assert dmg_dec.action == "move"
    assert dmg_dec.folder_id == "installers"
    assert dmg_dec.source == "rule"

    # 5. Photo JPG -> Photos with EXIF date
    photo_dec = by_name["IMG_4821.jpg"]
    assert photo_dec.action == "move"
    assert photo_dec.folder_id == "photos"
    assert "2026-11-15" in photo_dec.proposed_filename

    # 6. Screenshot PNG -> Screenshots
    sc_dec = by_name["Screen Shot 2026-11-28 at 9.15.02 PM.png"]
    assert sc_dec.action == "move"
    assert sc_dec.folder_id == "screenshots"

    # Apply moves and verify undo restores all files cleanly
    applied_count = 0
    for dec in by_name.values():
        res = apply_decision(dec, ledger, dry_run=False)
        if res["status"] == "applied":
            applied_count += 1
            assert dec.target_path.exists()

    assert applied_count >= 6
    undone = undo_operations(ledger, last=applied_count)
    assert len(undone) == applied_count
    for path in created:
        assert path.exists()


@pytest.mark.integration
def test_real_d1_2b_expanded_16_category_taxonomy(tmp_path: Path) -> None:
    import plistlib
    import zipfile

    # Build synthetic files matching real-world developer, media, ebook, and calendar downloads
    oauth_plist = tmp_path / "Google OAuth client ID.plist"
    oauth_plist.write_bytes(
        plistlib.dumps(
            {
                "CLIENT_ID": "9988776655-abcdef.apps.googleusercontent.com",
                "REVERSED_CLIENT_ID": "com.googleusercontent.apps.9988776655-abcdef",
                "PLIST_VERSION": "1",
                "BUNDLE_ID": "com.example.MyApp",
            },
            fmt=plistlib.FMT_XML,
        )
    )

    prov_profile = tmp_path / "Doe.provisionprofile"
    inner_plist = plistlib.dumps(
        {
            "AppIDName": "DoeApp",
            "Name": "Doe Development Profile",
            "TeamName": "Doe Labs Inc.",
            "Platform": ["OSX"],
            "ProvisionedDevices": ["00008103-001122334455"],
        },
        fmt=plistlib.FMT_XML,
    )
    prov_profile.write_bytes(b"\x30\x82\x01\x00CMS" + inner_plist + b"END")

    llms_md = tmp_path / "llms-full.md"
    llms_md.write_text(
        "# Liquid API Documentation\n\n## Authentication\nPass `Authorization: Bearer <key>`.\n\n## Endpoints\n`POST /v1/systemone` evaluates typed questions.\n",
        encoding="utf-8",
    )

    ics_file = tmp_path / "FlightSchedule.ics"
    ics_file.write_text(
        "BEGIN:VCALENDAR\nVERSION:2.0\nBEGIN:VEVENT\nDTSTART:20261212T083000Z\nSUMMARY:Flight UA 412 SFO to JFK\nLOCATION:San Francisco Airport\nEND:VEVENT\nEND:VCALENDAR\n",
        encoding="utf-8",
    )

    epub_file = tmp_path / "Sample_Book.epub"
    with zipfile.ZipFile(epub_file, "w") as zf:
        zf.writestr(
            "OEBPS/content.opf",
            '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Architecture Patterns with Python</dc:title><dc:creator>Harry Percival</dc:creator></metadata></package>',
        )

    jsonl_file = tmp_path / "fixtures.jsonl"
    jsonl_file.write_text(
        '{"id": "row_1", "prompt": "classify invoice", "expected": "receipts"}\n'
        '{"id": "row_2", "prompt": "classify resume", "expected": "resumes"}\n',
        encoding="utf-8",
    )

    svg_file = tmp_path / "logo-icon.svg"
    svg_file.write_text(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><circle cx="32" cy="32" r="28" fill="#4f46e5"/></svg>',
        encoding="utf-8",
    )

    vtt_file = tmp_path / "team-sync.vtt"
    vtt_file.write_text(
        "WEBVTT\n\n00:00:01.000 --> 00:00:05.000\nAlice: Welcome to the weekly engineering sync.\n",
        encoding="utf-8",
    )

    cfg = ManagerConfig(confidence_threshold=0.70)
    planner = DownloadsPlanner(D1MlxEngine(cfg.model_id), cfg)
    reserved: set[Path] = set()

    files = [oauth_plist, prov_profile, llms_md, ics_file, epub_file, jsonl_file, svg_file, vtt_file]
    results = {}
    for path in files:
        dec = planner.plan_file(path, tmp_path, reserved_targets=reserved)
        results[path.name] = dec
        print(
            f"[16-cat] {path.name} -> action={dec.action} folder={dec.folder_id} "
            f"conf={dec.confidence:.3f} target={dec.target_path.relative_to(tmp_path)} latency={dec.latency_ms:.0f}ms"
        )

    assert results["Google OAuth client ID.plist"].action == "move"
    assert results["Google OAuth client ID.plist"].folder_id == "dev_config"
    assert results["Google OAuth client ID.plist"].target_path.name == "Google OAuth client ID.plist"

    assert results["Doe.provisionprofile"].action == "move"
    assert results["Doe.provisionprofile"].folder_id == "dev_config"
    assert results["Doe.provisionprofile"].target_path.name == "Doe.provisionprofile"

    assert results["llms-full.md"].action == "move"
    assert results["llms-full.md"].folder_id == "dev_docs"
    assert results["llms-full.md"].target_path.name == "llms-full.md"

    assert results["FlightSchedule.ics"].action == "move"
    assert results["FlightSchedule.ics"].folder_id == "calendar_travel"
    assert results["FlightSchedule.ics"].target_path.name == "FlightSchedule.ics"

    assert results["Sample_Book.epub"].action == "move"
    assert results["Sample_Book.epub"].folder_id == "books_papers"

    assert results["fixtures.jsonl"].action == "move"
    assert results["fixtures.jsonl"].folder_id == "data_datasets"
    assert results["fixtures.jsonl"].target_path.name == "fixtures.jsonl"

    assert results["logo-icon.svg"].action == "move"
    assert results["logo-icon.svg"].folder_id == "design_assets"
    assert results["logo-icon.svg"].target_path.name == "logo-icon.svg"

    assert results["team-sync.vtt"].action == "move"
    assert results["team-sync.vtt"].folder_id == "media_recordings"
    assert results["team-sync.vtt"].target_path.name == "team-sync.vtt"


@pytest.mark.integration
def test_real_d1_2b_tag_mode_and_upload_prediction(tmp_path: Path) -> None:
    created = generate_sample_downloads(tmp_path)
    cfg = ManagerConfig(mode="tags", confidence_threshold=0.70, tag_threshold=0.55)
    engine = D1MlxEngine(cfg.model_id)
    planner = DownloadsPlanner(engine, cfg)
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)

    tagged_count = 0
    for path in sorted(created):
        dec = planner.plan_file(path, tmp_path)
        print(
            f"[tag-mode] {path.name} -> action={dec.action} tags={dec.tags} "
            f"conf={dec.confidence:.3f} sens={dec.is_sensitive} latency={dec.latency_ms:.0f}ms"
        )
        out = apply_decision(
            dec,
            ledger,
            dry_run=False,
            tag_colors=cfg.tag_colors_map(),
        )
        if out["status"] == "tagged":
            tagged_count += 1

    assert tagged_count >= 5
    resume_path = tmp_path / "final_v2_98123.pdf"
    receipt_path = tmp_path / "download_847291.pdf"
    assert resume_path.exists()
    assert "Resumes" in read_finder_tags(resume_path)
    assert "Receipts & Bills" in read_finder_tags(receipt_path)

    pred = predict_upload(
        UploadContext(
            button_label="Upload Resume",
            window_title="Software Engineer - Greenhouse",
            allowed_extensions=[".pdf"],
        ),
        tmp_path,
        cfg,
        engine=engine,
    )
    assert "Resumes" in pred.tags
    assert pred.matched_files
    assert pred.matched_files[0].name == "final_v2_98123.pdf"

    undone = undo_operations(ledger, last=tagged_count)
    assert len(undone) == tagged_count
    assert read_finder_tags(resume_path) == []
    assert read_finder_tags(receipt_path) == []
