#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${APP_ROOT}/dist"
APP_NAME="Kondo"
BUNDLE_ID="com.kondo.app"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
DMG_PATH="${DIST_DIR}/${APP_NAME}.dmg"

APP_VERSION="0.1.0"
APP_BUILD="1"
if [[ -f "${APP_ROOT}/VERSION" ]]; then
    APP_VERSION="$(sed -n '1p' "${APP_ROOT}/VERSION" | tr -d '[:space:]')"
    APP_BUILD="$(sed -n '2p' "${APP_ROOT}/VERSION" | tr -d '[:space:]')"
fi

BUILD_DMG=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dmg)
            BUILD_DMG=true
            shift
            ;;
        --version)
            APP_VERSION="$2"
            shift 2
            ;;
        --build)
            APP_BUILD="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Usage: $0 [--dmg] [--version <semver>] [--build <int>]" >&2
            exit 1
            ;;
    esac
done

SPARKLE_FEED_URL="${KONDO_SPARKLE_FEED_URL:-https://raw.githubusercontent.com/nayeemrahman13/Kondo/main/appcast.xml}"
SPARKLE_PUBLIC_KEY="${KONDO_SPARKLE_PUBLIC_KEY:-}"
if [[ -z "${SPARKLE_PUBLIC_KEY}" && -f "${APP_ROOT}/Config/sparkle-public-key.txt" ]]; then
    SPARKLE_PUBLIC_KEY="$(tr -d '[:space:]' < "${APP_ROOT}/Config/sparkle-public-key.txt")"
fi

echo "==> Building ${APP_NAME} v${APP_VERSION} (${APP_BUILD}) [release]..."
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
mkdir -p "${APP_BUNDLE}/Contents/Frameworks"
mkdir -p "${APP_BUNDLE}/Contents/Helpers"

cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

if [[ -f "${APP_ROOT}/Resources/AppIcon.icns" ]]; then
    cp "${APP_ROOT}/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi
if [[ -f "${APP_ROOT}/Resources/AppIcon.png" ]]; then
    cp "${APP_ROOT}/Resources/AppIcon.png" "${APP_BUNDLE}/Contents/Resources/AppIcon.png"
fi

# Bundle Sparkle.framework and wire @executable_path/../Frameworks rpath
SPARKLE_SRC="${APP_ROOT}/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [[ ! -d "${SPARKLE_SRC}" ]]; then
    SPARKLE_SRC="$(find "${APP_ROOT}/.build" -name "Sparkle.framework" -type d | head -n 1 || true)"
fi
if [[ -z "${SPARKLE_SRC}" || ! -d "${SPARKLE_SRC}" ]]; then
    echo "Error: Sparkle.framework not found under ${APP_ROOT}/.build" >&2
    exit 1
fi
echo "==> Bundling Sparkle.framework..."
cp -R "${SPARKLE_SRC}" "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework"

if ! otool -l "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
fi

SPARKLE_PLIST_BLOCK=""
if [[ -n "${SPARKLE_PUBLIC_KEY}" ]]; then
    SPARKLE_PLIST_BLOCK=$(cat <<PLIST
    <key>SUFeedURL</key>
    <string>${SPARKLE_FEED_URL}</string>
    <key>SUPublicEDKey</key>
    <string>${SPARKLE_PUBLIC_KEY}</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUScheduledCheckInterval</key>
    <integer>86400</integer>
    <key>SUAllowsAutomaticUpdates</key>
    <true/>
    <key>SUAutomaticallyUpdate</key>
    <true/>
PLIST
)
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
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
${SPARKLE_PLIST_BLOCK}
</dict>
</plist>
EOF

# Bundle llama-server so the installed app doesn't depend on Homebrew. EmbeddingGemma
# and /v1/systemone need llama.cpp b13656 or newer; older Homebrew builds can crash
# while loading the embedding model.
LLAMA_CPP_MIN_BUILD=13656
LLAMA_CPP_ARCHIVE_URL="https://github.com/ggml-org/llama.cpp/releases/download/b13656/llama-b13656-bin-macos-arm64.tar.gz"
LLAMA_CPP_ARCHIVE_SHA256="4b1d5e8023ec516558b4bb900bee3c2746a64fb86d8c606c54034f05ca635013"
LLAMA_SERVER_SRC=""
USING_PINNED_LLAMA=false

llama_build_number() {
    { "$1" --version 2>&1 || true; } | sed -n '1s/.*build \([0-9][0-9]*\).*/\1/p'
}

if [[ -n "${KONDO_LLAMA_SERVER:-}" && -x "${KONDO_LLAMA_SERVER}" ]]; then
    LLAMA_SERVER_SRC="${KONDO_LLAMA_SERVER}"
else
    for candidate in "/opt/homebrew/bin/llama-server" "/usr/local/bin/llama-server" "$(command -v llama-server 2>/dev/null || true)"; do
        if [[ -n "${candidate}" && -x "${candidate}" ]]; then
            build_number="$(llama_build_number "${candidate}")"
            if [[ -n "${build_number}" && "${build_number}" -ge "${LLAMA_CPP_MIN_BUILD}" ]]; then
                LLAMA_SERVER_SRC="${candidate}"
                break
            fi
        fi
    done
fi

if [[ -z "${LLAMA_SERVER_SRC}" ]]; then
    PINNED_DIR="${APP_ROOT}/.build/llama.cpp-b13656"
    PINNED_EXTRACT_DIR="${PINNED_DIR}/llama-b13656"
    PINNED_SERVER="${PINNED_EXTRACT_DIR}/llama-server"
    PINNED_COMPLETE="${PINNED_DIR}/.complete-b13656"
    if [[ ! -x "${PINNED_SERVER}" || ! -f "${PINNED_COMPLETE}" ]]; then
        echo "==> Downloading pinned llama.cpp b13656..."
        mkdir -p "${PINNED_DIR}"
        rm -rf "${PINNED_DIR}/.extract.tmp"
        rm -f "${PINNED_DIR}/llama.tar.gz.tmp"
        curl -L --fail --silent --show-error -o "${PINNED_DIR}/llama.tar.gz.tmp" "${LLAMA_CPP_ARCHIVE_URL}"
        echo "${LLAMA_CPP_ARCHIVE_SHA256}  ${PINNED_DIR}/llama.tar.gz.tmp" | shasum -a 256 -c -
        mkdir -p "${PINNED_DIR}/.extract.tmp"
        tar -xzf "${PINNED_DIR}/llama.tar.gz.tmp" -C "${PINNED_DIR}/.extract.tmp"
        test -x "${PINNED_DIR}/.extract.tmp/llama-b13656/llama-server"
        rm -rf "${PINNED_EXTRACT_DIR}"
        mv "${PINNED_DIR}/.extract.tmp/llama-b13656" "${PINNED_EXTRACT_DIR}"
        touch "${PINNED_COMPLETE}"
        rm -rf "${PINNED_DIR}/.extract.tmp" "${PINNED_DIR}/llama.tar.gz.tmp" "${PINNED_DIR}/llama.tar.gz"
    fi
    LLAMA_SERVER_SRC="${PINNED_SERVER}"
    USING_PINNED_LLAMA=true
fi

if [[ -n "${LLAMA_SERVER_SRC}" ]]; then
    echo "==> Bundling self-contained llama-server + dylibs + ggml backends from ${LLAMA_SERVER_SRC}..."
    HELPERS_DIR="${APP_BUNDLE}/Contents/Helpers"
    cp "${LLAMA_SERVER_SRC}" "${HELPERS_DIR}/llama-server"
    chmod 755 "${HELPERS_DIR}/llama-server"

    # Copy ggml dynamic backend plugins for Homebrew builds. The pinned upstream
    # distribution uses versioned dylib backends instead; mixing in older plugins breaks it.
    if [[ "${USING_PINNED_LLAMA}" != true ]]; then
        for backend_dir in "/opt/homebrew/opt/ggml/libexec" "/usr/local/opt/ggml/libexec"; do
            if [[ -d "${backend_dir}" ]]; then
                for plugin in "${backend_dir}"/*.so; do
                    if [[ -f "${plugin}" ]]; then
                        cp "${plugin}" "${HELPERS_DIR}/$(basename "${plugin}")"
                        chmod 755 "${HELPERS_DIR}/$(basename "${plugin}")"
                    fi
                done
            fi
        done
    fi

    # Recursively bundle all non-system dylibs and rewrite to @loader_path/
    python3 - "${HELPERS_DIR}" "$(dirname "${LLAMA_SERVER_SRC}")" <<'PY'
from __future__ import annotations

import os
import shutil
import subprocess
import sys
from collections import deque
from pathlib import Path

helpers_dir = Path(sys.argv[1])
llama_source_dir = Path(sys.argv[2]).resolve()
search_dirs = [
    llama_source_dir,
    Path("/opt/homebrew/opt/llama.cpp/lib"),
    Path("/opt/homebrew/opt/ggml/lib"),
    Path("/opt/homebrew/opt/libomp/lib"),
    Path("/opt/homebrew/opt/openssl@4/lib"),
    Path("/opt/homebrew/lib"),
    Path("/usr/local/lib"),
]

def list_deps(binary: Path) -> list[str]:
    out = subprocess.check_output(["otool", "-L", str(binary)], text=True)
    deps = []
    for line in out.splitlines()[1:]:
        dep = line.strip().split(" (", 1)[0]
        if not dep:
            continue
        if dep.startswith("/System/") or dep.startswith("/usr/lib/"):
            continue
        deps.append(dep)
    return deps

def resolve_dep(dep: str, current_src_dir: Path | None) -> Path | None:
    if dep.startswith("@rpath/") or dep.startswith("@loader_path/"):
        name = dep.split("/", 1)[1]
        candidates = ([current_src_dir / name] if current_src_dir else []) + [d / name for d in search_dirs]
        for c in candidates:
            if c.exists():
                return c.resolve()
        return None
    p = Path(dep)
    return p.resolve() if p.exists() else None

queue: deque[tuple[Path, Path | None]] = deque()
processed: set[str] = set()
for item in sorted(helpers_dir.iterdir()):
    if item.is_file():
        queue.append((item, llama_source_dir))

copied_names: set[str] = {p.name for p in helpers_dir.iterdir() if p.is_file()}

while queue:
    binary, src_dir = queue.popleft()
    if binary.name in processed:
        continue
    processed.add(binary.name)

    deps = list_deps(binary)
    for dep in deps:
        dep_name = os.path.basename(dep)
        if dep_name == binary.name:
            continue
        dst = helpers_dir / dep_name
        resolved = resolve_dep(dep, src_dir)
        if dep_name not in copied_names:
            if resolved is None:
                raise RuntimeError(f"Could not resolve dependency {dep} for {binary.name}")
            shutil.copy2(resolved, dst)
            os.chmod(dst, 0o755)
            copied_names.add(dep_name)
            queue.append((dst, resolved.parent))
        new_ref = f"@loader_path/{dep_name}"
        if dep != new_ref:
            subprocess.check_call(["install_name_tool", "-change", dep, new_ref, str(binary)])

    if binary.suffix in (".dylib", ".so"):
        subprocess.check_call(["install_name_tool", "-id", f"@loader_path/{binary.name}", str(binary)])

# Ensure llama-server has @loader_path in LC_RPATH
llama_bin = helpers_dir / "llama-server"
rpath_out = subprocess.check_output(["otool", "-l", str(llama_bin)], text=True)
if "@loader_path" not in rpath_out:
    subprocess.check_call(["install_name_tool", "-add_rpath", "@loader_path", str(llama_bin)])

print(f"Bundled {len(copied_names)} files in Contents/Helpers/")
PY

    # Verify zero /opt/homebrew or /usr/local links remain
    if otool -L "${HELPERS_DIR}"/* | grep -E "/opt/homebrew|/usr/local"; then
        echo "Error: Non-relocated Homebrew/local library path remains in Contents/Helpers/" >&2
        exit 1
    fi
else
    # Without the bundled engine Kondo can't organize anything, so never ship a build that lacks it.
    echo "Error: llama-server not found on this Mac, so the organizer engine can't be bundled." >&2
    echo "Install it with 'brew install llama.cpp' and run this script again." >&2
    exit 1
fi

# Detect Developer ID Application signing identity, fallback to ad-hoc
SIGN_IDENTITY="${KONDO_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_IDENTITY}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}' || true)"
fi

sign_item() {
    local target="$1"
    if [[ -n "${SIGN_IDENTITY}" ]]; then
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${target}"
    else
        codesign --force --sign - "${target}"
    fi
}

if [[ -n "${SIGN_IDENTITY}" ]]; then
    echo "==> Signing with identity: ${SIGN_IDENTITY}"
else
    echo "==> No Developer ID Application identity found; using ad-hoc signature (-)"
fi

# Sign Sparkle nested XPC services and helpers inside-out
SPARKLE_DST="${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework"
for nested in \
    "${SPARKLE_DST}/Versions/B/XPCServices/Installer.xpc" \
    "${SPARKLE_DST}/Versions/B/XPCServices/Downloader.xpc" \
    "${SPARKLE_DST}/Versions/B/Autoupdate" \
    "${SPARKLE_DST}/Versions/B/Updater.app" \
    "${SPARKLE_DST}"; do
    if [[ -e "${nested}" ]]; then
        sign_item "${nested}"
    fi
done

if [[ -d "${APP_BUNDLE}/Contents/Helpers" ]]; then
    for helper_lib in "${APP_BUNDLE}/Contents/Helpers"/*.dylib "${APP_BUNDLE}/Contents/Helpers"/*.so; do
        if [[ -f "${helper_lib}" ]]; then
            sign_item "${helper_lib}"
        fi
    done
fi
if [[ -x "${APP_BUNDLE}/Contents/Helpers/llama-server" ]]; then
    sign_item "${APP_BUNDLE}/Contents/Helpers/llama-server"
fi

sign_item "${APP_BUNDLE}"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

if [[ "${BUILD_DMG}" == "true" ]]; then
    echo "==> Building ${DMG_PATH}..."
    "${SCRIPT_DIR}/make-dmg.sh" "${APP_BUNDLE}" "${DMG_PATH}" "${APP_NAME}"
    echo ""
    echo "To notarize for public distribution:"
    echo "  xcrun notarytool submit \"${DMG_PATH}\" --keychain-profile \"kondo-notary\" --wait"
    echo "  xcrun stapler staple \"${DMG_PATH}\""
fi

echo "==> Done: ${APP_BUNDLE}"
