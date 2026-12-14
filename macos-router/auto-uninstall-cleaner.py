#!/usr/bin/env python3
"""
macOS 自动彻底卸载清理模块（由 ExternalStorageRouter 守护服务调用）
原理：
1. 维护已安装应用的精确指纹台账（Bundle ID + App 名 + 路径 + 来源作用域）。
2. 当某应用从安装目录消失，且未搬迁至其他目录、无同 Bundle ID 进程运行、
   外置盘来源时外置盘处于已挂载状态，并经过 60 秒二次确认（防止软件自动更新瞬间误判）后，
   自动清理该应用在内置盘与外置盘的全部残留配置、缓存、日志、沙盒容器与自启项。
"""

import json
import os
import plistlib
import shutil
import subprocess
import sys
import time
from pathlib import Path

VOL = Path(os.environ.get("EXTERNAL_STORAGE_VOLUME", "/Volumes/wenjian"))
HOME_ROOT = Path(os.environ.get("ROUTER_TEST_HOME") or os.path.expanduser("~"))
STATE_DIR = Path(
    os.environ.get(
        "ROUTER_TEST_STATE_DIR",
        str(HOME_ROOT / "Library/Application Support/ExternalDiskStartup"),
    )
)
REGISTRY_FILE = STATE_DIR / "installed_apps_registry.json"
LOG_FILE = HOME_ROOT / "Library/Logs/auto-uninstall-cleanup.log"
CONFIRM_DELAY_SECONDS = int(os.environ.get("AUTO_UNINSTALL_CONFIRM_SEC", "60"))

# 通用名/系统名保护：绝不按裸目录名误删系统或共享目录
PROTECTED_APP_NAMES = {
    "app",
    "apps",
    "application",
    "applications",
    "apple",
    "system",
    "library",
    "mail",
    "notes",
    "music",
    "photos",
    "podcasts",
    "books",
    "calendar",
    "contacts",
    "reminders",
    "messages",
    "safari",
    "finder",
    "preview",
    "terminal",
    "utilities",
    "google",
    "microsoft",
    "adobe",
    "tencent",
    "openai",
    "anthropic",
    "cloud",
    "icloud",
}


def log(msg: str) -> None:
    try:
        target = (VOL / "日志/守护服务/auto-uninstall-cleanup.log") if is_volume_mounted() else LOG_FILE
        target.parent.mkdir(parents=True, exist_ok=True)
        ts = time.strftime("%Y-%m-%d %H:%M:%S")
        with target.open("a", encoding="utf-8") as f:
            f.write(f"[{ts}] {msg}\n")
    except Exception:
        pass


def is_volume_mounted() -> bool:
    forced = os.environ.get("ROUTER_FORCE_MOUNT_STATE", "")
    if forced == "mounted":
        return True
    if forced == "unmounted":
        return False
    try:
        out = subprocess.check_output(["/sbin/mount"], text=True, stderr=subprocess.DEVNULL)
        return f" on {VOL} (" in out
    except Exception:
        return False


def read_bundle_id(app_path: Path) -> str:
    info_plist = app_path / "Contents" / "Info.plist"
    if not info_plist.is_file():
        return ""
    try:
        with info_plist.open("rb") as f:
            data = plistlib.load(f)
        bid = data.get("CFBundleIdentifier", "")
        if isinstance(bid, str):
            return bid.strip()
    except Exception:
        pass
    return ""


def scan_installed_apps(vol_mounted: bool) -> dict:
    """扫描当前已安装的 .app，返回以 bundle_id 为键的字典。"""
    found = {}
    scan_roots = []
    if os.environ.get("ROUTER_TEST_HOME"):
        test_apps = os.environ.get("ROUTER_TEST_APPS_DIR")
        if test_apps:
            scan_roots.append((Path(test_apps), "local", 1))
        scan_roots.append((HOME_ROOT / "Applications", "local", 2))
    else:
        scan_roots.append((Path("/Applications"), "local", 1))
        scan_roots.append((HOME_ROOT / "Applications", "local", 2))

    if vol_mounted:
        for ext_sub in ("游戏/平台客户端", "游戏/独立游戏", "游戏/AppStore", "Applications"):
            scan_roots.append((VOL / ext_sub, "external", 2))

    for root, scope, max_depth in scan_roots:
        if not root.is_dir():
            continue
        for current_root, dirs, _files in os.walk(root):
            cur_path = Path(current_root)
            try:
                depth = len(cur_path.relative_to(root).parts)
            except Exception:
                depth = 0
            if depth >= max_depth:
                # 到达最大深度后不再递归非 .app 子目录，但仍检查当前层 .app
                next_dirs = []
            else:
                next_dirs = []
            for d in list(dirs):
                full = cur_path / d
                if d.endswith(".app") and full.is_dir() and not full.is_symlink():
                    bid = read_bundle_id(full)
                    if bid and not bid.startswith("com.apple.") and "/" not in bid:
                        found[bid] = {
                            "bundle_id": bid,
                            "app_name": d[:-4],
                            "path": str(full),
                            "scope": scope,
                        }
                elif depth < max_depth and not d.startswith(".") and not d.endswith(".app"):
                    next_dirs.append(d)
            dirs[:] = next_dirs
    return found


def is_bundle_running(bundle_id: str) -> bool:
    if os.environ.get("ROUTER_TEST_HOME"):
        return False
    try:
        res = subprocess.run(
            ["/usr/bin/lsappinfo", "info", "-only", "pid", bundle_id],
            capture_output=True,
            text=True,
            check=False,
        )
        return '"pid"=' in res.stdout
    except Exception:
        return False


def safe_remove(target: Path, removed: list) -> None:
    if not target.exists() and not target.is_symlink():
        return
    try:
        if target.is_symlink() or target.is_file():
            target.unlink()
        elif target.is_dir():
            shutil.rmtree(target)
        removed.append(str(target))
    except Exception:
        pass


def cleanup_app_residuals(entry: dict, vol_mounted: bool) -> list:
    bid = entry["bundle_id"]
    app_name = entry["app_name"]
    removed = []

    if not bid or bid.startswith("com.apple.") or "/" in bid or ".." in bid:
        return removed

    lib = HOME_ROOT / "Library"

    # 1. 先停掉并清理该应用在用户目录注册的 LaunchAgents
    la_dir = lib / "LaunchAgents"
    if la_dir.is_dir():
        uid_num = os.getuid()
        for plist in la_dir.glob(f"{bid}*.plist"):
            if not os.environ.get("ROUTER_TEST_HOME"):
                subprocess.run(
                    ["/bin/launchctl", "bootout", f"gui/{uid_num}", str(plist)],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
            safe_remove(plist, removed)

    # 2. 按精确 Bundle ID 清理内置盘残留（安全、零误伤）
    exact_bid_targets = [
        lib / "Application Support" / bid,
        lib / "Caches" / bid,
        lib / "Caches" / f"{bid}.ShipIt",
        lib / "Saved Application State" / f"{bid}.savedState",
        lib / "HTTPStorages" / bid,
        lib / "HTTPStorages" / f"{bid}.binarycookies",
        lib / "WebKit" / bid,
        lib / "Logs" / bid,
        lib / "Containers" / bid,
        lib / "Preferences" / f"{bid}.plist",
    ]
    for p in exact_bid_targets:
        safe_remove(p, removed)

    # 清理带前缀的偏好设置文件（如 <bid>.helper.plist）
    pref_dir = lib / "Preferences"
    if pref_dir.is_dir():
        for p in pref_dir.glob(f"{bid}.*.plist"):
            safe_remove(p, removed)

    # 3. 按精确 App 名称清理非系统通用目录（如 Application Support/<AppName>）
    clean_name = app_name.strip()
    if (
        len(clean_name) >= 3
        and "/" not in clean_name
        and ".." not in clean_name
        and clean_name.lower() not in PROTECTED_APP_NAMES
    ):
        for p in (
            lib / "Application Support" / clean_name,
            lib / "Caches" / clean_name,
            lib / "Logs" / clean_name,
        ):
            safe_remove(p, removed)

    # 4. 清理外置盘游戏运行数据残留（如果外置盘已挂载）
    if vol_mounted:
        for p in (
            VOL / "游戏/运行数据/AppSupport" / bid,
            VOL / "游戏/运行数据/Caches" / bid,
            VOL / "游戏/运行数据/Logs" / bid,
            VOL / "游戏/运行数据/SavedState" / f"{bid}.savedState",
        ):
            safe_remove(p, removed)

    return removed


def load_registry() -> dict:
    if not REGISTRY_FILE.is_file():
        return {"apps": {}, "pending_missing": {}}
    try:
        with REGISTRY_FILE.open("r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("apps"), dict):
            data.setdefault("pending_missing", {})
            return data
    except Exception:
        pass
    return {"apps": {}, "pending_missing": {}}


def save_registry(data: dict) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = REGISTRY_FILE.with_suffix(".json.tmp")
    with tmp.open("w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp, REGISTRY_FILE)


def main() -> int:
    vol_mounted = is_volume_mounted()
    now = time.time()
    reg = load_registry()
    prev_apps: dict = reg["apps"]
    pending: dict = reg["pending_missing"]

    current_apps = scan_installed_apps(vol_mounted)

    # 首次初始化只建台账，不执行清理
    if not prev_apps and not REGISTRY_FILE.is_file():
        save_registry({"apps": current_apps, "pending_missing": {}})
        log(f"初始化已安装应用台账，共纳管 {len(current_apps)} 个应用。")
        return 0

    # 当前仍存在的应用：更新路径与作用域，并移出 pending
    for bid, info in current_apps.items():
        prev_apps[bid] = info
        pending.pop(bid, None)

    # 检查从台账中消失的应用
    for bid in list(prev_apps.keys()):
        if bid in current_apps:
            continue
        entry = prev_apps[bid]
        # 若为外置盘应用且当前外置盘未挂载，绝不误判为卸载
        if entry.get("scope") == "external" and not vol_mounted:
            pending.pop(bid, None)
            continue
        # 若该应用仍在运行（可能正在更新替换中），重置等待计时
        if is_bundle_running(bid):
            pending.pop(bid, None)
            continue

        first_missing = pending.get(bid)
        if first_missing is None:
            pending[bid] = now
            continue

        if now - float(first_missing) < CONFIRM_DELAY_SECONDS:
            continue

        # 经过二次确认已卸载，执行彻底清理
        removed = cleanup_app_residuals(entry, vol_mounted)
        prev_apps.pop(bid, None)
        pending.pop(bid, None)
        if removed:
            log(
                f"已自动彻底清理卸载应用 {entry['app_name']} ({bid})，共清除 {len(removed)} 项残留: "
                + ", ".join(removed)
            )
        else:
            log(f"检测到应用 {entry['app_name']} ({bid}) 已卸载，无残留文件需清理。")

    save_registry({"apps": prev_apps, "pending_missing": pending})
    return 0


if __name__ == "__main__":
    sys.exit(main())
