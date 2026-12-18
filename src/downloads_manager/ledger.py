"""SQLite audit log and undo ledger for file operations."""

from __future__ import annotations

import hashlib
import json
import sqlite3
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


DEFAULT_DB_NAME = ".downloads-manager.db"


@dataclass(frozen=True)
class LedgerEntry:
    """A single recorded move/review operation."""

    id: int
    timestamp: str
    source_path: str
    dest_path: str
    sha256: str
    folder_id: str
    confidence: float
    is_sensitive: bool
    decision_json: str
    status: str


class Ledger:
    """SQLite-backed operation log supporting atomic history and undo."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_schema(self) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS operations (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    timestamp TEXT NOT NULL,
                    source_path TEXT NOT NULL,
                    dest_path TEXT NOT NULL,
                    sha256 TEXT NOT NULL,
                    folder_id TEXT NOT NULL,
                    confidence REAL NOT NULL,
                    is_sensitive INTEGER NOT NULL,
                    decision_json TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'applied'
                )
                """
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_operations_status ON operations(status)"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_operations_dest ON operations(dest_path)"
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS seen_files (
                    path TEXT PRIMARY KEY,
                    inode INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    mtime_ns INTEGER NOT NULL,
                    status TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS meta (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                )
                """
            )

    @staticmethod
    def compute_sha256(path: Path) -> str:
        """Compute hex SHA-256 digest of a file."""
        h = hashlib.sha256()
        with path.open("rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return h.hexdigest()

    def record_move(
        self,
        *,
        source_path: Path,
        dest_path: Path,
        sha256: str,
        folder_id: str,
        confidence: float,
        is_sensitive: bool,
        decision: dict[str, Any],
        status: str = "applied",
    ) -> int:
        """Persist a file move operation and return its row id."""
        ts = datetime.now(timezone.utc).isoformat()
        with self._connect() as conn:
            cur = conn.execute(
                """
                INSERT INTO operations (
                    timestamp, source_path, dest_path, sha256,
                    folder_id, confidence, is_sensitive, decision_json, status
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    ts,
                    str(source_path),
                    str(dest_path),
                    sha256,
                    folder_id,
                    float(confidence),
                    1 if is_sensitive else 0,
                    json.dumps(decision, default=str),
                    status,
                ),
            )
            return int(cur.lastrowid)

    @staticmethod
    def _row_to_entry(row: sqlite3.Row) -> LedgerEntry:
        return LedgerEntry(
            id=int(row["id"]),
            timestamp=str(row["timestamp"]),
            source_path=str(row["source_path"]),
            dest_path=str(row["dest_path"]),
            sha256=str(row["sha256"]),
            folder_id=str(row["folder_id"]),
            confidence=float(row["confidence"]),
            is_sensitive=bool(row["is_sensitive"]),
            decision_json=str(row["decision_json"]),
            status=str(row["status"]),
        )

    def list_operations(
        self, limit: int = 20, include_undone: bool = True
    ) -> list[LedgerEntry]:
        """Return most recent recorded operations."""
        query = "SELECT * FROM operations"
        params: list[Any] = []
        if not include_undone:
            query += " WHERE status = 'applied'"
        query += " ORDER BY id DESC LIMIT ?"
        params.append(limit)
        with self._connect() as conn:
            rows = conn.execute(query, params).fetchall()
        return [self._row_to_entry(r) for r in rows]

    def get_undoable(
        self, last: int = 1, op_id: int | None = None
    ) -> list[LedgerEntry]:
        """Return applied operations to undo, newest first."""
        with self._connect() as conn:
            if op_id is not None:
                rows = conn.execute(
                    "SELECT * FROM operations WHERE id = ? AND status = 'applied'",
                    (op_id,),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT * FROM operations WHERE status = 'applied' ORDER BY id DESC LIMIT ?",
                    (last,),
                ).fetchall()
        return [self._row_to_entry(r) for r in rows]

    def mark_undone(self, op_id: int) -> None:
        """Mark an operation as undone."""
        with self._connect() as conn:
            conn.execute(
                "UPDATE operations SET status = 'undone' WHERE id = ?",
                (op_id,),
            )

    def has_processed_dest(self, path: Path) -> bool:
        """Check whether a path is already the destination of an applied move."""
        with self._connect() as conn:
            row = conn.execute(
                "SELECT 1 FROM operations WHERE dest_path = ? AND status = 'applied' LIMIT 1",
                (str(path),),
            ).fetchone()
        return row is not None

    def is_baseline_initialized(self) -> bool:
        """Return True once the initial folder baseline snapshot has been recorded."""
        with self._connect() as conn:
            row = conn.execute(
                "SELECT value FROM meta WHERE key = 'baseline_initialized' LIMIT 1"
            ).fetchone()
        return row is not None and str(row["value"]) == "1"

    def mark_baseline_initialized(self) -> None:
        """Mark the folder baseline as initialized."""
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO meta (key, value) VALUES ('baseline_initialized', '1')
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """
            )

    def record_seen(
        self,
        path: Path,
        *,
        inode: int,
        size: int,
        mtime_ns: int,
        status: str,
    ) -> None:
        """Record or update a file fingerprint in seen_files."""
        ts = datetime.now(timezone.utc).isoformat()
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO seen_files (path, inode, size, mtime_ns, status, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET
                    inode = excluded.inode,
                    size = excluded.size,
                    mtime_ns = excluded.mtime_ns,
                    status = excluded.status,
                    updated_at = excluded.updated_at
                """,
                (str(path), int(inode), int(size), int(mtime_ns), status, ts),
            )

    def is_file_seen(
        self,
        path: Path,
        *,
        inode: int,
        size: int,
        mtime_ns: int,
        include_dry_run: bool = False,
    ) -> bool:
        """Return True if path matches an exact seen fingerprint (inode, size, mtime_ns).

        Rows recorded as `dry_run` only count when include_dry_run is True, so a
        dry-run pass can skip files it already reviewed while a later apply pass
        still processes them for real.
        """
        with self._connect() as conn:
            row = conn.execute(
                """
                SELECT inode, size, mtime_ns, status FROM seen_files
                WHERE path = ? LIMIT 1
                """,
                (str(path),),
            ).fetchone()
        if row is None:
            return False
        if not (
            int(row["inode"]) == int(inode)
            and int(row["size"]) == int(size)
            and int(row["mtime_ns"]) == int(mtime_ns)
        ):
            return False
        status = str(row["status"])
        if status == "dry_run":
            return include_dry_run
        return True

    def baseline_files(self, paths: list[Path]) -> int:
        """Snapshot existing files as 'baseline' and mark baseline initialized."""
        ts = datetime.now(timezone.utc).isoformat()
        rows: list[tuple[str, int, int, int, str, str]] = []
        for path in paths:
            try:
                st = path.stat()
            except OSError:
                continue
            rows.append(
                (str(path), int(st.st_ino), int(st.st_size), int(st.st_mtime_ns), "baseline", ts)
            )
        with self._connect() as conn:
            if rows:
                conn.executemany(
                    """
                    INSERT INTO seen_files (path, inode, size, mtime_ns, status, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET
                        inode = excluded.inode,
                        size = excluded.size,
                        mtime_ns = excluded.mtime_ns,
                        status = excluded.status,
                        updated_at = excluded.updated_at
                    """,
                    rows,
                )
            conn.execute(
                """
                INSERT INTO meta (key, value) VALUES ('baseline_initialized', '1')
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """
            )
        return len(rows)

    def prune_missing_seen(self, existing_paths: set[str]) -> int:
        """Remove seen_files rows whose paths no longer exist in the watched folder."""
        with self._connect() as conn:
            rows = conn.execute("SELECT path FROM seen_files").fetchall()
            to_delete = [(str(r["path"]),) for r in rows if str(r["path"]) not in existing_paths]
            if to_delete:
                conn.executemany("DELETE FROM seen_files WHERE path = ?", to_delete)
        return len(to_delete)

    def count_seen_by_status(self) -> dict[str, int]:
        """Return counts of tracked seen_files grouped by status."""
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT status, COUNT(*) AS cnt FROM seen_files GROUP BY status"
            ).fetchall()
        return {str(r["status"]): int(r["cnt"]) for r in rows}

    def clear_seen_by_status(self, status: str = "review") -> int:
        """Delete seen_files entries matching status (preserving baseline and undone)."""
        with self._connect() as conn:
            cur = conn.execute(
                "DELETE FROM seen_files WHERE status = ?",
                (status,),
            )
            return int(cur.rowcount)
