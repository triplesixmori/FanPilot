#!/bin/bash
# Установка FanPilot из готовой сборки:
#   sudo bash install.sh
# Ставит приложение в /Applications, службу управления вентиляторами — в launchd.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Запустите так: sudo bash \"$0\""; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
USER_NAME="${SUDO_USER:-$(stat -f %Su /dev/console)}"
PLIST=/Library/LaunchDaemons/com.fanpilot.daemon.plist

# Файлы скачаны из интернета: снимаем карантин, иначе macOS не даст их запустить.
xattr -dr com.apple.quarantine "$HERE" 2>/dev/null || true

echo "Устанавливаю службу…"
launchctl bootout system "$PLIST" 2>/dev/null || true
install -d -m 755 -o root -g wheel /Library/PrivilegedHelperTools
install -m 755 -o root -g wheel "$HERE/fanpilotd" /Library/PrivilegedHelperTools/fanpilotd
install -m 644 -o root -g wheel "$HERE/com.fanpilot.daemon.plist" "$PLIST"
launchctl bootstrap system "$PLIST"

echo "Копирую приложение в /Applications…"
pkill -x FanPilot 2>/dev/null || true
rm -rf /Applications/FanPilot.app
ditto "$HERE/FanPilot.app" /Applications/FanPilot.app

sleep 1
if [[ -S /var/run/fanpilotd.sock ]]; then
  echo "Служба запущена."
else
  echo "Служба не запустилась. Журнал: /var/log/fanpilotd.log"
fi

# Запускаем приложение от имени пользователя, а не root.
launchctl asuser "$(id -u "$USER_NAME")" sudo -u "$USER_NAME" open /Applications/FanPilot.app || true
echo "Готово. Значок FanPilot — в строке меню справа вверху."
