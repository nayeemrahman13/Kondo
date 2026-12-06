"""Compiler, signed .app bundler, and LaunchAgent helpers for UploadPickerHelper."""

from __future__ import annotations

import json
import logging
import os
import plistlib
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any

from downloads_manager.launchagent import resolve_dm_executable
from downloads_manager.tags import DEFAULT_SAVED_SEARCHES_DIR

logger = logging.getLogger(__name__)


PICKER_AGENT_LABEL = "com.downloads-manager.picker"
PICKER_BUNDLE_ID = "com.downloads-manager.UploadPickerHelper"
DEFAULT_LAUNCH_AGENTS_DIR = Path.home() / "Library" / "LaunchAgents"
DEFAULT_PICKER_APP = (
    Path.home() / ".local" / "share" / "downloads-manager" / "UploadPickerHelper.app"
)
DEFAULT_PICKER_BINARY = DEFAULT_PICKER_APP / "Contents" / "MacOS" / "UploadPickerHelper"
DEFAULT_PICKER_LOG_PATH = (
    Path.home() / "Library" / "Logs" / "downloads-manager-picker.log"
)


def locate_swift_source() -> Path:
    """Locate macos/UploadPickerHelper.swift relative to the project root."""
    candidates = [
        Path(__file__).resolve().parents[2] / "macos" / "UploadPickerHelper.swift",
        Path.cwd() / "macos" / "UploadPickerHelper.swift",
    ]
    for cand in candidates:
        if cand.is_file():
            return cand
    raise FileNotFoundError("Could not find macos/UploadPickerHelper.swift")


def compile_picker_helper(
    output_binary: Path = DEFAULT_PICKER_BINARY,
    swift_source: Path | None = None,
) -> Path:
    """Compile UploadPickerHelper.swift into a native macOS arm64 binary."""
    swiftc = shutil.which("swiftc") or "/usr/bin/swiftc"
    if not Path(swiftc).exists():
        raise FileNotFoundError("swiftc not found; Xcode Command Line Tools required.")

    src = (swift_source or locate_swift_source()).expanduser().resolve()
    out = output_binary.expanduser().resolve()
    out.parent.mkdir(parents=True, exist_ok=True)

    res = subprocess.run(
        [
            swiftc,
            "-O",
            "-parse-as-library",
            "-framework",
            "Cocoa",
            "-framework",
            "ApplicationServices",
            str(src),
            "-o",
            str(out),
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"swiftc failed ({res.returncode}):\n{res.stderr or res.stdout}"
        )
    return out


_IDENTITY_RE = re.compile(r'^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"([^"]+)"', re.MULTILINE)


def parse_codesign_identities(raw_output: str) -> list[tuple[str, str]]:
    """Parse `security find-identity -v -p codesigning` output into (sha1, name) pairs."""
    return [(m.group(1), m.group(2)) for m in _IDENTITY_RE.finditer(raw_output or "")]


def resolve_signing_identity(preferred: str | None = None) -> str:
    """Choose a stable macOS code-signing identity, preferring Developer ID Application."""
    if preferred:
        return preferred
    security = shutil.which("security") or "/usr/bin/security"
    if not Path(security).exists():
        return "-"
    try:
        res = subprocess.run(
            [security, "find-identity", "-v", "-p", "codesigning"],
            check=False,
            capture_output=True,
            text=True,
            timeout=5.0,
        )
    except (OSError, subprocess.SubprocessError):
        return "-"
    if res.returncode != 0:
        return "-"
    identities = parse_codesign_identities(res.stdout)
    for sha1, name in identities:
        if name.startswith("Developer ID Application:"):
            return sha1
    for sha1, name in identities:
        if name.startswith("Apple Development:"):
            return sha1
    return "-"


def build_picker_app_bundle(
    app_bundle: Path = DEFAULT_PICKER_APP,
    swift_source: Path | None = None,
    *,
    bundle_id: str = PICKER_BUNDLE_ID,
    signing_identity: str | None = None,
) -> Path:
    """Compile UploadPickerHelper into a signed macOS .app bundle for stable TCC Accessibility."""
    bundle_dir = app_bundle.expanduser().resolve()
    contents_dir = bundle_dir / "Contents"
    macos_dir = contents_dir / "MacOS"
    macos_dir.mkdir(parents=True, exist_ok=True)

    exec_path = macos_dir / "UploadPickerHelper"
    compile_picker_helper(output_binary=exec_path, swift_source=swift_source)

    info_plist = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "UploadPickerHelper",
        "CFBundleIdentifier": bundle_id,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "UploadPickerHelper",
        "CFBundleDisplayName": "UploadPickerHelper",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "LSUIElement": True,
        "NSAccessibilityUsageDescription": (
            "UploadPickerHelper reads the clicked upload button and active browser URL "
            "to filter macOS Open dialogs by your Downloads Manager Finder Tags."
        ),
    }
    (contents_dir / "Info.plist").write_bytes(
        plistlib.dumps(info_plist, fmt=plistlib.FMT_XML, sort_keys=False)
    )

    codesign = shutil.which("codesign") or "/usr/bin/codesign"
    if Path(codesign).exists():
        identity = resolve_signing_identity(signing_identity)

        def _sign(sign_id: str) -> subprocess.CompletedProcess[str]:
            cmd = [codesign, "--force", "--deep"]
            if sign_id != "-":
                cmd.extend(["--options", "runtime"])
            cmd.extend(["--sign", sign_id, "--identifier", bundle_id, str(bundle_dir)])
            return subprocess.run(cmd, check=False, capture_output=True, text=True)

        sign_res = _sign(identity)
        if sign_res.returncode != 0 and identity != "-":
            # Fall back to ad-hoc if keychain identity is locked or unavailable
            sign_res = _sign("-")
        if sign_res.returncode != 0:
            raise RuntimeError(
                f"codesign failed ({sign_res.returncode}):\n{sign_res.stderr or sign_res.stdout}"
            )

    return exec_path


def _query_helper_json(exec_path: Path, flag: str) -> dict[str, Any]:
    res = subprocess.run(
        [str(exec_path), flag],
        check=False,
        capture_output=True,
        text=True,
        timeout=10.0,
    )
    raw = (res.stdout or "").strip()
    if raw:
        try:
            data = json.loads(raw)
            if isinstance(data, dict):
                return data
        except json.JSONDecodeError as exc:
            logger.debug("Non-JSON output from %s: %s", exec_path, exc)
    return {
        "accessibility_trusted": False,
        "bundle_id": "",
        "executable": str(exec_path),
        "error": (res.stderr or raw or f"exit code {res.returncode}").strip(),
    }


def request_picker_accessibility(
    app_bundle: Path = DEFAULT_PICKER_APP,
    swift_source: Path | None = None,
) -> dict[str, Any]:
    """Build UploadPickerHelper.app if needed, trigger macOS Accessibility prompt, and open Settings."""
    bundle_dir = app_bundle.expanduser().resolve()
    exec_path = bundle_dir / "Contents" / "MacOS" / "UploadPickerHelper"
    if not exec_path.exists():
        exec_path = build_picker_app_bundle(bundle_dir, swift_source=swift_source)
    status = _query_helper_json(exec_path, "--request-accessibility")
    return {
        "app_bundle": bundle_dir,
        "executable": exec_path,
        "accessibility_trusted": bool(status.get("accessibility_trusted", False)),
        "bundle_id": str(status.get("bundle_id", "")),
        "raw": status,
    }


def build_picker_launchagent_plist(
    watch_dir: Path,
    *,
    binary_path: Path,
    dm_executable: Path,
    label: str = PICKER_AGENT_LABEL,
    log_path: Path = DEFAULT_PICKER_LOG_PATH,
    auto_filter: bool = True,
    auto_search: bool = True,
    fast_only: bool = False,
    menubar: bool = False,
) -> dict[str, Any]:
    """Build a launchd plist to keep UploadPickerHelper running in the background."""
    resolved_watch = watch_dir.expanduser().resolve()
    args = [
        str(binary_path),
        "--dir",
        str(resolved_watch),
        "--dm",
        str(dm_executable),
        "--auto-filter" if auto_filter else "--no-auto-filter",
        "--auto-search" if auto_search else "--no-auto-search",
    ]
    if menubar:
        args.append("--menubar")
    if fast_only:
        args.append("--fast-only")

    return {
        "Label": label,
        "ProgramArguments": args,
        "RunAtLoad": True,
        "KeepAlive": False,
        "LimitLoadToSessionType": "Aqua",
        "ProcessType": "Interactive",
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


def install_picker_agent(
    watch_dir: Path,
    *,
    label: str = PICKER_AGENT_LABEL,
    launch_agents_dir: Path = DEFAULT_LAUNCH_AGENTS_DIR,
    app_bundle: Path = DEFAULT_PICKER_APP,
    log_path: Path = DEFAULT_PICKER_LOG_PATH,
    auto_filter: bool = True,
    auto_search: bool = True,
    fast_only: bool = False,
    menubar: bool = False,
) -> dict[str, Any]:
    """Build signed UploadPickerHelper.app, write its LaunchAgent plist, and load it."""
    signing_id = resolve_signing_identity()
    compiled = build_picker_app_bundle(app_bundle=app_bundle, signing_identity=signing_id)
    dm_exec = resolve_dm_executable()
    plist_dict = build_picker_launchagent_plist(
        watch_dir,
        binary_path=compiled,
        dm_executable=dm_exec,
        label=label,
        log_path=log_path,
        auto_filter=auto_filter,
        auto_search=auto_search,
        fast_only=fast_only,
        menubar=menubar,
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

    status = _query_helper_json(compiled, "--status")

    return {
        "label": label,
        "app_bundle": app_bundle.expanduser().resolve(),
        "binary_path": compiled,
        "signing_identity": signing_id,
        "plist_path": plist_path,
        "log_path": log_path,
        "loaded": loaded,
        "accessibility_trusted": bool(status.get("accessibility_trusted", False)),
        "launchctl_output": output.strip(),
    }


def uninstall_picker_agent(
    *,
    label: str = PICKER_AGENT_LABEL,
    launch_agents_dir: Path = DEFAULT_LAUNCH_AGENTS_DIR,
) -> dict[str, Any]:
    """Unload and remove the UploadPickerHelper LaunchAgent plist."""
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


def get_picker_status(
    *,
    label: str = PICKER_AGENT_LABEL,
    app_bundle: Path = DEFAULT_PICKER_APP,
    launch_agents_dir: Path = DEFAULT_LAUNCH_AGENTS_DIR,
    log_path: Path = DEFAULT_PICKER_LOG_PATH,
    saved_searches_dir: Path = DEFAULT_SAVED_SEARCHES_DIR,
    tail_lines: int = 10,
) -> dict[str, Any]:
    """Inspect UploadPickerHelper.app, live Accessibility trust, LaunchAgent, and Smart Folders."""
    bundle_dir = app_bundle.expanduser().resolve()
    exec_path = bundle_dir / "Contents" / "MacOS" / "UploadPickerHelper"
    app_built = exec_path.exists()

    trust_info: dict[str, Any] = {"accessibility_trusted": False, "bundle_id": ""}
    if app_built:
        trust_info = _query_helper_json(exec_path, "--status")

    plist_path = launch_agents_dir / f"{label}.plist"
    plist_exists = plist_path.exists()
    domain = _gui_domain()
    loaded = _run_launchctl(["print", f"{domain}/{label}"]).returncode == 0

    smart_folder_count = 0
    if saved_searches_dir.is_dir():
        smart_folder_count = sum(
            1
            for p in saved_searches_dir.iterdir()
            if p.name.startswith("Downloads - ") and p.suffix == ".savedSearch"
        )

    recent_logs: list[str] = []
    if log_path.exists():
        try:
            recent_logs = log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-tail_lines:]
        except OSError as exc:
            logger.debug("Failed to read picker log %s: %s", log_path, exc)

    return {
        "label": label,
        "app_bundle": bundle_dir,
        "app_built": app_built,
        "accessibility_trusted": bool(trust_info.get("accessibility_trusted", False)),
        "bundle_id": str(trust_info.get("bundle_id", "")),
        "plist_path": plist_path,
        "plist_exists": plist_exists,
        "loaded": loaded,
        "smart_folder_count": smart_folder_count,
        "log_path": log_path,
        "recent_logs": recent_logs,
    }
