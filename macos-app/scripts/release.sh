#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <version> <build> [--notarize[=<profile>]] [--publish]" >&2
    echo "Example: $0 0.1.0 1 --notarize=kondo-notary --publish" >&2
    exit 1
fi

VERSION="$1"
BUILD="$2"
shift 2

NOTARIZE=false
NOTARY_PROFILE="${KONDO_NOTARY_PROFILE:-kondo-notary}"
PUBLISH=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --notarize)
            NOTARIZE=true
            shift
            ;;
        --notarize=*)
            NOTARIZE=true
            NOTARY_PROFILE="${1#*=}"
            shift
            ;;
        --publish)
            PUBLISH=true
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Usage: $0 <version> <build> [--notarize[=<profile>]] [--publish]" >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${APP_ROOT}/.." && pwd)"
DIST_DIR="${APP_ROOT}/dist"
APP_BUNDLE="${DIST_DIR}/Kondo.app"
ZIP_PATH="${DIST_DIR}/Kondo-${VERSION}.zip"
DMG_PATH="${DIST_DIR}/Kondo.dmg"
APPCAST_PATH="${REPO_ROOT}/appcast.xml"

printf '%s\n%s\n' "${VERSION}" "${BUILD}" > "${APP_ROOT}/VERSION"

echo "==> Building & deep-signing Kondo v${VERSION} (${BUILD})..."
"${SCRIPT_DIR}/build-app.sh" --version "${VERSION}" --build "${BUILD}"

if [[ "${NOTARIZE}" == "true" ]]; then
    NOTARIZE_ZIP="${DIST_DIR}/Kondo-notarize.zip"
    rm -f "${NOTARIZE_ZIP}"
    echo "==> Packaging Kondo.app for Apple notarization..."
    ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${NOTARIZE_ZIP}"

    echo "==> Submitting Kondo.app to Apple Notary Service (profile: ${NOTARY_PROFILE})..."
    xcrun notarytool submit "${NOTARIZE_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --wait
    rm -f "${NOTARIZE_ZIP}"

    echo "==> Stapling & validating notarization ticket on Kondo.app..."
    xcrun stapler staple "${APP_BUNDLE}"
    xcrun stapler validate "${APP_BUNDLE}"
    spctl -a -vvv -t exec "${APP_BUNDLE}"
fi

echo "==> Creating Sparkle update archive ${ZIP_PATH}..."
rm -f "${ZIP_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

echo "==> Building polished ${DMG_PATH}..."
"${SCRIPT_DIR}/make-dmg.sh" "${APP_BUNDLE}" "${DMG_PATH}" "Kondo"

if [[ "${NOTARIZE}" == "true" ]]; then
    SIGN_IDENTITY="${KONDO_SIGN_IDENTITY:-}"
    if [[ -z "${SIGN_IDENTITY}" ]]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}' || true)"
    fi
    if [[ -n "${SIGN_IDENTITY}" ]]; then
        echo "==> Signing ${DMG_PATH}..."
        codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${DMG_PATH}"
    fi
    echo "==> Submitting ${DMG_PATH} to Apple Notary Service..."
    xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait
    echo "==> Stapling & validating ${DMG_PATH}..."
    xcrun stapler staple "${DMG_PATH}"
    xcrun stapler validate "${DMG_PATH}"
fi

SIGN_UPDATE="${APP_ROOT}/.build/artifacts/sparkle/Sparkle/bin/sign_update"
if [[ ! -x "${SIGN_UPDATE}" ]]; then
    echo "Error: Sparkle sign_update not found at ${SIGN_UPDATE}" >&2
    exit 1
fi

echo "==> Signing update archive with Sparkle EdDSA key (--account kondo)..."
SIG_OUTPUT="$("${SIGN_UPDATE}" --account kondo "${ZIP_PATH}")"
ED_SIG="$(echo "${SIG_OUTPUT}" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
LENGTH="$(echo "${SIG_OUTPUT}" | sed -n 's/.*length="\([^"]*\)".*/\1/p')"

if [[ -z "${ED_SIG}" || -z "${LENGTH}" ]]; then
    echo "Error: Could not parse sign_update output: ${SIG_OUTPUT}" >&2
    exit 1
fi

DOWNLOAD_URL="https://github.com/nayeemrahman13/Kondo/releases/download/v${VERSION}/Kondo-${VERSION}.zip"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

echo "==> Updating ${APPCAST_PATH}..."
python3 - "${APPCAST_PATH}" "${VERSION}" "${BUILD}" "${DOWNLOAD_URL}" "${PUB_DATE}" "${ED_SIG}" "${LENGTH}" <<'PY'
import sys
import xml.etree.ElementTree as ET

appcast_path, version, build, url, pub_date, ed_sig, length = sys.argv[1:]
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)

tree = ET.parse(appcast_path)
root = tree.getroot()
channel = root.find("channel")
assert channel is not None

for existing in list(channel.findall("item")):
    enc = existing.find("enclosure")
    if enc is not None and enc.get(f"{{{SPARKLE_NS}}}version") == build:
        channel.remove(existing)

item = ET.Element("item")
ET.SubElement(item, "title").text = f"Kondo {version}"
ET.SubElement(item, "pubDate").text = pub_date
ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = "15.0"
enclosure = ET.SubElement(item, "enclosure")
enclosure.set("url", url)
enclosure.set(f"{{{SPARKLE_NS}}}version", build)
enclosure.set(f"{{{SPARKLE_NS}}}shortVersionString", version)
enclosure.set(f"{{{SPARKLE_NS}}}edSignature", ed_sig)
enclosure.set("length", length)
enclosure.set("type", "application/octet-stream")

insert_idx = len(list(channel))
for idx, child in enumerate(list(channel)):
    if child.tag == "item":
        insert_idx = idx
        break
channel.insert(insert_idx, item)
ET.indent(tree, space="  ")
tree.write(appcast_path, encoding="utf-8", xml_declaration=True)
PY

if [[ "${PUBLISH}" == "true" ]]; then
    echo "==> Publishing GitHub Release v${VERSION}..."
    NOTES=$(cat <<EOF
## Kondo v${VERSION} — 100% On-Device macOS File Intelligence Powered by Liquid AI \`d1-2B\`

Built for Apple Silicon (macOS 15+) with bundled \`llama-server\` (Metal GPU) running single-pass structured decisions (\`choice\`, \`noul\`, \`score\`) from **Liquid AI \`d1-2B\`**—zero cloud APIs, zero generative-LLM JSON parsing.

### What's New in v${VERSION}
- **Top-K Single-Pass \`d1-2B\` Reranking**: Scores up to 6 competing candidates in one forward pass in both Quick Finder and the Browser Upload Picker (transient in-memory snippets, sensitive content redacted).
- **Action & Obligation Triage**: Flags **Needs Action** (unpaid bills, unsigned contracts, open deadlines), **Ready to Expense** (reimbursable receipts), and **Tax Relevant** (W-2/1099/1040/deductible receipts) across your working set, with a dedicated **Actions** view, revision-aware **Mark Done**, and opt-in Finder tags.
- **48-Hour Ephemeral Screenshot Triage & Content-Level Duplicate Detection**: Cleanup now detects exact byte duplicates and content-level newer revisions across your working set, named-month expiry dates, and ephemeral screenshots older than 48 hours—always reviewed first with reversible \`.Kondo Archive\` batch Undo.
- **Shared Working Set & Configurable Quick Finder (\`⌃⌥K\`)**: Indexes \`~/Downloads\`, \`~/Desktop\`, AirDrop, and custom working folders into a zero-raw-text hashed \`DocumentIndex\`, with preset search shortcuts (\`⌃⌥K\`, \`⌃⌥F\`, \`⌥⇧Space\`, \`⌃⇧Space\`).
- **Polished Retina DMG Installer**: Custom Golden Hour Clarity drag-to-Applications installer, Developer ID signed, Apple Notarized, and Sparkle 2 EdDSA auto-updates.

### Install
1. Download **\`Kondo.dmg\`** below and drag **Kondo** into **Applications**.
2. Open Kondo—on first launch it downloads \`LiquidAI/d1-2B-GGUF\` locally into \`~/Library/Application Support/Kondo/models/\`.
EOF
)
    gh release create "v${VERSION}" "${DMG_PATH}" "${ZIP_PATH}" \
        --repo nayeemrahman13/Kondo \
        --title "Kondo v${VERSION}" \
        --notes "${NOTES}"
    echo "==> Published! Now commit and push appcast.xml and macos-app/VERSION to main."
else
    echo "==> Release artifacts ready:"
    echo "    Zip:     ${ZIP_PATH}"
    echo "    DMG:     ${DMG_PATH}"
    echo "    Appcast: ${APPCAST_PATH}"
fi
