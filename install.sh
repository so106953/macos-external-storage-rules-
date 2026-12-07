#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VOL="${EXTERNAL_STORAGE_VOLUME:-/Volumes/wenjian}"
REBUILD_APP=0

if [ "${1:-}" = "--rebuild-app" ]; then
  REBUILD_APP=1
fi

CURRENT_HOME="${HOME:-$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}')}"
[ -n "$CURRENT_HOME" ] || CURRENT_HOME="/Users/$(/usr/bin/id -un)"

SUPPORT_DIR="$CURRENT_HOME/Library/Application Support/ExternalDiskStartup"
APP_DIR="$SUPPORT_DIR/ExternalStorageRouter.app"
LAUNCH_AGENT_DIR="$CURRENT_HOME/Library/LaunchAgents"
LAUNCH_AGENT_PLIST="$LAUNCH_AGENT_DIR/com.chuck.external-storage-router.plist"
AI_PROXY_LAUNCHER_PLIST="$LAUNCH_AGENT_DIR/com.chuck.ai-proxy-launcher.plist"
LOG_DIR="$CURRENT_HOME/Library/Logs"

copy_with_backup() {
  local src="$1"
  local dst="$2"
  mkdir -p "$(dirname "$dst")"
  if [ -e "$dst" ] && [ ! -L "$dst" ]; then
    if ! cmp -s "$src" "$dst"; then
      cp -p "$dst" "${dst}.bak"
    fi
  fi
  cp -p "$src" "$dst"
}

echo ">>> [1/5] 检查外置硬盘根目录: $VOL"
if /sbin/mount | /usr/bin/grep -Fq " on $VOL (" && [ -w "$VOL" ]; then
  mkdir -p \
    "$VOL/下载" \
    "$VOL/隔空投送" \
    "$VOL/桌面" \
    "$VOL/图片" \
    "$VOL/截图" \
    "$VOL/日志" \
    "$VOL/缓存" \
    "$VOL/微信" \
    "$VOL/游戏/平台客户端" \
    "$VOL/游戏/Steam" \
    "$VOL/游戏/Epic" \
    "$VOL/游戏/BattleNet" \
    "$VOL/游戏/CrossOver" \
    "$VOL/游戏/独立游戏" \
    "$VOL/游戏/AppStore" \
    "$VOL/游戏/运行数据/Steam" \
    "$VOL/游戏/运行数据/Epic" \
    "$VOL/游戏/运行数据/Battle.net" \
    "$VOL/游戏/运行数据/Blizzard" \
    "$VOL/游戏/运行数据/CrossOver" \
    "$VOL/游戏/运行数据/AppSupport" \
    "$VOL/游戏/运行数据/Caches" \
    "$VOL/游戏/运行数据/Logs" \
    "$VOL/游戏/运行数据/SavedState" \
    "$VOL/游戏/运行数据/Documents"

  cp -p "$SCRIPT_DIR/rules/GEMINI.md" "$VOL/GEMINI.md"
  cp -p "$SCRIPT_DIR/rules/AGENTS.md" "$VOL/AGENTS.md"
  cp -p "$SCRIPT_DIR/全机软件外置存储规则说明.md" "$VOL/全机软件外置存储规则说明.md"
  echo "    已补齐外置盘标准分类与游戏目录。"
else
  echo "    提示：未检测到已挂载且可写的外置盘 $VOL，先部署本机守护服务与 AI 规则（插盘后自动生效）。"
fi

echo ">>> [2/5] 安装 AI 全局规则文件 (Antigravity / Codex / Claude)..."
copy_with_backup "$SCRIPT_DIR/rules/GEMINI.md" "$CURRENT_HOME/.gemini/config/GEMINI.md"
copy_with_backup "$SCRIPT_DIR/rules/AGENTS.md" "$CURRENT_HOME/.codex/AGENTS.md"
copy_with_backup "$SCRIPT_DIR/rules/CLAUDE.md" "$CURRENT_HOME/.claude/CLAUDE.md"

echo ">>> [3/5] 部署统一外置路由脚本..."
mkdir -p "$SUPPORT_DIR" "$LOG_DIR"
cp -p "$SCRIPT_DIR/macos-router/storage-sync-router.sh" "$SUPPORT_DIR/storage-sync-router.sh"
cp -p "$SCRIPT_DIR/macos-router/launch-when-ready.sh" "$SUPPORT_DIR/launch-when-ready.sh"
cp -p "$SCRIPT_DIR/macos-router/ai-proxy-launcher.sh" "$SUPPORT_DIR/ai-proxy-launcher.sh"
cp -p "$SCRIPT_DIR/macos-router/auto-uninstall-cleaner.py" "$SUPPORT_DIR/auto-uninstall-cleaner.py"
chmod +x "$SUPPORT_DIR/storage-sync-router.sh" "$SUPPORT_DIR/launch-when-ready.sh" "$SUPPORT_DIR/ai-proxy-launcher.sh" "$SUPPORT_DIR/auto-uninstall-cleaner.py"

echo ">>> [4/5] 检查或构建 ExternalStorageRouter.app..."
if [ ! -d "$APP_DIR" ] || [ "$REBUILD_APP" -eq 1 ]; then
  mkdir -p "$APP_DIR/Contents/MacOS"
  cp -p "$SCRIPT_DIR/macos-router/Info.plist" "$APP_DIR/Contents/Info.plist"
  if command -v /usr/bin/cc >/dev/null 2>&1 && /usr/bin/cc -O2 "$SCRIPT_DIR/macos-router/ExternalStorageRouter.c" -o "$APP_DIR/Contents/MacOS/ExternalStorageRouter" 2>/dev/null; then
    echo "    已使用本机编译器构建 ExternalStorageRouter。"
  else
    cp -p "$SCRIPT_DIR/macos-router/ExternalStorageRouter.universal" "$APP_DIR/Contents/MacOS/ExternalStorageRouter"
    echo "    已安装通用双架构 ExternalStorageRouter 二进制。"
  fi
  chmod +x "$APP_DIR/Contents/MacOS/ExternalStorageRouter"
  /usr/bin/codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true
else
  echo "    保留现有 ExternalStorageRouter.app（避免重置系统权限授权；如需强制重建请传 --rebuild-app）。"
fi

echo ">>> [5/5] 注册并启动 LaunchAgent 守护服务..."
mkdir -p "$LAUNCH_AGENT_DIR"
/usr/bin/sed "s|__HOME__|$CURRENT_HOME|g" "$SCRIPT_DIR/macos-router/LaunchAgent.plist.template" > "$LAUNCH_AGENT_PLIST"
/usr/bin/sed "s|__HOME__|$CURRENT_HOME|g" "$SCRIPT_DIR/macos-router/com.chuck.ai-proxy-launcher.plist.template" > "$AI_PROXY_LAUNCHER_PLIST"

UID_NUM="$(/usr/bin/id -u)"
/bin/launchctl bootout "gui/$UID_NUM" "$LAUNCH_AGENT_PLIST" >/dev/null 2>&1 || true
/bin/launchctl bootstrap "gui/$UID_NUM" "$LAUNCH_AGENT_PLIST"
/bin/launchctl kickstart -k "gui/$UID_NUM/com.chuck.external-storage-router"

/bin/launchctl bootout "gui/$UID_NUM" "$AI_PROXY_LAUNCHER_PLIST" >/dev/null 2>&1 || true
/bin/launchctl bootstrap "gui/$UID_NUM" "$AI_PROXY_LAUNCHER_PLIST"

cat <<'EOF'

✅ 部署完成！新电脑首次使用请确认以下两项系统设置：
1. 若系统弹出“ExternalStorageRouter 想访问可移动宗卷/下载/桌面文件夹”或提示权限不足：
   打开『系统设置 -> 隐私与安全性 -> 文件与文件夹』，允许 ExternalStorageRouter 访问对应目录；
   若希望拖入 /Applications 的游戏自动搬家，请在『系统设置 -> 隐私与安全性 -> App 管理』允许 ExternalStorageRouter。
2. Mac App Store 大型游戏（>1GB）自动外置：
   打开 App Store -> 设置（Cmd + ,）-> 勾选“下载并安装大型 App 到独立存储盘”并选择 wenjian。
EOF
