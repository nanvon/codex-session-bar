#!/bin/zsh
# 卸载：停掉后台服务、移除开机启动和应用；Codex 如果正以调试端口运行，正常退出后以普通方式重新打开。
# 价格配置 ~/.config/codex-session-bar/prices.json 保留，不需要可自行删除。
set -euo pipefail

LABEL=com.nanvon.codex-session-bar
DEST="$HOME/Applications/CodexSessionBar.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT="$HOME/Library/Application Support/CodexSessionBar"
CODEX_ID=com.openai.codex

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
[[ -f "$PLIST" ]] && trash "$PLIST"
[[ -d "$DEST" ]] && trash "$DEST"
[[ -d "$SUPPORT" ]] && trash "$SUPPORT"

codex_pid=$(pgrep -f '/ChatGPT.app/Contents/MacOS/ChatGPT( |$)' | head -1 || true)
if [[ -n "$codex_pid" ]] && ps -o args= -p "$codex_pid" | grep -q -- '--remote-debugging-port='; then
  if read -q "?Codex 仍开着调试端口，重启一次即可完全恢复（进行中的回复会中断）。现在重启吗？[y/N] "; then
    echo
    osascript -e "tell application id \"$CODEX_ID\" to quit"
    for _ in {1..75}; do pgrep -f '/ChatGPT.app/Contents/MacOS/ChatGPT( |$)' >/dev/null || break; sleep 0.2; done
    open -b "$CODEX_ID"
  else
    echo
    echo "下次退出 Codex 后恢复原样。"
  fi
fi
echo "已卸载"
