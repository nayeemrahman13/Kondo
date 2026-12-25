#!/usr/bin/env bash
set -euo pipefail

FIXTURE_ROOT="${KONDO_VERIFY_ROOT:-/private/tmp/kondo-verify}"
DOWNLOADS_DIR="${FIXTURE_ROOT}/Downloads"
SUPPORT_DIR="${HOME}/Library/Application Support/Kondo"
BACKUP_DIR="${HOME}/.kondo-verify-state"
CONFIG_FILE="${SUPPORT_DIR}/config.json"
CONFIG_BACKUP="${BACKUP_DIR}/config.json"
CONFIG_ABSENT_MARKER="${BACKUP_DIR}/config-was-absent"
INDEX_DIR="${SUPPORT_DIR}/DocumentIndex"
INDEX_BACKUP="${BACKUP_DIR}/DocumentIndex"
INDEX_ABSENT_MARKER="${BACKUP_DIR}/document-index-was-absent"
LEDGER_BACKUP="${BACKUP_DIR}/ledger"
LEDGER_ABSENT_MARKER="${BACKUP_DIR}/ledger-was-absent"
PREFS_DOMAIN="com.kondo.app"
PREFS_BACKUP="${BACKUP_DIR}/com.kondo.app.plist"
PREFS_ABSENT_MARKER="${BACKUP_DIR}/prefs-were-absent"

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

require_kondo_stopped() {
    if pgrep -x Kondo >/dev/null 2>&1; then
        echo "Quit Kondo before running $0 so verification state is not copied or restored live" >&2
        exit 1
    fi
}

backup_state_exists() {
    [[ -e "${CONFIG_BACKUP}" || -e "${CONFIG_ABSENT_MARKER}" || -e "${INDEX_BACKUP}" || -e "${INDEX_ABSENT_MARKER}" || -e "${LEDGER_BACKUP}" || -e "${LEDGER_ABSENT_MARKER}" || -e "${PREFS_BACKUP}" || -e "${PREFS_ABSENT_MARKER}" ]]
}

backup_state_complete() {
    [[ -f "${CONFIG_BACKUP}" || -f "${CONFIG_ABSENT_MARKER}" ]] &&
        [[ -d "${INDEX_BACKUP}" || -f "${INDEX_ABSENT_MARKER}" ]] &&
        [[ -d "${LEDGER_BACKUP}" || -f "${LEDGER_ABSENT_MARKER}" ]] &&
        [[ -f "${PREFS_BACKUP}" || -f "${PREFS_ABSENT_MARKER}" ]]
}

backup_state() {
    install -d -m 700 "${BACKUP_DIR}"
    chmod 700 "${BACKUP_DIR}"

    if [[ -f "${CONFIG_FILE}" ]]; then
        cp -p "${CONFIG_FILE}" "${CONFIG_BACKUP}"
    else
        touch "${CONFIG_ABSENT_MARKER}"
    fi

    if [[ -d "${INDEX_DIR}" ]]; then
        rm -rf "${INDEX_BACKUP}"
        ditto "${INDEX_DIR}" "${INDEX_BACKUP}"
    else
        touch "${INDEX_ABSENT_MARKER}"
    fi

    shopt -s nullglob
    ledger_files=("${SUPPORT_DIR}"/kondo.db*)
    shopt -u nullglob
    if (( ${#ledger_files[@]} > 0 )); then
        rm -rf "${LEDGER_BACKUP}"
        install -d -m 700 "${LEDGER_BACKUP}"
        for file in "${ledger_files[@]}"; do
            cp -p "${file}" "${LEDGER_BACKUP}/"
        done
    else
        touch "${LEDGER_ABSENT_MARKER}"
    fi

    prefs_read_error="${BACKUP_DIR}/.prefs-read-error"
    if defaults read "${PREFS_DOMAIN}" >/dev/null 2>"${prefs_read_error}"; then
        rm -f "${prefs_read_error}"
        if ! defaults export "${PREFS_DOMAIN}" "${PREFS_BACKUP}" >/dev/null 2>&1; then
            echo "Could not export existing ${PREFS_DOMAIN} preferences; left Kondo state untouched" >&2
            exit 1
        fi
        rm -f "${PREFS_ABSENT_MARKER}"
    elif grep -q "does not exist" "${prefs_read_error}" 2>/dev/null; then
        rm -f "${prefs_read_error}" "${PREFS_BACKUP}"
        touch "${PREFS_ABSENT_MARKER}"
    else
        cat "${prefs_read_error}" >&2 2>/dev/null || true
        rm -f "${prefs_read_error}"
        echo "Could not read existing ${PREFS_DOMAIN} preferences; left Kondo state untouched" >&2
        exit 1
    fi
}

clear_live_state_for_verification() {
    rm -rf "${INDEX_DIR}"
    rm -f "${SUPPORT_DIR}"/kondo.db*
    defaults delete "${PREFS_DOMAIN}" >/dev/null 2>&1 || true
    defaults write "${PREFS_DOMAIN}" didInitialOrganize -bool true
}

clear_backup_state() {
    rm -f "${CONFIG_BACKUP}" "${CONFIG_ABSENT_MARKER}" "${INDEX_ABSENT_MARKER}" "${LEDGER_ABSENT_MARKER}" "${PREFS_BACKUP}" "${PREFS_ABSENT_MARKER}"
    rm -rf "${INDEX_BACKUP}" "${LEDGER_BACKUP}"
}

prepare() {
    require_kondo_stopped
    mkdir -p "${SUPPORT_DIR}"
    if backup_state_exists; then
        if ! backup_state_complete; then
            echo "Incomplete verification backup in ${BACKUP_DIR}; resolve it manually before preparing again" >&2
            exit 1
        fi
        echo "Reusing existing verification backup in ${BACKUP_DIR}; restore it before capturing newer settings" >&2
    else
        backup_state
    fi
    clear_live_state_for_verification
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
    echo "Kondo state backup is in ${BACKUP_DIR}"
}

restore() {
    require_kondo_stopped
    if ! backup_state_exists; then
        echo "No verification backup found at ${BACKUP_DIR}; left Kondo state untouched" >&2
        exit 1
    fi
    if ! backup_state_complete; then
        echo "Incomplete verification backup in ${BACKUP_DIR}; resolve it manually before restoring" >&2
        exit 1
    fi

    if [[ -f "${CONFIG_BACKUP}" ]]; then
        cp -p "${CONFIG_BACKUP}" "${CONFIG_FILE}"
    elif [[ -f "${CONFIG_ABSENT_MARKER}" ]]; then
        rm -f "${CONFIG_FILE}"
    fi

    rm -rf "${INDEX_DIR}"
    if [[ -d "${INDEX_BACKUP}" ]]; then
        ditto "${INDEX_BACKUP}" "${INDEX_DIR}"
    fi

    rm -f "${SUPPORT_DIR}"/kondo.db*
    if [[ -d "${LEDGER_BACKUP}" ]]; then
        for file in "${LEDGER_BACKUP}"/*; do
            [[ -e "${file}" ]] || continue
            cp -p "${file}" "${SUPPORT_DIR}/"
        done
    fi

    defaults delete "${PREFS_DOMAIN}" >/dev/null 2>&1 || true
    if [[ -f "${PREFS_BACKUP}" ]]; then
        defaults import "${PREFS_DOMAIN}" "${PREFS_BACKUP}"
    fi

    clear_backup_state
    rmdir "${BACKUP_DIR}" 2>/dev/null || true
    echo "Restored Kondo's prior config, preferences, document index, and ledger state"
}

case "${1:-}" in
    prepare) prepare ;;
    restore) restore ;;
    *) usage ;;
esac
