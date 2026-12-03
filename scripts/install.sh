#!/bin/zsh
# 安装：编译 → 放到 ~/Applications → 注册为登录后自动运行的后台服务（无菜单栏图标）。
# 装好后关掉终端、重启电脑都一直生效；卸载用 scripts/uninstall.sh。
set -euo pipefail
cd "${0:A:h}/.."

LABEL=com.nanvon.codex-session-bar
DEST="$HOME/Applications/CodexSessionBar.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT="$HOME/Library/Application Support/CodexSessionBar"
PRICES="$HOME/.config/codex-session-bar/prices.json"
CODEX_ID=com.openai.codex

scripts/build-app.sh

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$SUPPORT" "${PRICES:h}"
[[ -d "$DEST" ]] && trash "$DEST"
cp -R build/CodexSessionBar.app "$DEST"

if [[ ! -f "$PRICES" ]]; then
  cp Resources/prices.example.json "$PRICES"
  echo "已生成价格配置：$PRICES"
fi

# Codex 正在运行且没有调试端口时，要重启一次才能生效
codex_pid=$(pgrep -f '/ChatGPT.app/Contents/MacOS/ChatGPT( |$)' | head -1 || true)
if [[ -n "$codex_pid" ]] && ! ps -o args= -p "$codex_pid" | grep -q -- '--remote-debugging-port='; then
  if read -q "?Codex 正在运行，需要重启一次才能显示统计（进行中的回复会中断）。现在重启吗？[y/N] "; then
    echo
    osascript -e "tell application id \"$CODEX_ID\" to quit"
    for _ in {1..75}; do pgrep -f '/ChatGPT.app/Contents/MacOS/ChatGPT( |$)' >/dev/null || break; sleep 0.2; done
    # 助手启动后看到这个标记，会用调试端口重新打开 Codex
    touch "$SUPPORT/launch-codex"
  else
    echo
    echo "下次打开 Codex 时生效。"
  fi
fi

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$DEST/Contents/MacOS/CodexSessionBar</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ProcessType</key>
	<string>Background</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "已安装：$DEST（后台运行，日志 ~/Library/Logs/CodexSessionBar.log）"
