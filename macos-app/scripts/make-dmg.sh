#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <app-bundle> <output-dmg> [volume-name]" >&2
    exit 1
fi

APP_BUNDLE="$1"
DMG_PATH="$2"
VOL_NAME="${3:-Kondo}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BG_TIFF="${APP_ROOT}/Resources/dmg-background.tiff"
VOL_ICON="${APP_ROOT}/Resources/AppIcon.icns"

if [[ ! -d "${APP_BUNDLE}" ]]; then
    echo "Error: App bundle not found at ${APP_BUNDLE}" >&2
    exit 1
fi

APP_NAME="$(basename "${APP_BUNDLE}")"

# Detach any stale volume with the same name so AppleScript targets the right mount
for existing in "/Volumes/${VOL_NAME}" "/Volumes/${VOL_NAME}"\ *; do
    if [[ -d "${existing}" ]]; then
        hdiutil detach "${existing}" -force >/dev/null 2>&1 || true
    fi
done

WORK_DIR="$(mktemp -d)"
MOUNT_POINT=""
cleanup() {
    if [[ -n "${MOUNT_POINT}" && -d "${MOUNT_POINT}" ]]; then
        hdiutil detach "${MOUNT_POINT}" -force >/dev/null 2>&1 || true
    fi
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

STAGE_DIR="${WORK_DIR}/stage"
RW_DMG="${WORK_DIR}/${VOL_NAME}-rw.dmg"
mkdir -p "${STAGE_DIR}"

cp -R "${APP_BUNDLE}" "${STAGE_DIR}/${APP_NAME}"
ln -s /Applications "${STAGE_DIR}/Applications"

if [[ -f "${BG_TIFF}" ]]; then
    mkdir -p "${STAGE_DIR}/.background"
    cp "${BG_TIFF}" "${STAGE_DIR}/.background/background.tiff"
fi

if [[ -f "${VOL_ICON}" ]]; then
    cp "${VOL_ICON}" "${STAGE_DIR}/.VolumeIcon.icns"
fi

STAGE_MB="$(du -sm "${STAGE_DIR}" | awk '{print $1}')"
DMG_SIZE_MB=$((STAGE_MB + 36))

echo "==> Creating read-write DMG (${DMG_SIZE_MB} MB)..."
hdiutil create \
    -volname "${VOL_NAME}" \
    -srcfolder "${STAGE_DIR}" \
    -ov \
    -format UDRW \
    -fs HFS+ \
    -size "${DMG_SIZE_MB}m" \
    "${RW_DMG}" >/dev/null

echo "==> Mounting read-write DMG for Finder layout..."
ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "${RW_DMG}")"
MOUNT_POINT="$(echo "${ATTACH_OUT}" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"

if [[ -z "${MOUNT_POINT}" || ! -d "${MOUNT_POINT}" ]]; then
    echo "Error: Failed to mount ${RW_DMG}" >&2
    exit 1
fi

MOUNT_NAME="$(basename "${MOUNT_POINT}")"

# Set custom volume icon & hide metadata folders if SetFile is available
SETFILE_BIN=""
if command -v SetFile >/dev/null 2>&1; then
    SETFILE_BIN="$(command -v SetFile)"
elif xcrun -f SetFile >/dev/null 2>&1; then
    SETFILE_BIN="$(xcrun -f SetFile)"
fi

if [[ -n "${SETFILE_BIN}" ]]; then
    if [[ -f "${MOUNT_POINT}/.VolumeIcon.icns" ]]; then
        "${SETFILE_BIN}" -a C "${MOUNT_POINT}" || true
        "${SETFILE_BIN}" -a V "${MOUNT_POINT}/.VolumeIcon.icns" || true
    fi
    if [[ -d "${MOUNT_POINT}/.background" ]]; then
        "${SETFILE_BIN}" -a V "${MOUNT_POINT}/.background" || true
    fi
fi

# Configure Finder window layout (.DS_Store)
echo "==> Applying Finder window layout (${MOUNT_NAME})..."
if ! osascript <<APPLESCRIPT
tell application "Finder"
    tell disk "${MOUNT_NAME}"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 840, 528}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 104
        set text size of viewOptions to 13
        try
            set background picture of viewOptions to file ".background:background.tiff"
        end try
        set position of item "${APP_NAME}" of container window to {185, 195}
        set position of item "Applications" of container window to {455, 195}
        close
        open
        update without registering applications
        delay 2
        close
    end tell
end tell
APPLESCRIPT
then
    echo "Warning: Finder AppleScript layout skipped (headless or Automation denied); continuing with standard DMG." >&2
fi

# Clean stray Finder trash/fsevents artifacts inside the volume
rm -rf "${MOUNT_POINT}/.Trashes" "${MOUNT_POINT}/.fseventsd" 2>/dev/null || true
sync
sleep 1

echo "==> Detaching ${MOUNT_POINT}..."
for attempt in 1 2 3; do
    if hdiutil detach "${MOUNT_POINT}" >/dev/null 2>&1; then
        MOUNT_POINT=""
        break
    fi
    sleep 1
done
if [[ -n "${MOUNT_POINT}" ]]; then
    hdiutil detach "${MOUNT_POINT}" -force >/dev/null 2>&1 || true
    MOUNT_POINT=""
fi

echo "==> Compressing final DMG to ${DMG_PATH}..."
rm -f "${DMG_PATH}"
hdiutil convert "${RW_DMG}" -format UDZO -imagekey zlib-level=9 -ov -o "${DMG_PATH}" >/dev/null
echo "==> Created polished DMG: ${DMG_PATH}"
