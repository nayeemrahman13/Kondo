#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${APP_ROOT}/dist"
APP_NAME="Kondo"
BUNDLE_ID="com.kondo.app"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
DMG_PATH="${DIST_DIR}/${APP_NAME}.dmg"

BUILD_DMG=false
for arg in "$@"; do
    case "$arg" in
        --dmg) BUILD_DMG=true ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Usage: $0 [--dmg]" >&2
            exit 1
            ;;
    esac
done

echo "==> Building ${APP_NAME} (release)..."
cd "${APP_ROOT}"
swift build -c release --product "${APP_NAME}"
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"

if [[ ! -x "${BIN_PATH}" ]]; then
    echo "Error: compiled binary not found at ${BIN_PATH}" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"
mkdir -p "${APP_BUNDLE}/Contents/Helpers"

cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

if [[ -f "${APP_ROOT}/Resources/AppIcon.icns" ]]; then
    cp "${APP_ROOT}/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi
if [[ -f "${APP_ROOT}/Resources/AppIcon.png" ]]; then
    cp "${APP_ROOT}/Resources/AppIcon.png" "${APP_BUNDLE}/Contents/Resources/AppIcon.png"
fi

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

# Optionally bundle llama-server if installed on this machine
LLAMA_SERVER_SRC=""
if [[ -x "/opt/homebrew/bin/llama-server" ]]; then
    LLAMA_SERVER_SRC="/opt/homebrew/bin/llama-server"
elif command -v llama-server >/dev/null 2>&1; then
    LLAMA_SERVER_SRC="$(command -v llama-server)"
fi

if [[ -n "${LLAMA_SERVER_SRC}" ]]; then
    echo "==> Bundling llama-server from ${LLAMA_SERVER_SRC}..."
    cp "${LLAMA_SERVER_SRC}" "${APP_BUNDLE}/Contents/Helpers/llama-server"
    chmod +x "${APP_BUNDLE}/Contents/Helpers/llama-server"
else
    echo "==> Note: llama-server not found on host; skipping helper bundling (install via 'brew install llama.cpp' to bundle)."
fi

# Detect Developer ID Application signing identity, fallback to ad-hoc
SIGN_IDENTITY="${KONDO_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_IDENTITY}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}' || true)"
fi

if [[ -n "${SIGN_IDENTITY}" ]]; then
    echo "==> Signing with identity: ${SIGN_IDENTITY}"
    if [[ -x "${APP_BUNDLE}/Contents/Helpers/llama-server" ]]; then
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}/Contents/Helpers/llama-server"
    fi
    codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
else
    echo "==> No Developer ID Application identity found; using ad-hoc signature (-)"
    if [[ -x "${APP_BUNDLE}/Contents/Helpers/llama-server" ]]; then
        codesign --force --sign - "${APP_BUNDLE}/Contents/Helpers/llama-server"
    fi
    codesign --force --sign - "${APP_BUNDLE}"
fi

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

if [[ "${BUILD_DMG}" == "true" ]]; then
    echo "==> Building ${DMG_PATH}..."
    STAGE_DIR="$(mktemp -d)"
    trap 'rm -rf "${STAGE_DIR}"' EXIT
    cp -R "${APP_BUNDLE}" "${STAGE_DIR}/${APP_NAME}.app"
    ln -s /Applications "${STAGE_DIR}/Applications"
    rm -f "${DMG_PATH}"
    hdiutil create \
        -volname "${APP_NAME}" \
        -srcfolder "${STAGE_DIR}" \
        -ov \
        -format UDZO \
        "${DMG_PATH}"
    echo "==> Created ${DMG_PATH}"
    echo ""
    echo "To notarize for public distribution:"
    echo "  xcrun notarytool submit \"${DMG_PATH}\" --keychain-profile \"AC_PASSWORD\" --wait"
    echo "  xcrun stapler staple \"${DMG_PATH}\""
fi

echo "==> Done: ${APP_BUNDLE}"
