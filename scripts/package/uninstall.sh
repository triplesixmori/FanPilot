#!/bin/bash
# Удаление FanPilot: sudo bash uninstall.sh
# При остановке служба возвращает все вентиляторы под управление системы.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Запустите так: sudo bash \"$0\""; exit 1; }

PLIST=/Library/LaunchDaemons/com.fanpilot.daemon.plist
pkill -x FanPilot 2>/dev/null || true
launchctl bootout system "$PLIST" 2>/dev/null || true
rm -f "$PLIST" /Library/PrivilegedHelperTools/fanpilotd /var/run/fanpilotd.sock
rm -rf "/Library/Application Support/FanPilot" /Applications/FanPilot.app
echo "FanPilot удалён, вентиляторы под управлением системы."
