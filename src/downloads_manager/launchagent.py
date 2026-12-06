"""macOS launchd LaunchAgent installer and status helpers for WatchPaths."""

from __future__ import annotations

import logging
import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

from downloads_manager.config import load_manager_config
from downloads_manager.incremental import _list_candidates
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger

logger = logging.getLogger(__name__)


DEFAULT_AGENT_LABEL = "com.downloads-manager.watch"
DEFAULT_LAUNCH_AGENTS_DIR = Path.home() / "Library" / "LaunchAgents"
DEFAULT_LOG_PATH = Path.home() / "Library" / "Logs" / "downloads-manager.log"


def resolve_dm_executable() -> Path:
    """Resolve the installed `dm` executable path inside the active venv or PATH."""
    candidate = Path(sys.executable).parent / "dm"
    if candidate.exists() and os.access(candidate, os.X_OK):
        return candidate
    found = shutil.which("dm")
    if found:
        return Path(found)
    raise FileNotFoundError(
        "Could not locate the `dm` executable alongside sys.executable or in PATH."
    )


def build_launchagent_plist(
    watch_dir: Path,
    *,
    dm_executable: Path,
    label: str = DEFAULT_AGENT_LABEL,
    log_path: Path = DEFAULT_LOG_PATH,
    apply: bool = False,
    mode: str | None = None,
    grace_period: float = 15.0,
    threshold: float = 0.75,
    move_review: bool = False,
    notify: bool = True,
    model_id: str = "LiquidAI/d1-2B-MLX-8bit",
    config_path: Path | None = None,
    throttle_interval: int = 5,
) -> dict[str, Any]:
    """Build a macOS launchd plist dictionary using WatchPaths."""
    resolved_watch = watch_dir.expanduser().resolve()
    args = [
        str(dm_executable),
        "process-new",
        str(resolved_watch),
        "--apply" if apply else "--dry-run",
        "--grace-period",
        str(grace_period),
        "--threshold",
        str(threshold),
        "--notify" if notify else "--no-notify",
        "--model",
        model_id,
    ]
    if mode is not None:
        args.extend(["--mode", mode])
    if move_review:
        args.append("--move-review")
    if config_path is not None:
        args.extend(["--config", str(config_path.expanduser().resolve())])

    return {
        "Label": label,
        "ProgramArguments": args,
        "WatchPaths": [str(resolved_watch)],
        "RunAtLoad": False,
        "ThrottleInterval": int(throttle_interval),
        "LimitLoadToSessionType": "Aqua",
        "ProcessType": "Background",
        "StandardOutPath": str(log_path),
        "StandardErrorPath": str(log_path),
        "EnvironmentVariables": {
            "HF_HUB_DISABLE_PROGRESS_BARS": "1",
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        },
    }


def _gui_domain() -> str:
    return f"gui/{os.getuid()}"


def _run_launchctl(args: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["launchctl", *args],
        check=False,
        capture_output=True,
        text=True,
    )


def install_launchagent(
    watch_dir: Path,
    *,
    label: str = DEFAULT_AGENT_LABEL,
    launch_agents_dir: Path = DEFAULT_LAUNCH_AGENTS_DIR,
    log_path: Path = DEFAULT_LOG_PATH,
    apply: bool = False,
    mode: str | None = None,
    grace_period: float | None = None,
    threshold: float | None = None,
    move_review: bool | None = None,
    notify: bool = True,
    model_id: str | None = None,
    config_path: Path | None = None,
    throttle_interval: int = 5,
) -> dict[str, Any]:
    """Baseline watch_dir, write the LaunchAgent plist, and load it into launchd."""
    resolved_watch = watch_dir.expanduser().resolve()
    if not resolved_watch.is_dir():
        raise FileNotFoundError(f"Watch directory does not exist: {resolved_watch}")

    cfg = load_manager_config(
        config_path,
        mode=mode,
        model_id=model_id,
        confidence_threshold=threshold,
        grace_period_seconds=grace_period,
        move_review=move_review,
    )
    ledger = Ledger(resolved_watch / DEFAULT_DB_NAME)
    existing = _list_candidates(resolved_watch, cfg)
    baselined_count = ledger.baseline_files(existing)

    dm_exec = resolve_dm_executable()
    plist_dict = build_launchagent_plist(
        resolved_watch,
        dm_executable=dm_exec,
        label=label,
        log_path=log_path,
        apply=apply,
        mode=cfg.mode,
        grace_period=cfg.grace_period_seconds,
        threshold=cfg.confidence_threshold,
        move_review=cfg.move_review,
        notify=notify,
        model_id=cfg.model_id,
        config_path=config_path,
        throttle_interval=throttle_interval,
    )

    launch_agents_dir.mkdir(parents=True, exist_ok=True)
    log_path.parent.mkdir(parents=True, exist_ok=True)
    plist_path = launch_agents_dir / f"{label}.plist"
    plist_path.write_bytes(plistlib.dumps(plist_dict, sort_keys=False))

    domain = _gui_domain()
    _run_launchctl(["bootout", f"{domain}/{label}"])
    boot = _run_launchctl(["bootstrap", domain, str(plist_path)])
    output = (boot.stdout or "") + (boot.stderr or "")
    loaded = boot.returncode == 0
    if not loaded:
        legacy = _run_launchctl(["load", "-w", str(plist_path)])
        output = (output + "\n" + (legacy.stdout or "") + (legacy.stderr or "")).strip()
        loaded = legacy.returncode == 0

    return {
        "plist_path": plist_path,
        "log_path": log_path,
        "label": label,
        "watch_dir": resolved_watch,
        "baselined_count": baselined_count,
        "loaded": loaded,
        "launchctl_output": output.strip(),
    }


def uninstall_launchagent(
    *,
    label: str = DEFAULT_AGENT_LABEL,
    launch_agents_dir: Path = DEFAULT_LAUNCH_AGENTS_DIR,
) -> dict[str, Any]:
    """Unload and remove the LaunchAgent plist if present."""
    plist_path = launch_agents_dir / f"{label}.plist"
    domain = _gui_domain()
    res = _run_launchctl(["bootout", f"{domain}/{label}"])
    removed = False
    if plist_path.exists():
        plist_path.unlink()
        removed = True
    return {
        "label": label,
        "plist_path": plist_path,
        "removed": removed,
        "launchctl_output": ((res.stdout or "") + (res.stderr or "")).strip(),
    }


def get_launchagent_status(
    *,
    label: str = DEFAULT_AGENT_LABEL,
    watch_dir: Path | None = None,
    launch_agents_dir: Path = DEFAULT_LAUNCH_AGENTS_DIR,
    log_path: Path = DEFAULT_LOG_PATH,
    tail_lines: int = 10,
) -> dict[str, Any]:
    """Inspect LaunchAgent plist, launchctl state, ledger counts, and recent logs."""
    plist_path = launch_agents_dir / f"{label}.plist"
    plist_exists = plist_path.exists()
    watch_paths: list[str] = []
    program_args: list[str] = []

    if plist_exists:
        try:
            parsed = plistlib.loads(plist_path.read_bytes())
            watch_paths = [str(p) for p in parsed.get("WatchPaths", [])]
            program_args = [str(a) for a in parsed.get("ProgramArguments", [])]
        except (OSError, plistlib.InvalidFileException, ValueError, TypeError) as exc:
            logger.debug("Failed to parse LaunchAgent plist %s: %s", plist_path, exc)

    domain = _gui_domain()
    printed = _run_launchctl(["print", f"{domain}/{label}"])
    loaded = printed.returncode == 0

    effective_watch = watch_dir.expanduser().resolve() if watch_dir else (
        Path(watch_paths[0]) if watch_paths else None
    )
    seen_counts: dict[str, int] = {}
    baseline_initialized = False
    if effective_watch is not None:
        db_path = effective_watch / DEFAULT_DB_NAME
        if db_path.exists():
            ledger = Ledger(db_path)
            baseline_initialized = ledger.is_baseline_initialized()
            seen_counts = ledger.count_seen_by_status()

    recent_logs: list[str] = []
    if log_path.exists():
        try:
            lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
            recent_logs = lines[-tail_lines:]
        except OSError as exc:
            logger.debug("Failed to read LaunchAgent log %s: %s", log_path, exc)

    return {
        "label": label,
        "plist_path": plist_path,
        "plist_exists": plist_exists,
        "loaded": loaded,
        "watch_paths": watch_paths,
        "program_arguments": program_args,
        "effective_watch_dir": str(effective_watch) if effective_watch else None,
        "baseline_initialized": baseline_initialized,
        "seen_counts": seen_counts,
        "log_path": log_path,
        "recent_logs": recent_logs,
    }
