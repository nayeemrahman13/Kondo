#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${APP_ROOT}"

LIVE=false
if [[ "${1:-}" == "--live" ]]; then
    LIVE=true
fi

echo "==> Running 27-site deterministic upload eval..."
swift test --filter realSiteUploadEvalRules

if [[ "${LIVE}" == "true" ]]; then
    SERVER_BIN="${KONDO_TEST_SERVER:-}"
    if [[ -z "${SERVER_BIN}" && -x "${APP_ROOT}/dist/Kondo.app/Contents/Helpers/llama-server" ]]; then
        SERVER_BIN="${APP_ROOT}/dist/Kondo.app/Contents/Helpers/llama-server"
    elif [[ -z "${SERVER_BIN}" ]] && command -v llama-server >/dev/null 2>&1; then
        SERVER_BIN="$(command -v llama-server)"
    fi
    if [[ -z "${SERVER_BIN}" || ! -x "${SERVER_BIN}" ]]; then
        echo "Error: llama-server binary not found. Set KONDO_TEST_SERVER or build Kondo.app first." >&2
        exit 1
    fi
    echo "==> Running live d1-2B real-site upload eval via ${SERVER_BIN}..."
    KONDO_TEST_SERVER="${SERVER_BIN}" swift test --filter 'realSiteUploadEvalLiveD1|rulesVsModelArbitrationScorecard'
fi
