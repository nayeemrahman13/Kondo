"""On-demand incremental download processor that skips unchanged files."""

from __future__ import annotations

import fcntl
import subprocess
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

from downloads_manager.config import TEMP_EXTENSIONS, ManagerConfig
from downloads_manager.executor import apply_decision
from downloads_manager.ledger import Ledger
from downloads_manager.planner import DownloadsPlanner, FileDecision
from downloads_manager.watcher import is_candidate_file


LOCK_FILE_NAME = ".downloads-manager.lock"


@contextmanager
def _nonblocking_dir_lock(lock_path: Path) -> Iterator[bool]:
    """Acquire an exclusive non-blocking advisory lock; yields False if busy."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fd = lock_path.open("a+")
    try:
        try:
            fcntl.flock(fd.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
            return
        try:
            yield True
        finally:
            try:
                fcntl.flock(fd.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
    finally:
        fd.close()


def _list_candidates(watch_dir: Path, config: ManagerConfig) -> list[Path]:
    """List direct candidate files in watch_dir, raising a helpful PermissionError if blocked."""
    try:
        entries = list(watch_dir.iterdir())
    except PermissionError as exc:
        raise PermissionError(
            f"Permission denied reading '{watch_dir}'. On macOS, grant Full Disk Access "
            f"or Files & Folders (Downloads) access in System Settings -> Privacy & Security."
        ) from exc
    return sorted(
        p.resolve() for p in entries if is_candidate_file(p, watch_dir, config)
    )


def find_unseen_candidates(
    watch_dir: Path,
    ledger: Ledger,
    config: ManagerConfig,
    *,
    include_dry_run: bool = False,
) -> list[Path]:
    """Return candidate files in watch_dir whose (inode, size, mtime_ns) is unseen."""
    unseen: list[Path] = []
    for path in _list_candidates(watch_dir, config):
        try:
            st = path.stat()
        except OSError:
            continue
        if not ledger.is_file_seen(
            path,
            inode=st.st_ino,
            size=st.st_size,
            mtime_ns=st.st_mtime_ns,
            include_dry_run=include_dry_run,
        ):
            unseen.append(path)
    return unseen


def has_active_temp_downloads(watch_dir: Path) -> bool:
    """Return True if any direct child in watch_dir has a partial browser download suffix."""
    try:
        entries = list(watch_dir.iterdir())
    except OSError:
        return False
    for p in entries:
        if p.name.startswith("."):
            continue
        if p.suffix.lower() in TEMP_EXTENSIONS and p.is_file():
            return True
    return False


def send_macos_notification(title: str, message: str) -> None:
    """Best-effort macOS desktop notification via osascript."""
    safe_title = title.replace("\\", "\\\\").replace('"', '\\"')
    safe_msg = message.replace("\\", "\\\\").replace('"', '\\"')
    script = f'display notification "{safe_msg}" with title "{safe_title}"'
    try:
        subprocess.run(
            ["osascript", "-e", script],
            check=False,
            capture_output=True,
            timeout=3.0,
        )
    except (OSError, subprocess.SubprocessError):
        pass


def _wait_until_ready(
    watch_dir: Path,
    ledger: Ledger,
    config: ManagerConfig,
    *,
    max_wait_seconds: float,
    poll_interval: float,
    include_dry_run: bool = False,
) -> list[Path]:
    """Wait for active temp downloads, file stability, and grace period."""
    deadline = time.monotonic() + max(0.0, max_wait_seconds)
    # Track stability by (path -> (stable_since_monotonic, size, mtime_ns))
    tracker: dict[Path, tuple[float, int, int]] = {}

    while True:
        now_mono = time.monotonic()
        now_wall = time.time()
        unseen = find_unseen_candidates(
            watch_dir, ledger, config, include_dry_run=include_dry_run
        )
        temp_active = has_active_temp_downloads(watch_dir)

        if not unseen and not temp_active:
            return []

        unseen_set = set(unseen)
        for stale in list(tracker):
            if stale not in unseen_set:
                tracker.pop(stale, None)

        all_files_ready = bool(unseen) and not temp_active
        for path in unseen:
            try:
                st = path.stat()
            except OSError:
                all_files_ready = False
                continue

            prev = tracker.get(path)
            if prev is None or prev[1] != st.st_size or prev[2] != st.st_mtime_ns:
                tracker[path] = (now_mono, st.st_size, st.st_mtime_ns)
                stable_for = 0.0
            else:
                stable_for = now_mono - prev[0]

            mtime_age = now_wall - (st.st_mtime_ns / 1_000_000_000.0)
            if (
                (config.stabilize_seconds > 0 and stable_for < config.stabilize_seconds)
                or (config.grace_period_seconds > 0 and mtime_age < config.grace_period_seconds)
            ):
                all_files_ready = False

        if all_files_ready:
            return unseen

        if now_mono >= deadline:
            # Timeout reached: return only files that are at least currently stable
            ready_now: list[Path] = []
            for path in unseen:
                if path in tracker:
                    ready_now.append(path)
            return ready_now

        time.sleep(min(poll_interval, max(0.01, deadline - now_mono)))


def process_new_downloads(
    watch_dir: Path,
    planner: DownloadsPlanner,
    ledger: Ledger,
    config: ManagerConfig,
    *,
    apply: bool = False,
    notify: bool = False,
    auto_baseline: bool = True,
    retry_review: bool = False,
    max_wait_seconds: float = 60.0,
    poll_interval: float = 0.25,
) -> dict[str, Any]:
    """Process only unseen files added to watch_dir; exit fast without loading the model if none.

    Dry-run passes record a `dry_run` fingerprint so repeat wakes skip
    already-reviewed files; those rows never block a later apply pass.
    """
    resolved_dir = watch_dir.expanduser().resolve()
    lock_path = resolved_dir / LOCK_FILE_NAME

    with _nonblocking_dir_lock(lock_path) as acquired:
        if not acquired:
            return {
                "status": "locked_busy",
                "decisions": [],
                "outcomes": [],
                "moved_count": 0,
                "review_count": 0,
            }

        candidates = _list_candidates(resolved_dir, config)

        if not ledger.is_baseline_initialized() and auto_baseline:
            count = ledger.baseline_files(candidates)
            return {
                "status": "baselined",
                "baselined_count": count,
                "decisions": [],
                "outcomes": [],
                "moved_count": 0,
                "review_count": 0,
            }

        if retry_review:
            ledger.clear_seen_by_status("review")

        ledger.prune_missing_seen({str(p) for p in candidates})

        initial_unseen = find_unseen_candidates(
            resolved_dir, ledger, config, include_dry_run=not apply
        )
        if not initial_unseen and not has_active_temp_downloads(resolved_dir):
            return {
                "status": "no_changes",
                "decisions": [],
                "outcomes": [],
                "moved_count": 0,
                "review_count": 0,
            }

        ready_files = _wait_until_ready(
            resolved_dir,
            ledger,
            config,
            max_wait_seconds=max_wait_seconds,
            poll_interval=poll_interval,
            include_dry_run=not apply,
        )
        if not ready_files:
            return {
                "status": "no_changes",
                "decisions": [],
                "outcomes": [],
                "moved_count": 0,
                "review_count": 0,
            }

        reserved: set[Path] = set()
        decisions: list[FileDecision] = []
        outcomes: list[dict[str, Any]] = []
        moved_count = 0
        tagged_count = 0
        review_count = 0
        tag_colors = config.tag_colors_map()

        for path in ready_files:
            if not path.exists():
                continue
            dec = planner.plan_file(path, resolved_dir, reserved_targets=reserved)
            out = apply_decision(
                dec,
                ledger,
                dry_run=not apply,
                move_review=config.move_review,
                tag_colors=tag_colors,
            )
            decisions.append(dec)
            outcomes.append(out)

            status = out.get("status")
            if status == "applied":
                moved_count += 1
            elif status == "tagged":
                tagged_count += 1
            elif status in {"review_left_in_place", "noop", "skipped"}:
                review_count += 1
                if apply and path.exists():
                    try:
                        st = path.stat()
                        ledger.record_seen(
                            path,
                            inode=st.st_ino,
                            size=st.st_size,
                            mtime_ns=st.st_mtime_ns,
                            status="review",
                        )
                    except OSError:
                        pass

            if not apply and path.exists():
                try:
                    st = path.stat()
                    ledger.record_seen(
                        path,
                        inode=st.st_ino,
                        size=st.st_size,
                        mtime_ns=st.st_mtime_ns,
                        status="dry_run",
                    )
                except OSError:
                    pass

        changed_count = moved_count + tagged_count
        if apply and notify and changed_count > 0:
            if changed_count == 1:
                d = decisions[0]
                if outcomes[0].get("status") == "tagged":
                    send_macos_notification(
                        "Downloads Manager",
                        f"Labeled {d.source_path.name} [{', '.join(d.tags)}]",
                    )
                else:
                    try:
                        rel = d.target_path.relative_to(resolved_dir)
                    except ValueError:
                        rel = d.target_path
                    send_macos_notification(
                        "Downloads Manager",
                        f"Moved {d.source_path.name} -> {rel}",
                    )
            else:
                verb = "Labeled" if tagged_count > 0 and moved_count == 0 else "Organized"
                send_macos_notification(
                    "Downloads Manager",
                    f"{verb} {changed_count} new download(s) in {resolved_dir.name}.",
                )

        return {
            "status": "processed",
            "decisions": decisions,
            "outcomes": outcomes,
            "moved_count": moved_count,
            "tagged_count": tagged_count,
            "review_count": review_count,
        }
