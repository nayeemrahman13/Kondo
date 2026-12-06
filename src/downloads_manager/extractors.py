"""Signal extraction from downloaded files (metadata, xattrs, PDF/DOCX/ZIP/EXIF/thumbnails)."""

from __future__ import annotations

import logging
import mimetypes
import plistlib
import xml.etree.ElementTree as ET
import zipfile
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import pymupdf
from PIL import ExifTags, Image

try:
    from pillow_heif import register_heif_opener

    register_heif_opener()
except ImportError:
    pass

from downloads_manager.config import (
    ARCHIVE_EXTENSIONS,
    EBOOK_EXTENSIONS,
    IMAGE_EXTENSIONS,
    MEDIA_EXTENSIONS,
    PROVISION_EXTENSIONS,
    TEXT_EXTENSIONS,
    ManagerConfig,
)
from downloads_manager.tags import get_xattr

logger = logging.getLogger(__name__)
_EXIF_TAG_MAP = {tag_id: name for tag_id, name in ExifTags.TAGS.items()}


@dataclass
class FileSignals:
    """Compact structured and visual signals extracted from a downloaded file."""

    path: Path
    filename: str
    stem: str
    extension: str
    size_bytes: int
    mime_type: str
    created_date: str
    modified_date: str
    source_urls: list[str] = field(default_factory=list)
    source_domain: str | None = None
    is_screen_capture: bool = False
    exif: dict[str, Any] = field(default_factory=dict)
    text_preview: str = ""
    zip_entries: list[str] = field(default_factory=list)
    media_images: list[Image.Image] = field(default_factory=list)
    extraction_notes: list[str] = field(default_factory=list)

    def to_state_text(self) -> str:
        """Render signals as clean unescaped plain text for d1-2B."""
        lines: list[str] = [
            "File Metadata",
            f"Filename: {self.filename}",
            f"Extension: {self.extension or '(none)'}",
            f"MIME Type: {self.mime_type}",
            f"Size Bytes: {self.size_bytes}",
            f"Created Date: {self.created_date}",
            f"Modified Date: {self.modified_date}",
        ]
        if self.source_domain:
            lines.append(f"Source Domain: {self.source_domain}")
        if self.source_urls:
            lines.append(f"Source URL: {self.source_urls[0]}")
        if self.is_screen_capture:
            lines.append("macOS Screen Capture: true")
        if self.exif:
            exif_parts = [f"{k}={v}" for k, v in self.exif.items() if v is not None]
            if exif_parts:
                lines.append("EXIF: " + ", ".join(exif_parts))
        if self.zip_entries:
            lines.append("Archive Entries: " + ", ".join(self.zip_entries))
        if self.extraction_notes:
            lines.append("Notes: " + "; ".join(self.extraction_notes))
        if self.text_preview:
            lines.append("")
            lines.append("Content:")
            lines.append(self.text_preview)
        return "\n".join(lines)


def _sniff_mime(path: Path) -> str:
    """Detect MIME type from magic bytes first, falling back to extension."""
    try:
        with path.open("rb") as f:
            head = f.read(32)
    except OSError:
        head = b""

    if head.startswith(b"%PDF-"):
        return "application/pdf"
    if head.startswith(b"bplist00"):
        return "application/x-apple-binary-plist"
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if head.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if head.startswith((b"GIF87a", b"GIF89a")):
        return "image/gif"
    if len(head) >= 12 and head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "image/webp"
    if len(head) >= 12 and head[:4] == b"RIFF" and head[8:12] == b"WAVE":
        return "audio/wav"
    if head.startswith(b"ID3") or (len(head) >= 2 and head[0] == 0xFF and (head[1] & 0xE0) == 0xE0):
        return "audio/mpeg"
    if len(head) >= 12 and head[4:8] == b"ftyp":
        brand = head[8:12]
        if brand in (b"heic", b"heix", b"hevc", b"mif1", b"msf1"):
            return "image/heic"
        if brand in (b"M4A ", b"M4B "):
            return "audio/mp4"
        if brand in (b"qt  ",):
            return "video/quicktime"
        if brand in (b"isom", b"mp41", b"mp42", b"avc1", b"iso2"):
            return "video/mp4"
    if head.startswith(b"PK\x03\x04"):
        ext = path.suffix.lower()
        if ext == ".docx":
            return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        if ext == ".epub":
            return "application/epub+zip"
        return "application/zip"

    guessed, _ = mimetypes.guess_type(path.name)
    return guessed or "application/octet-stream"


def _read_macos_xattrs(path: Path) -> tuple[list[str], str | None, bool]:
    """Read macOS download provenance and screenshot xattrs if present."""
    urls: list[str] = []
    domain: str | None = None
    is_screen_capture = False

    try:
        raw = get_xattr(path, "com.apple.metadata:kMDItemWhereFroms")
        if raw:
            parsed = plistlib.loads(raw)
            if isinstance(parsed, list):
                urls = [str(u) for u in parsed if isinstance(u, str) and u]
                if urls:
                    netloc = urlparse(urls[0]).netloc
                    domain = netloc or None
    except (OSError, plistlib.InvalidFileException, ValueError):
        pass

    try:
        raw_sc = get_xattr(path, "com.apple.metadata:kMDItemIsScreenCapture")
        if raw_sc:
            parsed_sc = plistlib.loads(raw_sc)
            is_screen_capture = bool(parsed_sc)
    except (OSError, plistlib.InvalidFileException, ValueError):
        pass

    return urls, domain, is_screen_capture


def _normalize_exif_date(raw: Any) -> str | None:
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip()
    if len(cleaned) >= 10 and cleaned[4] == ":" and cleaned[7] == ":":
        return f"{cleaned[:4]}-{cleaned[5:7]}-{cleaned[8:10]}"
    if len(cleaned) >= 10 and cleaned[4] == "-" and cleaned[7] == "-":
        return cleaned[:10]
    return None


def _downscale_image(img: Image.Image, max_edge: int) -> Image.Image:
    rgb = img.convert("RGB")
    rgb.thumbnail((max_edge, max_edge), Image.Resampling.LANCZOS)
    return rgb


def _extract_pdf(
    path: Path, max_text_chars: int, max_image_edge: int
) -> tuple[str, list[Image.Image], list[str]]:
    text_parts: list[str] = []
    images: list[Image.Image] = []
    notes: list[str] = []

    try:
        with pymupdf.open(path) as doc:
            page_count = len(doc)
            for page_idx in range(min(2, page_count)):
                page = doc[page_idx]
                page_text = page.get_text("text").strip()
                if page_text:
                    text_parts.append(page_text)
            combined = "\n\n".join(text_parts).strip()
            non_ws_len = len("".join(combined.split()))
            if non_ws_len < 60 and page_count > 0:
                pix = doc[0].get_pixmap(dpi=150, alpha=False)
                pil_img = Image.frombytes("RGB", (pix.width, pix.height), pix.samples)
                images.append(_downscale_image(pil_img, max_image_edge))
                notes.append("Scanned or image-only PDF: rendered page 1 for vision analysis")
            return combined[:max_text_chars], images, notes
    except Exception as exc:  # noqa: BLE001
        notes.append(f"PDF extraction failed: {exc}")
        return "", images, notes


def _extract_image(
    path: Path, max_image_edge: int
) -> tuple[dict[str, Any], list[Image.Image], list[str]]:
    exif_info: dict[str, Any] = {}
    images: list[Image.Image] = []
    notes: list[str] = []
    try:
        with Image.open(path) as img:
            exif_info["width"] = img.width
            exif_info["height"] = img.height
            raw_exif = img.getexif()
            if raw_exif:
                named = {_EXIF_TAG_MAP.get(k, str(k)): v for k, v in raw_exif.items()}
                if "Make" in named:
                    exif_info["camera_make"] = str(named["Make"]).strip()
                if "Model" in named:
                    exif_info["camera_model"] = str(named["Model"]).strip()
                date_val = (
                    named.get("DateTimeOriginal")
                    or named.get("DateTimeDigitized")
                    or named.get("DateTime")
                )
                norm_date = _normalize_exif_date(date_val)
                if norm_date:
                    exif_info["date_taken"] = norm_date
                # Check standard ExifIFD sub-IFD for DateTimeOriginal and GPSInfo
                try:
                    exif_ifd = raw_exif.get_ifd(ExifTags.IFD.Exif)
                    if exif_ifd and "date_taken" not in exif_info:
                        sub_named = {
                            _EXIF_TAG_MAP.get(k, str(k)): v for k, v in exif_ifd.items()
                        }
                        norm_sub = _normalize_exif_date(
                            sub_named.get("DateTimeOriginal")
                            or sub_named.get("DateTimeDigitized")
                        )
                        if norm_sub:
                            exif_info["date_taken"] = norm_sub
                except (KeyError, ValueError, TypeError, OSError) as exc:
                    logger.debug("Failed reading Exif sub-IFD for %s: %s", path.name, exc)
                try:
                    gps_ifd = raw_exif.get_ifd(ExifTags.IFD.GPSInfo)
                    if gps_ifd:
                        exif_info["has_gps"] = True
                except (KeyError, ValueError, TypeError, OSError) as exc:
                    logger.debug("Failed reading GPS sub-IFD for %s: %s", path.name, exc)

            images.append(_downscale_image(img, max_image_edge))
    except Exception as exc:  # noqa: BLE001
        notes.append(f"Image extraction failed: {exc}")
    return exif_info, images, notes


def _extract_docx(path: Path, max_text_chars: int) -> tuple[str, list[str]]:
    notes: list[str] = []
    try:
        with zipfile.ZipFile(path) as zf:
            xml_bytes = zf.read("word/document.xml")
        root = ET.fromstring(xml_bytes)
        paragraphs: list[str] = []
        w_ns = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
        for para in root.iter(f"{w_ns}p"):
            texts = [node.text for node in para.iter(f"{w_ns}t") if node.text]
            if texts:
                paragraphs.append("".join(texts))
        return "\n".join(paragraphs)[:max_text_chars], notes
    except Exception as exc:  # noqa: BLE001
        notes.append(f"DOCX extraction failed: {exc}")
        return "", notes


def _extract_zip(path: Path) -> tuple[list[str], list[str]]:
    notes: list[str] = []
    try:
        with zipfile.ZipFile(path) as zf:
            return zf.namelist()[:40], notes
    except Exception as exc:  # noqa: BLE001
        notes.append(f"ZIP inspection failed: {exc}")
        return [], notes


def _format_plist_value(value: Any) -> str:
    if isinstance(value, (bytes, bytearray)):
        return f"<bytes len={len(value)}>"
    if isinstance(value, dict):
        keys = ", ".join(str(k) for k in list(value.keys())[:15])
        return f"{{{keys}}}"
    if isinstance(value, list):
        if len(value) > 8:
            preview = ", ".join(_format_plist_value(v) for v in value[:5])
            return f"[{preview}, ... ({len(value)} items)]"
        return "[" + ", ".join(_format_plist_value(v) for v in value) + "]"
    return str(value)


def _extract_plist(path: Path, max_text_chars: int) -> tuple[str, list[str]]:
    notes = ["Apple property list (.plist)"]
    try:
        with path.open("rb") as f:
            data = plistlib.load(f)
        if isinstance(data, dict):
            lines = [f"{k}: {_format_plist_value(v)}" for k, v in data.items()]
            return "\n".join(lines)[:max_text_chars], notes
        return _format_plist_value(data)[:max_text_chars], notes
    except Exception:  # noqa: BLE001
        return _extract_plain_text(path, max_text_chars)


def _extract_provisionprofile(path: Path, max_text_chars: int) -> tuple[str, list[str]]:
    notes = ["Apple provisioning profile"]
    try:
        raw = path.read_bytes()
        start = raw.find(b"<?xml")
        if start == -1:
            start = raw.find(b"<plist")
        end = raw.find(b"</plist>", start if start != -1 else 0)
        if start == -1 or end == -1:
            notes.append("Embedded plist not found")
            return "", notes
        plist_bytes = raw[start : end + len(b"</plist>")]
        data = plistlib.loads(plist_bytes)
        if not isinstance(data, dict):
            return "", notes
        lines: list[str] = []
        for key in (
            "Name",
            "AppIDName",
            "TeamName",
            "TeamIdentifier",
            "Platform",
            "ApplicationIdentifierPrefix",
            "CreationDate",
            "ExpirationDate",
            "UUID",
        ):
            if key in data:
                lines.append(f"{key}: {_format_plist_value(data[key])}")
        devices = data.get("ProvisionedDevices")
        if isinstance(devices, list):
            lines.append(f"ProvisionedDevices: {len(devices)} device(s)")
        return "\n".join(lines)[:max_text_chars], notes
    except Exception as exc:  # noqa: BLE001
        notes.append(f"Provisioning profile parse failed: {exc}")
        return "", notes


def _extract_epub(path: Path, max_text_chars: int) -> tuple[str, list[str]]:
    notes = ["Ebook (EPUB)"]
    try:
        with zipfile.ZipFile(path) as zf:
            opf_names = [n for n in zf.namelist() if n.lower().endswith(".opf")]
            if not opf_names:
                return "", notes
            opf_bytes = zf.read(opf_names[0])
        root = ET.fromstring(opf_bytes)
        dc_ns = "{http://purl.org/dc/elements/1.1/}"
        fields: list[str] = []
        for tag, label in (
            ("title", "Title"),
            ("creator", "Author"),
            ("publisher", "Publisher"),
            ("date", "Date"),
            ("language", "Language"),
        ):
            vals = [el.text.strip() for el in root.iter(f"{dc_ns}{tag}") if el.text and el.text.strip()]
            if vals:
                fields.append(f"{label}: {', '.join(vals)}")
        return "\n".join(fields)[:max_text_chars], notes
    except Exception as exc:  # noqa: BLE001
        notes.append(f"EPUB metadata extraction failed: {exc}")
        return "", notes


def _extract_plain_text(path: Path, max_text_chars: int) -> tuple[str, list[str]]:
    notes: list[str] = []
    try:
        with path.open("r", encoding="utf-8", errors="replace") as f:
            return f.read(max_text_chars).strip(), notes
    except Exception as exc:  # noqa: BLE001
        notes.append(f"Text extraction failed: {exc}")
        return "", notes


def extract_signals(path: Path, config: ManagerConfig | None = None) -> FileSignals:
    """Extract compact metadata, text preview, and visual thumbnails for a file."""
    cfg = config or ManagerConfig()
    stat = path.stat()
    ext = path.suffix.lower()
    mime = _sniff_mime(path)
    urls, domain, is_sc_attr = _read_macos_xattrs(path)

    created_ts = getattr(stat, "st_birthtime", stat.st_mtime)
    created_date = datetime.fromtimestamp(created_ts).strftime("%Y-%m-%d")
    modified_date = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d")

    name_lower = path.name.lower()
    is_screen_capture = is_sc_attr or (
        ext in IMAGE_EXTENSIONS
        and name_lower.startswith(("screen shot", "screenshot", "cleanshot"))
    )

    text_preview = ""
    zip_entries: list[str] = []
    media_images: list[Image.Image] = []
    exif_info: dict[str, Any] = {}
    notes: list[str] = []

    if mime == "application/pdf" or ext == ".pdf":
        text_preview, media_images, notes = _extract_pdf(
            path, cfg.max_text_chars, cfg.max_image_edge
        )
    elif mime.startswith("image/") or ext in IMAGE_EXTENSIONS:
        exif_info, media_images, notes = _extract_image(path, cfg.max_image_edge)
    elif ext in PROVISION_EXTENSIONS:
        text_preview, notes = _extract_provisionprofile(path, cfg.max_text_chars)
    elif ext == ".plist" or mime == "application/x-apple-binary-plist":
        text_preview, notes = _extract_plist(path, cfg.max_text_chars)
    elif (
        mime == "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        or ext == ".docx"
    ):
        text_preview, notes = _extract_docx(path, cfg.max_text_chars)
    elif mime == "application/epub+zip" or ext == ".epub":
        text_preview, notes = _extract_epub(path, cfg.max_text_chars)
    elif ext in EBOOK_EXTENSIONS:
        notes.append(f"Ebook file ({ext})")
    elif ext in MEDIA_EXTENSIONS or mime.startswith(("video/", "audio/")):
        kind = "Audio recording file" if (mime.startswith("audio/") or ext in {".m4a", ".mp3", ".wav", ".aac", ".flac"}) else "Video file"
        notes.append(kind)
    elif mime == "application/zip" or ext == ".zip":
        zip_entries, notes = _extract_zip(path)
    elif ext in TEXT_EXTENSIONS or mime.startswith("text/"):
        text_preview, notes = _extract_plain_text(path, cfg.max_text_chars)
    elif ext in ARCHIVE_EXTENSIONS:
        notes.append("Compressed archive")

    return FileSignals(
        path=path,
        filename=path.name,
        stem=path.stem,
        extension=ext,
        size_bytes=stat.st_size,
        mime_type=mime,
        created_date=created_date,
        modified_date=modified_date,
        source_urls=urls,
        source_domain=domain,
        is_screen_capture=is_screen_capture,
        exif=exif_info,
        text_preview=text_preview,
        zip_entries=zip_entries,
        media_images=media_images,
        extraction_notes=notes,
    )
