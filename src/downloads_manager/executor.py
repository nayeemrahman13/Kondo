"""Safe atomic filesystem executor, Finder tag applicator, and undo handler."""

from __future__ import annotations

import json
import shutil
from collections.abc import Mapping
from pathlib import Path
from typing import Any

from downloads_manager.ledger import Ledger
from downloads_manager.planner import FileDecision, resolve_collision
from downloads_manager.tags import (
    read_raw_finder_tags,
    restore_raw_finder_tags,
    write_finder_tags,
)


def apply_decision(
    decision: FileDecision,
    ledger: Ledger,
    *,
    dry_run: bool = True,
    move_review: bool = False,
    tag_colors: Mapping[str, str | int] | None = None,
) -> dict[str, Any]:
    """Execute or simulate a FileDecision, recording applied/tagged ops in the ledger."""
    if decision.action == "skip":
        return {"status": "skipped", "decision": decision}

    if decision.action == "review" and not move_review:
        return {"status": "review_left_in_place", "decision": decision}

    if decision.action == "tag":
        if dry_run:
            return {"status": "dry_run", "decision": decision}

        if not decision.source_path.exists():
            return {"status": "missing_source", "decision": decision}

        prev_raw_tags = read_raw_finder_tags(decision.source_path)
        final_target = decision.source_path
        if decision.target_path != decision.source_path:
            decision.target_path.parent.mkdir(parents=True, exist_ok=True)
            final_target = resolve_collision(decision.target_path)
            shutil.move(str(decision.source_path), str(final_target))
            decision.target_path = final_target
            decision.proposed_filename = final_target.name

        applied_tags = write_finder_tags(
            final_target, decision.tags, colors=tag_colors, merge=True
        )
        sha256 = Ledger.compute_sha256(final_target)

        decision_payload = decision.to_dict()
        decision_payload["op_type"] = "tag"
        decision_payload["previous_raw_tags"] = prev_raw_tags
        decision_payload["applied_tags"] = applied_tags

        op_id = ledger.record_move(
            source_path=decision.source_path,
            dest_path=final_target,
            sha256=sha256,
            folder_id=decision.folder_id,
            confidence=decision.confidence,
            is_sensitive=decision.is_sensitive,
            decision=decision_payload,
            status="applied",
        )
        try:
            st = final_target.stat()
            ledger.record_seen(
                final_target,
                inode=st.st_ino,
                size=st.st_size,
                mtime_ns=st.st_mtime_ns,
                status="tagged",
            )
        except OSError:
            pass

        return {
            "status": "tagged",
            "op_id": op_id,
            "source": decision.source_path,
            "dest": final_target,
            "tags": applied_tags,
            "decision": decision,
        }

    if decision.target_path == decision.source_path:
        return {"status": "noop", "decision": decision}

    if dry_run:
        return {"status": "dry_run", "decision": decision}

    if not decision.source_path.exists():
        return {"status": "missing_source", "decision": decision}

    prev_raw_tags = read_raw_finder_tags(decision.source_path) if decision.tags else []

    decision.target_path.parent.mkdir(parents=True, exist_ok=True)
    # Re-check collision right before moving to avoid race conditions
    final_target = resolve_collision(decision.target_path)
    sha256 = Ledger.compute_sha256(decision.source_path)

    shutil.move(str(decision.source_path), str(final_target))

    decision.target_path = final_target
    decision.proposed_filename = final_target.name

    applied_tags = []
    if decision.tags:
        applied_tags = write_finder_tags(
            final_target, decision.tags, colors=tag_colors, merge=True
        )

    decision_payload = decision.to_dict()
    decision_payload["op_type"] = "move"
    if decision.tags:
        decision_payload["previous_raw_tags"] = prev_raw_tags
        decision_payload["applied_tags"] = applied_tags

    op_id = ledger.record_move(
        source_path=decision.source_path,
        dest_path=final_target,
        sha256=sha256,
        folder_id=decision.folder_id,
        confidence=decision.confidence,
        is_sensitive=decision.is_sensitive,
        decision=decision_payload,
        status="applied",
    )
    return {
        "status": "applied",
        "op_id": op_id,
        "source": decision.source_path,
        "dest": final_target,
        "tags": applied_tags,
        "decision": decision,
    }


def undo_operations(
    ledger: Ledger, *, last: int = 1, op_id: int | None = None
) -> list[dict[str, Any]]:
    """Restore moved/tagged files back to their original paths and tags."""
    entries = ledger.get_undoable(last=last, op_id=op_id)
    results: list[dict[str, Any]] = []

    for entry in entries:
        dest = Path(entry.dest_path)
        orig = Path(entry.source_path)
        if not dest.exists():
            results.append(
                {
                    "op_id": entry.id,
                    "status": "missing_dest",
                    "dest_path": entry.dest_path,
                    "source_path": entry.source_path,
                }
            )
            continue

        try:
            decision_data = json.loads(entry.decision_json)
        except (ValueError, TypeError):
            decision_data = {}

        op_type = decision_data.get("op_type", "move")
        has_prev_tags = "previous_raw_tags" in decision_data
        prev_raw_tags = decision_data.get("previous_raw_tags")

        if op_type == "tag" and dest == orig:
            restore_raw_finder_tags(dest, prev_raw_tags)
            ledger.mark_undone(entry.id)
            try:
                st = dest.stat()
                ledger.record_seen(
                    dest,
                    inode=st.st_ino,
                    size=st.st_size,
                    mtime_ns=st.st_mtime_ns,
                    status="undone",
                )
            except OSError:
                pass
            results.append(
                {
                    "op_id": entry.id,
                    "status": "undone",
                    "from": str(dest),
                    "to": str(dest),
                    "tags_restored": prev_raw_tags or [],
                }
            )
            continue

        orig.parent.mkdir(parents=True, exist_ok=True)
        restore_target = resolve_collision(orig)
        shutil.move(str(dest), str(restore_target))
        if has_prev_tags:
            restore_raw_finder_tags(restore_target, prev_raw_tags)

        ledger.mark_undone(entry.id)
        try:
            st = restore_target.stat()
            ledger.record_seen(
                restore_target,
                inode=st.st_ino,
                size=st.st_size,
                mtime_ns=st.st_mtime_ns,
                status="undone",
            )
        except OSError:
            pass

        # Clean up empty managed parent directory if we created it and it's now empty
        try:
            if dest.parent != orig.parent and dest.parent.exists() and not any(dest.parent.iterdir()):
                dest.parent.rmdir()
        except OSError:
            pass

        results.append(
            {
                "op_id": entry.id,
                "status": "undone",
                "from": str(dest),
                "to": str(restore_target),
            }
        )

    return results
