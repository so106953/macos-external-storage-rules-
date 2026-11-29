#!/bin/sh
# 启动所需的检查器留在内置盘；外置盘未挂载时正常退出，避免报错和循环重试。
VOLUME_PATH="${EXTERNAL_STARTUP_VOLUME:-/Volumes/wenjian}"
/sbin/mount | /usr/bin/grep -Fq " on $VOLUME_PATH (" || exit 0
case "$1" in
  xianyu)
    SERVICE_PATH="$VOLUME_PATH/AI/闲鱼经营助手/接待服务.py"
    [ -r "$SERVICE_PATH" ] || exit 0
    /usr/bin/head -c 1 "$SERVICE_PATH" >/dev/null 2>&1 || exit 0
    exec /usr/bin/caffeinate -i /usr/bin/python3 -B "$SERVICE_PATH"
    ;;
  claude)
    [ -d "$VOLUME_PATH/cloude" ] || exit 0
    [ -d /Applications/Claude.app ] || exit 0
    [ -e "$HOME/.claude.json" ] || exit 0
    /usr/bin/pgrep -f '^/Applications/Claude.app/Contents/MacOS/Claude$' >/dev/null && exit 0
    exec /usr/bin/open -g -a /Applications/Claude.app
    ;;
  check)
    echo "外置盘已挂载，启动条件正常"
    ;;
esac
