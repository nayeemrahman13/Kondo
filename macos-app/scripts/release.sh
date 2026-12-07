#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <version> <build> [--publish]" >&2
    echo "Example: $0 0.2.0 2 --publish" >&2
    exit 1
fi

VERSION="$1"
BUILD="$2"
PUBLISH=false
if [[ "${3:-}" == "--publish" ]]; then
    PUBLISH=true
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${APP_ROOT}/.." && pwd)"
DIST_DIR="${APP_ROOT}/dist"
APP_BUNDLE="${DIST_DIR}/Kondo.app"
ZIP_PATH="${DIST_DIR}/Kondo-${VERSION}.zip"
DMG_PATH="${DIST_DIR}/Kondo.dmg"
APPCAST_PATH="${REPO_ROOT}/appcast.xml"

printf '%s\n%s\n' "${VERSION}" "${BUILD}" > "${APP_ROOT}/VERSION"

echo "==> Building Kondo v${VERSION} (${BUILD})..."
"${SCRIPT_DIR}/build-app.sh" --dmg --version "${VERSION}" --build "${BUILD}"

echo "==> Creating Sparkle update archive ${ZIP_PATH}..."
rm -f "${ZIP_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

SIGN_UPDATE="${APP_ROOT}/.build/artifacts/sparkle/Sparkle/bin/sign_update"
if [[ ! -x "${SIGN_UPDATE}" ]]; then
    echo "Error: Sparkle sign_update not found at ${SIGN_UPDATE}" >&2
    exit 1
fi

echo "==> Signing update archive with EdDSA key (--account kondo)..."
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

# Remove any existing item with the same build number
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

# Insert new item right after <language>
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
    gh release create "v${VERSION}" "${ZIP_PATH}" "${DMG_PATH}" \
        --repo nayeemrahman13/Kondo \
        --title "Kondo v${VERSION}" \
        --notes "Kondo v${VERSION} (build ${BUILD})."
    echo "==> Published! Now commit and push appcast.xml and macos-app/VERSION to main."
else
    echo "==> Release artifacts ready:"
    echo "    Zip:     ${ZIP_PATH}"
    echo "    DMG:     ${DMG_PATH}"
    echo "    Appcast: ${APPCAST_PATH}"
    echo "Re-run with --publish to create the GitHub Release, then commit & push appcast.xml."
fi
