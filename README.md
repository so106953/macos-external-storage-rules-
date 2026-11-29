# macOS 全机外置存储与 AI 全局规则包

本仓库汇总了 macOS 全机软件外置存储规则、游戏安装与运行全外置规则、后台动态路由守护脚本，以及适配 **Antigravity / Codex / Claude** 的通用规则文件，支持**跨 Mac 一键部署**、**拔盘零报错兜底**与 **GitHub 自动同步**。

---

## 目录结构

```text
macOS-外置存储规则包/
├── README.md                          # 使用与部署说明
├── 全机软件外置存储规则说明.md          # 全机外置存储总则（人类与 AI 可读）
├── install.sh                         # 其他 Mac 一键安装脚本
├── sync-rules-repo.sh                 # 双向同步 + 自动提交推送 GitHub 脚本
├── rules/                             # 可直接复制到各 AI 工具的全局规则文件
│   ├── GEMINI.md                      # 适用于 Antigravity / Gemini (~/.gemini/config/GEMINI.md)
│   ├── AGENTS.md                      # 适用于 Codex (~/.codex/AGENTS.md)
│   └── CLAUDE.md                      # 适用于 Claude (~/.claude/CLAUDE.md)
└── macos-router/                      # 后台动态外置路由组件（无用户名硬编码）
    ├── storage-sync-router.sh         # 核心路由与自动清理脚本
    ├── launch-when-ready.sh           # 按需等待外置盘辅助脚本
    ├── ExternalStorageRouter.c        # 动态读取 $HOME 的原生包装器源码
    ├── ExternalStorageRouter.universal# arm64 + x86_64 通用双架构预编译二进制
    ├── Info.plist                     # 应用权限声明
    └── LaunchAgent.plist.template     # LaunchAgent 模板
```

---

## 其他电脑如何一键启用

### 方式 A：直接插上外置盘 `wenjian`（最快捷）
在任意新 Mac 上挂载 `/Volumes/wenjian` 后，打开终端运行：

```bash
bash "/Volumes/wenjian/macOS-外置存储规则包/install.sh"
```

### 方式 B：从 GitHub 克隆后安装（更换更大新硬盘 / 新电脑重装）
```bash
git clone git@github.com:so106953/macos-external-storage-rules.git
cd macos-external-storage-rules
bash install.sh
```

> 若新硬盘不是默认名称 `wenjian`（建议直接命名为 `wenjian`），可在运行安装前或 LaunchAgent 中指定环境变量 `EXTERNAL_STORAGE_VOLUME=/Volumes/你的盘名`。

---

## 各工具全局规则手动复制对照表

如果只想在另一台电脑单独复制 AI 规则文件而不安装后台服务，直接复制对应文件即可：

| 工具 | 仓库内源文件 | 目标路径（任意 Mac 通用） |
| :--- | :--- | :--- |
| **Antigravity / Gemini** | `rules/GEMINI.md` | `~/.gemini/config/GEMINI.md` |
| **Codex** | `rules/AGENTS.md` | `~/.codex/AGENTS.md` |
| **Claude** | `rules/CLAUDE.md` | `~/.claude/CLAUDE.md` |
| **总规则说明（项目/人类可读）** | `全机软件外置存储规则说明.md` | `/Volumes/wenjian/全机软件外置存储规则说明.md` |

---

## 自动同步到 GitHub 机制

- 守护服务 `com.chuck.external-storage-router` 每次在插着 `/Volumes/wenjian` 时运行（开机、插拔盘及每 5 分钟），都会自动调用 `sync-rules-repo.sh`：
  1. 以 `cmp -s` + 修改时间比对本机已部署的脚本/规则与本仓库对应文件，自动把最新修改同步入库；
  2. 若存在内容变更，自动执行 `git commit`；
  3. 若本地有未推送提交，自动通过 SSH 静默 `git push origin main`（断网或无更新时不产生报错或阻塞）。
