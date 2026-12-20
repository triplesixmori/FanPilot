#!/bin/bash
# Сборка FanPilot.app и службы fanpilotd в папку build/.
# Нужны Xcode или Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)"

APP="build/FanPilot.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/FanPilot" "$APP/Contents/MacOS/FanPilot"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN/fanpilotd" build/fanpilotd

# Подпись ad-hoc: достаточно для запуска на своём Mac.
codesign --force --sign - "$APP"
codesign --force --sign - build/fanpilotd

echo "Готово:"
echo "  $APP"
echo "  build/fanpilotd"
echo "Дальше: sudo ./scripts/install-helper.sh  и  open $APP"
