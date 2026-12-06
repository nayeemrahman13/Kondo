"""Filesystem watcher with download stabilization and grace period."""

from __future__ import annotations

import logging
import os
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from watchdog.events import FileSystemEvent, FileSystemEventHandler
from watchdog.observers import Observer

from downloads_manager.config import TEMP_EXTENSIONS, ManagerConfig
from downloads_manager.executor import apply_decision
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger
from downloads_manager.planner import DownloadsPlanner

logger = logging.getLogger(__name__)


def is_candidate_file(path: Path, watch_dir: Path, config: ManagerConfig) -> bool:
    """Return True if path is a direct non-temp file inside watch_dir eligible for routing."""
    try:
        if path.parent.resolve() != watch_dir.resolve():
            return False
    except OSError:
        return False

    name = path.name
    if not name or name.startswith("."):
        return False
    if name.startswith(DEFAULT_DB_NAME):
        return False
    if name in config.managed_dir_names():
        return False
    if path.suffix.lower() in TEMP_EXTENSIONS:
        return False
    return path.is_file()


@dataclass
class _PendingEntry:
    first_seen: float
    stable_since: float
    size: int
    mtime_ns: int


class _DownloadEventHandler(FileSystemEventHandler):
    def __init__(self, watcher: DownloadsWatcher) -> None:
        self._watcher = watcher

    def on_created(self, event: FileSystemEvent) -> None:
        if not event.is_directory:
            self._watcher.enqueue(Path(os.fsdecode(event.src_path)))

    def on_modified(self, event: FileSystemEvent) -> None:
        if not event.is_directory:
            self._watcher.enqueue(Path(os.fsdecode(event.src_path)))

    def on_moved(self, event: FileSystemEvent) -> None:
        dest_path = getattr(event, "dest_path", None)
        if not event.is_directory and dest_path:
            self._watcher.enqueue(Path(os.fsdecode(dest_path)))


class DownloadsWatcher:
    """Watches a directory for completed downloads and runs the planner safely."""

    def __init__(
        self,
        watch_dir: Path,
        planner: DownloadsPlanner,
        ledger: Ledger,
        config: ManagerConfig | None = None,
        *,
        apply: bool = False,
        on_event: Callable[[dict[str, Any]], None] | None = None,
    ) -> None:
        self.watch_dir = watch_dir.resolve()
        self.planner = planner
        self.ledger = ledger
        self.config = config or planner.config
        self.apply = apply
        self.on_event = on_event

        self._lock = threading.Lock()
        self._pending: dict[Path, _PendingEntry] = {}
        self._processed_in_dry_run: set[Path] = set()
        self._stop_event = threading.Event()
        self._observer = Observer()

    def enqueue(self, path: Path) -> None:
        """Register or refresh a candidate file in the pending stability queue."""
        if not is_candidate_file(path, self.watch_dir, self.config):
            return
        if self.ledger.has_processed_dest(path):
            return

        try:
            st = path.stat()
        except OSError:
            return

        now = time.monotonic()
        with self._lock:
            existing = self._pending.get(path)
            if existing is None:
                self._pending[path] = _PendingEntry(
                    first_seen=now,
                    stable_since=now,
                    size=st.st_size,
                    mtime_ns=st.st_mtime_ns,
                )
            elif existing.size != st.st_size or existing.mtime_ns != st.st_mtime_ns:
                existing.size = st.st_size
                existing.mtime_ns = st.st_mtime_ns
                existing.stable_since = now

    def poll_ready(self) -> list[dict[str, Any]]:
        """Process any pending files that are both stable and past the grace period."""
        now = time.monotonic()
        ready: list[Path] = []

        with self._lock:
            for path, entry in list(self._pending.items()):
                if not path.exists():
                    self._pending.pop(path, None)
                    continue
                try:
                    st = path.stat()
                except OSError:
                    self._pending.pop(path, None)
                    continue

                if st.st_size != entry.size or st.st_mtime_ns != entry.mtime_ns:
                    entry.size = st.st_size
                    entry.mtime_ns = st.st_mtime_ns
                    entry.stable_since = now
                    continue

                stable_for = now - entry.stable_since
                waited_for = now - entry.first_seen
                if (
                    stable_for >= self.config.stabilize_seconds
                    and waited_for >= self.config.grace_period_seconds
                ):
                    ready.append(path)
                    self._pending.pop(path, None)

        results: list[dict[str, Any]] = []
        for path in ready:
            if not is_candidate_file(path, self.watch_dir, self.config):
                continue
            if not self.apply and path in self._processed_in_dry_run:
                continue
            decision = self.planner.plan_file(path, self.watch_dir)
            outcome = apply_decision(
                decision,
                self.ledger,
                dry_run=not self.apply,
                move_review=self.config.move_review,
            )
            if not self.apply:
                self._processed_in_dry_run.add(path)
            results.append(outcome)
            if self.on_event is not None:
                self.on_event(outcome)
        return results

    def start(self) -> None:
        """Start the background filesystem observer (non-blocking)."""
        handler = _DownloadEventHandler(self)
        self._observer.schedule(handler, str(self.watch_dir), recursive=False)
        self._observer.start()

    def stop(self) -> None:
        """Stop the filesystem observer cleanly."""
        self._stop_event.set()
        if self._observer.is_alive():
            self._observer.stop()
            self._observer.join(timeout=5.0)

    def run_forever(self, poll_interval: float = 0.5) -> None:
        """Block and watch until stop() or KeyboardInterrupt."""
        self.start()
        try:
            while not self._stop_event.is_set():
                self.poll_ready()
                self._stop_event.wait(poll_interval)
        except KeyboardInterrupt:
            logger.debug("Downloads watcher stopped by KeyboardInterrupt")
        finally:
            self.stop()
