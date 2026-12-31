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
  boot_sec="$(/usr/sbin/sysctl -n kern.boottime 2>/dev/null | /usr/bin/awk -F'[=,]' '{gsub(/[^0-9]/,"",$2);print $2}')"
  now_sec="$(/bin/date +%s)"
  if [[ "$boot_sec" =~ ^[0-9]+$ ]] && [[ "$now_sec" =~ ^[0-9]+$ ]] && [ $((now_sec - boot_sec)) -lt 90 ]; then
    for _ in 1 2 3 4 5; do
      /bin/sleep 1
      is_volume_mounted && break
    done
  fi
fi

# 本机可选绑定卷标识，避免同名磁盘收到个人文件
if [ -z "${ROUTER_TEST_HOME:-}" ] && is_volume_mounted && [ -s "$STATE_DIR/volume.uuid" ]; then
  actual_uuid="$(/usr/sbin/diskutil info -plist "$VOL" | /usr/bin/plutil -extract VolumeUUID raw - 2>/dev/null)"
  if [ "$actual_uuid" != "$(cat "$STATE_DIR/volume.uuid")" ]; then
    ROUTER_FORCE_MOUNT_STATE=unmounted
  fi
fi
if is_volume_mounted; then
  if ! has_volume_access; then
    LOG_FILE="$HOME_ROOT/Library/Logs/external-storage-router.err.log"
    MSG="[提示] 外置盘已挂载，但 ExternalStorageRouter 尚未获得可移动宗卷访问权限；请在系统弹窗或『系统设置 -> 隐私与安全性 -> 文件与文件夹』中允许访问。"
    if ! tail -n 1 "$LOG_FILE" 2>/dev/null | grep -Fq "尚未获得可移动宗卷访问权限"; then
      echo "$(date '+%F %T') $MSG" >&2
    fi
    ROUTER_FORCE_MOUNT_STATE=unmounted
  fi
fi

# 直接切换 Codex 会话目录。旧文件句柄仍写入原 inode，等关闭后再校验清理。
sync_ai_sessions() {
  local mode=off
  is_volume_mounted && mode=on
  /usr/bin/python3 -B - "$HOME_ROOT/.codex" "$VOL" "$mode" "${ROUTER_TEST_HOME:-}" <<'PY_SESSIONS'
import ctypes, os, shutil, subprocess, sys, tempfile, uuid
from pathlib import Path

base, volume = map(Path, sys.argv[1:3])
online = sys.argv[3] == 'on'
testing = bool(sys.argv[4])
base.mkdir(parents=True, exist_ok=True)
lib = ctypes.CDLL(None, use_errno=True)

def swap(a, b):
    # macOS RENAME_SWAP 原子互换，避免切换期间应用创建同名目录。
    if lib.renamex_np(os.fsencode(a), os.fsencode(b), 2):
        n = ctypes.get_errno()
        raise OSError(n, os.strerror(n))

def busy(path):
    r = subprocess.run(['/usr/sbin/lsof', '-t', '--', str(path)], capture_output=True)
    return r.returncode != 1 or bool(r.stdout or r.stderr)

def prefix(a, b):
    with a.open('rb') as left, b.open('rb') as right:
        while True:
            data = left.read(262144)
            if not data:
                return True
            if data != right.read(len(data)):
                return False

def stamp(p):
    st = p.stat()
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns

def transfer(src, dst, cleanup):
    if dst.is_symlink():
        raise OSError('目标文件是符号链接')
    dst.parent.mkdir(parents=True, exist_ok=True)
    before = stamp(src)
    # 仅允许追加型日志向前推进，决不以落后的内置副本覆盖外置新内容。
    if not dst.exists() or not prefix(src, dst):
        prior = stamp(dst) if dst.exists() else None
        if prior and (busy(dst) or not prefix(dst, src)):
            raise OSError('外置文件使用中或内容分叉，保留两份等待核对')
        with tempfile.NamedTemporaryFile(dir=dst.parent, delete=False) as f:
            tmp = Path(f.name)
            try:
                with src.open('rb') as reader:
                    shutil.copyfileobj(reader, f)
                f.flush()
                os.fsync(f.fileno())
                if stamp(src)[:2] != before[:2] or tmp.stat().st_size < before[2] or not prefix(tmp, src):
                    raise OSError('复制时内容发生变化，稍后重试')
                shutil.copystat(src, tmp)
                if prior:
                    if not prefix(dst,tmp) or busy(dst) or stamp(dst) != prior:
                        raise OSError('目标正在变化，稍后重试')
                    os.replace(tmp, dst)
                else:
                    os.link(tmp, dst)
            finally:
                tmp.unlink(missing_ok=True)
    if cleanup and not busy(src) and stamp(src) == before and prefix(src, dst) and stamp(src) == before:
        src.unlink()

def drain(folder, target, cleanup):
    if folder.is_symlink() or not folder.is_dir():
        return
    for root, dirs, files in os.walk(folder, topdown=False):
        for name in files + dirs:
            src = Path(root) / name
            dst = target / src.relative_to(folder)
            if src.is_symlink():
                if cleanup and os.readlink(src) == str(dst) and dst.is_file():
                    src.unlink()
                continue
            if src.is_dir():
                if cleanup and not any(src.iterdir()):
                    src.rmdir()
                continue
            if name == '.DS_Store':
                if cleanup:
                    src.unlink()
                continue
            if not src.is_file() or not dst.parent.resolve().is_relative_to(target.resolve()):
                raise OSError('会话目录包含异常路径')
            transfer(src, dst, cleanup)
    if cleanup and not any(folder.iterdir()):
        folder.rmdir()

def route(name):
    local = base / name
    target = volume / 'codex-data' / name
    if local.is_symlink() and os.readlink(local) != str(target):
        raise OSError('保留未知来源的目录链接')
    ready = online and (testing or os.path.ismount(volume))
    if ready:
        try:
            if target.parent.is_symlink() or target.is_symlink():
                raise OSError('目标目录不可为链接')
            target.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryFile(dir=target):
                pass
        except OSError:
            ready = False
    if not ready:
        if local.is_symlink():
            stage = base / ('.router-offline-' + uuid.uuid4().hex)
            stage.mkdir(mode=0o700)
            swap(local, stage)
            stage.unlink()
        else:
            local.mkdir(mode=0o700, exist_ok=True)
        return
    pattern = '.router-pending-' + name + '-'
    if not local.is_symlink():
        if local.exists():
            drain(local, target, False)
            stage = base / (pattern + uuid.uuid4().hex)
            stage.symlink_to(target)
            try:
                swap(local, stage)
            except OSError:
                stage.unlink()
                raise
        else:
            local.symlink_to(target)
    for stage in base.glob(pattern + '*'):
        if stage.is_dir() and not stage.is_symlink():
            drain(stage, target, True)

for name in ('sessions', 'archived_sessions'):
    try:
        route(name)
    except OSError as e:
        print('[Codex] ' + name + ' 切换未完成，保留原文件，下轮重试：' + str(e), file=sys.stderr)
# 普通应用目录按文件完整核验，SQLite 及其辅助文件仅在整个目录空闲时切换。
home = base.parent
support = home / 'Library/Application Support'
cache = home / 'Library/Caches'
def occupied(folder):
    r = subprocess.run(['/usr/sbin/lsof','-nP','-t','+D',str(folder)], capture_output=True)
    return bool(r.stdout or r.stderr) or r.returncode != 1

def identical(a, b):
    return a.is_file() and not a.is_symlink() and b.is_file() and not b.is_symlink() and a.stat().st_size == b.stat().st_size and prefix(a,b)

def entries(root, target):
    # 不遍历旧版逐文件链接。未知链接、套接字或目录类型冲突均保留原位。
    for src in root.iterdir():
        dst = target / src.name
        if dst.is_symlink():
            raise OSError('目标是链接，保留原目录')
        if src.is_symlink():
            if os.readlink(src) != str(dst) or not dst.exists():
                raise OSError('保留非托管链接')
        elif src.is_dir():
            if dst.exists() and not dst.is_dir():
                raise OSError('目录类型冲突')
            yield from entries(src,dst)
        elif not src.is_file():
            raise OSError('存在特殊文件，暂不切换')
        yield src,dst

def copy_checked(src,dst):
    before = stamp(src)
    with tempfile.TemporaryDirectory(dir=dst.parent) as temp:
        tmp = Path(temp)/'copy'
        shutil.copy2(src,tmp)
        if before != stamp(src) or not identical(src,tmp):
            raise OSError('源文件正在变化')
        with tmp.open('rb') as f:
            os.fsync(f.fileno())
        os.link(tmp,dst)

def merge_idle(root,target,cleanup):
    if occupied(root):
        return False
    items = list(entries(root,target))
    # 同名数据库的主文件与伴随文件必须整组匹配，不能混用两块盘的事务日志。
    if not cleanup:
        for src,dst in items:
            if src.is_symlink() or not src.is_file(): continue
            if src.name.endswith(('.db','.store')) and (dst.exists() or any(Path(str(dst)+s).exists() for s in ('-wal','-shm','-journal'))):
                for suffix in ('-wal','-shm','-journal'):
                    if not dst.exists() or Path(str(src)+suffix).exists()!=Path(str(dst)+suffix).exists():
                        raise OSError('数据库伴随文件不一致')

    for src,dst in items:
        if src.is_symlink() or src.is_dir():
            continue
        if src.name.endswith(('-shm','-wal','-journal')) and not src.with_name(src.name.rsplit('-',1)[0]).is_file():
            raise OSError('缺少数据库主文件，保留原目录')
        if dst.exists() and not identical(src,dst):
            raise OSError('同路径内容不同，保留两端，等待核对')
    for src,dst in reversed(items):
        if src.is_symlink():
            continue
        if src.is_dir():
            dst.mkdir(exist_ok=True,mode=0o700)
        elif not dst.exists():
            copy_checked(src,dst)
    if occupied(root):
        return False
    checked = list(entries(root,target))
    if cleanup:
        for src,dst in checked:
            if src.is_symlink(): continue
            if src.is_file() and not identical(src,dst): return False
        if occupied(root): return False
    for src,dst in checked:
        if src.is_symlink():
            if cleanup: src.unlink()
        elif src.is_dir():
            if not dst.is_dir(): return False
            if cleanup: src.rmdir()
        elif not identical(src,dst):
            return False
        elif cleanup:
            src.unlink()
    if cleanup: root.rmdir()
    return True

def route_idle(local,target):
    if not local.parent.is_dir() or local.parent.resolve()!=local.parent: return
    if local.is_symlink() and os.readlink(local)!=str(target):
        raise OSError('未知来源的链接')
    ready = online and (testing or os.path.ismount(volume))
    if ready:
        try:
            expected = volume.resolve()/target.relative_to(volume)
            # Claude 的「对话」入口兼容既有的同卷桌面版目录，仅允许这两个已知别名。
            alias = volume.resolve()/'cloude/数据/Claude桌面版'/local.name
            allow_alias = (target.parent==volume/'cloude/对话' and local.parent==support/'Claude'
                           and target.resolve()==alias)
            if target.resolve()!=expected and not allow_alias: raise OSError('外置目标包含其他链接')
            target.mkdir(parents=True,exist_ok=True,mode=0o700)
            with tempfile.TemporaryFile(dir=target): pass
        except OSError:
            ready=False
    if not ready:
        if local.is_symlink():
            stage=local.parent/('.router-offline-'+uuid.uuid4().hex)
            stage.mkdir(mode=0o700)
            swap(local,stage)
            stage.unlink()
        else:
            local.mkdir(exist_ok=True,mode=0o700)
        return
    marker='.router-idle-'+local.name+'-'
    if not local.is_symlink():
        if local.exists():
            if not testing and local == cache/'com.google.GeminiMacOS/Gemini':
                if subprocess.run(['/usr/bin/pgrep','-x','Gemini'],stdout=subprocess.DEVNULL).returncode != 1:
                    return
            if not local.is_dir() or occupied(target) or not merge_idle(local,target,False): return
            stage=local.parent/(marker+uuid.uuid4().hex)
            stage.symlink_to(target)
            try:
                swap(local,stage)
            except OSError:
                stage.unlink()
                raise
        else:
            local.symlink_to(target)
    for stage in local.parent.glob(marker+'*'):
        if stage.is_dir() and not stage.is_symlink() and not occupied(target):
            merge_idle(stage,target,True)

pairs = [(base/x,volume/'codex-data'/x) for x in ('generated_images','visualizations','dictation-history')]
for x in ('claude-code-sessions','local-agent-mode-sessions'):
    pairs.append((support/'Claude'/x,volume/'cloude/对话'/x))
for x in ('projects','file-history','transcripts','sessions','plans'):
    if (home/'.claude').is_dir():
        pairs.append((home/'.claude'/x,volume/'cloude/对话/CLI'/x))
for app,folder in [('antigravity','Data'),('antigravity-ide','Data-IDE')]:
    for name in ('conversations','brain','voice_chats','annotations','chapter_titles'):
        pairs.append((home/'.gemini'/app/name,volume/'AI/Gemini'/folder/name))
pairs.extend([
    (home/'.gemini/tasks',volume/'AI/Gemini/任务'),
    (cache/'com.google.GeminiMacOS/Gemini',volume/'AI/Gemini/桌面会话'),
    (cache/'com.google.GeminiMacOS/Logs',volume/'日志/Gemini-客户端'),
    (cache/'com.google.GeminiMacOS/PerformanceLogs',volume/'日志/Gemini-性能'),
    (support/'Antigravity IDE/logs',volume/'日志/Antigravity-IDE-编辑器'),
])
# 只接管已有工具的独立文件缓存，不触碰认证数据库、浏览器配置或更新目录。
for bundle in ('com.openai.codex','com.openai.sky.CUAService','com.anthropic.claudefordesktop',
               'com.meta.endo','com.google.GeminiMacOS','com.google.antigravity','boo.peekaboo.mac'):
    path=cache/bundle/'fsCachedData'
    if path.is_dir() or path.is_symlink():
        pairs.append((path,volume/'缓存/AI文件缓存'/bundle))
for local,target in [
    (home/'.gemini/tmp',volume/'AI/Gemini/CLI会话'),
    (home/'.gemini/history',volume/'AI/Gemini/CLI历史'),
    (home/'.claude/debug',volume/'日志/Claude-CLI'),
    (cache/'claude-cli-nodejs',volume/'缓存/Claude-CLI'),
    (cache/'com.meta.endo/DebugLogs',volume/'日志/Muse'),
]:
    if local.is_dir() or local.is_symlink():
        pairs.append((local,target))
for local,target in pairs:
    try:
        route_idle(local,target)
    except OSError as exc:
        print('[AI目录]',local.name,exc,file=sys.stderr)

PY_SESSIONS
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
        if ! is_path_in_use "$local_dir" && is_volume_mounted && [ -d "$ext_dir" ]; then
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
  for sub_name in DawnGraphiteCache DawnWebGPUCache ShaderCache GrShaderCache CachedData CachedExtensionVSIXs component_crx_cache GPUCache GraphiteDawnCache; do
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

# 桌面归档：文件 / 文件夹内任一对象的创建、修改或状态变更距今不足24小时，
# 一律保留。复制/下载旧文件时即使原始 mtime 被保留，ctime/birthtime 仍可保护新文件。
desktop_item_ready() {
  local target="$1" now_ts="$2"
  /usr/bin/python3 -B - "$target" "$now_ts" <<'PY_DESKTOP_AGE'
import os, stat, sys
target, now = sys.argv[1], int(sys.argv[2])
cutoff = now - 86400
def eligible(path):
    s = os.lstat(path)
    if max(s.st_mtime, s.st_ctime, getattr(s, 'st_birthtime', s.st_ctime)) > cutoff:
        return False
    if stat.S_ISLNK(s.st_mode):
        return True  # 不跟随目录内部的链接
    if stat.S_ISDIR(s.st_mode):
        with os.scandir(path) as entries:
            return all(eligible(entry.path) for entry in entries)
    return stat.S_ISREG(s.st_mode)
try:
    sys.exit(0 if eligible(target) else 1)
except (OSError, ValueError):
    sys.exit(1)  # 无法确定年龄时宁可留在桌面
PY_DESKTOP_AGE
}

sweep_desktop_to_external() {
  local desk_dir="$HOME_ROOT/Desktop"
  local ext_desk_dir="$VOL/桌面"

  is_volume_mounted || return 0
  [ -d "$desk_dir" ] || return 0
  ls "$desk_dir" >/dev/null 2>&1 || return 0

  mkdir -p "$ext_desk_dir"
  local item base dest now_ts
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
    # 测试环境外不允许绕过 24 小时保护。
    if [ -z "${ROUTER_TEST_HOME:-}" ] || [ "${ROUTER_DISABLE_RECENT_CHECK:-0}" != "1" ]; then
      desktop_item_ready "$item" "$now_ts" || continue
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

sync_ai_sessions

# 离线项目回迁、同名合并、冷缓存与已安装版本归档
route_mode=off
is_volume_mounted && route_mode=on
if [ -z "${ROUTER_TEST_HOME:-}" ] && [ -s "$STATE_DIR/volume.uuid" ]; then
  /usr/bin/python3 -B - "$HOME_ROOT" "$VOL" "$route_mode" "" <<'PY_CODEX_RUNTIME'
# 只处理可重新安装的工具运行包，不移动账号、数据库、锁文件或项目。
import os,sys,subprocess as sp,ctypes,stat,hashlib,shutil,tempfile
from pathlib import Path as P
h,v=map(P,sys.argv[1:3])
test=bool(sys.argv[4])
online=sys.argv[3]=='on' and (test or os.path.ismount(v))
root=v/'codex-data/工具运行包'
def idle(p):
    r=sp.run(['/usr/sbin/lsof','-nP','-t','+D',str(p)],capture_output=True)
    return r.returncode==1 and not (r.stdout or r.stderr)
def ready():
    return online and (test or os.path.ismount(v)) and root.resolve()==root and root.stat().st_dev==v.stat().st_dev
def swap(a,b):
    lib=ctypes.CDLL(None,use_errno=True)
    if lib.renamex_np(os.fsencode(a),os.fsencode(b),2):
        raise OSError(ctypes.get_errno(),'交换失败')
def tree(folder,full):
    result={}
    def walk(p):
        s=p.lstat()
        k=p.relative_to(folder)
        if stat.S_ISLNK(s.st_mode):
            result[k]=('link',os.readlink(p))
        elif stat.S_ISDIR(s.st_mode):
            result[k]=('dir',s.st_mode&0o777)
            for child in p.iterdir():walk(child)
        elif stat.S_ISREG(s.st_mode):
            data=(s.st_ino,s.st_mtime_ns,s.st_ctime_ns)
            if full:
                digest=hashlib.sha256()
                with p.open('rb') as f:
                    for b in iter(lambda:f.read(1048576),b''):digest.update(b)
                data=digest.digest()
            result[k]=(s.st_mode&0o777,s.st_size,data)
        else:raise OSError('存在特殊文件')
    walk(folder)
    return result
def clear(p):
    for folder,ds,fs in os.walk(p):
        os.chmod(folder,0o700)
    shutil.rmtree(p)
def quiet(name):
    if test:return True
    procs=sp.check_output(['/bin/ps','-axo','comm='])
    if name=='runtime-generations':
        return not any(x in procs for x in (b'/ChatGPT.app/',b'/Codex.app/'))
    return b'/codex-primary-runtime/' not in procs
def route(p):
    name=p.name
    dst=root/name
    if not p.parent.is_dir() or p.parent.resolve()!=p.parent:return
    if p.is_symlink() and os.readlink(p)!=str(dst):return
    if not online or root.resolve()!=root or dst.is_symlink() or not os.access(v,os.W_OK):
        if p.is_symlink():p.unlink()
        return
    if p.is_symlink() and dst.is_dir():return
    if p.is_symlink():p.unlink()
    if not p.exists():
        if dst.is_dir():p.symlink_to(dst)
        return
    if not p.is_dir() or not quiet(name) or not idle(p):return
    if not any(p.iterdir()) and dst.is_dir():
        p.rmdir()
        p.symlink_to(dst)
        return
    if name=='codex-primary-runtime' and not (p/'runtime.json').is_file():return
    if name=='runtime-generations' and not any(p.glob('generation-*/runtime/bin')):return
    root.mkdir(mode=0o700,exist_ok=True,parents=True)
    if not ready():return
    before=tree(p,False)
    with tempfile.TemporaryDirectory(dir=root) as t:
        stage=P(t)/'data'
        if not dst.exists():
            sp.run(['/usr/bin/ditto',str(p),str(stage)],check=True)
            if tree(stage,True)!=tree(p,True):raise OSError('校验失败')
            if not ready() or not quiet(name) or not idle(p) or tree(p,False)!=before:return
            if dst.exists() or dst.is_symlink():return
            stage.rename(dst)
        elif not dst.is_dir() or not idle(dst) or tree(dst,True)!=tree(p,True):
            return
    if not ready() or not quiet(name) or not idle(p) or tree(p,False)!=before:return
    prev=p.parent/('.router-verified-'+name)
    prev.symlink_to(dst)
    try:swap(prev,p)
    except OSError:
        prev.unlink()
        raise
    if ready() and idle(prev) and tree(prev,False)==before and tree(prev,True)==tree(dst,True) and ready():
        clear(prev)
for path in [h/'.cache/codex-runtimes/codex-primary-runtime',h/'Library/Application Support/Codex/artifact-sessions/runtime-generations']:
    try:route(path)
    except (OSError,sp.SubprocessError) as e:print('[运行包]',path.name,type(e).__name__,file=sys.stderr)
PY_CODEX_RUNTIME
fi
if [ -z "${ROUTER_TEST_HOME:-}" ]; then
/usr/bin/python3 -B - "$HOME_ROOT" "$VOL" "$route_mode" <<'PY_EXTRA'
import os,sys,subprocess as sp,plistlib,time,zipfile,json,uuid,stat,shutil,filecmp
from pathlib import Path as P
h,v=P(sys.argv[1]),P(sys.argv[2])
online=sys.argv[3]=='on'
test=len(sys.argv)>4
lib=h/'Library'
sup=lib/'Application Support'
cache=lib/'Caches'
now=time.time()
dev=v.stat().st_dev if online else None
def ready():
    return online and v.is_dir() and v.stat().st_dev==dev and (test or os.path.ismount(v))
def occupied(p):
    a=sp.run(['/usr/sbin/lsof','-nP','-t']+(['+D'] if p.is_dir() else ['--'])+[str(p)],capture_output=True)
    return a.returncode!=1 or bool(a.stdout or a.stderr)
def tree(p):
    yield p
    if not p.is_symlink() and p.is_dir():
        for c in p.iterdir(): yield from tree(c)
def stamp(p):
    s=p.lstat()
    return (s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
def archive(p,d,age):
    if not ready() or p.is_symlink() or not p.exists() or p.resolve()!=p.absolute():return
    items=list(tree(p))
    if any(x.lstat().st_mtime>now-age or not (x.is_symlink() or x.is_file() or x.is_dir()) for x in items):return
    if occupied(p):return
    before={x:stamp(x) for x in items}
    if d.resolve()!=d.absolute():return
    d.parent.mkdir(parents=True,exist_ok=True)
    if not ready() or d.parent.stat().st_dev!=dev:return
    # 先检查目标树，拒绝跨卷、类型冲突和链接穿透。
    exists=os.path.lexists
    if exists(d) and occupied(d):return
    def kind(x):return stat.S_IFMT(x.lstat().st_mode)
    pairs=[(x,d/x.relative_to(p) if x!=p else d) for x in items]
    targets={}
    for x,y in pairs:
        if exists(y):
            if kind(x)!=kind(y) or y.lstat().st_dev!=dev:return
            if not y.is_dir() or y.is_symlink():targets[y]=stamp(y)
    size=0
    written={}
    for x,y in pairs:
        if not ready() or stamp(x)!=before[x] or y.parent.stat().st_dev!=dev:return
        if not x.is_symlink() and x.is_dir():
            if y.is_symlink():return
            y.mkdir(exist_ok=True,mode=stat.S_IMODE(x.stat().st_mode))
            continue
        if not x.is_symlink():size+=x.stat().st_size
        def unchanged():
            return (stamp(y) if exists(y) else None)==targets.get(y)
        if not unchanged():return
        if exists(y) and (os.readlink(x)==os.readlink(y) if x.is_symlink() else filecmp.cmp(x,y,shallow=False) and stat.S_IMODE(x.stat().st_mode)==stat.S_IMODE(y.stat().st_mode)):
            written[y]=stamp(y)
            continue
        t=y.with_name('.router-'+uuid.uuid4().hex)
        try:
            if x.is_symlink():t.symlink_to(os.readlink(x))
            else:
                sp.run(['/usr/bin/ditto',str(x),str(t)],check=True)
                with t.open('rb') as f:os.fsync(f.fileno())
                if not filecmp.cmp(x,t,shallow=False):return
            if not ready() or not unchanged() or stamp(x)!=before[x]:return
            if exists(y) and not y.is_symlink() and occupied(y):return
            t.replace(y)
            written[y]=stamp(y)
        finally:
            if ready() and exists(t):t.unlink()
    if occupied(p) or before!={x:stamp(x) for x in tree(p)} or not ready() or not d.exists():return
    if any(stamp(y)!=value for y,value in written.items()):return
    # 仅移除校验通过的原件，忽略同步中新增的文件
    for x in reversed(items):
        if not ready():return
        if x.is_symlink() or x.is_file():
            if stamp(x)==before[x]:x.unlink()
        else:x.rmdir()
    with (v/'日志/守护服务/归档记录.tsv').open('a') as f:
        print(time.strftime('%F %T'),size,d.relative_to(v),sep='\t',file=f)
def attempt(fn,*args):
    try:fn(*args)
    except Exception as e:print('归档待重试',type(e).__name__,str(e)[:180],file=sys.stderr)
def project(p,d):
    # 正常在线时仅核对入口，不遍历项目，不写本机副本。
    if p.parent.resolve()!=p.parent:return
    if p.is_symlink() and os.readlink(p)!=str(d):return
    if not online:
        if p.is_symlink():p.unlink()
        if not os.path.lexists(p):p.mkdir(parents=True,exist_ok=True)
        return
    if not ready() or d.resolve()!=d.absolute():return
    if not d.is_dir():d.mkdir(parents=True,exist_ok=True)
    if not ready() or d.stat().st_dev!=dev:return
    if p.is_symlink():return
    if p.is_dir():
        # 仅断盘期间形成的真实目录需要合并，仍在编辑的内容不移动。
        for x in list(p.iterdir()):
            if x.name=='.DS_Store' and x.is_file() and not x.is_symlink():
                if not occupied(x):x.unlink()
                continue
            attempt(archive,x,d/x.name,900)
        if any(p.iterdir()) or occupied(p):return
        p.rmdir()
    if not os.path.lexists(p) and ready():
        if not p.parent.exists():p.parent.mkdir(parents=True,exist_ok=True)
        p.symlink_to(d)
if online and not ready() and not test:sys.exit(1)
if online:(v/'日志/守护服务').mkdir(parents=True,exist_ok=True)
for name,target in [('Codex','codex-projects'),('Gemini','AI/Gemini/项目'),('Claude','cloude/项目'),('其他','AI/其他项目')]:
    if name=='Codex':attempt(project,h/'Documents/Codex',v/target)
    attempt(project,h/'AI离线项目'/name,v/target)
if (sup/'Claude').is_dir():
    attempt(project,sup/'Claude/CoworkFallback',v/'cloude/文件/Cowork')
if not online or test:sys.exit()
def version(app):
    return plistlib.loads((P('/Applications')/(app+'.app/Contents/Info.plist')).read_bytes())['CFBundleShortVersionString']
out=v/'缓存/已安装版本更新包'
def updates():
    g=cache/'com.google.GeminiMacOS/Updates'
    ver=version('Gemini')
    attempt(archive,g/ver/'update.dmg',out/'Gemini'/ver/'update.dmg',3600)
def chrome():
    g=sup/'Google/GoogleUpdater/crx_cache'
    ver=version('Google Chrome')
    for f in g.glob('?'*64):
        if f.is_symlink() or not f.is_file():continue
        with zipfile.ZipFile(f) as z:
            info=json.loads(z.read("manifest.json"))
        if info.get("version")==ver:
                attempt(archive,f,out/'Chrome'/ver/f.name,3600)
def agy():
    a=cache/'com.google.antigravity'
    ver=version('Antigravity')
    for f in (a/"update.zip",):
        if not f.is_file() or f.is_symlink():continue
        with zipfile.ZipFile(f) as z:
            info=plistlib.loads(z.read("Antigravity.app/Contents/Info.plist"))
        if info["CFBundleShortVersionString"]==ver:
                attempt(archive,f,out/'Antigravity'/ver/f.name,3600)
for fn,app in [(updates,"Gemini"),(chrome,"Google Chrome"),(agy,"Antigravity")]:
    if (P("/Applications")/(app+".app")).exists():attempt(fn)
c=P(sp.check_output(['/usr/bin/getconf','DARWIN_USER_CACHE_DIR'],text=True).strip()).resolve()
for name in ('clang/ModuleCache','org.blenderfoundation.blender'):
    for x in (c/name).glob('*'):
        if x.is_dir():attempt(archive,x,v/'缓存/开发工具冷缓存'/name/x.name,7*86400)
for folder in cache.glob('*/Logs'):
    if folder.is_symlink() or folder.parent.name.startswith('com.apple.'):continue
    for f in folder.glob('*.log*'):
        if f.is_file():attempt(archive,f,v/'日志'/folder.parent.name/f.name,900)
if ready():(v/'日志/守护服务/归档巡检时间').touch()
PY_EXTRA
fi
# AI 会话已在项目回迁之前切换。插件市场缓存与安装目录需要同卷。
route_cache_dir "$HOME_ROOT/.codex/cache" "$VOL/codex-data/cache"

# 5. Electron / Chromium 桌面软件通用缓存引擎
route_electron_app_caches "$HOME_ROOT/Library/Application Support/antigravity" "$VOL/AI/Gemini/Data/app-cache"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/Antigravity IDE" "$VOL/antigravity/缓存/IDE-app-cache"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/Codex" "$VOL/codex-data/app-cache"
# 默认用户的图形缓存与顶层缓存分开。正在占用时不复制缓存索引。
route_codex_graphics() {
  local p="$HOME_ROOT/Library/Application Support/Codex/Default" n src dst
  [ -d "$p" ] && [ ! -L "$p" ] || return 0
  for n in DawnGraphiteCache DawnWebGPUCache GPUCache; do
    src="$p/$n"
    dst="$VOL/codex-data/app-cache/Default/$n"
    if [ -L "$src" ]; then
      [ "$(readlink "$src")" = "$dst" ] || continue
    elif [ -d "$src" ] && is_volume_mounted; then
      # 后台任务的 lsof 可能看不到其他应用的映射文件，运行中不切换图形缓存。
      if [ -z "${ROUTER_TEST_HOME:-}" ]; then
        local processes
        processes="$(/bin/ps -axo comm=)" || return 0
        if [[ "$processes" == *"/ChatGPT.app/Contents/"* || "$processes" == *"/Codex.app/Contents/"* ]]; then return 0; fi
      fi
      if is_path_in_use "$src" || is_path_in_use "$dst"; then continue; fi
    fi
    route_if_present "$src" "$dst"
  done
}
route_codex_graphics
route_electron_app_caches "$HOME_ROOT/Library/Application Support/Claude" "$VOL/cloude/缓存"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/微信开发者工具" "$VOL/缓存/微信开发者工具/app-cache"
route_electron_app_caches "$HOME_ROOT/Library/Application Support/com.meta.endo" "$VOL/缓存/Muse-app-cache"

# 6. 其余已装软件专属缓存、快照与日志
# Gemini 运行中不切换 Core Data，使用 SQLite 快照包含 WAL 中已提交的数据。
if is_volume_mounted && [ ! -L "$HOME_ROOT/Library/Caches/com.google.GeminiMacOS/Gemini" ]; then
  for store in "$HOME_ROOT/Library/Caches/com.google.GeminiMacOS/Gemini"/*/ChatInfo2.store; do
    [ -f "$store" ] || continue
    snapshot="$VOL/缓存/GeminiMacOS/在线快照/$(basename "$(dirname "$store")")"
    mkdir -p "$snapshot" || continue
    /usr/bin/python3 -B - "$store" "$snapshot" <<'PY_STORE'
import os,sqlite3,sys,tempfile
from pathlib import Path
from contextlib import closing
src,folder=map(Path,sys.argv[1:])
with tempfile.TemporaryDirectory(dir=folder) as tmp:
    db=Path(tmp)/'chat.sqlite'
    with closing(sqlite3.connect(src.as_uri()+'?mode=ro',uri=True,timeout=2)) as reader, closing(sqlite3.connect(db)) as dest:
        reader.backup(dest)
        if dest.execute('PRAGMA quick_check').fetchone()!=('ok',): raise RuntimeError('Gemini 快照未通过校验')
        dest.execute('PRAGMA journal_mode=DELETE')
    os.replace(db,folder/'ChatInfo2.snapshot')
PY_STORE
  done
fi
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
# Chrome / Office web: external first, broken links fail over, then re-route only while Chrome is closed.
route_chrome_office_caches() {
  local profile="$HOME_ROOT/Library/Application Support/Google/Chrome" src dst rel
  local chrome_running=0
  if [ -z "${ROUTER_TEST_HOME:-}" ] && /usr/bin/pgrep -x "Google Chrome" >/dev/null 2>&1; then
    chrome_running=1
  fi
  local -a sources destinations
  sources=("$HOME_ROOT/Library/Caches/Google/Chrome")
  destinations=("$VOL/缓存/Chrome")
  for rel in "Default/DawnGraphiteCache" "Default/GPUCache" "Default/Service Worker/CacheStorage" "Default/DawnWebGPUCache" "GraphiteDawnCache" "GPUPersistentCache"; do
    sources+=("$profile/$rel")
    destinations+=("$VOL/缓存/Chrome网页游戏/$rel")
  done
  local n
  for ((n=0;n<${#sources[@]};n++)); do
    src="${sources[n]}";dst="${destinations[n]}"
    [ -d "$(dirname "$src")" ] || continue
    if [ -L "$src" ]; then
      # Do not change unrelated symlinks or valid live links.
      [ "$(readlink "$src")" = "$dst" ] || continue
      if ! is_volume_mounted; then
        rm -f "$src" && mkdir -p "$src"
      fi
    elif is_volume_mounted; then
      # Don't migrate an active browser's cache indexes.
      [ "$chrome_running" = 0 ] || continue
      if [ -d "$src" ] || [ -d "$dst" ]; then route_cache_dir "$src" "$dst"; fi
    elif [ ! -e "$src" ]; then
      mkdir -p "$src"
    fi
  done
}
route_chrome_office_caches

route_if_present "$HOME_ROOT/Library/Caches/Yarn" "$VOL/缓存/yarn"
route_if_present "$HOME_ROOT/Library/pnpm/store" "$VOL/缓存/pnpm-store"
route_if_present "$HOME_ROOT/Library/Caches/pnpm" "$VOL/缓存/pnpm-cache"
route_if_present "$HOME_ROOT/Library/Caches/ms-playwright" "$VOL/缓存/ms-playwright"
route_if_present "$HOME_ROOT/.cache/puppeteer" "$VOL/缓存/puppeteer"
route_if_present "$HOME_ROOT/.cache/huggingface" "$VOL/缓存/huggingface"
route_if_present "$HOME_ROOT/.cache/uv" "$VOL/缓存/uv"
route_if_present "$HOME_ROOT/Library/Caches/Homebrew" "$VOL/缓存/Homebrew"
route_if_present "$HOME_ROOT/Library/Caches/go-build" "$VOL/缓存/go-build"

# 8. 已关闭的诊断日志转存并限时清理。保留本机日志目录，避免断盘时启动失败。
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
    # 普通诊断日志不参与版本备份，保持其他数据的防覆盖策略。
    local history="$ext_dir/.历史/$(date +%Y%m%d-%H%M%S)-$$"
    # 仅处理非日志文件的历史备份，保留不同内容。应用日志由下方按占用状态处理。
    /usr/bin/rsync -a --exclude='*.log' --exclude='*.log.[0-9]*' --exclude='*.log.gz' --backup --backup-dir="$history" "$local_dir/" "$ext_dir/" 2>/dev/null || return 0
    /usr/bin/python3 -B - "$local_dir" "$ext_dir" <<'PY_CLOSED'
import os,re,subprocess,sys,shutil,tempfile
from pathlib import Path
src,dst=map(Path,sys.argv[1:])
if src.resolve()!=src or dst.resolve()!=dst: sys.exit(0)
def idle(f):
    r=subprocess.run(['/usr/sbin/lsof','-nP','-t','--',str(f)],capture_output=True)
    return r.returncode==1 and not r.stdout and not r.stderr
def stamp(f):
    s=f.lstat()
    return s.st_dev,s.st_ino,s.st_mtime_ns,s.st_size,s.st_ctime_ns
for folder,dirs,files in os.walk(src):
    if 'CURRENT' in files or any(n.startswith('MANIFEST-') for n in files):
        dirs.clear()
        continue
    dirs[:]=[d for d in dirs if d.lower() not in ('leveldb','indexeddb','databases','sessions','conversations','.git','node_modules','local storage','session storage')]
    for name in files:
        if not re.fullmatch(r'(?![0-9]+\.log$).+\.log(?:\.\d+)?(?:\.gz)?',name):continue
        f=Path(folder)/name
        t=dst/f.relative_to(src)
        try:
            if f.is_symlink() or not f.is_file() or f.stat().st_nlink!=1 or t.resolve()!=t:continue
            if not idle(f) or (t.exists() and (not t.is_file() or not idle(t))):continue
            before=stamp(f)
            previous=stamp(t) if t.exists() else None
            t.parent.mkdir(parents=True,exist_ok=True)
            with tempfile.TemporaryDirectory(dir=t.parent) as tmp:
                copy=Path(tmp)/'log'
                shutil.copy2(f,copy)
                if stamp(f)!=before or not idle(f) or stamp(f)!=before:continue
                if previous:
                    if stamp(t)!=previous or t.stat().st_mtime_ns>f.stat().st_mtime_ns:continue
                    os.replace(copy,t)
                else:
                    os.link(copy,t)
                if stamp(f)==before and t.stat().st_size==before[3] and idle(f) and stamp(f)==before:f.unlink()
        except OSError:
            continue
PY_CLOSED
    # 仅当旧日志的每个字节都已包含在同路径新日志开头时，移除本次冗余快照。
    if [ -d "$history" ] && [ ! -L "$history" ]; then
      /usr/bin/python3 -B - "$history" "$ext_dir" <<'PY_LOG'
from pathlib import Path
import sys,os
old,new = map(Path,sys.argv[1:])
for root,dirs,files in os.walk(old,topdown=False):
    for name in files:
        src=Path(root)/name
        dst=new/src.relative_to(old)
        if src.is_symlink() or not dst.is_file() or dst.resolve()!=dst or src.stat().st_size>dst.stat().st_size:continue
        with src.open('rb') as a,dst.open('rb') as b:
            for block in iter(lambda:a.read(262144),b''):
                if block!=b.read(len(block)): break
            else:src.unlink()
    if not any(Path(root).iterdir()):Path(root).rmdir()
PY_LOG
    fi
    local log_f
    while IFS= read -r -d '' log_f; do
      case "$log_f" in *.log|*.log.[0-9]*|*.log.gz) continue ;; esac
      if ! is_path_in_use "$log_f" && is_volume_mounted && /usr/bin/cmp -s "$log_f" "$ext_dir/${log_f#"$local_dir"/}"; then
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

# 只回收应用诊断日志。数据库事务日志、会话、工作区和系统目录不在范围内。
prune_diagnostic_logs() {
  local mounted=off
  is_volume_mounted && mounted=on
  /usr/bin/python3 -B - "$HOME_ROOT" "$VOL" "$mounted" "${ROUTER_TEST_HOME:-}" <<'PY_PRUNE'
import os, re, stat, subprocess, sys, time
from pathlib import Path
home,vol=map(Path,sys.argv[1:3])
online=sys.argv[3]=='on' and (bool(sys.argv[4]) or os.path.ismount(vol))
cutoff=time.time()-900
ordinary=re.compile(r'^(?![0-9]+\.log$).+\.log(?:\.\d+)?(?:\.gz)?$')
excluded={'leveldb','indexeddb','local storage','session storage','databases','sessions','conversations','.git','node_modules'}
def available(p):
    r=subprocess.run(['/usr/sbin/lsof','-nP','-t','--',str(p)],capture_output=True)
    return r.returncode==1 and not r.stdout and not r.stderr
def clear(p,root):
    try:
        if not ordinary.fullmatch(p.name) or p.is_symlink(): return
        s=p.lstat()
        if not stat.S_ISREG(s.st_mode) or s.st_nlink!=1 or s.st_mtime>cutoff: return
        if p.resolve()!=p or s.st_dev!=root.stat().st_dev or not available(p): return
        t=p.lstat()
        if (s.st_ino,s.st_mtime_ns,s.st_size,s.st_ctime_ns)==(t.st_ino,t.st_mtime_ns,t.st_size,t.st_ctime_ns):
            p.unlink()
    except OSError:
        pass
def sweep(root,archive=False):
    if not root.is_dir() or root.is_symlink() or root.resolve()!=root: return
    for folder,dirs,files in os.walk(root):
        d=Path(folder)
        # 小豆的普通日志关闭后归档，断盘等待期间和外置归档均不按 15 分钟清除。
        if archive and d==root:
            dirs[:]=[n for n in dirs if n!='com.openai.codex']
        dirs[:]=[n for n in dirs if n.lower() not in excluded and not (d/n).is_symlink()]
        if 'CURRENT' in files or any(n.startswith('MANIFEST-') for n in files):
            dirs.clear()
            continue
        for name in files: clear(d/name,root)
    if archive:
        for folder,dirs,files in os.walk(root,topdown=False):
            d=Path(folder)
            if '.历史' in d.relative_to(root).parts:
                try: d.rmdir()
                except OSError: pass

if online:
    sweep(vol/'日志',True)
local=home/'Library/Logs'
for name in ('Antigravity','Claude','Antigravity IDE'):
    sweep(local/name)
for name in ('antigravity','antigravity-ide'):
    sweep(home/'.gemini'/name/'log')
for path in ('Library/Application Support/Antigravity IDE/logs','Library/Caches/com.google.GeminiMacOS/Logs',
             'Library/Caches/com.meta.endo/DebugLogs'):
    sweep(home/path)
PY_PRUNE
}
prune_diagnostic_logs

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
  # 项目入口由归档流程统一管理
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
        if ! is_path_in_use "$local_dir" && is_volume_mounted && [ -d "$ext_dir" ]; then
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

# 10. 长效清扫超过 24 小时的中断下载与包解压残骸、超过 3 天的桌面软件更新残留包、已卸载应用残留自动清理，以及无外置盘时终极断链清扫
clean_stale_local_temp
# 已安装版本由归档程序核对，保留 pending 中的待应用更新
if [ -f "$STATE_DIR/auto-uninstall-cleaner.py" ]; then
  /usr/bin/python3 "$STATE_DIR/auto-uninstall-cleaner.py" >/dev/null 2>&1 || true
fi
cleanup_any_dangling_external_links

# 可选的知识整理任务。仅使用本机已安装的运行程序。
kb_runner="$HOME_ROOT/Library/Application Support/KnowledgeBaseSync/bin/universal.py"
if [ -z "${ROUTER_TEST_HOME:-}" ] && is_volume_mounted && [ -f "$kb_runner" ]; then
  /usr/bin/python3 -B "$kb_runner" --timer
fi
# 11. 规则包与 GitHub 自动同步
if is_volume_mounted && [ -z "${ROUTER_TEST_HOME:-}" ] && [ -x "$VOL/macOS-外置存储规则包/sync-rules-repo.sh" ]; then
  "$VOL/macOS-外置存储规则包/sync-rules-repo.sh" >/dev/null 2>&1 || true
fi
