# 中文与外置盘规则

- 使用简体中文。
- Claude 产出统一保存在 /Volumes/wenjian/cloude 下。
- 新项目：/Volumes/wenjian/cloude/项目；独立代码：/Volumes/wenjian/cloude/代码。
- 图片：/Volumes/wenjian/cloude/图片；下载：/Volumes/wenjian/cloude/下载；其他文件：/Volumes/wenjian/cloude/文件。
- 已有项目按用户明确指定的路径编辑，不搬动其他软件的项目。


## 2026-11-28 全机动态外置与跨机规则更新
- 软件本体、启动配置、状态数据库、登录凭证与运行必需核心文件保留内置盘，软件启动不得依赖外置盘。
- 用户项目中新生成的代码、文件、图片、下载、导出内容，以及全部游戏（启动器、游戏库、独立游戏与游戏运行数据）均保存至 `/Volumes/wenjian` 下对应目录。
- 系统级守护服务 `com.chuck.external-storage-router` 已统一托管 Claude、Codex、Antigravity、Chrome、开发缓存与游戏全外置路由；拔盘自动清除悬空软链接并回退本地可写兜底（零报错），重插后自动合并并同步规则包 `/Volumes/wenjian/macOS-外置存储规则包` 至 GitHub。
- 外置盘未挂载或不可写时，暂停需要读写外置盘的工程操作并说明原因；不得擅自把用户产出改存内置盘。
