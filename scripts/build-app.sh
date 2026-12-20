#!/bin/bash
# Сборка FanPilot.app и службы fanpilotd в папку build/.
# Нужны Xcode или Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")/.."

# UNIVERSAL=1 — общая сборка для Apple Silicon и Intel (нужен полный Xcode).
ARGS=(-c release)
if [[ "${UNIVERSAL:-0}" == 1 ]]; then ARGS+=(--arch arm64 --arch x86_64); fi

swift build "${ARGS[@]}"
BIN="$(swift build "${ARGS[@]}" --show-bin-path)"

APP="build/FanPilot.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/FanPilot" "$APP/Contents/MacOS/FanPilot"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN/fanpilotd" build/fanpilotd

# VERSION=0.2.0 BUILD_NUMBER=7 — записать номер версии в Info.plist (так делает сборка выпуска).
if [[ -n "${VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-1}" "$APP/Contents/Info.plist"
fi

# Подпись ad-hoc: достаточно для запуска на своём Mac.
codesign --force --sign - "$APP"
codesign --force --sign - build/fanpilotd

echo "Готово:"
echo "  $APP"
echo "  build/fanpilotd"
echo "Дальше: sudo ./scripts/install-helper.sh  и  open $APP"
