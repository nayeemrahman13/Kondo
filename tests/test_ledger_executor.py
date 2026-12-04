"""Unit tests for dry-run, apply, collision safety, SQLite ledger, and undo."""

from __future__ import annotations

from pathlib import Path

from downloads_manager.executor import apply_decision, undo_operations
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger
from downloads_manager.planner import FileDecision


def _make_decision(src: Path, dst: Path, action: str = "move") -> FileDecision:
    return FileDecision(
        source_path=src,
        action=action,
        folder_id="receipts",
        folder_dir_name="Receipts",
        confidence=0.94,
        probabilities={"receipts": 0.94},
        keep_original_name=False,
        is_sensitive=False,
        proposed_filename=dst.name,
        target_path=dst,
        reason="Test move",
    )


def test_dry_run_makes_zero_filesystem_changes(tmp_path: Path) -> None:
    src = tmp_path / "download_1.pdf"
    src.write_bytes(b"%PDF-1.4 test")
    dst = tmp_path / "Receipts" / "2026-11-18_Acme_receipt.pdf"
    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)

    res = apply_decision(_make_decision(src, dst), ledger, dry_run=True)
    assert res["status"] == "dry_run"
    assert src.exists()
    assert not dst.exists()
    assert ledger.list_operations() == []


def test_apply_and_undo_round_trip(tmp_path: Path) -> None:
    src = tmp_path / "download_1.pdf"
    src.write_bytes(b"%PDF-1.4 original bytes")
    dst_dir = tmp_path / "Receipts"
    dst = dst_dir / "2026-11-18_Acme_receipt.pdf"
    # Pre-create destination to verify apply collision suffixing
    dst_dir.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(b"%PDF-1.4 existing file")

    ledger = Ledger(tmp_path / DEFAULT_DB_NAME)
    res = apply_decision(_make_decision(src, dst), ledger, dry_run=False)

    assert res["status"] == "applied"
    actual_dest = res["dest"]
    assert actual_dest.name == "2026-11-18_Acme_receipt_2.pdf"
    assert actual_dest.exists()
    assert not src.exists()
    assert dst.read_bytes() == b"%PDF-1.4 existing file"

    ops = ledger.list_operations()
    assert len(ops) == 1
    assert ops[0].status == "applied"

    undone = undo_operations(ledger, last=1)
    assert len(undone) == 1
    assert undone[0]["status"] == "undone"
    assert src.exists()
    assert src.read_bytes() == b"%PDF-1.4 original bytes"
    assert not actual_dest.exists()
    assert ledger.list_operations()[0].status == "undone"
