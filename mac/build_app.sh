#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="${SCRIPT_DIR}/ToucanScroll"
BUILD_DIR="${SCRIPT_DIR}/build"
APP_NAME="ToucanScroll.app"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}"
INSTALL_DIR="/Applications"

INSTALL=0
LAUNCH=0
SIGN_IDENTITY="${SIGN_IDENTITY:-}"

usage() {
  cat <<EOF
Build ToucanScroll.app (macOS menu-bar smooth scroll app for Toucan2).

Usage:
  $(basename "$0") [--install] [--open]

Options:
  --install   Copy built ToucanScroll.app to /Applications/ToucanScroll.app
  --open      Launch ToucanScroll.app after building/installing
  -h, --help  Show this help

Environment:
  SIGN_IDENTITY  Optional codesign identity (default: auto-detect "ToucanScroll Dev" or ad-hoc "-")
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install) INSTALL=1 ;;
    --open)    LAUNCH=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
  shift
done

echo "==> Building ${APP_NAME}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

SWIFT_CACHE="${TMPDIR:-/tmp}/toucanscroll-swift-cache"
mkdir -p "${SWIFT_CACHE}"

TMPDIR="${TMPDIR:-/tmp}" swiftc -O \
  -module-cache-path "${SWIFT_CACHE}" \
  -framework AppKit \
  -framework CoreGraphics \
  -framework IOKit \
  -framework ServiceManagement \
  "${SRC_DIR}/main.swift" \
  -o "${APP_BUNDLE}/Contents/MacOS/ToucanScroll"

cp "${SRC_DIR}/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"

if [[ -z "${SIGN_IDENTITY}" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"ToucanScroll Dev"'; then
    SIGN_IDENTITY="ToucanScroll Dev"
  else
    SIGN_IDENTITY="-"
  fi
fi

echo "==> Signing with identity: ${SIGN_IDENTITY}"
codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"

echo "==> Built: ${APP_BUNDLE}"

TARGET_APP="${APP_BUNDLE}"
if [[ "${INSTALL}" -eq 1 ]]; then
  echo "==> Installing to ${INSTALL_DIR}/${APP_NAME}..."
  pkill -x ToucanScroll 2>/dev/null || true
  sleep 0.2
  rm -rf "${INSTALL_DIR}/${APP_NAME}"
  cp -R "${APP_BUNDLE}" "${INSTALL_DIR}/${APP_NAME}"
  TARGET_APP="${INSTALL_DIR}/${APP_NAME}"
  echo "==> Installed: ${TARGET_APP}"
fi

if [[ "${LAUNCH}" -eq 1 ]]; then
  echo "==> Launching ${TARGET_APP}..."
  open "${TARGET_APP}"
fi
