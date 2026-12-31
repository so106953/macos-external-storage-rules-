#!/bin/bash
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
VOL="${EXTERNAL_STORAGE_VOLUME:-/Volumes/wenjian}"
LOCK_DIR="$REPO_DIR/.sync.lock"

/sbin/mount | /usr/bin/grep -Fq " on $VOL (" || exit 0
[ -w "$REPO_DIR" ] || exit 0
[ -d "$REPO_DIR/.git" ] || exit 0

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  old_pid=""
  if [ -f "$LOCK_DIR/pid" ]; then
    old_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  fi
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    exit 0
  fi
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null || exit 0
fi
echo "$$" > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

CURRENT_HOME="${HOME:-$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}')}"
[ -n "$CURRENT_HOME" ] || CURRENT_HOME="/Users/$(/usr/bin/id -un)"
HOME_ROOT="${ROUTER_TEST_HOME:-$CURRENT_HOME}"

sync_pair() {
  local a="$1"
  local b="$2"
  if [ -f "$a" ] && [ -f "$b" ]; then
    if ! cmp -s "$a" "$b"; then
      if [ "$a" -nt "$b" ]; then
        cp -p "$a" "$b"
      else
        cp -p "$b" "$a"
      fi
    fi
  elif [ -f "$a" ] && [ ! -e "$b" ]; then
    mkdir -p "$(dirname "$b")"
    cp -p "$a" "$b"
  elif [ -f "$b" ] && [ ! -e "$a" ]; then
    mkdir -p "$(dirname "$a")"
    cp -p "$b" "$a"
  fi
}

sync_pair "$HOME_ROOT/Library/Application Support/ExternalDiskStartup/storage-sync-router.sh" "$REPO_DIR/macos-router/storage-sync-router.sh"
sync_pair "$HOME_ROOT/Library/Application Support/ExternalDiskStartup/launch-when-ready.sh" "$REPO_DIR/macos-router/launch-when-ready.sh"
sync_pair "$VOL/全机软件外置存储规则说明.md" "$REPO_DIR/全机软件外置存储规则说明.md"
sync_pair "$VOL/外置存储与跨电脑使用说明.md" "$REPO_DIR/README.md"
sync_pair "$HOME_ROOT/.gemini/config/GEMINI.md" "$REPO_DIR/rules/GEMINI.md"
sync_pair "$HOME_ROOT/.codex/AGENTS.md" "$REPO_DIR/rules/AGENTS.md"
sync_pair "$HOME_ROOT/.claude/CLAUDE.md" "$REPO_DIR/rules/CLAUDE.md"

if [ -f "$REPO_DIR/rules/GEMINI.md" ] && { [ ! -f "$VOL/GEMINI.md" ] || ! cmp -s "$REPO_DIR/rules/GEMINI.md" "$VOL/GEMINI.md"; }; then
  cp -p "$REPO_DIR/rules/GEMINI.md" "$VOL/GEMINI.md"
fi
if [ -f "$REPO_DIR/rules/AGENTS.md" ] && { [ ! -f "$VOL/AGENTS.md" ] || ! cmp -s "$REPO_DIR/rules/AGENTS.md" "$VOL/AGENTS.md"; }; then
  cp -p "$REPO_DIR/rules/AGENTS.md" "$VOL/AGENTS.md"
fi

# Finder navigation: keep the fixed rule paths unchanged, but present them together
# through their existing verified aliases. Reapply Finder flags after cp -p sync.
hide_linked_root_rule_docs() {
  local name src link
  for name in AGENTS.md GEMINI.md 全机软件外置存储规则说明.md 外置存储与跨电脑使用说明.md; do
    src="$VOL/$name"
    link="$VOL/00-使用说明与导航/规则说明/$name"
    if [ -f "$src" ] && [ ! -L "$src" ] && [ -L "$link" ] &&
       [ "$(readlink "$link")" = "../../$name" ] && [ -f "$link" ]; then
      /usr/bin/chflags hidden "$src" 2>/dev/null || true
    fi
  done
}
hide_linked_root_rule_docs

chmod +x \
  "$REPO_DIR/install.sh" \
  "$REPO_DIR/sync-rules-repo.sh" \
  "$REPO_DIR/macos-router/storage-sync-router.sh" \
  "$REPO_DIR/macos-router/launch-when-ready.sh" 2>/dev/null || true

if [ -n "$(/usr/bin/git -C "$REPO_DIR" status --porcelain 2>/dev/null || true)" ]; then
  /usr/bin/git -C "$REPO_DIR" add -A >/dev/null 2>&1 || true
  /usr/bin/git -C "$REPO_DIR" commit -m "chore: 自动同步外置存储与全局规则 ($(/bin/date '+%Y-%m-%d %H:%M:%S'))" >/dev/null 2>&1 || true
fi

if /usr/bin/git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1; then
  ahead="$(/usr/bin/git -C "$REPO_DIR" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 1)"
  if [ "${ahead:-0}" -gt 0 ]; then
    GIT_SSH_COMMAND="/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=8" /usr/bin/git -C "$REPO_DIR" push -u origin main >/dev/null 2>&1 || true
  fi
fi
