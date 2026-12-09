#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_NAME="ToucanTrackpad"
APP_BUNDLE="${PROJECT_DIR}/build/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

cd "${PROJECT_DIR}"

echo "Building ${APP_NAME} (release)..."
swift build -c release "$@"
BIN_PATH="$(swift build -c release "$@" --show-bin-path)/${APP_NAME}"

if [[ ! -f "${BIN_PATH}" ]]; then
    echo "Error: Built binary not found at ${BIN_PATH}" >&2
    exit 1
fi

echo "Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
cp "${PROJECT_DIR}/Resources/Info.plist" "${CONTENTS_DIR}/Info.plist"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"
xattr -cr "${APP_BUNDLE}" 2>/dev/null || true

echo "Ad-hoc codesigning ${APP_BUNDLE}..."
codesign --force --deep --sign - "${APP_BUNDLE}"

if [[ -x "${LSREGISTER}" ]]; then
    echo "Registering with LaunchServices..."
    "${LSREGISTER}" -f "${APP_BUNDLE}" 2>/dev/null || true
fi

echo "Done: ${APP_BUNDLE}"
