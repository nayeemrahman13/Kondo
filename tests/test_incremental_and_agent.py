"""Unit tests for incremental baseline/seen-file tracking, locking, undo safety, and plist generation."""

from __future__ import annotations

import fcntl
import plistlib
from pathlib import Path

from downloads_manager.config import ManagerConfig
from downloads_manager.engine import FakeDecisionEngine
from downloads_manager.executor import undo_operations
from downloads_manager.incremental import LOCK_FILE_NAME, process_new_downloads
from downloads_manager.launchagent import build_launchagent_plist
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger
from downloads_manager.planner import DownloadsPlanner


def _fast_config() -> ManagerConfig:
    return ManagerConfig(
        confidence_threshold=0.75,
        grace_period_seconds=0.0,
        stabilize_seconds=0.0,
    )


def _mock_engine_factory(default_folder: str = "documents", conf: float = 0.92):
    def responder(state, questions, media):
        if "folder" in questions:
            return {
                "answers": {
                    "folder": {
                        "choice": default_folder,
                        "confidence": conf,
                        "probabilities": {default_folder: conf},
                    },
                    "filename_already_good": {"noul": 0.9},
                    "is_sensitive": {"noul": 0.1},
                }
            }
        return {"answers": {}}

    return FakeDecisionEngine(responder)


def test_baseline_skips_existing_files_with_zero_model_calls(tmp_path: Path) -> None:
    old1 = tmp_path / "existing_resume.txt"
    old2 = tmp_path / "existing_photo.txt"
    old1.write_text("old 1")
    old2.write_text("old 2")

    cfg = _fast_config()
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)
    ledger.baseline_files([old1.resolve(), old2.resolve()])

    engine = _mock_engine_factory()
    planner = DownloadsPlanner(engine, cfg)

    res = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res["status"] == "no_changes"
    assert engine.calls == []
    assert old1.exists() and old2.exists()


def test_only_newly_added_file_is_processed_after_baseline(tmp_path: Path) -> None:
    old_file = tmp_path / "already_here.txt"
    old_file.write_text("do not move me")

    cfg = _fast_config()
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)
    ledger.baseline_files([old_file.resolve()])

    new_file = tmp_path / "new_report.txt"
    new_file.write_text("brand new report")

    engine = _mock_engine_factory(default_folder="documents", conf=0.95)
    planner = DownloadsPlanner(engine, cfg)

    res = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res["status"] == "processed"
    assert res["moved_count"] == 1
    assert len(engine.calls) == 1
    assert old_file.exists()
    assert not new_file.exists()
    assert (tmp_path / "Documents" / "new_report.txt").exists()

    # Subsequent wake-up sees nothing new and makes 0 engine calls
    res2 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res2["status"] == "no_changes"
    assert len(engine.calls) == 1


def test_review_file_marked_seen_and_reprocessed_only_when_modified(tmp_path: Path) -> None:
    cfg = _fast_config()
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)
    ledger.baseline_files([])

    ambiguous = tmp_path / "ambiguous.txt"
    ambiguous.write_text("v1")

    engine = _mock_engine_factory(default_folder="other", conf=0.88)
    planner = DownloadsPlanner(engine, cfg)

    res1 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res1["status"] == "processed"
    assert res1["review_count"] == 1
    assert ambiguous.exists()
    assert len(engine.calls) == 1

    # Unmodified review file should not be re-evaluated
    res2 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res2["status"] == "no_changes"
    assert len(engine.calls) == 1

    # Modifying the file changes size/mtime -> triggers re-evaluation
    ambiguous.write_text("v2 with significantly more content")
    res3 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res3["status"] == "processed"
    assert len(engine.calls) == 2


def test_undo_records_seen_so_background_does_not_re_move(tmp_path: Path) -> None:
    cfg = _fast_config()
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)
    ledger.baseline_files([])

    new_file = tmp_path / "My_Report.txt"
    new_file.write_text("hello")

    engine = _mock_engine_factory(default_folder="documents", conf=0.95)
    planner = DownloadsPlanner(engine, cfg)

    res1 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res1["moved_count"] == 1
    assert not new_file.exists()

    undone = undo_operations(ledger, last=1)
    assert len(undone) == 1
    assert new_file.exists()

    # Background trigger after undo must NOT re-move the restored file
    calls_before = len(engine.calls)
    res2 = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
    assert res2["status"] == "no_changes"
    assert len(engine.calls) == calls_before
    assert new_file.exists()


def test_lock_contention_returns_locked_busy(tmp_path: Path) -> None:
    cfg = _fast_config()
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)
    ledger.baseline_files([])

    new_file = tmp_path / "fresh.txt"
    new_file.write_text("content")

    engine = _mock_engine_factory()
    planner = DownloadsPlanner(engine, cfg)

    lock_path = tmp_path / LOCK_FILE_NAME
    with lock_path.open("a+") as f:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            res = process_new_downloads(tmp_path, planner, ledger, cfg, apply=True)
            assert res["status"] == "locked_busy"
            assert engine.calls == []
        finally:
            fcntl.flock(f.fileno(), fcntl.LOCK_UN)


def test_build_launchagent_plist_structure(tmp_path: Path) -> None:
    watch_dir = tmp_path / "Downloads"
    watch_dir.mkdir()
    dm_exec = tmp_path / "dm"
    log_path = tmp_path / "dm.log"

    plist_dict = build_launchagent_plist(
        watch_dir,
        dm_executable=dm_exec,
        log_path=log_path,
        apply=True,
        grace_period=20.0,
        threshold=0.8,
        move_review=False,
        notify=True,
    )
    xml_bytes = plistlib.dumps(plist_dict)
    parsed = plistlib.loads(xml_bytes)

    assert parsed["Label"] == "com.downloads-manager.watch"
    assert parsed["WatchPaths"] == [str(watch_dir.resolve())]
    assert parsed["RunAtLoad"] is False
    assert parsed["LimitLoadToSessionType"] == "Aqua"
    assert parsed["ThrottleInterval"] == 5
    assert parsed["ProgramArguments"][:4] == [
        str(dm_exec),
        "process-new",
        str(watch_dir.resolve()),
        "--apply",
    ]
    assert "--notify" in parsed["ProgramArguments"]


def test_retry_review_clears_only_review_entries(tmp_path: Path) -> None:
    cfg = _fast_config()
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)

    base_file = tmp_path / "baseline_doc.txt"
    base_file.write_text("base")
    ledger.baseline_files([base_file.resolve()])

    review_file = tmp_path / "held_doc.txt"
    review_file.write_text("held")

    # Pass 1 marks it as review
    review_engine = _mock_engine_factory(default_folder="other", conf=0.90)
    res1 = process_new_downloads(
        tmp_path, DownloadsPlanner(review_engine, cfg), ledger, cfg, apply=True
    )
    assert res1["review_count"] == 1
    assert ledger.count_seen_by_status() == {"baseline": 1, "review": 1}

    # With retry_review=True and an upgraded taxonomy/engine, review_file is retried while baseline_doc is untouched
    doc_engine = _mock_engine_factory(default_folder="documents", conf=0.95)
    res2 = process_new_downloads(
        tmp_path,
        DownloadsPlanner(doc_engine, cfg),
        ledger,
        cfg,
        apply=True,
        retry_review=True,
    )
    assert res2["status"] == "processed"
    assert res2["moved_count"] == 1
    assert base_file.exists()
    assert (tmp_path / "Documents" / "held_doc.txt").exists()
    assert ledger.count_seen_by_status() == {"baseline": 1}


def test_dry_run_repeat_wakes_skip_already_reviewed_files(tmp_path: Path) -> None:
    cfg = _fast_config()
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)
    ledger.baseline_files([])

    doc = tmp_path / "invoice.txt"
    doc.write_text("invoice")

    engine = _mock_engine_factory(default_folder="documents", conf=0.95)
    res1 = process_new_downloads(
        tmp_path, DownloadsPlanner(engine, cfg), ledger, cfg, apply=False
    )
    assert res1["status"] == "processed"
    assert doc.exists()
    assert ledger.count_seen_by_status().get("dry_run") == 1

    calls_after_first = len(engine.calls)
    res2 = process_new_downloads(
        tmp_path, DownloadsPlanner(engine, cfg), ledger, cfg, apply=False
    )
    assert res2["status"] == "no_changes"
    assert len(engine.calls) == calls_after_first

    apply_engine = _mock_engine_factory(default_folder="documents", conf=0.95)
    res3 = process_new_downloads(
        tmp_path, DownloadsPlanner(apply_engine, cfg), ledger, cfg, apply=True
    )
    assert res3["status"] == "processed"
    assert res3["moved_count"] == 1
    assert (tmp_path / "Documents" / "invoice.txt").exists()
    assert not doc.exists()


def test_scan_skips_reviewed_files_until_rescan(
    tmp_path: Path, monkeypatch
) -> None:
    from downloads_manager import cli as cli_module
    from downloads_manager.cli import _scan_directory

    doc = tmp_path / "invoice.txt"
    doc.write_text("invoice")

    engines: list[FakeDecisionEngine] = []

    def fake_engine(model_id: str | None = None) -> FakeDecisionEngine:
        engine = _mock_engine_factory(default_folder="documents", conf=0.95)
        engines.append(engine)
        return engine

    monkeypatch.setattr(cli_module, "D1MlxEngine", fake_engine)

    def run_scan(*, apply: bool, rescan: bool = False):
        return _scan_directory(
            tmp_path,
            apply=apply,
            mode=None,
            threshold=None,
            move_review=None,
            model_id=None,
            config_path=None,
            json_output=True,
            rescan=rescan,
        )

    decisions1, _ = run_scan(apply=False)
    assert len(decisions1) == 1
    assert engines[-1].calls

    decisions2, _ = run_scan(apply=False)
    assert decisions2 == []
    assert engines[-1].calls == []

    decisions3, _ = run_scan(apply=False, rescan=True)
    assert len(decisions3) == 1
    assert engines[-1].calls

    decisions4, _ = run_scan(apply=True)
    assert len(decisions4) == 1
    assert (tmp_path / "Documents" / "invoice.txt").exists()
    assert not doc.exists()
