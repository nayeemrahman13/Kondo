"""Unit tests for signal extraction across PDF, DOCX, ZIP, image EXIF, and text."""

from __future__ import annotations

import zipfile
from pathlib import Path

import pymupdf
from PIL import Image, ImageDraw

from downloads_manager.config import ManagerConfig
from downloads_manager.extractors import extract_signals


def test_extract_pdf_text_and_magic_mime(tmp_path: Path) -> None:
    pdf_path = tmp_path / "doc_123.pdf"
    doc = pymupdf.open()
    page = doc.new_page()
    page.insert_text(
        (72, 72),
        "ACME Cloud Services Invoice #INV-2026-01\nTotal Due: $149.00 on 2026-11-18\nThank you for your business.",
    )
    doc.save(pdf_path)
    doc.close()

    signals = extract_signals(pdf_path, ManagerConfig())
    assert signals.mime_type == "application/pdf"
    assert "ACME Cloud Services" in signals.text_preview
    assert signals.media_images == []
    state = signals.to_state_text()
    assert "Filename: doc_123.pdf" in state
    assert "Content:\n" in state


def test_extract_scanned_pdf_renders_image_fallback(tmp_path: Path) -> None:
    # Create an image-only PDF with zero text layer
    img = Image.new("RGB", (400, 300), color=(240, 240, 240))
    draw = ImageDraw.Draw(img)
    draw.rectangle((40, 40, 360, 260), fill=(40, 90, 180))
    img_bytes_path = tmp_path / "page.png"
    img.save(img_bytes_path)

    pdf_path = tmp_path / "scan_001.pdf"
    doc = pymupdf.open()
    page = doc.new_page(width=400, height=300)
    page.insert_image(page.rect, filename=str(img_bytes_path))
    doc.save(pdf_path)
    doc.close()

    signals = extract_signals(pdf_path, ManagerConfig(max_image_edge=256))
    assert signals.mime_type == "application/pdf"
    assert len(signals.media_images) == 1
    assert max(signals.media_images[0].size) <= 256
    assert any("Scanned" in n for n in signals.extraction_notes)


def test_extract_jpeg_exif_and_thumbnail(tmp_path: Path) -> None:
    jpg_path = tmp_path / "IMG_9999.jpg"
    img = Image.new("RGB", (1600, 1200), color=(100, 180, 220))
    exif = Image.Exif()
    exif[271] = "Apple"
    exif[272] = "iPhone 16 Pro"
    exif[36867] = "2026:10:05 14:30:00"
    img.save(jpg_path, format="JPEG", exif=exif)

    signals = extract_signals(jpg_path, ManagerConfig(max_image_edge=512))
    assert signals.mime_type == "image/jpeg"
    assert signals.exif["camera_make"] == "Apple"
    assert signals.exif["date_taken"] == "2026-10-05"
    assert len(signals.media_images) == 1
    assert max(signals.media_images[0].size) <= 512


def test_extract_docx_and_zip(tmp_path: Path) -> None:
    docx_path = tmp_path / "contract.docx"
    doc_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        "<w:body><w:p><w:r><w:t>Master Services Agreement</w:t></w:r></w:p></w:body>"
        "</w:document>"
    )
    with zipfile.ZipFile(docx_path, "w") as zf:
        zf.writestr("word/document.xml", doc_xml)

    docx_sig = extract_signals(docx_path)
    assert (
        docx_sig.mime_type
        == "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    )
    assert "Master Services Agreement" in docx_sig.text_preview

    zip_path = tmp_path / "bundle.zip"
    with zipfile.ZipFile(zip_path, "w") as zf:
        zf.writestr("src/main.py", "print('hi')")
        zf.writestr("README.md", "# Hi")

    zip_sig = extract_signals(zip_path)
    assert zip_sig.mime_type == "application/zip"
    assert "src/main.py" in zip_sig.zip_entries
    assert "Archive Entries:" in zip_sig.to_state_text()


def test_extract_plist_provisionprofile_epub_ics_jsonl(tmp_path: Path) -> None:
    import plistlib

    # XML plist
    xml_plist = tmp_path / "oauth.plist"
    xml_plist.write_bytes(
        plistlib.dumps({"CLIENT_ID": "123-abc.apps.googleusercontent.com", "BUNDLE_ID": "com.example.app"}, fmt=plistlib.FMT_XML)
    )
    xml_sig = extract_signals(xml_plist)
    assert "CLIENT_ID: 123-abc.apps.googleusercontent.com" in xml_sig.text_preview

    # Binary plist
    bin_plist = tmp_path / "prefs.plist"
    bin_plist.write_bytes(plistlib.dumps({"TeamName": "Acme Corp", "SecretBytes": b"0123456789"}, fmt=plistlib.FMT_BINARY))
    bin_sig = extract_signals(bin_plist)
    assert bin_sig.mime_type == "application/x-apple-binary-plist"
    assert "TeamName: Acme Corp" in bin_sig.text_preview
    assert "<bytes len=10>" in bin_sig.text_preview

    # Provisioning profile wrapped in binary CMS bytes
    prov = tmp_path / "App.provisionprofile"
    inner_xml = plistlib.dumps(
        {
            "Name": "App Dev Profile",
            "AppIDName": "My App",
            "TeamName": "Northstar Labs",
            "Platform": ["iOS"],
            "ProvisionedDevices": ["dev1", "dev2"],
        },
        fmt=plistlib.FMT_XML,
    )
    prov.write_bytes(b"\x30\x82\x01\x00PKCS7HEADER" + inner_xml + b"\x00\x00TRAILER")
    prov_sig = extract_signals(prov)
    assert "TeamName: Northstar Labs" in prov_sig.text_preview
    assert "ProvisionedDevices: 2 device(s)" in prov_sig.text_preview

    # EPUB with OPF metadata
    epub = tmp_path / "book.epub"
    opf_xml = (
        '<?xml version="1.0" encoding="utf-8"?>'
        '<package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
        '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
        "<dc:title>Designing Data-Intensive Applications</dc:title>"
        "<dc:creator>Martin Kleppmann</dc:creator>"
        "</metadata></package>"
    )
    with zipfile.ZipFile(epub, "w") as zf:
        zf.writestr("OEBPS/content.opf", opf_xml)
    epub_sig = extract_signals(epub)
    assert epub_sig.mime_type == "application/epub+zip"
    assert "Designing Data-Intensive Applications" in epub_sig.text_preview
    assert "Martin Kleppmann" in epub_sig.text_preview

    # ICS & JSONL
    ics = tmp_path / "flight.ics"
    ics.write_text("BEGIN:VCALENDAR\nSUMMARY:Flight to NYC\nDTSTART:20261201T090000Z\nEND:VCALENDAR\n")
    assert "Flight to NYC" in extract_signals(ics).text_preview

    jsonl = tmp_path / "fixtures.jsonl"
    jsonl.write_text('{"id": 1, "label": "pass"}\n{"id": 2, "label": "fail"}\n')
    assert '"label": "pass"' in extract_signals(jsonl).text_preview
