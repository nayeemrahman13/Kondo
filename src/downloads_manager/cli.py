"""Typer CLI for Downloads Manager powered by LiquidAI/d1-2B-MLX-4bit."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path
from typing import Any

import typer
from rich.console import Console
from rich.table import Table

from downloads_manager.config import (
    DEFAULT_CONFIG_PATH,
    ManagerConfig,
    load_manager_config,
    render_default_config_toml,
)
from downloads_manager.engine import D1MlxEngine
from downloads_manager.executor import apply_decision, undo_operations
from downloads_manager.incremental import _list_candidates, process_new_downloads
from downloads_manager.launchagent import (
    DEFAULT_AGENT_LABEL,
    DEFAULT_LOG_PATH,
    get_launchagent_status,
    install_launchagent,
    resolve_dm_executable,
    uninstall_launchagent,
)
from downloads_manager.ledger import DEFAULT_DB_NAME, Ledger
from downloads_manager.onboarding import (
    build_config_from_onboarding,
    parse_toggle_selection,
    run_interactive_onboarding,
)
from downloads_manager.picker import (
    DEFAULT_PICKER_APP,
    PICKER_AGENT_LABEL,
    build_picker_app_bundle,
    get_picker_status,
    install_picker_agent,
    request_picker_accessibility,
    uninstall_picker_agent,
)
from downloads_manager.planner import DownloadsPlanner, FileDecision
from downloads_manager.sample_data import generate_sample_downloads
from downloads_manager.tags import (
    DEFAULT_SAVED_SEARCHES_DIR,
    create_smart_folders,
    read_finder_tags,
)
from downloads_manager.upload_predictor import (
    UploadContext,
    find_matching_files,
    predict_upload,
)
from downloads_manager.watcher import DownloadsWatcher, is_candidate_file


app = typer.Typer(
    name="dm",
    help="Local Downloads Manager powered by Liquid AI's d1-2B decision model.",
    no_args_is_help=True,
)
agent_app = typer.Typer(
    name="agent",
    help="Manage the zero-idle-RAM macOS launchd WatchPaths background agent.",
    no_args_is_help=True,
)
taxonomy_app = typer.Typer(
    name="taxonomy",
    help="Inspect or initialize the folder/label taxonomy configuration (folders.toml).",
    no_args_is_help=True,
)
tags_app = typer.Typer(
    name="tags",
    help="Inspect macOS Finder Tags and generate Spotlight Smart Folders (.savedSearch).",
    no_args_is_help=True,
)
picker_app = typer.Typer(
    name="picker",
    help="Build and manage the native macOS Accessibility upload-dialog auto-filter helper.",
    no_args_is_help=True,
)
app.add_typer(agent_app, name="agent")
app.add_typer(taxonomy_app, name="taxonomy")
app.add_typer(tags_app, name="tags")
app.add_typer(picker_app, name="picker")
console = Console()


def _render_decisions_table(
    base_dir: Path,
    decisions: list[FileDecision],
    outcomes: list[dict[str, Any]],
    *,
    applied: bool,
) -> None:
    show_labels = any(d.tags or d.mode in {"tags", "both"} for d in decisions)
    title = (
        f"Downloads Manager — {'APPLIED' if applied else 'DRY RUN'} ({base_dir})"
    )
    table = Table(title=title, show_lines=False)
    table.add_column("Original", style="cyan", no_wrap=False, overflow="fold")
    table.add_column("Action", style="magenta")
    table.add_column("Target", style="green", no_wrap=False, overflow="fold")
    if show_labels:
        table.add_column("Labels", style="blue", no_wrap=False, overflow="fold")
    table.add_column("Conf", justify="right")
    table.add_column("Sens", justify="center")
    table.add_column("Latency", justify="right")
    table.add_column("Reason", style="dim")

    for dec, out in zip(decisions, outcomes):
        try:
            rel_target = str(dec.target_path.relative_to(base_dir))
        except ValueError:
            rel_target = str(dec.target_path)
        action_label = out.get("status", dec.action)
        if dec.action == "review":
            action_str = f"[yellow]{action_label}[/yellow]"
        elif dec.action in {"move", "tag"}:
            action_str = f"[green]{action_label}[/green]"
        else:
            action_str = action_label

        row: list[str] = [dec.source_path.name, action_str, rel_target]
        if show_labels:
            row.append(", ".join(dec.tags) if dec.tags else "-")
        row.extend(
            [
                f"{dec.confidence:.2f}",
                "yes" if dec.is_sensitive else "no",
                f"{dec.latency_ms:.0f}ms" if dec.latency_ms > 0 else "rule",
                dec.reason,
            ]
        )
        table.add_row(*row)

    console.print(table)


def _is_seen(ledger: Ledger, path: Path, *, include_dry_run: bool) -> bool:
    try:
        st = path.stat()
    except OSError:
        return False
    return ledger.is_file_seen(
        path,
        inode=st.st_ino,
        size=st.st_size,
        mtime_ns=st.st_mtime_ns,
        include_dry_run=include_dry_run,
    )


def _record_status(ledger: Ledger, path: Path, status: str) -> None:
    try:
        st = path.stat()
    except OSError:
        return
    ledger.record_seen(
        path, inode=st.st_ino, size=st.st_size, mtime_ns=st.st_mtime_ns, status=status
    )


def _scan_directory(
    directory: Path,
    *,
    apply: bool,
    mode: str | None,
    threshold: float | None,
    move_review: bool | None,
    model_id: str | None,
    config_path: Path | None,
    json_output: bool,
    rescan: bool = False,
) -> tuple[list[FileDecision], list[dict[str, Any]]]:
    target_dir = directory.expanduser().resolve()
    if not target_dir.is_dir():
        raise typer.BadParameter(f"Not a directory: {target_dir}")

    cfg = load_manager_config(
        config_path,
        mode=mode,
        model_id=model_id,
        confidence_threshold=threshold,
        move_review=move_review,
    )
    engine = D1MlxEngine(model_id=cfg.model_id)
    planner = DownloadsPlanner(engine=engine, config=cfg)
    ledger = Ledger(target_dir / DEFAULT_DB_NAME)

    all_candidates = sorted(
        p for p in target_dir.iterdir() if is_candidate_file(p, target_dir, cfg)
    )
    candidates = all_candidates
    if not rescan:
        candidates = [
            p
            for p in all_candidates
            if not _is_seen(ledger, p, include_dry_run=not apply)
        ]
    if not candidates:
        if json_output:
            typer.echo("[]")
        elif all_candidates and not rescan:
            console.print(
                f"[dim]No new files to classify in {target_dir} "
                f"(already reviewed; pass --rescan to re-evaluate everything).[/dim]"
            )
        else:
            console.print(f"[dim]No candidate files found in {target_dir}[/dim]")
        return [], []

    reserved: set[Path] = set()
    decisions: list[FileDecision] = []
    outcomes: list[dict[str, Any]] = []
    tag_colors = cfg.tag_colors_map()

    for path in candidates:
        dec = planner.plan_file(path, target_dir, reserved_targets=reserved)
        out = apply_decision(
            dec,
            ledger,
            dry_run=not apply,
            move_review=cfg.move_review,
            tag_colors=tag_colors,
        )
        decisions.append(dec)
        outcomes.append(out)

        status = out.get("status")
        if status in {"review_left_in_place", "noop", "skipped"}:
            _record_status(ledger, path, "review" if apply else "dry_run")
        elif not apply:
            _record_status(ledger, path, "dry_run")

    if json_output:
        payload = [
            {
                "status": out.get("status"),
                "op_id": out.get("op_id"),
                **dec.to_dict(),
            }
            for dec, out in zip(decisions, outcomes)
        ]
        typer.echo(json.dumps(payload, indent=2))
    else:
        _render_decisions_table(target_dir, decisions, outcomes, applied=apply)

    return decisions, outcomes


@app.command()
def scan(
    directory: Path = typer.Argument(..., help="Directory to scan (never modifies files unless --apply is passed)."),
    apply: bool = typer.Option(False, "--apply/--dry-run", help="Actually move, rename, or tag files."),
    mode: str | None = typer.Option(None, "--mode", help="Organization mode: folders, tags, or both."),
    threshold: float | None = typer.Option(None, "--threshold", min=0.0, max=1.0, help="Confidence threshold for auto-moving (default 0.75)."),
    move_review: bool | None = typer.Option(None, "--move-review", help="Move low-confidence files into Review/ instead of leaving them in place."),
    model: str | None = typer.Option(None, "--model", help="Hugging Face MLX d1 model id."),
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
    json_output: bool = typer.Option(False, "--json", help="Emit machine-readable JSON output."),
    rescan: bool = typer.Option(
        False, "--rescan/--no-rescan",
        help="Re-evaluate every file, including ones already reviewed or applied.",
    ),
) -> None:
    """Scan a directory and plan or apply file organization.

    By default only files not yet reviewed are classified; pass --rescan to
    re-evaluate everything.
    """
    _scan_directory(
        directory,
        apply=apply,
        mode=mode,
        threshold=threshold,
        move_review=move_review,
        model_id=model,
        config_path=config,
        json_output=json_output,
        rescan=rescan,
    )


@app.command()
def watch(
    directory: Path = typer.Argument(..., help="Directory to watch for new downloads."),
    apply: bool = typer.Option(False, "--apply/--dry-run", help="Actually move/tag new downloads."),
    mode: str | None = typer.Option(None, "--mode", help="Organization mode: folders, tags, or both."),
    grace_period: float | None = typer.Option(None, "--grace-period", min=0.0, help="Seconds to wait after download stabilizes (default 15)."),
    threshold: float | None = typer.Option(None, "--threshold", min=0.0, max=1.0, help="Confidence threshold for auto-moving (default 0.75)."),
    move_review: bool | None = typer.Option(None, "--move-review", help="Move low-confidence files into Review/."),
    model: str | None = typer.Option(None, "--model", help="Hugging Face MLX d1 model id."),
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
) -> None:
    """Watch a directory for newly completed downloads."""
    target_dir = directory.expanduser().resolve()
    if not target_dir.is_dir():
        raise typer.BadParameter(f"Not a directory: {target_dir}")

    cfg = load_manager_config(
        config,
        mode=mode,
        model_id=model,
        confidence_threshold=threshold,
        grace_period_seconds=grace_period,
        move_review=move_review,
    )
    engine = D1MlxEngine(model_id=cfg.model_id)
    planner = DownloadsPlanner(engine=engine, config=cfg)
    ledger = Ledger(target_dir / DEFAULT_DB_NAME)

    def _on_event(outcome: dict[str, Any]) -> None:
        dec: FileDecision = outcome["decision"]
        status = outcome.get("status", dec.action)
        console.print(
            f"[bold]{status}[/bold]: {dec.source_path.name} -> {dec.target_path.relative_to(target_dir) if dec.target_path.is_relative_to(target_dir) else dec.target_path} "
            f"(conf={dec.confidence:.2f}, {dec.latency_ms:.0f}ms)"
        )

    console.print(
        f"Watching [cyan]{target_dir}[/cyan] ({'APPLY' if apply else 'DRY RUN'}, grace={cfg.grace_period_seconds}s, threshold={cfg.confidence_threshold}). Press Ctrl+C to stop."
    )
    watcher = DownloadsWatcher(
        target_dir,
        planner,
        ledger,
        cfg,
        apply=apply,
        on_event=_on_event,
    )
    watcher.run_forever()


@app.command()
def undo(
    directory: Path = typer.Argument(..., help="Directory whose .downloads-manager.db ledger to undo."),
    last: int = typer.Option(1, "--last", min=1, help="Number of recent applied operations to undo."),
    op_id: int | None = typer.Option(None, "--id", help="Undo a specific ledger operation id."),
) -> None:
    """Restore moved files back to their original paths."""
    target_dir = directory.expanduser().resolve()
    ledger = Ledger(target_dir / DEFAULT_DB_NAME)
    results = undo_operations(ledger, last=last, op_id=op_id)
    if not results:
        console.print("[dim]No applied operations found to undo.[/dim]")
        return

    table = Table(title=f"Undo Results ({target_dir})")
    table.add_column("ID", justify="right")
    table.add_column("Status")
    table.add_column("From")
    table.add_column("To")
    for item in results:
        table.add_row(
            str(item["op_id"]),
            str(item["status"]),
            str(item.get("from", item.get("dest_path", ""))),
            str(item.get("to", item.get("source_path", ""))),
        )
    console.print(table)


@app.command()
def history(
    directory: Path = typer.Argument(..., help="Directory whose .downloads-manager.db ledger to inspect."),
    limit: int = typer.Option(20, "--limit", min=1, help="Max rows to show."),
) -> None:
    """Show recorded move operations from the SQLite audit ledger."""
    target_dir = directory.expanduser().resolve()
    ledger = Ledger(target_dir / DEFAULT_DB_NAME)
    entries = ledger.list_operations(limit=limit)
    if not entries:
        console.print("[dim]No operations recorded yet.[/dim]")
        return

    table = Table(title=f"Ledger History ({target_dir})")
    table.add_column("ID", justify="right")
    table.add_column("Status")
    table.add_column("Folder")
    table.add_column("Conf", justify="right")
    table.add_column("From")
    table.add_column("To")
    for e in entries:
        src = Path(e.source_path).name
        try:
            dst = str(Path(e.dest_path).relative_to(target_dir))
        except ValueError:
            dst = e.dest_path
        table.add_row(
            str(e.id),
            e.status,
            e.folder_id,
            f"{e.confidence:.2f}",
            src,
            dst,
        )
    console.print(table)


@app.command()
def demo(
    directory: Path = typer.Argument(
        Path("sample_downloads"),
        help="Sandbox directory where synthetic downloads will be created and scanned.",
    ),
    mode: str | None = typer.Option(None, "--mode", help="Organization mode: folders, tags, or both."),
    threshold: float | None = typer.Option(None, "--threshold", min=0.0, max=1.0),
    model: str | None = typer.Option(None, "--model"),
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
) -> None:
    """Generate sample downloads in a sandbox folder and run a dry-run d1-2B scan."""
    target_dir = directory.expanduser().resolve()
    created = generate_sample_downloads(target_dir)
    console.print(
        f"Generated {len(created)} synthetic sample files in [cyan]{target_dir}[/cyan]."
    )
    _scan_directory(
        target_dir,
        apply=False,
        mode=mode,
        threshold=threshold,
        move_review=None,
        model_id=model,
        config_path=config,
        json_output=False,
        rescan=True,
    )
    mode_flag = f" --mode {mode}" if mode else ""
    console.print(
        f"\nNext steps:\n"
        f"  Apply ops:    [bold]uv run dm scan {directory}{mode_flag} --apply[/bold]\n"
        f"  Undo ops:     [bold]uv run dm undo {directory} --last {len(created)}[/bold]"
    )


@app.command()
def baseline(
    directory: Path = typer.Argument(..., help="Directory whose current files should be baselined (left untouched)."),
) -> None:
    """Snapshot existing files so background runs only process newly added downloads."""
    target_dir = directory.expanduser().resolve()
    if not target_dir.is_dir():
        raise typer.BadParameter(f"Not a directory: {target_dir}")

    cfg = ManagerConfig()
    ledger = Ledger(target_dir / DEFAULT_DB_NAME)
    existing = _list_candidates(target_dir, cfg)
    count = ledger.baseline_files(existing)
    console.print(
        f"Baselined [bold]{count}[/bold] existing file(s) in [cyan]{target_dir}[/cyan] "
        f"(future `process-new` runs will leave them untouched)."
    )


@app.command("process-new")
def process_new(
    directory: Path = typer.Argument(..., help="Directory to check for newly added downloads."),
    apply: bool = typer.Option(False, "--apply/--dry-run", help="Actually move, rename, or tag newly added files."),
    mode: str | None = typer.Option(None, "--mode", help="Organization mode: folders, tags, or both."),
    grace_period: float | None = typer.Option(None, "--grace-period", min=0.0, help="Seconds after file mtime before processing (default 15)."),
    stabilize: float | None = typer.Option(None, "--stabilize", min=0.0, help="Seconds size and mtime must stay unchanged (default 2)."),
    threshold: float | None = typer.Option(None, "--threshold", min=0.0, max=1.0, help="Confidence threshold for auto-moving (default 0.75)."),
    move_review: bool | None = typer.Option(None, "--move-review", help="Move low-confidence files into Review/."),
    retry_review: bool = typer.Option(False, "--retry-review", help="Re-evaluate files previously held in review status."),
    notify: bool = typer.Option(False, "--notify/--no-notify", help="Send a macOS notification when files are organized."),
    model: str | None = typer.Option(None, "--model", help="Hugging Face MLX d1 model id."),
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
    json_output: bool = typer.Option(False, "--json", help="Emit machine-readable JSON output."),
) -> None:
    """Process only unseen downloads; exits fast without loading d1-2B if nothing changed."""
    target_dir = directory.expanduser().resolve()
    if not target_dir.is_dir():
        raise typer.BadParameter(f"Not a directory: {target_dir}")

    cfg = load_manager_config(
        config,
        mode=mode,
        model_id=model,
        confidence_threshold=threshold,
        grace_period_seconds=grace_period,
        stabilize_seconds=stabilize,
        move_review=move_review,
    )
    engine = D1MlxEngine(model_id=cfg.model_id)
    planner = DownloadsPlanner(engine=engine, config=cfg)
    ledger = Ledger(target_dir / DEFAULT_DB_NAME)

    result = process_new_downloads(
        target_dir,
        planner,
        ledger,
        cfg,
        apply=apply,
        notify=notify,
        auto_baseline=True,
        retry_review=retry_review,
    )

    if json_output:
        payload = {
            "status": result["status"],
            "moved_count": result["moved_count"],
            "review_count": result["review_count"],
            "baselined_count": result.get("baselined_count"),
            "items": [
                {
                    "status": out.get("status"),
                    "op_id": out.get("op_id"),
                    **dec.to_dict(),
                }
                for dec, out in zip(result["decisions"], result["outcomes"])
            ],
        }
        typer.echo(json.dumps(payload, indent=2))
        return

    status = result["status"]
    if status == "baselined":
        console.print(
            f"baselined: snapshotted {result['baselined_count']} existing file(s) in {target_dir}."
        )
        return
    if status in {"no_changes", "locked_busy"}:
        console.print(f"[dim]{status}[/dim]")
        return

    _render_decisions_table(
        target_dir, result["decisions"], result["outcomes"], applied=apply
    )


@agent_app.command("install")
def agent_install(
    directory: Path = typer.Argument(Path("~/Downloads"), help="Directory to watch on-demand via launchd WatchPaths."),
    apply: bool = typer.Option(False, "--apply/--dry-run", help="Move/tag files automatically (defaults to --dry-run)."),
    mode: str | None = typer.Option(None, "--mode", help="Organization mode: folders, tags, or both."),
    grace_period: float | None = typer.Option(None, "--grace-period", min=0.0, help="Seconds after download completes before processing (default 15)."),
    threshold: float | None = typer.Option(None, "--threshold", min=0.0, max=1.0, help="Confidence threshold for auto-moving (default 0.75)."),
    move_review: bool | None = typer.Option(None, "--move-review", help="Move low-confidence files into Review/."),
    notify: bool = typer.Option(True, "--notify/--no-notify", help="Send macOS notifications on moved/tagged files."),
    model: str | None = typer.Option(None, "--model", help="Hugging Face MLX d1 model id."),
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
    label: str = typer.Option(DEFAULT_AGENT_LABEL, "--label", help="LaunchAgent label."),
) -> None:
    """Baseline existing files and install a launchd WatchPaths agent."""
    info = install_launchagent(
        directory,
        label=label,
        apply=apply,
        mode=mode,
        grace_period=grace_period,
        threshold=threshold,
        move_review=move_review,
        notify=notify,
        model_id=model,
        config_path=config,
    )
    mode = "APPLY" if apply else "DRY RUN"
    console.print(f"Installed LaunchAgent [cyan]{info['label']}[/cyan] ({mode})")
    console.print(f"  Watch directory: {info['watch_dir']}")
    console.print(f"  Baselined files: {info['baselined_count']} (left untouched)")
    console.print(f"  Plist path:      {info['plist_path']}")
    console.print(f"  Log path:        {info['log_path']}")
    console.print(f"  Loaded:          {'yes' if info['loaded'] else 'no'}")
    if info["launchctl_output"]:
        console.print(f"  launchctl:       {info['launchctl_output']}")
    console.print(
        "\n[dim]Note: If macOS prompts for Downloads folder access on first background run, "
        "allow it in System Settings -> Privacy & Security -> Files & Folders.[/dim]"
    )


@agent_app.command("uninstall")
def agent_uninstall(
    label: str = typer.Option(DEFAULT_AGENT_LABEL, "--label", help="LaunchAgent label."),
) -> None:
    """Unload and remove the LaunchAgent plist."""
    info = uninstall_launchagent(label=label)
    console.print(
        f"Uninstalled [cyan]{info['label']}[/cyan] "
        f"(plist removed: {'yes' if info['removed'] else 'not found'})"
    )
    if info["launchctl_output"]:
        console.print(f"  launchctl: {info['launchctl_output']}")


@agent_app.command("status")
def agent_status(
    directory: Path | None = typer.Argument(None, help="Optional watched directory to inspect ledger counts."),
    label: str = typer.Option(DEFAULT_AGENT_LABEL, "--label", help="LaunchAgent label."),
) -> None:
    """Show LaunchAgent registration status, seen-file counts, and recent logs."""
    info = get_launchagent_status(label=label, watch_dir=directory)
    console.print(f"LaunchAgent [cyan]{info['label']}[/cyan]")
    console.print(f"  Plist exists:   {'yes' if info['plist_exists'] else 'no'} ({info['plist_path']})")
    console.print(f"  Loaded:         {'yes' if info['loaded'] else 'no'}")
    console.print(f"  WatchPaths:     {info['watch_paths'] or 'none'}")
    console.print(f"  Baselined:      {'yes' if info['baseline_initialized'] else 'no'}")
    console.print(f"  Seen counts:    {info['seen_counts'] or '{}'}")
    console.print(f"  Log path:       {info['log_path']}")
    if info["recent_logs"]:
        console.print("\nRecent logs:")
        for line in info["recent_logs"]:
            console.print(f"  [dim]{line}[/dim]")


@agent_app.command("logs")
def agent_logs(
    lines: int = typer.Option(30, "--lines", min=1, help="Number of trailing log lines to print."),
    log_path: Path = typer.Option(DEFAULT_LOG_PATH, "--log-path", help="Path to LaunchAgent log file."),
) -> None:
    """Print recent output from the background LaunchAgent log."""
    if not log_path.exists():
        console.print(f"[dim]No log file yet at {log_path}[/dim]")
        return
    tail = log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-lines:]
    for line in tail:
        typer.echo(line)


@taxonomy_app.command("show")
def taxonomy_show(
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
) -> None:
    """Display the active folder taxonomy and descriptions."""
    cfg = load_manager_config(config)
    table = Table(title=f"Folder Taxonomy ({len(cfg.folders)} categories)")
    table.add_column("ID", style="cyan")
    table.add_column("Folder Name", style="green")
    table.add_column("Renaming", style="magenta")
    table.add_column("Description", overflow="fold")
    for folder in cfg.folders:
        rename_label = "if ambiguous" if folder.allow_rename else "keep original"
        table.add_row(folder.id, folder.dir_name, rename_label, folder.description)
    console.print(table)


@taxonomy_app.command("init")
def taxonomy_init(
    path: Path = typer.Option(DEFAULT_CONFIG_PATH, "--path", help="Destination TOML path."),
    force: bool = typer.Option(False, "--force", help="Overwrite existing config file."),
) -> None:
    """Write a starter folders.toml configuration file you can customize."""
    dest = path.expanduser().resolve()
    if dest.exists() and not force:
        raise typer.BadParameter(
            f"Config already exists at {dest} (pass --force to overwrite)."
        )
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(render_default_config_toml(), encoding="utf-8")
    console.print(f"Wrote starter taxonomy config to [cyan]{dest}[/cyan].")


@tags_app.command("list")
def tags_list(
    directory: Path = typer.Argument(..., help="Directory whose files' macOS Finder Tags to inspect."),
) -> None:
    """List files in directory along with their macOS Finder Tags."""
    target_dir = directory.expanduser().resolve()
    if not target_dir.is_dir():
        raise typer.BadParameter(f"Not a directory: {target_dir}")

    cfg = load_manager_config()
    files = _list_candidates(target_dir, cfg)
    table = Table(title=f"Finder Tags ({target_dir})")
    table.add_column("File", style="cyan", overflow="fold")
    table.add_column("Finder Tags", style="blue", overflow="fold")
    for path in files:
        tags = read_finder_tags(path)
        table.add_row(path.name, ", ".join(tags) if tags else "[dim]-[/dim]")
    console.print(table)


@tags_app.command("smart-folders")
def tags_smart_folders(
    directory: Path = typer.Argument(Path("~/Downloads"), help="Directory scope for Spotlight Smart Folders."),
    output_dir: Path = typer.Option(DEFAULT_SAVED_SEARCHES_DIR, "--output-dir", help="Where to write .savedSearch files."),
    prefix: str = typer.Option("Downloads - ", "--prefix", help="Filename prefix for generated Smart Folders."),
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
) -> None:
    """Generate Finder Smart Folders (.savedSearch) for every taxonomy label."""
    target_dir = directory.expanduser().resolve()
    if not target_dir.is_dir():
        raise typer.BadParameter(f"Not a directory: {target_dir}")

    cfg = load_manager_config(config)
    written = create_smart_folders(
        target_dir,
        cfg.folders,
        include_sensitive=cfg.tag_sensitive,
        output_dir=output_dir,
        prefix=prefix,
    )
    console.print(
        f"Created [bold]{len(written)}[/bold] Smart Folder(s) in [cyan]{output_dir.expanduser().resolve()}[/cyan] scoped to [cyan]{target_dir}[/cyan]."
    )
    console.print(
        "[dim]Tip: Drag any .savedSearch into Finder's Favorites sidebar (or pin Tags in Finder Settings -> Tags) "
        "so NSOpenPanel can filter by them automatically.[/dim]"
    )


@tags_app.command("find")
def tags_find(
    directory: Path = typer.Argument(..., help="Directory to search."),
    label: str = typer.Argument(..., help="Label / Finder Tag name to match."),
    limit: int = typer.Option(20, "--limit", min=1, help="Max files to return."),
) -> None:
    """Find files matching a given Finder Tag or managed subfolder."""
    target_dir = directory.expanduser().resolve()
    if not target_dir.is_dir():
        raise typer.BadParameter(f"Not a directory: {target_dir}")

    matches = find_matching_files(target_dir, [label], limit=limit)
    if not matches:
        console.print(f"[dim]No matching files found for '{label}' in {target_dir}[/dim]")
        return

    table = Table(title=f"Matches for '{label}' ({target_dir})")
    table.add_column("File", style="cyan", overflow="fold")
    table.add_column("Tags", style="blue")
    table.add_column("Path", style="dim", overflow="fold")
    for m in matches:
        table.add_row(m.name, ", ".join(m.tags) if m.tags else "-", m.path)
    console.print(table)


@app.command("init")
def init_cmd(
    directory: Path = typer.Argument(Path("~/Downloads"), help="Downloads folder to configure."),
    config: Path = typer.Option(DEFAULT_CONFIG_PATH, "--config", help="Where to save folders.toml."),
    non_interactive: bool = typer.Option(False, "--non-interactive", help="Save config non-interactively using flags."),
    mode: str = typer.Option("both", "--mode", help="Organization mode for --non-interactive ('folders', 'tags', 'both')."),
    rename_preset: str = typer.Option("docs_and_images", "--rename-preset", help="Rename preset for --non-interactive ('docs_and_images', 'none', 'all', 'custom')."),
    rename_ids: str = typer.Option("", "--rename-ids", help="Comma-separated folder IDs/numbers when --rename-preset custom."),
) -> None:
    """Interactive onboarding to pick organization mode and which file types may be renamed."""
    if non_interactive:
        base_cfg = ManagerConfig()
        custom_ids = (
            parse_toggle_selection(rename_ids, base_cfg.folders)
            if rename_preset == "custom"
            else None
        )
        cfg = build_config_from_onboarding(
            mode=mode,
            rename_preset=rename_preset,
            custom_rename_ids=custom_ids,
            base_config=base_cfg,
        )
        dest = config.expanduser().resolve()
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(render_default_config_toml(cfg), encoding="utf-8")
        enabled = [f.id for f in cfg.folders if f.allow_rename]
        console.print(f"Saved config to [cyan]{dest}[/cyan] (mode={cfg.mode}, rename={enabled}).")
        return

    run_interactive_onboarding(
        target_dir=directory,
        config_path=config,
        console=console,
    )


@app.command("predict-upload")
def predict_upload_cmd(
    directory: Path = typer.Option(Path("~/Downloads"), "--dir", help="Watched downloads directory."),
    button: str = typer.Option("", "--button", help="Clicked button label (e.g. 'Upload Resume')."),
    window: str = typer.Option("", "--window", help="Frontmost window title."),
    page_url: str = typer.Option("", "--url", help="Current browser tab URL if available."),
    app_name: str = typer.Option("", "--app", help="Frontmost application name."),
    nearby: str = typer.Option("", "--nearby", help="Nearby form/label text."),
    ext: list[str] = typer.Option([], "--ext", help="Allowed file extension filter (repeatable, e.g. --ext .pdf)."),
    fast_only: bool = typer.Option(False, "--fast-only", help="Use Tier 0 deterministic rules only without loading d1-2B."),
    limit: int = typer.Option(8, "--limit", min=1, help="Maximum matching files to return."),
    config: Path | None = typer.Option(None, "--config", help="Optional path to folders.toml config file."),
    json_output: bool = typer.Option(False, "--json", help="Emit JSON output."),
) -> None:
    """Predict which labels/files the user wants to upload from button & window context."""
    target_dir = directory.expanduser().resolve()
    cfg = load_manager_config(config)
    ctx = UploadContext(
        button_label=button,
        window_title=window,
        page_url=page_url,
        app_name=app_name,
        nearby_text=nearby,
        allowed_extensions=list(ext),
    )
    pred = predict_upload(
        ctx,
        target_dir,
        cfg,
        use_model=not fast_only,
        limit=limit,
    )
    if json_output:
        typer.echo(json.dumps(pred.to_dict(), indent=2))
        return

    console.print(
        f"Predicted labels: [blue]{', '.join(pred.tags) or 'none'}[/blue] "
        f"(source={pred.source}, conf={pred.confidence:.2f}, {pred.latency_ms:.0f}ms)"
    )
    if pred.matched_files:
        table = Table(title="Top Matching Files")
        table.add_column("Name", style="cyan", overflow="fold")
        table.add_column("Tags", style="blue")
        table.add_column("Path", style="dim", overflow="fold")
        for m in pred.matched_files:
            table.add_row(m.name, ", ".join(m.tags) if m.tags else "-", m.path)
        console.print(table)
    else:
        console.print("[dim]No matching files found.[/dim]")


@picker_app.command("build")
def picker_build(
    app_bundle: Path = typer.Option(DEFAULT_PICKER_APP, "--app-bundle", help="Destination .app bundle path."),
) -> None:
    """Compile and ad-hoc sign UploadPickerHelper.app for macOS Accessibility."""
    exec_path = build_picker_app_bundle(app_bundle=app_bundle)
    console.print(f"Built signed bundle [cyan]{app_bundle.expanduser().resolve()}[/cyan]")
    console.print(f"  Executable: {exec_path}")


@picker_app.command("grant")
def picker_grant(
    app_bundle: Path = typer.Option(DEFAULT_PICKER_APP, "--app-bundle", help="Path to UploadPickerHelper.app."),
) -> None:
    """Build UploadPickerHelper.app, trigger the macOS Accessibility prompt, and open System Settings."""
    info = request_picker_accessibility(app_bundle=app_bundle)
    trusted = info["accessibility_trusted"]
    console.print(f"App bundle:    [cyan]{info['app_bundle']}[/cyan]")
    console.print(f"Bundle ID:     {info['bundle_id'] or 'com.downloads-manager.UploadPickerHelper'}")
    console.print(f"Accessibility: {'[green]Granted[/green]' if trusted else '[yellow]Not yet granted[/yellow]'}")
    if not trusted:
        console.print(
            "\nIn [bold]System Settings -> Privacy & Security -> Accessibility[/bold]:\n"
            f"  1. Enable [cyan]UploadPickerHelper[/cyan] (or click '+' and select [cyan]{info['app_bundle']}[/cyan]).\n"
            "  2. Verify with [bold]uv run dm picker status[/bold]."
        )


@picker_app.command("status")
def picker_status(
    label: str = typer.Option(PICKER_AGENT_LABEL, "--label", help="LaunchAgent label."),
    app_bundle: Path = typer.Option(DEFAULT_PICKER_APP, "--app-bundle", help="Path to UploadPickerHelper.app."),
) -> None:
    """Check UploadPickerHelper.app build, live Accessibility trust, LaunchAgent, and Smart Folders."""
    info = get_picker_status(label=label, app_bundle=app_bundle)
    console.print(f"Upload Picker Helper ([cyan]{info['label']}[/cyan])")
    console.print(f"  App bundle:     {'yes' if info['app_built'] else 'no'} ({info['app_bundle']})")
    console.print(f"  Accessibility:  {'[green]Granted[/green]' if info['accessibility_trusted'] else '[yellow]Not Granted[/yellow]'}")
    console.print(f"  LaunchAgent:    {'yes' if info['loaded'] else 'no'} ({info['plist_path']})")
    console.print(f"  Smart Folders:  {info['smart_folder_count']} in ~/Library/Saved Searches")
    console.print(f"  Log path:       {info['log_path']}")
    if not info["accessibility_trusted"]:
        console.print("\n[dim]Run `uv run dm picker grant` to open macOS Accessibility settings.[/dim]")
    if info["recent_logs"]:
        console.print("\nRecent logs:")
        for line in info["recent_logs"]:
            console.print(f"  [dim]{line}[/dim]")


@picker_app.command("run")
def picker_run(
    directory: Path = typer.Argument(Path("~/Downloads"), help="Watched downloads directory."),
    auto_filter: bool = typer.Option(True, "--auto-filter/--no-auto-filter", help="Automatically select matching sidebar label/Smart Folder in NSOpenPanel."),
    auto_search: bool = typer.Option(True, "--auto-search/--no-auto-search", help="Fallback to NSOpenPanel search bar 'tag:<Label>' if sidebar label is not pinned."),
    fast_only: bool = typer.Option(False, "--fast-only", help="Use Tier 0 rules only for instant upload prediction."),
    menubar: bool = typer.Option(False, "--menubar/--no-menubar", help="Show an optional menubar icon (hidden by default)."),
    app_bundle: Path = typer.Option(DEFAULT_PICKER_APP, "--app-bundle", help="Path to UploadPickerHelper.app."),
) -> None:
    """Build (if needed) and launch the native macOS UploadPickerHelper.app background helper."""
    bundle_dir = app_bundle.expanduser().resolve()
    exec_path = bundle_dir / "Contents" / "MacOS" / "UploadPickerHelper"
    if not exec_path.exists():
        exec_path = build_picker_app_bundle(app_bundle=bundle_dir)
    dm_exec = resolve_dm_executable()
    target_dir = directory.expanduser().resolve()
    cmd = [
        str(exec_path),
        "--dir",
        str(target_dir),
        "--dm",
        str(dm_exec),
        "--auto-filter" if auto_filter else "--no-auto-filter",
        "--auto-search" if auto_search else "--no-auto-search",
    ]
    if menubar:
        cmd.append("--menubar")
    if fast_only:
        cmd.append("--fast-only")
    console.print(f"Launching [cyan]{exec_path}[/cyan] for [cyan]{target_dir}[/cyan] (Ctrl+C to quit)…")
    subprocess.run(cmd, check=False)


@picker_app.command("install")
def picker_install(
    directory: Path = typer.Argument(Path("~/Downloads"), help="Watched downloads directory."),
    auto_filter: bool = typer.Option(True, "--auto-filter/--no-auto-filter", help="Auto-select matching sidebar label in NSOpenPanel."),
    auto_search: bool = typer.Option(True, "--auto-search/--no-auto-search", help="Fallback to search bar 'tag:<Label>' if sidebar label is missing."),
    fast_only: bool = typer.Option(False, "--fast-only", help="Use Tier 0 rules only."),
    menubar: bool = typer.Option(False, "--menubar/--no-menubar", help="Show an optional menubar icon (hidden by default)."),
    app_bundle: Path = typer.Option(DEFAULT_PICKER_APP, "--app-bundle", help="Path to UploadPickerHelper.app."),
    label: str = typer.Option(PICKER_AGENT_LABEL, "--label", help="LaunchAgent label."),
) -> None:
    """Build signed UploadPickerHelper.app and register it as a macOS login LaunchAgent."""
    info = install_picker_agent(
        directory,
        label=label,
        app_bundle=app_bundle,
        auto_filter=auto_filter,
        auto_search=auto_search,
        fast_only=fast_only,
        menubar=menubar,
    )
    console.print(f"Installed picker LaunchAgent [cyan]{info['label']}[/cyan]")
    console.print(f"  App bundle:    {info['app_bundle']}")
    console.print(f"  Signing ID:    {info.get('signing_identity', '-')}")
    console.print(f"  Plist path:    {info['plist_path']}")
    console.print(f"  Log path:      {info['log_path']}")
    console.print(f"  Loaded:        {'yes' if info['loaded'] else 'no'}")
    console.print(f"  Accessibility: {'[green]Granted[/green]' if info['accessibility_trusted'] else '[yellow]Not Granted[/yellow]'}")
    if not info["accessibility_trusted"]:
        console.print(
            "\n[dim]Next step: run `uv run dm picker grant` to enable UploadPickerHelper in "
            "System Settings -> Privacy & Security -> Accessibility.[/dim]"
        )


@picker_app.command("uninstall")
def picker_uninstall(
    label: str = typer.Option(PICKER_AGENT_LABEL, "--label", help="LaunchAgent label."),
) -> None:
    """Unload and remove the UploadPickerHelper LaunchAgent."""
    info = uninstall_picker_agent(label=label)
    console.print(
        f"Uninstalled [cyan]{info['label']}[/cyan] "
        f"(plist removed: {'yes' if info['removed'] else 'not found'})"
    )
