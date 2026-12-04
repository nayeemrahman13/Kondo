"""Interactive onboarding wizard (`dm init`) for mode, rename permissions, and setup."""

from __future__ import annotations

import re
from dataclasses import replace
from pathlib import Path
from typing import Any

import typer
from rich.console import Console
from rich.table import Table

from downloads_manager.config import (
    DEFAULT_CONFIG_PATH,
    DEFAULT_FOLDERS,
    VALID_MODES,
    FolderSpec,
    ManagerConfig,
    render_default_config_toml,
)
from downloads_manager.engine import D1MlxEngine
from downloads_manager.incremental import _list_candidates
from downloads_manager.launchagent import install_launchagent
from downloads_manager.picker import (
    DEFAULT_PICKER_APP,
    request_picker_accessibility,
)
from downloads_manager.planner import DownloadsPlanner
from downloads_manager.tags import create_smart_folders


DOCS_AND_IMAGES_RENAME_IDS: frozenset[str] = frozenset(
    {
        "resumes",
        "books_papers",
        "photos",
        "screenshots",
        "receipts",
        "finance_tax",
        "documents",
    }
)

VALID_RENAME_PRESETS: frozenset[str] = frozenset(
    {"docs_and_images", "none", "all", "custom"}
)

_CATEGORY_EXAMPLES: dict[str, str] = {
    "resumes": "final_v2_98123.pdf -> 2026-11_Jordan_Patel_resume.pdf",
    "books_papers": "book_1.epub -> Harry_Percival_Architecture_Patterns.epub",
    "photos": "IMG_4821.jpg -> 2026-11-15_nature.jpg",
    "screenshots": "Screen Shot 2026-...png -> 2026-11-30_code_screenshot.png",
    "design_assets": "logo-icon.svg -> kept verbatim",
    "media_recordings": "team-sync.vtt -> kept verbatim",
    "receipts": "download_847291.pdf -> 2026-11-18_ACME_receipt.pdf",
    "finance_tax": "doc_0042.pdf -> 2026-01-29_Northstar_tax_form.pdf",
    "dev_config": "Doe.provisionprofile -> kept verbatim",
    "dev_docs": "llms-full.md -> kept verbatim",
    "data_datasets": "fixtures.jsonl -> kept verbatim",
    "calendar_travel": "FlightSchedule.ics -> kept verbatim",
    "documents": "scan_001.pdf -> 2026-11-30_Project_Memo_report.pdf",
    "archives": "agent-skills-main.zip -> kept verbatim",
    "installers": "DockerDesktop-4.35.dmg -> kept verbatim",
}


def apply_rename_selection(
    folders: tuple[FolderSpec, ...], rename_ids: set[str]
) -> tuple[FolderSpec, ...]:
    """Return a new folder tuple with allow_rename set strictly for IDs in rename_ids."""
    cleaned_ids = {fid.strip() for fid in rename_ids if fid.strip() and fid.strip() != "other"}
    return tuple(
        replace(folder, allow_rename=(folder.id in cleaned_ids))
        for folder in folders
    )


def parse_toggle_selection(
    raw: str, folders: tuple[FolderSpec, ...]
) -> set[str]:
    """Parse comma/space-separated 1-based indices, folder IDs, or keywords ('all'/'none'/'default')."""
    text = raw.strip().lower()
    selectable = [f for f in folders if f.id != "other"]
    if not text or text == "default":
        return set(DOCS_AND_IMAGES_RENAME_IDS) & {f.id for f in selectable}
    if text == "none":
        return set()
    if text == "all":
        return {f.id for f in selectable}

    id_by_name = {f.id.lower(): f.id for f in selectable}
    dir_by_name = {f.dir_name.lower(): f.id for f in selectable}
    chosen: set[str] = set()
    for token in re.split(r"[\s,]+", text):
        if not token:
            continue
        if token.isdigit():
            idx = int(token)
            if 1 <= idx <= len(selectable):
                chosen.add(selectable[idx - 1].id)
        elif token in id_by_name:
            chosen.add(id_by_name[token])
        elif token in dir_by_name:
            chosen.add(dir_by_name[token])
    return chosen


def build_config_from_onboarding(
    *,
    mode: str = "folders",
    rename_preset: str = "docs_and_images",
    custom_rename_ids: set[str] | None = None,
    base_config: ManagerConfig | None = None,
) -> ManagerConfig:
    """Build a ManagerConfig from onboarding mode and rename policy choices."""
    if mode not in VALID_MODES:
        raise ValueError(f"Invalid mode {mode!r}; expected one of {sorted(VALID_MODES)}")
    if rename_preset not in VALID_RENAME_PRESETS:
        raise ValueError(
            f"Invalid rename_preset {rename_preset!r}; expected one of {sorted(VALID_RENAME_PRESETS)}"
        )

    cfg = replace(base_config) if base_config is not None else ManagerConfig()
    cfg.mode = mode
    folders = cfg.folders or DEFAULT_FOLDERS

    if rename_preset == "none":
        rename_ids: set[str] = set()
    elif rename_preset == "all":
        rename_ids = {f.id for f in folders if f.id != "other"}
    elif rename_preset == "custom":
        rename_ids = set(custom_rename_ids or set())
    else:
        rename_ids = set(DOCS_AND_IMAGES_RENAME_IDS)

    cfg.folders = apply_rename_selection(folders, rename_ids)
    return cfg


def _render_rename_table(
    console: Console, folders: tuple[FolderSpec, ...], selected_ids: set[str]
) -> None:
    selectable = [f for f in folders if f.id != "other"]
    table = Table(title="Rename Permissions (only applied when filename is ambiguous)")
    table.add_column("#", justify="right", style="dim")
    table.add_column("ID", style="cyan")
    table.add_column("Category", style="green")
    table.add_column("Rename?", justify="center")
    table.add_column("Example", style="dim", overflow="fold")

    for idx, folder in enumerate(selectable, start=1):
        enabled = folder.id in selected_ids
        status = "[green]if ambiguous[/green]" if enabled else "[dim]keep original[/dim]"
        example = _CATEGORY_EXAMPLES.get(folder.id, "")
        table.add_row(str(idx), folder.id, folder.dir_name, status, example)
    console.print(table)


def _preview_recent_files(
    target_dir: Path, cfg: ManagerConfig, console: Console, limit: int = 5
) -> None:
    candidates = _list_candidates(target_dir, cfg)
    if not candidates:
        console.print(f"[dim]No candidate files found in {target_dir} to preview.[/dim]")
        return

    recent = sorted(
        candidates,
        key=lambda p: p.stat().st_mtime if p.exists() else 0.0,
        reverse=True,
    )[:limit]

    console.print(
        f"\nRunning dry-run preview on your {len(recent)} most recent file(s) "
        f"in [cyan]{target_dir}[/cyan] (nothing will be moved)…"
    )
    planner = DownloadsPlanner(D1MlxEngine(cfg.model_id), cfg)
    reserved: set[Path] = set()

    table = Table(title=f"Dry-Run Preview ({cfg.mode} mode)")
    table.add_column("Original", style="cyan", overflow="fold")
    table.add_column("Action", style="magenta")
    table.add_column("Target / Tags", style="green", overflow="fold")
    table.add_column("Conf", justify="right")

    for path in recent:
        dec = planner.plan_file(path, target_dir, reserved_targets=reserved)
        try:
            rel = str(dec.target_path.relative_to(target_dir))
        except ValueError:
            rel = str(dec.target_path)
        if dec.tags:
            target_display = f"{rel}  [{', '.join(dec.tags)}]"
        else:
            target_display = rel
        table.add_row(path.name, dec.action, target_display, f"{dec.confidence:.2f}")

    console.print(table)


def run_interactive_onboarding(
    *,
    target_dir: Path,
    config_path: Path = DEFAULT_CONFIG_PATH,
    console: Console,
) -> dict[str, Any]:
    """Run the interactive `dm init` onboarding flow and persist folders.toml."""
    resolved_dir = target_dir.expanduser().resolve()
    resolved_cfg_path = config_path.expanduser().resolve()

    console.print("\n[bold]Downloads Manager Onboarding[/bold]")
    console.print(
        "Configure how downloads are organized and which file types may be renamed "
        "when their original filename is ambiguous.\n"
    )

    # Step 1: Organization mode
    console.print("[bold]1. Organization Mode[/bold]")
    console.print("  [cyan]1[/cyan]) folders  — Move downloads into category subfolders")
    console.print("  [cyan]2[/cyan]) tags     — Keep ~/Downloads flat and attach macOS Finder Tags (best for browser tag filtering)")
    console.print("  [cyan]3[/cyan]) both     — Move into subfolders AND attach macOS Finder Tags")
    mode_choice = typer.prompt("Choose mode [1/2/3]", default="3").strip().lower()
    mode_map = {"1": "folders", "2": "tags", "3": "both"}
    mode = mode_map.get(mode_choice, mode_choice if mode_choice in VALID_MODES else "both")

    # Step 2: Rename policy
    cfg: ManagerConfig | None = None
    while True:
        console.print("\n[bold]2. Which file types may be renamed (only when ambiguous)?[/bold]")
        console.print("  [cyan]1[/cyan]) Ambiguous docs & photos [Recommended] (Resumes, Photos, Screenshots, Receipts, Finance, Documents, Books)")
        console.print("  [cyan]2[/cyan]) Never rename any files (always keep original filenames)")
        console.print("  [cyan]3[/cyan]) Custom per-category selection")
        preset_choice = typer.prompt("Choose rename policy [1/2/3]", default="1").strip().lower()

        if preset_choice == "2" or preset_choice == "none":
            cfg = build_config_from_onboarding(mode=mode, rename_preset="none")
        elif preset_choice == "3" or preset_choice == "custom":
            selected = set(DOCS_AND_IMAGES_RENAME_IDS)
            while True:
                _render_rename_table(console, DEFAULT_FOLDERS, selected)
                raw = typer.prompt(
                    "Enter numbers/IDs to rename (e.g. '1,3,4' or 'resumes,photos', 'all', 'none', 'default', or press Enter to keep current)",
                    default="",
                    show_default=False,
                ).strip()
                if raw:
                    selected = parse_toggle_selection(raw, DEFAULT_FOLDERS)
                    _render_rename_table(console, DEFAULT_FOLDERS, selected)
                if typer.confirm("Use this rename selection?", default=True):
                    break
            cfg = build_config_from_onboarding(
                mode=mode, rename_preset="custom", custom_rename_ids=selected
            )
        else:
            cfg = build_config_from_onboarding(mode=mode, rename_preset="docs_and_images")
            _render_rename_table(
                console,
                cfg.folders,
                {f.id for f in cfg.folders if f.allow_rename},
            )

        # Step 3: Optional live dry-run preview
        if resolved_dir.is_dir() and typer.confirm(
            f"Run a read-only dry-run preview on your 5 most recent files in {resolved_dir}?",
            default=False,
        ):
            _preview_recent_files(resolved_dir, cfg, console, limit=5)
            if not typer.confirm("Happy with these rules?", default=True):
                continue
        break

    assert cfg is not None

    # Step 4: Save folders.toml
    resolved_cfg_path.parent.mkdir(parents=True, exist_ok=True)
    resolved_cfg_path.write_text(render_default_config_toml(cfg), encoding="utf-8")
    console.print(f"\nSaved configuration to [cyan]{resolved_cfg_path}[/cyan].")

    result: dict[str, Any] = {
        "config_path": resolved_cfg_path,
        "mode": cfg.mode,
        "rename_enabled": [f.id for f in cfg.folders if f.allow_rename],
        "smart_folders_created": 0,
        "agent_installed": False,
        "picker_requested": False,
    }

    # Step 5: Optional Smart Folders, background agent, and Accessibility picker setup
    if cfg.mode in {"tags", "both"} and resolved_dir.is_dir():
        if typer.confirm(
            "Create Finder Smart Folders (.savedSearch) for each label (e.g. 'Downloads - Resumes')?",
            default=True,
        ):
            written = create_smart_folders(
                resolved_dir,
                cfg.folders,
                include_sensitive=cfg.tag_sensitive,
            )
            result["smart_folders_created"] = len(written)
            console.print(
                f"Created [bold]{len(written)}[/bold] Smart Folder(s) in ~/Library/Saved Searches."
            )

    if resolved_dir.is_dir() and typer.confirm(
        f"Baseline existing files in {resolved_dir} and install the on-demand background agent?",
        default=False,
    ):
        apply_bg = typer.confirm(
            "Should the background agent automatically apply changes (No = dry-run logs only)?",
            default=True,
        )
        agent_info = install_launchagent(
            resolved_dir,
            apply=apply_bg,
            mode=cfg.mode,
            config_path=resolved_cfg_path,
        )
        result["agent_installed"] = bool(agent_info["loaded"])
        console.print(
            f"Installed LaunchAgent [cyan]{agent_info['label']}[/cyan] "
            f"(baselined {agent_info['baselined_count']} existing file(s), loaded={'yes' if agent_info['loaded'] else 'no'})."
        )

    if typer.confirm(
        "Build UploadPickerHelper.app and open macOS Accessibility settings for browser upload tag filtering?",
        default=False,
    ):
        grant_info = request_picker_accessibility(app_bundle=DEFAULT_PICKER_APP)
        result["picker_requested"] = True
        console.print(
            f"Built [cyan]{grant_info['app_bundle']}[/cyan] "
            f"(accessibility_trusted={'yes' if grant_info['accessibility_trusted'] else 'pending'})."
        )

    return result
