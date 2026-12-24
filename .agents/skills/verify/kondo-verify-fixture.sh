#!/usr/bin/env bash
set -euo pipefail

FIXTURE_ROOT="${KONDO_VERIFY_ROOT:-/private/tmp/kondo-verify}"
DOWNLOADS_DIR="${FIXTURE_ROOT}/Downloads"
SUPPORT_DIR="${HOME}/Library/Application Support/Kondo"
BACKUP_DIR="${HOME}/.kondo-verify-state"
CONFIG_FILE="${SUPPORT_DIR}/config.json"
CONFIG_BACKUP="${BACKUP_DIR}/config.json"
CONFIG_ABSENT_MARKER="${BACKUP_DIR}/config-was-absent"

usage() {
    echo "Usage: $0 prepare|restore" >&2
    exit 2
}

write_fixtures() {
    mkdir -p "${DOWNLOADS_DIR}"
    python3 - "${DOWNLOADS_DIR}" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])
root.mkdir(parents=True, exist_ok=True)

lease_lines = [
    "RESIDENTIAL RENTAL AGREEMENT TEMPLATE",
    "This residential rental agreement template provides standard terms for a",
    "tenant and landlord. Tenant name: __________________. Landlord name:",
    "__________________. Premises address: __________________________________.",
    "1. PREMISES. The landlord rents the premises to the tenant for use as",
    "a private residence. The premises include one bedroom, one bathroom,",
    "a kitchen, a living area, and a small storage closet.",
    "2. LEASE TERM. The lease term begins on the commencement date written",
    "in the blanks above and continues for twelve calendar months unless",
    "renewed or ended as allowed by law.",
    "3. MONTHLY RENT. The tenant agrees to pay monthly rent in the amount",
    "written in the rent blank. Rent is due on the first day of each month.",
    "4. OCCUPANCY. The premises may be occupied only by the tenant and any",
    "approved household members listed in writing by the landlord.",
    "5. UTILITIES. Responsibility for electricity, internet, water, sewer,",
    "and trash collection is allocated in the utilities blank.",
    "6. CARE OF PREMISES. The tenant must keep the premises clean, use",
    "fixtures reasonably, and promptly report leaks, damage, or needed repairs.",
    "7. ENTRY FOR REPAIRS. The landlord may enter the premises after proper",
    "notice for inspection, maintenance, or repair as permitted by law.",
    "8. PETS. No animal may live in the premises unless the landlord gives",
    "prior written permission.",
    "9. END OF TERM. At the end of the lease term the tenant must return keys,",
    "remove personal belongings, and leave the premises in clean condition.",
    "10. GENERAL TERMS. This template is governed by the law selected in the",
    "jurisdiction blank. If a provision is invalid, the rest continues in effect.",
    "This blank template contains no party-identifying information or signature.",
]

def pdf_text(lines):
    def escaped(line):
        return line.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
    stream_lines = ["BT /F1 11 Tf 54 760 Td 16 TL"]
    stream_lines.extend(f"({escaped(line)}) Tj T*" for line in lines)
    stream_lines.append("ET")
    stream = ("\n".join(stream_lines) + "\n").encode("latin-1")
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        b"<< /Length " + str(len(stream)).encode("ascii") + b" >>\nstream\n" + stream + b"endstream",
    ]
    output = b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n"
    offsets = [0]
    for number, obj in enumerate(objects, start=1):
        offsets.append(len(output))
        output += f"{number} 0 obj\n".encode("ascii") + obj + b"\nendobj\n"
    xref = len(output)
    output += f"xref\n0 {len(objects) + 1}\n".encode("ascii")
    output += b"0000000000 65535 f \n"
    for offset in offsets[1:]:
        output += f"{offset:010d} 00000 n \n".encode("ascii")
    output += (
        f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\n"
        f"startxref\n{xref}\n%%EOF\n"
    ).encode("ascii")
    return output

(root / "lease-scan.pdf").write_bytes(pdf_text(lease_lines))
(root / "pasta-notes.txt").write_text(
    "Weeknight pasta notes\n\n"
    "Cook spaghetti in salted water. Saute garlic in olive oil, add tomatoes, "
    "basil, and parmesan. Finish with black pepper and lemon zest.\n",
    encoding="utf-8",
)
PY
}

prepare() {
    install -d -m 700 "${BACKUP_DIR}"
    chmod 700 "${BACKUP_DIR}"
    mkdir -p "${SUPPORT_DIR}"
    if [[ ! -f "${CONFIG_BACKUP}" && ! -f "${CONFIG_ABSENT_MARKER}" ]]; then
        if [[ -f "${CONFIG_FILE}" ]]; then
            cp "${CONFIG_FILE}" "${CONFIG_BACKUP}"
        else
            touch "${CONFIG_ABSENT_MARKER}"
        fi
    fi
    write_fixtures
    python3 - "${CONFIG_FILE}" "${DOWNLOADS_DIR}" <<'PY'
import json
import sys
from pathlib import Path

config = {
    "watchDirectoryPath": sys.argv[2],
    "mode": "tags",
    "onboardingCompleted": True,
    "uploadHelperEnabled": False,
    "autoFilterOpenPanel": False,
    "autoSearchOpenPanel": False,
    "workspace": {
        "includeDesktop": False,
        "includeAirDropDownloads": False,
        "workingFolderPaths": [],
        "lifecycleEnabled": False,
    },
}
path = Path(sys.argv[1])
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(config, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
    echo "Prepared controlled Kondo fixture at ${DOWNLOADS_DIR}"
    echo "Config backup state is in ${BACKUP_DIR}"
}

restore() {
    if [[ -f "${CONFIG_BACKUP}" ]]; then
        cp "${CONFIG_BACKUP}" "${CONFIG_FILE}"
        echo "Restored ${CONFIG_FILE}"
    elif [[ -f "${CONFIG_ABSENT_MARKER}" ]]; then
        rm -f "${CONFIG_FILE}"
        echo "Removed verification config; there was no prior config"
    else
        echo "No fixture backup found at ${BACKUP_DIR}; left config untouched" >&2
        exit 1
    fi
}

case "${1:-}" in
    prepare) prepare ;;
    restore) restore ;;
    *) usage ;;
esac
