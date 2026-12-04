"""Synthetic sample downloads generator for safe local testing and demos."""

from __future__ import annotations

from pathlib import Path

import numpy as np
import pymupdf
from PIL import Image, ImageDraw, ImageFilter


def _write_pdf(path: Path, lines: list[tuple[str, int, bool]]) -> None:
    doc = pymupdf.open()
    page = doc.new_page(width=612, height=792)
    y = 64
    for text, size, bold in lines:
        fontname = "helv" if not bold else "hebo"
        page.insert_text((56, y), text, fontsize=size, fontname=fontname)
        y += size + 10
    doc.save(path)
    doc.close()


def _create_landscape_photo(path: Path) -> None:
    # Build a soft photographic landscape with sky gradient, distant haze, hills, and film grain
    w, h = 800, 600
    y_grad = np.linspace(0.0, 1.0, h)[:, None]
    sky_r = (65 + 115 * y_grad) * np.ones((1, w))
    sky_g = (135 + 75 * y_grad) * np.ones((1, w))
    sky_b = (225 + 25 * y_grad) * np.ones((1, w))
    arr = np.stack([sky_r, sky_g, sky_b], axis=-1).clip(0, 255).astype(np.uint8)
    img = Image.fromarray(arr, mode="RGB")

    draw = ImageDraw.Draw(img)
    # Soft sun glow
    draw.ellipse((585, 55, 705, 175), fill=(255, 240, 180))
    # Distant misty ridge and closer hills
    draw.polygon([(0, 410), (190, 275), (420, 390), (640, 250), (800, 380), (800, 600), (0, 600)], fill=(78, 112, 98))
    draw.polygon([(0, 445), (260, 340), (540, 420), (800, 330), (800, 600), (0, 600)], fill=(54, 108, 66))
    draw.rectangle((0, 445, 800, 600), fill=(48, 96, 56))
    img = img.filter(ImageFilter.GaussianBlur(radius=3.5))

    rng = np.random.default_rng(42)
    noisy = np.asarray(img, dtype=np.int16) + rng.integers(-6, 7, size=(h, w, 3), dtype=np.int16)
    img = Image.fromarray(noisy.clip(0, 255).astype(np.uint8), mode="RGB")

    exif = Image.Exif()
    exif[271] = "Apple"  # Make
    exif[272] = "iPhone 16 Pro"  # Model
    exif[36867] = "2026:11:15 16:20:00"  # DateTimeOriginal
    exif[306] = "2026:11:15 16:20:00"  # DateTime
    img.save(path, format="JPEG", exif=exif, quality=92)


def _create_terminal_screenshot(path: Path) -> None:
    img = Image.new("RGB", (900, 540), color=(24, 26, 32))
    draw = ImageDraw.Draw(img)
    # Window chrome bar
    draw.rectangle((0, 0, 900, 38), fill=(38, 41, 50))
    draw.ellipse((16, 12, 28, 24), fill=(255, 95, 86))
    draw.ellipse((38, 12, 50, 24), fill=(255, 189, 46))
    draw.ellipse((60, 12, 72, 24), fill=(39, 201, 63))
    draw.text((370, 12), "Terminal — zsh — uv run pytest", fill=(195, 200, 212))

    terminal_lines = [
        "$ uv run pytest -v",
        "===================== test session starts =====================",
        "platform darwin -- Python 3.12.13, pytest-9.2.0",
        "collected 14 items",
        "",
        "tests/test_api.py::test_auth_token FAILED                [ 50%]",
        "E   AssertionError: expected status 200, got 401 Unauthorized",
        "E   at src/auth/session.py:42",
        "===================== 1 failed, 13 passed =====================",
    ]
    y = 64
    for idx, line in enumerate(terminal_lines):
        color = (255, 110, 110) if "FAILED" in line or line.startswith("E ") else (210, 220, 230)
        if idx == 0:
            color = (120, 220, 150)
        draw.text((28, y), line, fill=color)
        y += 32

    img.save(path, format="PNG")


def generate_sample_downloads(target_dir: Path) -> list[Path]:
    """Generate realistic synthetic download files inside target_dir."""
    target_dir.mkdir(parents=True, exist_ok=True)
    created: list[Path] = []

    # 1. Generic-named Resume PDF
    resume_path = target_dir / "final_v2_98123.pdf"
    _write_pdf(
        resume_path,
        [
            ("Jordan Patel", 22, True),
            ("Senior Software Engineer | San Francisco, CA | jordan.patel@example.com", 11, False),
            ("SUMMARY", 13, True),
            ("Distributed systems engineer with 7 years building low-latency Python and Rust services.", 11, False),
            ("EXPERIENCE", 13, True),
            ("Staff Engineer, CloudScale Inc. (2023 - Present)", 11, True),
            ("- Architected event ingestion pipeline handling 120k events/sec.", 10, False),
            ("Software Engineer, DataFlow Systems (2019 - 2023)", 11, True),
            ("- Built ML inference worker pool and observability tooling.", 10, False),
            ("EDUCATION", 13, True),
            ("B.S. Computer Science, UC Berkeley, 2019", 11, False),
            ("SKILLS: Python, Rust, Kubernetes, SQLite, MLX", 11, False),
        ],
    )
    created.append(resume_path)

    # 2. Generic-named Invoice/Receipt PDF
    receipt_path = target_dir / "download_847291.pdf"
    _write_pdf(
        receipt_path,
        [
            ("ACME Cloud Services", 20, True),
            ("RECEIPT & INVOICE #INV-2026-1184", 13, True),
            ("Billing Date: 2026-11-18", 11, False),
            ("Customer: Alex Rivera", 11, False),
            ("Description: GPU Compute Instance (100 hrs) ............ $149.00", 11, False),
            ("Tax: $0.00", 11, False),
            ("Total Paid: $149.00 USD (Visa ending in 4242)", 12, True),
            ("Thank you for your payment.", 10, False),
        ],
    )
    created.append(receipt_path)

    # 3. Generic-named Tax Form PDF
    tax_path = target_dir / "doc_0042.pdf"
    _write_pdf(
        tax_path,
        [
            ("Form W-2 Wage and Tax Statement — Tax Year 2025", 16, True),
            ("Employer: Northstar Labs Inc.", 12, True),
            ("Employer Identification Number (EIN): 94-1234567", 11, False),
            ("Employee SSN: XXX-XX-8812", 11, False),
            ("Date Issued: 2026-01-29", 11, False),
            ("Box 1 Wages, tips, other compensation: $185,000.00", 11, False),
            ("Box 2 Federal income tax withheld: $34,200.00", 11, False),
        ],
    )
    created.append(tax_path)

    # 4. Camera Photo JPG with EXIF
    photo_path = target_dir / "IMG_4821.jpg"
    _create_landscape_photo(photo_path)
    created.append(photo_path)

    # 5. Terminal Screenshot PNG
    screenshot_path = target_dir / "Screen Shot 2026-11-28 at 9.15.02 PM.png"
    _create_terminal_screenshot(screenshot_path)
    created.append(screenshot_path)

    # 6. Binary Installer DMG
    dmg_path = target_dir / "DockerDesktop-4.35.dmg"
    dmg_path.write_bytes(b"UDIF-DUMMY-DISK-IMAGE" * 32)
    created.append(dmg_path)

    # 7. Ambiguous text file
    mystery_path = target_dir / "mystery_blob_xyz.txt"
    mystery_path.write_text("xq9 7741 -- pending note 004\n", encoding="utf-8")
    created.append(mystery_path)

    return created
