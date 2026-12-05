#!/bin/bash
set -uo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export LANG="en_US.UTF-8"
export LC_ALL="en_US.UTF-8"

CURRENT_HOME="${HOME:-$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}')}"
[ -n "$CURRENT_HOME" ] || CURRENT_HOME="/Users/$(/usr/bin/id -un)"
STATE_DIR="$CURRENT_HOME/Library/Application Support/ExternalDiskStartup"
LOCK_DIR="$STATE_DIR/.ai_proxy_launcher.lock"
BOOT_MARKER="$STATE_DIR/.ai_proxy_launcher_boot_id"

mkdir -p "$STATE_DIR"

# 防止重复实例并发运行
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  old_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    exit 0
  fi
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null || exit 0
fi
echo "$$" > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

get_boot_id() {
  /usr/sbin/sysctl -n kern.boottime 2>/dev/null \
    | /usr/bin/awk -F'sec = ' '{print $2}' \
    | /usr/bin/awk -F',' '{print $1}' \
    | /usr/bin/tr -d ' '
}

is_shadowrocket_connected() {
  /usr/sbin/scutil --nc list 2>/dev/null \
    | /usr/bin/grep -i "Shadowrocket" \
    | /usr/bin/grep -Fq "(Connected)"
}

is_app_running() {
  local app_path="$1"
  local bid=""
  if [ -f "$app_path/Contents/Info.plist" ]; then
    bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_path/Contents/Info.plist" 2>/dev/null || true)"
  fi
  if [ -n "$bid" ]; then
    /usr/bin/lsappinfo info -only pid "$bid" 2>/dev/null | /usr/bin/grep -Eq '"pid"=[0-9]+' && return 0
  fi
  local app_name
  app_name="$(basename "$app_path" .app)"
  /usr/bin/pgrep -x "$app_name" >/dev/null 2>&1
}

BOOT_ID="$(get_boot_id)"
if [ -n "$BOOT_ID" ] && [ -f "$BOOT_MARKER" ]; then
  LAST_BOOT_ID="$(cat "$BOOT_MARKER" 2>/dev/null || true)"
  if [ "$LAST_BOOT_ID" = "$BOOT_ID" ]; then
    # 本次开机已经联动启动过，不再重复拉起，避免打扰用户手动关闭软件
    exit 0
  fi
fi

# 1. 开机自动打开小火箭（如果已安装且当前尚未连接）
SHADOWROCKET_APP=""
for candidate in "/Applications/Shadowrocket.app" "$CURRENT_HOME/Applications/Shadowrocket.app"; do
  if [ -d "$candidate" ]; then
    SHADOWROCKET_APP="$candidate"
    break
  fi
done

if [ -n "$SHADOWROCKET_APP" ] && ! is_shadowrocket_connected; then
  if ! is_app_running "$SHADOWROCKET_APP"; then
    /usr/bin/open -a "$SHADOWROCKET_APP" >/dev/null 2>&1 || true
  fi
fi

# 2. 等待小火箭真正连接成功（VPN 状态变为 Connected）前，不启动任何桌面 AI 软件
while ! is_shadowrocket_connected; do
  /bin/sleep 2
done

# 路由与 DNS 稳定缓冲 2 秒
/bin/sleep 2

# 标记本次开机已完成联动启动
if [ -n "$BOOT_ID" ]; then
  printf '%s\n' "$BOOT_ID" > "$BOOT_MARKER"
fi

# 3. 依次错峰启动本机已安装的桌面 AI 软件（不抢焦点、已运行的跳过）
AI_APPS=(
  "/Applications/Antigravity.app"
  "/Applications/Claude.app"
  "/Applications/ChatGPT.app"
  "/Applications/Gemini.app"
  "/Applications/Antigravity IDE.app"
  "$CURRENT_HOME/Applications/Grok.app"
  "/Applications/Grok.app"
)

for app in "${AI_APPS[@]}"; do
  [ -d "$app" ] || continue
  if ! is_app_running "$app"; then
    /usr/bin/open -g -a "$app" >/dev/null 2>&1 || true
    /bin/sleep 1.5
  fi
done
