#!/bin/bash
# Установка службы fanpilotd (LaunchDaemon от root). Запускать через sudo.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Запустите так: sudo $0"; exit 1; }
cd "$(dirname "$0")/.."

SRC="build/fanpilotd"
DEST="/Library/PrivilegedHelperTools/fanpilotd"
PLIST="/Library/LaunchDaemons/com.fanpilot.daemon.plist"

[[ -x "$SRC" ]] || { echo "Нет $SRC. Сначала выполните ./scripts/build-app.sh"; exit 1; }

launchctl bootout system "$PLIST" 2>/dev/null || true
install -d -m 755 -o root -g wheel /Library/PrivilegedHelperTools
install -m 755 -o root -g wheel "$SRC" "$DEST"
install -m 644 -o root -g wheel Resources/com.fanpilot.daemon.plist "$PLIST"
launchctl bootstrap system "$PLIST"

sleep 1
if [[ -S /var/run/fanpilotd.sock ]]; then
  echo "Служба запущена. Журнал: /var/log/fanpilotd.log"
else
  echo "Служба не создала сокет. Смотрите /var/log/fanpilotd.log"
  exit 1
fi
