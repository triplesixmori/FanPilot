#!/bin/bash
# Удаление службы. При остановке она возвращает все вентиляторы в авто.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Запустите так: sudo $0"; exit 1; }

PLIST="/Library/LaunchDaemons/com.fanpilot.daemon.plist"
launchctl bootout system "$PLIST" 2>/dev/null || true
rm -f "$PLIST" /Library/PrivilegedHelperTools/fanpilotd /var/run/fanpilotd.sock
rm -rf "/Library/Application Support/FanPilot"
echo "Служба удалена, вентиляторы под управлением системы."
