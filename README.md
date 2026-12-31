# macOS 全机外置存储与 AI 全局规则使用手册

> 更新时间：2026-11-28  
> 适用范围：当前 Mac、其他新 Mac 电脑、更换更大容量外置硬盘，以及 **Antigravity / Gemini / Codex / Claude** 全工具规则复用。

本套配置遵循统一原则：**内置盘只留日常必需软件本体和核心运行凭证，彻底保持系统干净；项目代码、下载、图片截图、开发与软件缓存、日志以及全部游戏（安装 + 运行数据）一律外置至 `/Volumes/wenjian`；拔掉外置盘受管目录可回退内置盘；有更新自动提交并推送到 GitHub 备份。**

---

## 一、规则包文件清单与作用

规则包位于外置盘 `/Volumes/wenjian/macOS-外置存储规则包`：

| 文件 / 目录 | 作用说明 |
| :--- | :--- |
| `README.md` | 本完整使用与分步部署手册（同步副本在 `/Volumes/wenjian/外置存储与跨电脑使用说明.md`） |
| `全机软件外置存储规则说明.md` | 全机外置存储技术总则（人类与 AI 都可直接读取理解） |
| `install.sh` | **其他 Mac 一键安装脚本**（自动适配新电脑任意用户名、部署守护服务与 AI 规则） |
| `sync-rules-repo.sh` | **双向同步 + 自动备份 GitHub 脚本**（由后台服务定时静默执行） |
| `rules/GEMINI.md` | Antigravity / Gemini 全局规则文件（可单独复制） |
| `rules/AGENTS.md` | Codex 全局规则文件（可单独复制） |
| `rules/CLAUDE.md` | Claude 全局规则文件（可单独复制） |
| `macos-router/` | 无硬编码的通用守护脚本、`Info.plist`、`LaunchAgent` 模板及双架构二进制（支持 Apple Silicon 与 Intel） |

---

## 二、当前电脑日常使用步骤

日常使用时**不需要记住复杂命令**，按下面 5 个场景直接用即可：

### 1. 日常必需软件（微信、Chrome、办公、AI 客户端等）
- **安装方式**：照常拖进内置 **「应用程序」（`/Applications`）**，留在内置盘，保证不带硬盘也能随时打开。
- **运行产出**：软件产生的聊天截图、下载、缓存、日志由后台自动搬去外置盘。

### 2. 下载并安装 `.dmg` 独立游戏与 Steam / Epic / 战网 / CrossOver
1. **下载安装包**：用 Chrome 下载 `.dmg`，插盘时自动存入 `/Volumes/wenjian/下载`。
2. **安装方法**：双击打开 `.dmg` 后，**顺手拖进「应用程序」（`Applications`）** 即可（也可直接拖进底部 Dock 的「游戏」图标）。
3. **自动外置**：后台守护服务会按应用分类标签（`LSApplicationCategoryType`）和启动器名单自动识别：
   - 独立游戏 → 自动搬移至 `/Volumes/wenjian/游戏/独立游戏`
   - 游戏启动器（Steam / Epic / 战网 / CrossOver 等）→ 自动搬移至 `/Volumes/wenjian/游戏/平台客户端`
   - 游戏存档、容器、着色器缓存与日志 → 自动穿透至 `/Volumes/wenjian/游戏/运行数据`
   - *(非游戏工作软件与商店应用留在内置盘不动，不会误搬。)*
4. **打开玩游戏**：点击屏幕底部 Dock 栏右侧自动出现的 **「游戏」** 网格图标，点开即玩。

### 3. 在 Mac App Store 下载游戏
- **大于 1 GB 的大型游戏**：已配置自动外置，直接点 **「获取」**，系统自动装入外置盘 `wenjian`。
- **小于 1 GB 的小游戏**：装入「应用程序」后，如需外置可手动拖进 `/Volumes/wenjian/游戏/AppStore`。
- *(提示：若以后从 App Store 安装 Xcode、Final Cut Pro 等 >1 GB 的工作软件且需离线使用，装完后可手动拖回内置 `/Applications`。)*

### 4. 拔掉外置硬盘或重启电脑
- **安全推出**：请先保存并退出占用外置文件的应用，再从访达推出。回退需要时间，外置独有数据需重连后才能访问。
- **插回外置盘或开机重启**：守护服务在开机登录及硬盘插上时立即自动触发，把脱盘期间在内置盘临时产生的下载、隔空投送、桌面文件、截图、运行日志（含全部第三方应用日志）与软件缓存**自动合并迁移回 `/Volumes/wenjian`**，并在 Dock 栏重新挂载「游戏」图标。

### 5. 桌面 AI 软件启动方式（纯手动按需打开）
- 所有桌面 AI 软件（`Antigravity`、`Claude`、`ChatGPT`、`Gemini`、`Antigravity IDE`、`Grok`）均已关闭开机自启与自动窗口恢复，重启或连上小火箭（Shadowrocket）后**不会自动弹出任何 AI 软件**，用哪个就手动点开哪个。

### 6. 卸载软件自动彻底清理残留
- 后台内置 `auto-uninstall-cleaner.py` 并监听 `/Applications` 目录变动：已为本机与外置盘全部已装应用建立精确指纹台账（Bundle ID）。
- 以后只需把想卸载的软件**直接拖进废纸篓**，经过 60 秒防更新误判缓冲确认后，后台会自动清空它在内置盘（`Application Support`、`Caches`、`Preferences`、`Saved Application State`、`HTTPStorages`、`WebKit`、`Logs`、`Containers` 沙盒容器及 `LaunchAgents` 后台自启项）和外置盘游戏运行数据中的全部残留；清理记录保存在 `~/Library/Logs/auto-uninstall-cleanup.log`。

### 7. 桌面文件自动归档至外置盘
- 守护服务监听 `~/Desktop` 目录：插着外置盘 `wenjian` 时，放到桌面的普通文件与文件夹在**创建、修改或状态变更后满 24 小时且未被任何程序打开**（文件夹以其中最新变更为准）后，会自动完整归档至 **`/Volumes/wenjian/桌面`**（重名自动加时间戳，不覆盖原文件；拔掉外置盘时留在桌面正常使用，下次插盘自动归档）。

---

## 三、首次完成 GitHub 云端备份与后续自动同步

目前本机的 SSH 认证（443 端口，账号 `so106953`）、本地 Git 仓库及自动推送脚本已经全部就绪，只需确保 GitHub 上存在对应空仓库：

1. 在 Chrome 打开新建仓库页面：`https://github.com/new`（如未登录请先登录 `so106953`）。
2. 按以下内容填写：
   - **Repository name**：`macos-external-storage-rules-`
   - **Description**：`macOS 全机软件与游戏外置存储规则包（跨设备一键部署 + 自动同步）`
   - **可见性**：选择 **Private（私有）**
   - **Initialize this repository**：**全部不要勾选**（不加 README、不加 `.gitignore`、不加 license）。
3. 点击 **Create repository** 创建完成。
4. 创建完成后，可等待后台 5 分钟自动推送，或在终端运行一次手动触发命令立即同步：
   ```bash
   bash "/Volumes/wenjian/macOS-外置存储规则包/sync-rules-repo.sh"
   ```
5. **后续自动同步**：以后只要插着外置盘修改了任何规则文件或路由器脚本，守护服务每次巡检时会自动提交变更并静默 `git push -u origin main` 到 GitHub（无变更零网络请求，断网静默跳过并在联网后自动补推）。

---

## 四、换另一台 Mac 电脑怎么使用（完整步骤）

### 方法 A：直接插上外置盘 `wenjian` 一键部署（最推荐）
1. 将外置硬盘插入新的 Mac，确认桌面/访达出现卷名 **`wenjian`**（路径为 `/Volumes/wenjian`）。
2. 按 `Cmd + 空格` 搜索并打开 **「终端」（Terminal）**，粘贴执行下面一行命令：
   ```bash
   bash "/Volumes/wenjian/macOS-外置存储规则包/install.sh"
   ```
3. 脚本会自动为新电脑当前用户部署好后台路由服务、`LaunchAgent` 开机自启、外置目录及全部 AI 全局规则（原有配置文件会先备份为 `.bak`）。
4. **首次弹窗/系统设置授权（只需点一次）**：
   - 系统询问 `ExternalStorageRouter` 访问可移动宗卷 / 下载 / 桌面文件夹时，全部点 **「好 / 允许」**（或在 `系统设置 -> 隐私与安全性 -> 文件与文件夹` 中勾选 `ExternalStorageRouter`）。
   - 若需要自动搬移拖进 `/Applications` 的游戏，可在 `系统设置 -> 隐私与安全性 -> App 管理` 中允许 `ExternalStorageRouter`。
   - 打开 **App Store → 设置（`Cmd + ,`）**，勾选 **“下载并安装大型 App 到独立存储盘”** 并选 **`wenjian`**。

### 方法 B：不插旧硬盘，从 GitHub 下载部署（适合新电脑或重新初始化）
1. 在新 Mac 打开终端，先从 GitHub 克隆仓库并运行安装脚本：
   ```bash
   git clone git@github.com:so106953/macos-external-storage-rules-.git
   cd macos-external-storage-rules-
   bash install.sh
   ```
2. 再插上已格式化为 APFS、卷名为 `wenjian` 的外置硬盘，并按方法 A 第 4 步完成一次权限勾选即可。

### 方法 C：只想在新电脑单独复制 AI 规则（不装后台守护）
如果只想让其他电脑上的 AI 工具遵守存储和中文规范，直接复制对应文件到新电脑用户目录即可：

```bash
# 1. Antigravity / Gemini 全局规则
mkdir -p ~/.gemini/config && cp "/Volumes/wenjian/macOS-外置存储规则包/rules/GEMINI.md" ~/.gemini/config/GEMINI.md

# 2. Codex 全局规则
mkdir -p ~/.codex && cp "/Volumes/wenjian/macOS-外置存储规则包/rules/AGENTS.md" ~/.codex/AGENTS.md

# 3. Claude 全局规则
mkdir -p ~/.claude && cp "/Volumes/wenjian/macOS-外置存储规则包/rules/CLAUDE.md" ~/.claude/CLAUDE.md
```

---

## 五、以后更换更大容量新硬盘的迁移步骤

1. 准备可写的 APFS 新盘，复制旧盘全部文件，包括隐藏文件、知识库和项目。确认文件完整后再推出旧盘，保留旧盘数据直到验证完成。
2. 仅挂载新盘，确认路径为 `/Volumes/wenjian`。在磁盘工具中核对卷 UUID。若本机启用了 `volume.uuid`，须将其中的旧标识更新为已核实的新卷 UUID。仅改卷名不会更新绑定。
3. 运行 `launchctl kickstart "gui/$(id -u)/com.chuck.external-storage-router"`，检查归档巡检时间与实际项目路径。

## 六、常用自检与排障命令

- **立即手动运行一次外置同步 + GitHub 备份**：
  ```bash
  launchctl kickstart -k "gui/$(id -u)/com.chuck.external-storage-router"
  ```
- **查看守护服务最近退出状态（正常应为 `last exit code = 0`）**：
  ```bash
  launchctl print "gui/$(id -u)/com.chuck.external-storage-router" | grep -E "state =|last exit code"
  ```
- **查看守护服务错误日志（正常应为空）**：
  ```bash
  cat ~/Library/Logs/external-storage-router.err.log
  ```
- **检查 GitHub 规则仓库同步状态**：
  ```bash
  git -C "/Volumes/wenjian/macOS-外置存储规则包" status -sb
  ```

## AI 项目直接回迁

外置盘挂载且可写时，项目直接在外置盘读写。下表列出的离线入口在回迁完成后也直接指向对应外置目录，应用沿用旧路径时不会先在内置盘存一份。正常巡检只核对入口，不扫描已链接的项目树。断盘后等待守护服务切回本地目录再新建项目。

重连后，停止修改至少 15 分钟且未占用的项目直接迁入外置盘。同名目录合并，同路径文件以本次迁入内容为准，保留外置盘独有文件，不生成重名副本。迁移前检查两端占用情况，写入时校验文件内容。文件与目录类型冲突、权限不足或写入失败时，未完成的源文件留在本地等待处理。若两边都编辑过同一文件，迁入内容会覆盖外置版本，即使外置版本更新。不要在两边同时编辑。

| 工具 | 外置盘内默认目录 | 断盘时的新项目目录 |
|---|---|---|
| Codex | `codex-projects` | `~/AI离线项目/Codex` 或 `~/Documents/Codex` |
| Gemini、Antigravity | `AI/Gemini/项目` | `~/AI离线项目/Gemini` |
| Claude | `cloude/项目` | `~/AI离线项目/Claude` |
| Claude Cowork | `cloude/文件/Cowork` | Claude 应用支持目录中的 `CoworkFallback` |
| 其他工具手动指定 | `AI/其他项目` | `~/AI离线项目/其他` |

已有工程沿用原路径。桌面、下载、隔空投送和截图沿用各自的重名保护规则。

## 断盘与换盘

正常使用时，守护服务 `com.chuck.external-storage-router` 在登录、挂载和受监控目录变化时触发，每 5 分钟巡检。处理需要时间。拔盘前先保存并关闭占用外置文件的应用，再从访达推出。无盘时受管缓存和新项目可回退到内置，外置独有的项目、游戏和对话需等重连。

本机同时检查 `/Volumes/wenjian` 和卷 UUID。换盘前先完整复制并核对数据。仅保留新盘挂载后，核对磁盘工具中显示的卷 UUID，更新本机 `~/Library/Application Support/ExternalDiskStartup/volume.uuid`，再触发服务。仅改卷名不能完成换盘。

## 内置保留项与检查方法

保留应用本体、凭证、插件运行时、正在使用的数据库、沙盒核心数据和待应用更新。可安全迁移的缓存和日志按已配置目录处理。游戏优先存放在外置盘，受系统限制的应用不强制搬移。

- 查看 `/Volumes/wenjian/日志/守护服务/归档巡检时间` 的修改时间，确认归档流程最近是否执行。
- 查看同目录的 `归档记录.tsv` 核对项目及冷缓存迁移记录。巡检时间不能证明每个文件都已迁移。
- 若离线项目一直没有回迁，检查文件占用、修改时间、同路径类型、卷 UUID 和写入权限。
