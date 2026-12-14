#!/bin/bash
set -uo pipefail
shopt -s nullglob dotglob

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export LANG="en_US.UTF-8"
export LC_ALL="en_US.UTF-8"

VOL="${EXTERNAL_STORAGE_VOLUME:-/Volumes/wenjian}"
CURRENT_HOME="${HOME:-$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}')}"
[ -n "$CURRENT_HOME" ] || CURRENT_HOME="/Users/$(/usr/bin/id -un)"
HOME_ROOT="${ROUTER_TEST_HOME:-$CURRENT_HOME}"
STATE_DIR="${ROUTER_TEST_STATE_DIR:-$HOME_ROOT/Library/Application Support/ExternalDiskStartup}"
LOCK_DIR="$STATE_DIR/.router.lock"

mkdir -p "$STATE_DIR"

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

is_volume_mounted() {
  if [ "${ROUTER_FORCE_MOUNT_STATE:-}" = "mounted" ]; then
    return 0
  elif [ "${ROUTER_FORCE_MOUNT_STATE:-}" = "unmounted" ]; then
    return 1
  fi
  /sbin/mount | /usr/bin/grep -Fq " on $VOL ("
}

has_volume_access() {
  [ "${ROUTER_FORCE_NO_ACCESS:-0}" = "1" ] && return 1
  if [ "${ROUTER_FORCE_MOUNT_STATE:-}" = "mounted" ]; then
    [ -d "$VOL" ] && [ -w "$VOL" ]
    return $?
  fi
  ls "$VOL/AI" >/dev/null 2>&1 && [ -w "$VOL/AI" ]
}

is_path_in_use() {
  local target="$1"
  if [ -d "$target" ]; then
    /usr/sbin/lsof +D "$target" >/dev/null 2>&1
    return $?
  elif [ -f "$target" ]; then
    /usr/sbin/lsof -t -- "$target" >/dev/null 2>&1
    return $?
  fi
  return 1
}

is_recently_modified() {
  [ "${ROUTER_DISABLE_RECENT_CHECK:-0}" = "1" ] && return 1
  local target="$1"
  [ -e "$target" ] || return 1
  [ -n "$(/usr/bin/find "$target" -maxdepth 0 -mmin -15 2>/dev/null)" ]
}

if [ -z "${ROUTER_FORCE_MOUNT_STATE:-}" ] && [ -z "${ROUTER_TEST_HOME:-}" ] && ! is_volume_mounted; then
  boot_sec="$(/usr/sbin/sysctl -n kern.boottime 2>/dev/null | /usr/bin/awk -F'sec = ' '{print $2}' | /usr/bin/awk -F',' '{print $1}' | /usr/bin/tr -d ' ')"
  now_sec="$(/bin/date +%s)"
  if [[ "$boot_sec" =~ ^[0-9]+$ ]] && [[ "$now_sec" =~ ^[0-9]+$ ]] && [ $((now_sec - boot_sec)) -lt 90 ]; then
    for _ in 1 2 3 4 5; do
      /bin/sleep 1
      is_volume_mounted && break
    done
  fi
fi

if is_volume_mounted; then
  if ! has_volume_access; then
    LOG_FILE="$HOME_ROOT/Library/Logs/external-storage-router.err.log"
    MSG="[提示] 外置盘已挂载，但 ExternalStorageRouter 尚未获得可移动宗卷访问权限；请在系统弹窗或『系统设置 -> 隐私与安全性 -> 文件与文件夹』中允许访问。"
    if ! tail -n 1 "$LOG_FILE" 2>/dev/null | grep -Fq "尚未获得可移动宗卷访问权限"; then
      echo "$(date '+%F %T') $MSG" >&2
    fi
    exit 0
  fi
fi

sync_agy_conversations_dir() {
  local local_dir="$1"
  local ext_dir="$2"
  mkdir -p "$local_dir"

  if is_volume_mounted; then
    mkdir -p "$ext_dir"
    local item base ext_item
    for item in "$local_dir"/*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      base="$(basename "$item")"
      case "$base" in
        .|..|.DS_Store|*.db-wal|*.db-shm|*.tmp|*.bak_tmp)
          continue
          ;;
      esac
      if [ -f "$item" ] && [ ! -L "$item" ]; then
        if [[ "$base" == *.db ]] && { [ -e "${item}-wal" ] || [ -e "${item}-shm" ] || is_path_in_use "$item" || is_recently_modified "$item"; }; then
          rm -f "$ext_dir/$base.bak_tmp"
          if /usr/bin/sqlite3 "$item" ".timeout 2000" ".backup '$ext_dir/$base.bak_tmp'" >/dev/null 2>&1; then
            mv -f "$ext_dir/$base.bak_tmp" "$ext_dir/$base"
          else
            rm -f "$ext_dir/$base.bak_tmp"
          fi
        else
          if cp -p "$item" "$ext_dir/$base.tmp" && mv -f "$ext_dir/$base.tmp" "$ext_dir/$base" && [ -e "$ext_dir/$base" ]; then
            ln -sfn "$ext_dir/$base" "$item"
          else
            rm -f "$ext_dir/$base.tmp"
          fi
        fi
      fi
    done

    for ext_item in "$ext_dir"/*; do
      [ -e "$ext_item" ] || continue
      base="$(basename "$ext_item")"
      case "$base" in
        .|..|.DS_Store|*.tmp|*.bak_tmp|*.db-wal|*.db-shm)
          continue
          ;;
      esac
      if [ ! -e "$local_dir/$base" ] && [ ! -L "$local_dir/$base" ]; then
        ln -s "$ext_item" "$local_dir/$base"
      fi
    done
  else
    local item
    for item in "$local_dir"/*; do
      if [ -L "$item" ] && [ ! -e "$item" ]; then
        rm -f "$item"
      fi
    done
  fi
}

sync_agy_brain_dir() {
  local local_dir="$1"
  local conv_dir="$2"
  local ext_dir="$3"
  mkdir -p "$local_dir"

  if is_volume_mounted; then
    mkdir -p "$ext_dir"
    local item base ext_item
    for item in "$local_dir"/*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      base="$(basename "$item")"
      case "$base" in
        .|..|.DS_Store)
          continue
          ;;
      esac
      if [ ! -L "$item" ] && [ -e "$item" ]; then
        if [ "$base" = "tempmediaStorage" ] || [ -e "$conv_dir/${base}.db-wal" ] || [ -e "$conv_dir/${base}.db-shm" ] || is_recently_modified "$conv_dir/${base}.db" || is_path_in_use "$item"; then
          if [ -d "$item" ]; then
            mkdir -p "$ext_dir/$base"
            /usr/bin/rsync -a "$item/" "$ext_dir/$base/"
          else
            /usr/bin/rsync -a "$item" "$ext_dir/"
          fi
        else
          if [ -d "$item" ]; then
            mkdir -p "$ext_dir/$base"
            if /usr/bin/rsync -a "$item/" "$ext_dir/$base/"; then
              rm -rf "$item"
              ln -sfn "$ext_dir/$base" "$item"
            fi
          else
            if /usr/bin/rsync -a "$item" "$ext_dir/"; then
              rm -f "$item"
              ln -sfn "$ext_dir/$base" "$item"
            fi
          fi
        fi
      fi
    done

    for ext_item in "$ext_dir"/*; do
      [ -e "$ext_item" ] || continue
      base="$(basename "$ext_item")"
      case "$base" in
        .|..|.DS_Store|tempmediaStorage)
          continue
          ;;
      esac
      if [ ! -e "$local_dir/$base" ] && [ ! -L "$local_dir/$base" ]; then
        ln -s "$ext_item" "$local_dir/$base"
      fi
    done
  else
    local item
    for item in "$local_dir"/*; do
      if [ -L "$item" ] && [ ! -e "$item" ]; then
        rm -f "$item"
      fi
    done
  fi
}

sync_codex_sessions() {
  local local_dir="$HOME_ROOT/.codex/sessions"
  local ext_dir="$VOL/codex-data/sessions"
  mkdir -p "$local_dir"

  if is_volume_mounted; then
    mkdir -p "$ext_dir"
    local file rel ext_file
    while IFS= read -r -d '' file; do
      rel="${file#$local_dir/}"
      mkdir -p "$(dirname "$ext_dir/$rel")"
      if is_path_in_use "$file"; then
        if cp -p "$file" "$ext_dir/$rel.tmp" && mv -f "$ext_dir/$rel.tmp" "$ext_dir/$rel"; then
          :
        else
          rm -f "$ext_dir/$rel.tmp"
        fi
      else
        if cp -p "$file" "$ext_dir/$rel.tmp" && mv -f "$ext_dir/$rel.tmp" "$ext_dir/$rel" && [ -e "$ext_dir/$rel" ]; then
          ln -sfn "$ext_dir/$rel" "$file"
        else
          rm -f "$ext_dir/$rel.tmp"
        fi
      fi
    done < <(find "$local_dir" -type f -name "*.jsonl" -print0 2>/dev/null)

    while IFS= read -r -d '' ext_file; do
      rel="${ext_file#$ext_dir/}"
      mkdir -p "$(dirname "$local_dir/$rel")"
      if [ ! -e "$local_dir/$rel" ] && [ ! -L "$local_dir/$rel" ]; then
        ln -s "$ext_file" "$local_dir/$rel"
      fi
    done < <(find "$ext_dir" -type f -name "*.jsonl" -print0 2>/dev/null)
  else
    local link
    while IFS= read -r -d '' link; do
      if [ ! -e "$link" ]; then
        rm -f "$link"
      fi
    done < <(find "$local_dir" -type l -print0 2>/dev/null)
  fi
}

sync_flat_items() {
  local local_dir="$1"
  local ext_dir="$2"

  if [ -L "$local_dir" ]; then
    rm -f "$local_dir"
  fi
  mkdir -p "$local_dir"

  if is_volume_mounted; then
    mkdir -p "$ext_dir"
    local item base ext_item
    for item in "$local_dir"/*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      base="$(basename "$item")"
      case "$base" in
        .|..|.DS_Store)
          continue
          ;;
      esac
      if [ ! -L "$item" ] && [ -e "$item" ]; then
        if ! is_path_in_use "$item"; then
          if /usr/bin/rsync -a "$item" "$ext_dir/"; then
            rm -rf "$item"
            ln -sfn "$ext_dir/$base" "$item"
          fi
        fi
      fi
    done

    for ext_item in "$ext_dir"/*; do
      [ -e "$ext_item" ] || continue
      base="$(basename "$ext_item")"
      case "$base" in
        .|..|.DS_Store)
          continue
          ;;
      esac
      if [ ! -e "$local_dir/$base" ] && [ ! -L "$local_dir/$base" ]; then
        ln -s "$ext_item" "$local_dir/$base"
      fi
    done
  else
    local item
    for item in "$local_dir"/*; do
      if [ -L "$item" ] && [ ! -e "$item" ]; then
        rm -f "$item"
      fi
    done
  fi
}

route_cache_dir() {
  local local_dir="$1"
  local ext_dir="$2"

  if is_volume_mounted; then
    mkdir -p "$(dirname "$local_dir")" "$ext_dir"
    if [ -L "$local_dir" ]; then
      local cur_target
      cur_target="$(readlink "$local_dir" 2>/dev/null || true)"
      if [ "$cur_target" != "$ext_dir" ]; then
        rm -f "$local_dir"
        ln -sfn "$ext_dir" "$local_dir"
      fi
    elif [ -d "$local_dir" ]; then
      if /usr/bin/rsync -a "$local_dir/" "$ext_dir/"; then
        if ! is_path_in_use "$local_dir"; then
          rm -rf "$local_dir"
          ln -sfn "$ext_dir" "$local_dir"
        fi
      fi
    elif [ ! -e "$local_dir" ]; then
      ln -sfn "$ext_dir" "$local_dir"
    fi
  else
    if [ -L "$local_dir" ]; then
      rm -f "$local_dir"
      mkdir -p "$local_dir"
    elif [ ! -e "$local_dir" ]; then
      mkdir -p "$local_dir"
    fi
  fi
}

route_optional_cache() {
  local parent_dir="$1"
  local local_dir="$2"
  local ext_dir="$3"
  if [ -d "$parent_dir" ]; then
    route_cache_dir "$local_dir" "$ext_dir"
  fi
}

route_if_present() {
  local local_dir="$1"
  local ext_dir="$2"
  if is_volume_mounted; then
    if [ -e "$local_dir" ] || [ -L "$local_dir" ] || [ -d "$ext_dir" ]; then
      route_cache_dir "$local_dir" "$ext_dir"
    fi
  else
    if [ -L "$local_dir" ]; then
      rm -f "$local_dir"
      mkdir -p "$local_dir"
    fi
  fi
}

route_electron_app_caches() {
  local app_dir="$1"
  local ext_base="$2"
  [ -d "$app_dir" ] || return 0

  route_cache_dir "$app_dir/Cache" "$ext_base/Cache"
  route_cache_dir "$app_dir/Code Cache" "$ext_base/CodeCache"

  local sub_name
  for sub_name in CachedData CachedExtensionVSIXs component_crx_cache GPUCache GraphiteDawnCache; do
    route_if_present "$app_dir/$sub_name" "$ext_base/$sub_name"
  done

  if [ -d "$app_dir/Partitions" ]; then
    local part_dir part_name
    for part_dir in "$app_dir/Partitions"/*; do
      [ -d "$part_dir" ] && [ ! -L "$part_dir" ] || continue
      part_name="$(basename "$part_dir")"
      case "$part_name" in
        .|..|.DS_Store)
          continue
          ;;
      esac
      route_cache_dir "$part_dir/Cache" "$ext_base/Partitions/$part_name/Cache"
      route_cache_dir "$part_dir/Code Cache" "$ext_base/Partitions/$part_name/CodeCache"
    done
  fi
}

sync_screencapture_location() {
  local local_shot_dir="$HOME_ROOT/Pictures/临时截图"
  local ext_shot_dir="$VOL/截图"

  if is_volume_mounted; then
    mkdir -p "$ext_shot_dir"
    if [ -d "$local_shot_dir" ] && ls "$local_shot_dir" >/dev/null 2>&1; then
      local item base dest
      for item in "$local_shot_dir"/*; do
        [ -e "$item" ] || continue
        base="$(basename "$item")"
        case "$base" in
          .*)
            continue
            ;;
        esac
        if [ ! -L "$item" ] && ! is_path_in_use "$item"; then
          dest="$ext_shot_dir/$base"
          if [ -e "$dest" ]; then
            dest="$ext_shot_dir/${base}_$(date +%Y%m%d_%H%M%S)"
          fi
          if /usr/bin/rsync -a "$item" "$dest"; then
            rm -rf "$item"
          fi
        fi
      done
      if [ -z "$(ls -A "$local_shot_dir" 2>/dev/null)" ]; then
        rmdir "$local_shot_dir" 2>/dev/null || true
      fi
    fi

    if [ -z "${ROUTER_TEST_HOME:-}" ]; then
      local cur_loc
      cur_loc="$(/usr/bin/defaults read com.apple.screencapture location 2>/dev/null || true)"
      if [ "$cur_loc" != "$ext_shot_dir" ]; then
        /usr/bin/defaults write com.apple.screencapture location "$ext_shot_dir"
        /usr/bin/killall SystemUIServer 2>/dev/null || true
      fi
    fi
  else
    mkdir -p "$local_shot_dir" 2>/dev/null || true
    if [ -z "${ROUTER_TEST_HOME:-}" ]; then
      local cur_loc
      cur_loc="$(/usr/bin/defaults read com.apple.screencapture location 2>/dev/null || true)"
      if [ "$cur_loc" != "$local_shot_dir" ]; then
        /usr/bin/defaults write com.apple.screencapture location "$local_shot_dir"
        /usr/bin/killall SystemUIServer 2>/dev/null || true
      fi
    fi
  fi
}

is_airdrop_item() {
  local target="$1"
  local qval=""
  qval="$(/usr/bin/xattr -p com.apple.quarantine "$target" 2>/dev/null || true)"
  case "$qval" in
    *sharingd*|*AirDrop*)
      return 0
      ;;
  esac
  return 1
}

sweep_downloads_to_external() {
  local dl_dir="$HOME_ROOT/Downloads"
  local ext_dl_dir="$VOL/下载"
  local ext_airdrop_dir="$VOL/隔空投送"

  is_volume_mounted || return 0
  [ -d "$dl_dir" ] || return 0
  ls "$dl_dir" >/dev/null 2>&1 || return 0

  mkdir -p "$ext_dl_dir" "$ext_airdrop_dir"
  local item base dest target_root
  for item in "$dl_dir"/*; do
    [ -e "$item" ] || continue
    [ -L "$item" ] && continue
    base="$(basename "$item")"
    case "$base" in
      .*|*.download|*.crdownload|*.part|*.partial|*.tmp|*.sb-*|*.airdrop)
        continue
        ;;
    esac
    if is_path_in_use "$item"; then
      continue
    fi
    if is_airdrop_item "$item"; then
      target_root="$ext_airdrop_dir"
    else
      target_root="$ext_dl_dir"
    fi
    dest="$target_root/$base"
    if [ -e "$dest" ]; then
      dest="$target_root/${base}_$(date +%Y%m%d_%H%M%S)"
    fi
    if /usr/bin/rsync -a "$item" "$dest"; then
      rm -rf "$item"
    fi
  done
}

sweep_desktop_to_external() {
  local desk_dir="$HOME_ROOT/Desktop"
  local ext_desk_dir="$VOL/桌面"

  is_volume_mounted || return 0
  [ -d "$desk_dir" ] || return 0
  ls "$desk_dir" >/dev/null 2>&1 || return 0

  mkdir -p "$ext_desk_dir"
  local item base dest now_ts newest_mtime
  now_ts="$(/bin/date +%s)"
  for item in "$desk_dir"/*; do
    [ -e "$item" ] || continue
    [ -L "$item" ] && continue
    base="$(basename "$item")"
    case "$base" in
      .*|*.download|*.crdownload|*.part|*.partial|*.tmp|*.sb-*|*.airdrop)
        continue
        ;;
    esac
    if is_path_in_use "$item"; then
      continue
    fi
    if [ "${ROUTER_DISABLE_RECENT_CHECK:-0}" != "1" ]; then
      if [ -d "$item" ]; then
        newest_mtime="$(/usr/bin/find "$item" -exec /usr/bin/stat -f %m {} + 2>/dev/null | /usr/bin/sort -nr | /usr/bin/head -n 1)"
      else
        newest_mtime="$(/usr/bin/stat -f %m "$item" 2>/dev/null || echo 0)"
      fi
      if [[ "$newest_mtime" =~ ^[0-9]+$ ]] && [ $((now_ts - newest_mtime)) -lt 30 ]; then
        continue
      fi
    fi
    dest="$ext_desk_dir/$base"
    if [ -e "$dest" ]; then
      dest="$ext_desk_dir/${base}_$(date +%Y%m%d_%H%M%S)"
    fi
    if /usr/bin/rsync -a "$item" "$dest"; then
      rm -rf "$item"
    fi
  done
}

# 1. Antigravity 桌面版
sync_agy_conversations_dir "$HOME_ROOT/.gemini/antigravity/conversations" "$VOL/AI/Gemini/Data/conversations"
sync_agy_brain_dir "$HOME_ROOT/.gemini/antigravity/brain" "$HOME_ROOT/.gemini/antigravity/conversations" "$VOL/AI/Gemini/Data/brain"
# 插件市场安装需要从 cache/marketplaces 同盘 rename 到 ~/.gemini/config/plugins，保留内置盘避免 cross-device link（仅约 11MB）
# route_cache_dir "$HOME_ROOT/.gemini/antigravity/cache" "$VOL/AI/Gemini/Data/cache"

# 2. Antigravity IDE 版（存在时同步与外置）
if [ -d "$HOME_ROOT/.gemini/antigravity-ide" ]; then
  sync_agy_conversations_dir "$HOME_ROOT/.gemini/antigravity-ide/conversations" "$VOL/AI/Gemini/Data-IDE/conversations"
  sync_agy_brain_dir "$HOME_ROOT/.gemini/antigravity-ide/brain" "$HOME_ROOT/.gemini/antigravity-ide/conversations" "$VOL/AI/Gemini/Data-IDE/brain"
  # 同样保留内置盘，避免插件安装跨盘 rename 报错
  # route_cache_dir "$HOME_ROOT/.gemini/antigravity-ide/cache" "$VOL/AI/Gemini/Data-IDE/cache"
fi

# 3. Codex 会话、生图与缓存
sync_codex_sessions
sync_flat_items "$HOME_ROOT/.codex/archived_sessions" "$VOL/codex-data/archived_sessions"
sync_flat_items "$HOME_ROOT/.codex/generated_images" "$VOL/codex-data/generated_images"
route_cache_dir "$HOME_ROOT/.codex/cache" "$VOL/codex-data/cache"

# 4. Claude 会话
if [ -d "$HOME_ROOT/Library/Application Support/Claude" ]; then
  sync_flat_items "$HOME_ROOT/Library/Application Support/Claude/local-agent-mode-sessions" "$VOL/cloude/对话/local-agent-mode-sessions"
  sync_flat_items "$HOME_ROOT/Library/Application Support/Claude/claude-code-sessions" "$VOL/cloude/对话/claude-code-sessions"
fi

# 5. Electron / Chromium 桌面软件通用缓存引擎
route_electron_app_caches "$HOME_ROOT/Library/Application Support/antigravity" "$VOL/AI/Gemini/Data/app-cache"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/Antigravity IDE" "$VOL/antigravity/缓存/IDE-app-cache"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/Codex" "$VOL/codex-data/app-cache"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/Claude" "$VOL/cloude/缓存"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/微信开发者工具" "$VOL/缓存/微信开发者工具/app-cache"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/com.meta.endo" "$VOL/缓存/Muse-app-cache"

# 6. 其余已装软件专属缓存、快照与日志
# Gemini.app 核心 CoreData 状态库必须留在内置盘防热拔盘 SIGBUS，有盘时做单向安全热备
backup_gemini_macos_store() {
  local local_gemini="$HOME_ROOT/Library/Caches/com.google.GeminiMacOS/Gemini"
  local ext_gemini="$VOL/缓存/GeminiMacOS"
  [ -d "$HOME_ROOT/Library/Caches/com.google.GeminiMacOS" ] || return 0
  if [ -L "$local_gemini" ]; then
    if ! is_path_in_use "$local_gemini"; then
      rm -f "$local_gemini"
      mkdir -p "$local_gemini"
      if is_volume_mounted && [ -d "$ext_gemini" ]; then
        /usr/bin/rsync -a "$ext_gemini/" "$local_gemini/" 2>/dev/null || true
      fi
    fi
  elif is_volume_mounted && [ -d "$local_gemini" ]; then
    mkdir -p "$ext_gemini"
    /usr/bin/rsync -a --exclude='*-wal' --exclude='*-shm' "$local_gemini/" "$ext_gemini/" 2>/dev/null || true
  fi
}
backup_gemini_macos_store
route_optional_cache "$HOME_ROOT/Library/Caches" "$HOME_ROOT/Library/Caches/Codex" "$VOL/缓存/Codex-SysCache"
if [ -d "$HOME_ROOT/.peekaboo/snapshots" ]; then
  for pk_item in "$HOME_ROOT/.peekaboo/snapshots"/*; do
    if [ -L "$pk_item" ]; then
      pk_target="$(readlink "$pk_item" 2>/dev/null || true)"
      rm -f "$pk_item"
      [ -n "$pk_target" ] && [ -e "$pk_target" ] && cp -pR "$pk_target" "$pk_item" 2>/dev/null || true
    fi
  done
  /usr/bin/find "$HOME_ROOT/.peekaboo/snapshots" -mindepth 1 -maxdepth 1 -not -name '.*' -mtime +1 -exec rm -rf {} + 2>/dev/null || true
fi
if [ -d "$HOME_ROOT/Library/Application Support/微信开发者工具" ]; then
  for wechat_dev_profile in "$HOME_ROOT/Library/Application Support/微信开发者工具"/*; do
    [ -d "$wechat_dev_profile" ] || continue
    wechat_prof_name="$(basename "$wechat_dev_profile")"
    case "$wechat_prof_name" in
      [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*)
        if [ -d "$VOL/缓存/微信开发者工具/WeappCache" ] && [ "$wechat_prof_name" = "d1e8765721a6c23d43b14c95b1843e6b" ]; then
          route_optional_cache "$wechat_dev_profile" "$wechat_dev_profile/WeappForeignPkgs" "$VOL/缓存/微信开发者工具/WeappForeignPkgs"
          route_optional_cache "$wechat_dev_profile" "$wechat_dev_profile/WeappCache" "$VOL/缓存/微信开发者工具/WeappCache"
          route_optional_cache "$wechat_dev_profile" "$wechat_dev_profile/WeappLog" "$VOL/日志/微信开发者工具/WeappLog"
        else
          route_optional_cache "$wechat_dev_profile" "$wechat_dev_profile/WeappForeignPkgs" "$VOL/缓存/微信开发者工具/$wechat_prof_name/WeappForeignPkgs"
          route_optional_cache "$wechat_dev_profile" "$wechat_dev_profile/WeappCache" "$VOL/缓存/微信开发者工具/$wechat_prof_name/WeappCache"
          route_optional_cache "$wechat_dev_profile" "$wechat_dev_profile/WeappLog" "$VOL/日志/微信开发者工具/$wechat_prof_name/WeappLog"
        fi
        ;;
    esac
  done
fi

# 7. 开发工具链、浏览器与按需未来工具缓存
route_cache_dir "$HOME_ROOT/.npm" "$VOL/缓存/npm"
route_cache_dir "$HOME_ROOT/Library/Caches/pip" "$VOL/缓存/pip"
route_cache_dir "$HOME_ROOT/Library/Caches/node-gyp" "$VOL/缓存/node-gyp"
route_cache_dir "$HOME_ROOT/Library/Caches/com.apple.python" "$VOL/缓存/apple-python"
route_optional_cache "$HOME_ROOT/Library/Caches/Google" "$HOME_ROOT/Library/Caches/Google/Chrome" "$VOL/缓存/Chrome"

route_if_present "$HOME_ROOT/Library/Caches/Yarn" "$VOL/缓存/yarn"
route_if_present "$HOME_ROOT/Library/pnpm/store" "$VOL/缓存/pnpm-store"
route_if_present "$HOME_ROOT/Library/Caches/pnpm" "$VOL/缓存/pnpm-cache"
route_if_present "$HOME_ROOT/Library/Caches/ms-playwright" "$VOL/缓存/ms-playwright"
route_if_present "$HOME_ROOT/.cache/puppeteer" "$VOL/缓存/puppeteer"
route_if_present "$HOME_ROOT/.cache/huggingface" "$VOL/缓存/huggingface"
route_if_present "$HOME_ROOT/.cache/uv" "$VOL/缓存/uv"
route_if_present "$HOME_ROOT/Library/Caches/Homebrew" "$VOL/缓存/Homebrew"
route_if_present "$HOME_ROOT/Library/Caches/go-build" "$VOL/缓存/go-build"

# 8. 运行日志全外置（保留内置真实空目录壳以防开机未挂盘时 Electron 报 Failed to get 'logs' path，内部日志文件立即搬往外置盘）
sync_local_logs_safe() {
  local local_dir="$1"
  local ext_dir="$2"
  if [ -L "$local_dir" ]; then
    rm -f "$local_dir"
    mkdir -p "$local_dir"
  elif [ ! -d "$local_dir" ]; then
    mkdir -p "$local_dir"
  fi
  if is_volume_mounted; then
    mkdir -p "$ext_dir"
    /usr/bin/rsync -a "$local_dir/" "$ext_dir/" 2>/dev/null || true
    local log_f
    while IFS= read -r -d '' log_f; do
      if ! is_path_in_use "$log_f"; then
        rm -f "$log_f"
      fi
    done < <(/usr/bin/find "$local_dir" -type f -print0 2>/dev/null)
    /usr/bin/find "$local_dir" -mindepth 1 -type d -empty -delete 2>/dev/null || true
  fi
}

offload_daemon_log_file() {
  local local_log="$1"
  local ext_log="$2"
  is_volume_mounted || return 0
  [ -f "$local_log" ] && [ ! -L "$local_log" ] && [ -s "$local_log" ] || return 0
  mkdir -p "$(dirname "$ext_log")"
  if cat "$local_log" >> "$ext_log" 2>/dev/null; then
    : > "$local_log" 2>/dev/null || true
  fi
}

sync_local_logs_safe "$HOME_ROOT/Library/Logs/com.openai.codex" "$VOL/日志/com.openai.codex"
sync_local_logs_safe "$HOME_ROOT/Library/Logs/Antigravity" "$VOL/日志/Antigravity"
sync_local_logs_safe "$HOME_ROOT/Library/Logs/Claude" "$VOL/日志/Claude"
[ -d "$HOME_ROOT/Library/Logs/Antigravity IDE" ] && sync_local_logs_safe "$HOME_ROOT/Library/Logs/Antigravity IDE" "$VOL/日志/Antigravity-IDE-App"
[ -d "$HOME_ROOT/.gemini/antigravity" ] && sync_local_logs_safe "$HOME_ROOT/.gemini/antigravity/log" "$VOL/日志/Antigravity-CLI"
[ -d "$HOME_ROOT/.gemini/antigravity-ide" ] && sync_local_logs_safe "$HOME_ROOT/.gemini/antigravity-ide/log" "$VOL/日志/Antigravity-IDE"

# 自动接管其余及未来新安装的第三方桌面软件日志目录（保留内置空壳防启动报错，文件自动迁往外置）
sweep_all_third_party_logs() {
  local logs_root="$HOME_ROOT/Library/Logs"
  [ -d "$logs_root" ] || return 0
  local entry bn
  for entry in "$logs_root"/*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    bn="$(basename "$entry")"
    case "$bn" in
      .|..|com.apple.*|AppAnalytics|DiagnosticReports|CrashReporter|Baseband|Assistant|SiriTTSService|PrivacyPreservingMeasurement|Photos*|com.openai.codex|Antigravity|"Antigravity IDE"|Claude|"Unreal Engine"|Unity)
        continue
        ;;
    esac
    sync_local_logs_safe "$entry" "$VOL/日志/$bn"
  done
}
sweep_all_third_party_logs

offload_daemon_log_file "$HOME_ROOT/Library/Logs/external-storage-router.err.log" "$VOL/日志/守护服务/external-storage-router.err.log"
offload_daemon_log_file "$HOME_ROOT/Library/Logs/ai-proxy-launcher.out.log" "$VOL/日志/守护服务/ai-proxy-launcher.out.log"
offload_daemon_log_file "$HOME_ROOT/Library/Logs/ai-proxy-launcher.err.log" "$VOL/日志/守护服务/ai-proxy-launcher.err.log"
offload_daemon_log_file "$HOME_ROOT/Library/Logs/auto-uninstall-cleanup.log" "$VOL/日志/守护服务/auto-uninstall-cleanup.log"
offload_daemon_log_file "$HOME_ROOT/Library/Logs/crd-watchdog.log" "$VOL/日志/守护服务/crd-watchdog.log"

clean_stale_local_temp() {
  local scan_dir=""
  if [ -n "${ROUTER_TEST_TMP_DIR:-}" ]; then
    scan_dir="$ROUTER_TEST_TMP_DIR"
  elif [ -z "${ROUTER_TEST_HOME:-}" ]; then
    scan_dir="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  fi
  [ -n "$scan_dir" ] && [ -d "$scan_dir" ] || return 0

  local stale_item
  while IFS= read -r -d '' stale_item; do
    if ! is_path_in_use "$stale_item"; then
      rm -rf "$stale_item"
    fi
  done < <(/usr/bin/find "$scan_dir" -mindepth 1 -maxdepth 1 -mtime +1 \( \
    -name 'CFNetworkDownload_*.tmp' -o \
    -name 'pip-unpack-*' -o \
    -name 'pip-install-*' -o \
    -name 'pip-build-*' -o \
    -name 'tmp*cacert.pem' \
  \) -print0 2>/dev/null)
}

sync_chrome_download_location() {
  [ -z "${ROUTER_TEST_HOME:-}" ] || return 0
  local target_dir cur_dir
  if is_volume_mounted; then
    target_dir="$VOL/下载"
    mkdir -p "$target_dir" 2>/dev/null || true
  else
    target_dir="$HOME_ROOT/Downloads"
    mkdir -p "$target_dir" 2>/dev/null || true
  fi
  cur_dir="$(/usr/bin/defaults read com.google.Chrome DownloadDirectory 2>/dev/null || true)"
  if [ "$cur_dir" != "$target_dir" ]; then
    /usr/bin/defaults write com.google.Chrome DownloadDirectory "$target_dir" 2>/dev/null || true
  fi
}

sync_claude_cowork_path() {
  local claude_dir="$HOME_ROOT/Library/Application Support/Claude"
  local claude_cfg="$claude_dir/claude_desktop_config.json"
  local local_cowork="$claude_dir/CoworkFallback"
  local ext_cowork="$VOL/cloude/文件/Cowork"
  [ -f "$claude_cfg" ] || return 0

  local target_cowork
  if is_volume_mounted; then
    mkdir -p "$ext_cowork"
    if [ -d "$local_cowork" ]; then
      if /usr/bin/rsync -a "$local_cowork/" "$ext_cowork/"; then
        rm -rf "$local_cowork"
      fi
    fi
    target_cowork="$ext_cowork"
  else
    mkdir -p "$local_cowork"
    target_cowork="$local_cowork"
  fi

  /usr/bin/python3 - "$claude_cfg" "$target_cowork" <<'PY' 2>/dev/null || true
import json, os, sys
cfg_path, target = sys.argv[1], sys.argv[2]
with open(cfg_path, "r", encoding="utf-8") as f:
    data = json.load(f)
if data.get("coworkUserFilesPath") != target:
    data["coworkUserFilesPath"] = target
    tmp_path = cfg_path + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp_path, cfg_path)
PY
}

sync_finder_shortcut_safe() {
  local parent_dir="$1"
  local link_path="$2"
  local target_path="$3"
  [ -d "$parent_dir" ] || return 0
  ls "$parent_dir" >/dev/null 2>&1 || return 0
  [ -w "$parent_dir" ] || return 0

  if is_volume_mounted; then
    if [ -d "$target_path" ]; then
      if [ -L "$link_path" ]; then
        local cur_link_target
        cur_link_target="$(readlink "$link_path" 2>/dev/null || true)"
        if [ "$cur_link_target" != "$target_path" ]; then
          ln -sfn "$target_path" "$link_path" 2>/dev/null || true
        fi
      elif [ ! -e "$link_path" ]; then
        ln -sfn "$target_path" "$link_path" 2>/dev/null || true
      fi
    fi
  else
    if [ -L "$link_path" ] && [ ! -e "$link_path" ]; then
      rm -f "$link_path" 2>/dev/null || true
    fi
  fi
}

sync_finder_shortcuts_if_permitted() {
  sync_finder_shortcut_safe "$HOME_ROOT/Documents" "$HOME_ROOT/Documents/Codex" "$VOL/codex-projects"
  sync_finder_shortcut_safe "$HOME_ROOT/Downloads" "$HOME_ROOT/Downloads/外置盘下载" "$VOL/下载"
  sync_finder_shortcut_safe "$HOME_ROOT/Downloads" "$HOME_ROOT/Downloads/外置盘隔空投送" "$VOL/隔空投送"
}

route_game_dir_preseed() {
  local local_dir="$1"
  local ext_dir="$2"

  if is_volume_mounted; then
    mkdir -p "$(dirname "$local_dir")" "$ext_dir"
    if [ -L "$local_dir" ]; then
      local cur_target
      cur_target="$(readlink "$local_dir" 2>/dev/null || true)"
      if [ "$cur_target" != "$ext_dir" ]; then
        rm -f "$local_dir"
        ln -sfn "$ext_dir" "$local_dir"
      fi
    elif [ -d "$local_dir" ]; then
      if /usr/bin/rsync -a "$local_dir/" "$ext_dir/"; then
        if ! is_path_in_use "$local_dir"; then
          rm -rf "$local_dir"
          ln -sfn "$ext_dir" "$local_dir"
        fi
      fi
    elif [ ! -e "$local_dir" ]; then
      ln -sfn "$ext_dir" "$local_dir"
    fi
  else
    if [ -L "$local_dir" ]; then
      rm -f "$local_dir"
    fi
  fi
}

route_game_dir_on_demand() {
  local local_dir="$1"
  local ext_dir="$2"

  if is_volume_mounted; then
    if [ -e "$local_dir" ] || [ -L "$local_dir" ] || [ -d "$ext_dir" ]; then
      route_game_dir_preseed "$local_dir" "$ext_dir"
    fi
  else
    if [ -L "$local_dir" ]; then
      rm -f "$local_dir"
    fi
  fi
}

sweep_local_game_apps() {
  is_volume_mounted || return 0

  local scan_dirs=()
  if [ -n "${ROUTER_TEST_HOME:-}" ]; then
    if [ -n "${ROUTER_TEST_APPS_DIR:-}" ]; then
      scan_dirs=("$ROUTER_TEST_APPS_DIR" "$HOME_ROOT/Applications")
    else
      scan_dirs=("$HOME_ROOT/Applications")
    fi
  else
    scan_dirs=("/Applications" "$HOME_ROOT/Applications")
  fi

  local scan_dir app base target_subdir cat_raw cat_lower
  for scan_dir in "${scan_dirs[@]}"; do
    [ -d "$scan_dir" ] || continue
    for app in "$scan_dir"/*.app; do
      [ -d "$app" ] && [ ! -L "$app" ] || continue
      [ -O "$app" ] || continue
      [ ! -d "$app/Contents/_MASReceipt" ] || continue

      base="$(basename "$app")"
      case "$base" in
        Antigravity*.app|ChatGPT.app|Claude.app|Codex.app|Gemini.app|"Google Chrome.app"|Safari.app|WeChat.app|Peekaboo.app|Muse.app|Shadowrocket.app|wechatwebdevtools.app|ExternalStorageRouter.app)
          continue
          ;;
      esac

      if is_path_in_use "$app"; then
        continue
      fi

      if [ "${ROUTER_DISABLE_RECENT_CHECK:-0}" != "1" ]; then
        local mtime now_ts
        mtime="$(/usr/bin/stat -f %m "$app" 2>/dev/null || echo 0)"
        now_ts="$(/bin/date +%s)"
        if [ $((now_ts - mtime)) -lt 30 ]; then
          continue
        fi
      fi

      target_subdir=""
      case "$base" in
        Steam.app|"Epic Games Launcher.app"|Battle.net.app|CrossOver.app|Whisky.app|Heroic.app|"Prism Launcher.app"|HMCL.app|"Lunar Client.app"|OpenEmu.app|RetroArch.app|Ryujinx.app|RPCS3.app|Dolphin.app)
          target_subdir="平台客户端"
          ;;
        *)
          if [ -f "$app/Contents/Info.plist" ]; then
            cat_raw="$(/usr/libexec/PlistBuddy -c "Print :LSApplicationCategoryType" "$app/Contents/Info.plist" 2>/dev/null || true)"
            cat_lower="$(printf '%s' "$cat_raw" | /usr/bin/tr '[:upper:]' '[:lower:]')"
            case "$cat_lower" in
              public.app-category.*game*)
                target_subdir="独立游戏"
                ;;
            esac
          fi
          ;;
      esac

      [ -n "$target_subdir" ] || continue

      local ext_target_dir="$VOL/游戏/$target_subdir"
      mkdir -p "$ext_target_dir"
      local stem="${base%.app}"
      local dest="$ext_target_dir/$base"
      local n=2
      while [ -e "$dest" ]; do
        dest="$ext_target_dir/${stem} (${n}).app"
        n=$((n + 1))
      done

      local stage_dir="$VOL/游戏/.app_stage_$$"
      rm -rf "$stage_dir"
      mkdir -p "$stage_dir"
      if /usr/bin/rsync -a "$app" "$stage_dir/" && [ -d "$stage_dir/$base/Contents" ] && mv "$stage_dir/$base" "$dest"; then
        rm -rf "$stage_dir"
        rm -rf "$app" 2>/dev/null || true
        if [ -e "$app" ]; then
          rm -rf "$dest"
          local err_log="$HOME_ROOT/Library/Logs/external-storage-router.err.log"
          local tcc_msg="[提示] 搬迁游戏 $base 时被系统『App 管理』权限拦截，请前往『系统设置 -> 隐私与安全性 -> App 管理』允许 ExternalStorageRouter 后自动生效。"
          if ! grep -Fq "系统『App 管理』权限拦截" "$err_log" 2>/dev/null; then
            echo "$(/bin/date '+%F %T') $tcc_msg" >&2
          fi
        fi
      else
        rm -rf "$stage_dir"
      fi
    done
  done
}

sync_game_dock_folder() {
  [ -z "${ROUTER_TEST_HOME:-}" ] || return 0
  local want_present="0"
  if is_volume_mounted && [ -d "$VOL/游戏" ]; then
    want_present="1"
  fi
  local tmp_plist="$STATE_DIR/dock_sync_$$.plist"
  local py_rc=0
  /usr/bin/python3 - "$want_present" "$VOL/游戏" "$tmp_plist" <<'PY' || py_rc=$?
import plistlib
import subprocess
import sys
from urllib.parse import quote, unquote

want_present, target_dir, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
proc = subprocess.run(
    ["/usr/bin/defaults", "export", "com.apple.dock", "-"],
    capture_output=True,
    check=False,
)
if proc.returncode != 0 or not proc.stdout:
    sys.exit(0)
data = plistlib.loads(proc.stdout)
others = list(data.get("persistent-others", []))
target_norm = target_dir.rstrip("/")

def is_game_tile(item):
    td = item.get("tile-data", {})
    fd = td.get("file-data", {})
    url = fd.get("_CFURLString", "")
    if not url.startswith("file://"):
        return False
    path = unquote(url[len("file://"):]).rstrip("/")
    return path == target_norm

has_tile = any(is_game_tile(item) for item in others)

if want_present == "1" and not has_tile:
    others.append({
        "tile-data": {
            "arrangement": 1,
            "displayas": 1,
            "file-data": {
                "_CFURLString": "file://" + quote(target_norm + "/"),
                "_CFURLStringType": 15,
            },
            "file-label": "游戏",
            "file-type": 2,
            "preferreditemsize": -1,
            "showas": 2,
        },
        "tile-type": "directory-tile",
    })
    data["persistent-others"] = others
    with open(out_path, "wb") as f:
        plistlib.dump(data, f, fmt=plistlib.FMT_BINARY)
    sys.exit(10)
elif want_present == "0" and has_tile:
    data["persistent-others"] = [item for item in others if not is_game_tile(item)]
    with open(out_path, "wb") as f:
        plistlib.dump(data, f, fmt=plistlib.FMT_BINARY)
    sys.exit(10)

sys.exit(0)
PY
  if [ "$py_rc" -eq 10 ] && [ -f "$tmp_plist" ]; then
    /usr/bin/defaults import com.apple.dock "$tmp_plist" 2>/dev/null || true
    rm -f "$tmp_plist"
    /usr/bin/killall Dock 2>/dev/null || true
  else
    rm -f "$tmp_plist"
  fi
}

sync_game_platforms_and_runtime() {
  # 1. 五大主流平台运行数据预置直连外置盘（首次安装或更新直接写外置，不经过内置盘）
  route_game_dir_preseed "$HOME_ROOT/Library/Application Support/Steam" "$VOL/游戏/运行数据/Steam"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/Epic" "$VOL/游戏/运行数据/Epic"
  route_game_dir_preseed "$HOME_ROOT/Library/Application Support/Battle.net" "$VOL/游戏/运行数据/Battle.net"
  route_game_dir_preseed "$HOME_ROOT/Library/Application Support/Blizzard" "$VOL/游戏/运行数据/Blizzard"
  route_game_dir_preseed "$HOME_ROOT/Library/Application Support/CrossOver" "$VOL/游戏/运行数据/CrossOver"

  # 2. CrossOver 默认容器路径自动同步
  if [ -z "${ROUTER_TEST_HOME:-}" ]; then
    local cur_bottle_dir
    cur_bottle_dir="$(/usr/bin/defaults read com.codeweavers.CrossOver BottleDir 2>/dev/null || true)"
    if is_volume_mounted; then
      mkdir -p "$VOL/游戏/CrossOver"
      if [ "$cur_bottle_dir" != "$VOL/游戏/CrossOver" ]; then
        /usr/bin/defaults write com.codeweavers.CrossOver BottleDir "$VOL/游戏/CrossOver" 2>/dev/null || true
      fi
    else
      if [[ "$cur_bottle_dir" == "$VOL/"* ]]; then
        /usr/bin/defaults delete com.codeweavers.CrossOver BottleDir 2>/dev/null || true
      fi
    fi
  fi

  # 3. 常见游戏启动器 / 模拟器 / 引擎运行缓存按需接管
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/com.isaacmarovitz.Whisky" "$VOL/游戏/运行数据/Whisky"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/heroic" "$VOL/游戏/运行数据/heroic"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/OpenEmu" "$VOL/游戏/运行数据/OpenEmu"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/RetroArch" "$VOL/游戏/运行数据/RetroArch"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/Ryujinx" "$VOL/游戏/运行数据/Ryujinx"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/rpcs3" "$VOL/游戏/运行数据/rpcs3"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/Dolphin" "$VOL/游戏/运行数据/Dolphin"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/PrismLauncher" "$VOL/游戏/运行数据/PrismLauncher"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/minecraft" "$VOL/游戏/运行数据/minecraft"
  route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/Unity" "$VOL/游戏/运行数据/Unity"

  route_game_dir_on_demand "$HOME_ROOT/Library/Caches/com.valvesoftware.steam" "$VOL/游戏/运行数据/Caches/com.valvesoftware.steam"
  route_game_dir_on_demand "$HOME_ROOT/Library/Caches/com.valvesoftware.steam.helper" "$VOL/游戏/运行数据/Caches/com.valvesoftware.steam.helper"
  route_game_dir_on_demand "$HOME_ROOT/Library/Caches/com.epicgames.EpicGamesLauncher" "$VOL/游戏/运行数据/Caches/com.epicgames.EpicGamesLauncher"
  route_game_dir_on_demand "$HOME_ROOT/Library/Caches/com.codeweavers.CrossOver" "$VOL/游戏/运行数据/Caches/com.codeweavers.CrossOver"
  route_game_dir_on_demand "$HOME_ROOT/Library/Caches/net.battle.app" "$VOL/游戏/运行数据/Caches/net.battle.app"

  route_game_dir_on_demand "$HOME_ROOT/Library/Logs/Unreal Engine" "$VOL/游戏/运行数据/Logs/UnrealEngine"
  route_game_dir_on_demand "$HOME_ROOT/Library/Logs/Unity" "$VOL/游戏/运行数据/Logs/Unity"

  if ls "$HOME_ROOT/Documents" >/dev/null 2>&1; then
    local doc_game_dir
    for doc_game_dir in "My Games" "Paradox Interactive" "Electronic Arts" "Rockstar Games" "Larian Studios" "Klei"; do
      route_game_dir_on_demand "$HOME_ROOT/Documents/$doc_game_dir" "$VOL/游戏/运行数据/Documents/$doc_game_dir"
    done
  fi

  # 4. 自动扫描外置盘已装游戏 .app 并按 Bundle ID 接管其运行期数据（不动 Containers 沙盒）
  if is_volume_mounted; then
    local scan_dir game_app bundle_id
    for scan_dir in "$VOL/游戏" "$VOL/Applications"; do
      [ -d "$scan_dir" ] || continue
      while IFS= read -r -d '' game_app; do
        [ -f "$game_app/Contents/Info.plist" ] || continue
        bundle_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$game_app/Contents/Info.plist" 2>/dev/null || true)"
        [ -n "$bundle_id" ] || continue
        case "$bundle_id" in
          com.apple.*|*/*|*" "*)
            continue
            ;;
        esac
        route_game_dir_on_demand "$HOME_ROOT/Library/Application Support/$bundle_id" "$VOL/游戏/运行数据/AppSupport/$bundle_id"
        route_game_dir_on_demand "$HOME_ROOT/Library/Caches/$bundle_id" "$VOL/游戏/运行数据/Caches/$bundle_id"
        route_game_dir_on_demand "$HOME_ROOT/Library/Logs/$bundle_id" "$VOL/游戏/运行数据/Logs/$bundle_id"
        route_game_dir_on_demand "$HOME_ROOT/Library/Saved Application State/${bundle_id}.savedState" "$VOL/游戏/运行数据/SavedState/${bundle_id}.savedState"
      done < <(/usr/bin/find "$scan_dir" -maxdepth 4 -name "*.app" -prune -print0 2>/dev/null)
    done
  fi
}

cleanup_any_dangling_external_links() {
  is_volume_mounted && return 0

  # 优先清理指向外置游戏目录的断链（不创建本地空目录，保持内置盘彻底干净）
  local game_scan_root game_lnk
  for game_scan_root in \
    "$HOME_ROOT/Library/Application Support" \
    "$HOME_ROOT/Library/Caches" \
    "$HOME_ROOT/Library/Logs" \
    "$HOME_ROOT/Library/Saved Application State"
  do
    [ -d "$game_scan_root" ] || continue
    while IFS= read -r -d '' game_lnk; do
      if [ ! -e "$game_lnk" ]; then
        rm -f "$game_lnk"
      fi
    done < <(/usr/bin/find "$game_scan_root" -maxdepth 1 -type l -lname "$VOL/游戏/*" -print0 2>/dev/null)
  done
  if ls "$HOME_ROOT/Documents" >/dev/null 2>&1; then
    while IFS= read -r -d '' game_lnk; do
      if [ ! -e "$game_lnk" ]; then
        rm -f "$game_lnk"
      fi
    done < <(/usr/bin/find "$HOME_ROOT/Documents" -maxdepth 1 -type l -lname "$VOL/游戏/*" -print0 2>/dev/null)
  fi
  local scan_root lnk base
  for scan_root in \
    "$HOME_ROOT/.gemini" \
    "$HOME_ROOT/.codex" \
    "$HOME_ROOT/.peekaboo" \
    "$HOME_ROOT/.cache" \
    "$HOME_ROOT/Library/Caches" \
    "$HOME_ROOT/Library/Logs" \
    "$HOME_ROOT/Library/pnpm" \
    "$HOME_ROOT/Library/Application Support"
  do
    [ -d "$scan_root" ] || continue
    while IFS= read -r -d '' lnk; do
      if [ ! -e "$lnk" ]; then
        base="$(basename "$lnk")"
        case "$base" in
          *Cache*|*cache*|*Cached*|*log*|*Logs*|*ForeignPkgs*)
            rm -f "$lnk"
            mkdir -p "$lnk"
            ;;
          *)
            rm -f "$lnk"
            ;;
        esac
      fi
    done < <(/usr/bin/find "$scan_root" -type l -lname "$VOL*" -print0 2>/dev/null)
  done
}

# 9. 系统截屏、Chrome 下载策略、Claude Cowork、游戏自动搬迁与运行期外置、访达/Dock 快捷方式自适应
sync_screencapture_location
sync_chrome_download_location
sync_claude_cowork_path
sweep_downloads_to_external
sweep_desktop_to_external
sweep_local_game_apps
sync_game_platforms_and_runtime
sync_finder_shortcuts_if_permitted
sync_game_dock_folder

clean_stale_app_update_installers() {
  local caches_dir="$HOME_ROOT/Library/Caches"
  [ -d "$caches_dir" ] || return 0

  local item update_dir
  # 1. Antigravity 桌面版 / IDE 版残留更新包（超过 3 天且未被占用）
  for update_dir in \
    "$caches_dir/com.google.antigravity" \
    "$caches_dir/com.google.antigravity-ide"
  do
    [ -d "$update_dir" ] || continue
    while IFS= read -r -d '' item; do
      if ! is_path_in_use "$item"; then
        rm -rf "$item"
      fi
    done < <(/usr/bin/find "$update_dir" -maxdepth 2 -type f -mtime +3 \( -name 'update.zip' -o -name '*.zip' -o -name '*.dmg' -o -name '*.pkg' \) -print0 2>/dev/null)
  done

  # 2. Electron ShipIt 自动更新缓存（Claude / Codex 等）
  for update_dir in "$caches_dir"/*.ShipIt; do
    [ -d "$update_dir" ] || continue
    while IFS= read -r -d '' item; do
      if ! is_path_in_use "$item"; then
        rm -rf "$item"
      fi
    done < <(/usr/bin/find "$update_dir" -mindepth 1 -maxdepth 2 -mtime +3 \( -name '*.zip' -o -name '*.dmg' -o -name '*.pkg' -o -name 'update.*' \) -print0 2>/dev/null)
  done

  # 3. Sparkle 自动更新缓存（ChatGPT 等）
  for update_dir in "$caches_dir"/*/org.sparkle-project.Sparkle/PersistentDownloads; do
    [ -d "$update_dir" ] || continue
    while IFS= read -r -d '' item; do
      if ! is_path_in_use "$item"; then
        rm -rf "$item"
      fi
    done < <(/usr/bin/find "$update_dir" -mindepth 1 -maxdepth 1 -mtime +3 -print0 2>/dev/null)
  done

  # 4. Chrome GoogleUpdater 残留大安装包缓存（crx_cache 中超过 3 天的更新包，保留 metadata.json）
  local gup_dir="$HOME_ROOT/Library/Application Support/Google/GoogleUpdater"
  if [ -d "$gup_dir/crx_cache" ]; then
    while IFS= read -r -d '' item; do
      if ! is_path_in_use "$item"; then
        rm -rf "$item"
      fi
    done < <(/usr/bin/find "$gup_dir/crx_cache" -mindepth 1 -maxdepth 1 -not -name 'metadata.json' -mtime +3 -print0 2>/dev/null)
  fi
  if [ -d "$gup_dir" ]; then
    /usr/bin/find "$gup_dir" -maxdepth 1 -type f -name '*.old' -mtime +3 -delete 2>/dev/null || true
  fi
}

# 10. 长效清扫超过 24 小时的中断下载与包解压残骸、超过 3 天的桌面软件更新残留包、已卸载应用残留自动清理，以及无外置盘时终极断链清扫
clean_stale_local_temp
clean_stale_app_update_installers
if [ -f "$STATE_DIR/auto-uninstall-cleaner.py" ]; then
  /usr/bin/python3 "$STATE_DIR/auto-uninstall-cleaner.py" >/dev/null 2>&1 || true
fi
cleanup_any_dangling_external_links

# 11. 规则包与 GitHub 自动同步
if is_volume_mounted && [ -z "${ROUTER_TEST_HOME:-}" ] && [ -x "$VOL/macOS-外置存储规则包/sync-rules-repo.sh" ]; then
  "$VOL/macOS-外置存储规则包/sync-rules-repo.sh" >/dev/null 2>&1 || true
fi
