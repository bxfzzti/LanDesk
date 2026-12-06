#!/bin/bash
set -euo pipefail

# Installs or removes a system-wide LaunchAgent for LanDeskHost covering BOTH
# pre-login LoginWindow and logged-in Aqua GUI sessions.
# Note: Requires root privileges (sudo). After installation, remember to allow
# Screen Recording and Accessibility for /Applications/LanDeskHost.app in
# System Settings -> Privacy & Security when logged into the desktop session.

PLIST_PATH="/Library/LaunchAgents/com.landesk.host.plist"
HOST_BIN="/Applications/LanDeskHost.app/Contents/MacOS/LanDeskHost"
LABEL="com.landesk.host"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本："
  echo "  sudo bash $0 ${1:-}"
  exit 1
fi

if [ "${1:-}" = "--uninstall" ]; then
  launchctl bootout system/"$LABEL" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  echo "✓ 已卸载系统级 LoginWindow LaunchAgent: $PLIST_PATH"
  exit 0
fi

if [ ! -x "$HOST_BIN" ]; then
  echo "错误：未找到 $HOST_BIN，请先将 LanDeskHost.app 安装到 /Applications/LanDeskHost.app"
  exit 1
fi

cat > "$PLIST_PATH" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.landesk.host</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/LanDeskHost.app/Contents/MacOS/LanDeskHost</string>
    </array>
    <key>LimitLoadToSessionType</key>
    <array>
        <string>Aqua</string>
        <string>LoginWindow</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
PLIST

chown root:wheel "$PLIST_PATH"
chmod 644 "$PLIST_PATH"

echo "✓ 已安装支持 LoginWindow + Aqua 的 LaunchAgent：$PLIST_PATH"
echo "说明："
echo "  1. 下次注销或重启进入登录界面（LoginWindow）时，LanDeskHost 将自动就绪；"
echo "  2. 首次使用仍需在桌面会话 系统设置 → 隐私与安全性 中为 LanDeskHost 勾选「屏幕录制」与「辅助功能」；"
echo "  3. 如需移除，运行：sudo bash $0 --uninstall"
