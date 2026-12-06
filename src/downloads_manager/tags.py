"""macOS Finder Tags (xattr) and Spotlight Smart Folder (.savedSearch) support."""

from __future__ import annotations

import ctypes
import errno
import os
import plistlib
import sys
from collections.abc import Mapping
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from downloads_manager.config import FolderSpec


USER_TAGS_XATTR = "com.apple.metadata:_kMDItemUserTags"
DEFAULT_SAVED_SEARCHES_DIR = Path.home() / "Library" / "Saved Searches"

TAG_COLOR_INDEX: dict[str, int] = {
    "none": 0,
    "gray": 1,
    "grey": 1,
    "green": 2,
    "purple": 3,
    "blue": 4,
    "yellow": 5,
    "red": 6,
    "orange": 7,
}

_ENOATTR = getattr(errno, "ENOATTR", 93)


def _load_darwin_libc() -> ctypes.CDLL | None:
    if sys.platform != "darwin":
        return None
    try:
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    except OSError:
        return None

    libc.getxattr.argtypes = [
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_uint32,
        ctypes.c_int,
    ]
    libc.getxattr.restype = ctypes.c_ssize_t

    libc.setxattr.argtypes = [
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_uint32,
        ctypes.c_int,
    ]
    libc.setxattr.restype = ctypes.c_int

    libc.removexattr.argtypes = [
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_int,
    ]
    libc.removexattr.restype = ctypes.c_int
    return libc


_LIBC = _load_darwin_libc()


def get_xattr(path: Path, name: str) -> bytes | None:
    """Read a macOS extended attribute, returning None if absent or unsupported."""
    if _LIBC is None:
        os_getxattr = getattr(os, "getxattr", None)
        if os_getxattr is None:
            return None
        try:
            return bytes(os_getxattr(path, name))
        except OSError:
            return None

    path_b = os.fsencode(path)
    name_b = name.encode("utf-8")

    ctypes.set_errno(0)
    size = _LIBC.getxattr(path_b, name_b, None, 0, 0, 0)
    if size < 0:
        err = ctypes.get_errno()
        if err in (_ENOATTR, errno.ENOENT, errno.ENOTSUP):
            return None
        raise OSError(err, os.strerror(err), str(path))

    if size == 0:
        return b""

    buf = ctypes.create_string_buffer(size)
    ctypes.set_errno(0)
    read_size = _LIBC.getxattr(path_b, name_b, buf, size, 0, 0)
    if read_size < 0:
        err = ctypes.get_errno()
        if err in (_ENOATTR, errno.ENOENT, errno.ENOTSUP):
            return None
        raise OSError(err, os.strerror(err), str(path))
    return buf.raw[:read_size]


def set_xattr(path: Path, name: str, value: bytes) -> None:
    """Write a macOS extended attribute."""
    if _LIBC is None:
        os_setxattr = getattr(os, "setxattr", None)
        if os_setxattr is None:
            raise OSError(errno.ENOTSUP, "Extended attributes are not supported on this platform")
        os_setxattr(path, name, value)
        return

    path_b = os.fsencode(path)
    name_b = name.encode("utf-8")
    buf = ctypes.create_string_buffer(value, len(value)) if value else None
    ctypes.set_errno(0)
    rc = _LIBC.setxattr(path_b, name_b, buf, len(value), 0, 0)
    if rc != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(path))


def remove_xattr(path: Path, name: str) -> None:
    """Remove a macOS extended attribute, ignoring missing-attribute errors."""
    if _LIBC is None:
        os_removexattr = getattr(os, "removexattr", None)
        if os_removexattr is None:
            return
        try:
            os_removexattr(path, name)
        except OSError as exc:
            if exc.errno not in (_ENOATTR, errno.ENOENT):
                raise
        return

    path_b = os.fsencode(path)
    name_b = name.encode("utf-8")
    ctypes.set_errno(0)
    rc = _LIBC.removexattr(path_b, name_b, 0)
    if rc != 0:
        err = ctypes.get_errno()
        if err not in (_ENOATTR, errno.ENOENT, errno.ENOTSUP):
            raise OSError(err, os.strerror(err), str(path))


def strip_tag_color(raw_tag: str) -> str:
    """Strip macOS Finder color suffix ('\\n<0-7>') from a raw tag entry."""
    if "\n" in raw_tag:
        name, _, suffix = raw_tag.rpartition("\n")
        if suffix.isdigit():
            return name
    return raw_tag


def _resolve_color_index(color: str | int | None) -> int:
    if isinstance(color, int):
        return color if 0 <= color <= 7 else 0
    if isinstance(color, str):
        return TAG_COLOR_INDEX.get(color.strip().lower(), 0)
    return 0


def read_raw_finder_tags(path: Path) -> list[str]:
    """Read raw Finder tag plist entries (including color suffixes) from path."""
    raw = get_xattr(path, USER_TAGS_XATTR)
    if not raw:
        return []
    try:
        parsed = plistlib.loads(raw)
    except (plistlib.InvalidFileException, ValueError):
        return []
    if not isinstance(parsed, list):
        return []
    return [str(item) for item in parsed if isinstance(item, str) and item]


def read_finder_tags(path: Path) -> list[str]:
    """Read display Finder tag names (without color suffix) from path."""
    return [strip_tag_color(entry) for entry in read_raw_finder_tags(path)]


def write_finder_tags(
    path: Path,
    tags: list[str],
    *,
    colors: Mapping[str, str | int] | None = None,
    merge: bool = True,
) -> list[str]:
    """Write macOS Finder tags to path and return the resulting display tag list."""
    existing_raw = read_raw_finder_tags(path) if merge else []
    combined_raw: list[str] = []
    seen_lower: set[str] = set()

    for entry in existing_raw:
        display = strip_tag_color(entry).strip()
        if display and display.lower() not in seen_lower:
            seen_lower.add(display.lower())
            combined_raw.append(entry)

    color_lookup = {k.lower(): v for k, v in (colors or {}).items()}
    for tag in tags:
        clean = str(tag).strip()
        if not clean or clean.lower() in seen_lower:
            continue
        seen_lower.add(clean.lower())
        color_idx = _resolve_color_index(
            (colors or {}).get(clean) or color_lookup.get(clean.lower())
        )
        combined_raw.append(f"{clean}\n{color_idx}" if color_idx > 0 else clean)

    if not combined_raw:
        remove_xattr(path, USER_TAGS_XATTR)
        return []

    payload = plistlib.dumps(combined_raw, fmt=plistlib.FMT_BINARY)
    set_xattr(path, USER_TAGS_XATTR, payload)
    return [strip_tag_color(entry) for entry in combined_raw]


def restore_raw_finder_tags(path: Path, raw_tags: list[str] | None) -> None:
    """Restore exact prior raw Finder tag entries (or remove xattr if empty/None)."""
    if not raw_tags:
        remove_xattr(path, USER_TAGS_XATTR)
        return
    payload = plistlib.dumps(list(raw_tags), fmt=plistlib.FMT_BINARY)
    set_xattr(path, USER_TAGS_XATTR, payload)


def build_saved_search_plist(tag_name: str, scope_dir: Path) -> dict[str, Any]:
    """Build a macOS Finder Smart Folder (.savedSearch) XML plist filtering by Finder tag."""
    resolved_scope = str(scope_dir.expanduser().resolve())
    escaped_tag = tag_name.replace("\\", "\\\\").replace('"', '\\"')
    raw_query = f'(kMDItemUserTags = "{escaped_tag}"cd)'
    return {
        "CompatibleVersion": 1,
        "RawQuery": raw_query,
        "RawQueryDict": {
            "FinderFilesOnly": True,
            "RawQuery": raw_query,
            "SearchScopes": [resolved_scope],
            "UserFilesOnly": True,
        },
        "SearchCriteria": {
            "CurrentFolderPath": [resolved_scope],
            "FXCriteriaSlices": [],
            "FXScope": 1396925814,
            "FXScopeArrayOfPaths": [resolved_scope],
        },
    }


def create_smart_folders(
    scope_dir: Path,
    folders: tuple[FolderSpec, ...],
    *,
    include_sensitive: bool = True,
    output_dir: Path = DEFAULT_SAVED_SEARCHES_DIR,
    prefix: str = "Downloads - ",
) -> list[Path]:
    """Write .savedSearch Smart Folders scoped to scope_dir for each taxonomy label."""
    out_dir = output_dir.expanduser().resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    resolved_scope = scope_dir.expanduser().resolve()

    label_names: list[str] = []
    seen: set[str] = set()
    for folder in folders:
        if folder.id == "other":
            continue
        if folder.dir_name.lower() not in seen:
            seen.add(folder.dir_name.lower())
            label_names.append(folder.dir_name)

    if include_sensitive and "sensitive" not in seen:
        label_names.append("Sensitive")

    written: list[Path] = []
    for label in label_names:
        safe_name = label.replace("/", "-")
        target = out_dir / f"{prefix}{safe_name}.savedSearch"
        plist_dict = build_saved_search_plist(label, resolved_scope)
        target.write_bytes(plistlib.dumps(plist_dict, fmt=plistlib.FMT_XML, sort_keys=False))
        written.append(target)
    return written
