# Changelog

## [Unreleased]

### English

#### Refinements

- The installer window has a new look: raked sand leads Jing toward Applications.
- In-app updates now switch mirrors automatically if a download stalls to a crawl.

### 简体中文

#### 优化改进

- 安装窗口换了新设计：一片耙过的细沙，将 Jing 引向「应用程序」。
- 应用内更新在下载持续过慢时会自动切换备用源。

## [0.1.0] - 2026-12-22

### English

#### New features

- Native macOS 14+ application (`Jing.app`, SwiftUI and AppKit) for disk cleanup and application uninstallation, alongside the `bin/jing` command-line tool.
- Swift scanners in `JingCore` for user caches, logs, developer artifacts, downloaded installers, orphaned application leftovers, read-only manual storage guidance, installed application inventory, and uninstall remnants.
- Selective execution and receipt scripts in `Engine/` built on a bundled GPL-3.0 source subset of `tw93/Mole`, with fresh pre-execution re-scans, live file identity checks, and per-item receipts including interrupted runs.
- Permanent deletion workflow for Clean and Trash-based workflow for Uninstall (with `brew uninstall --cask` and `brew autoremove` for single-app Homebrew casks, running-app quit and force-quit support, and automatic Trash monitoring for newly trashed apps when Full Disk Access is granted).
- Shared Mole state support (`~/.config/mole/whitelist`, `~/.cache/mole`, and `~/Library/Logs/mole`).
- On-demand administrator execution (`PrivilegedAuth` and `Engine/privileged.sh`) verifying a root-owned bundle copy against the running process code hash, restricting root `PATH` to system directories, isolating root logs and caches to a private root-owned state directory, and appending logs to `~/Library/Logs/mole` with the invoking user's rights.
- Automatic updates that download in the background and install when you quit Jing or while it is idle with its window closed, with Stable, Preview, and Beta channels and no telemetry.
- Simplified Chinese and English interface localization.

### 简体中文

#### 新功能

- 原生 macOS 14+ 应用（`Jing.app`，SwiftUI 与 AppKit），用于磁盘清理与应用卸载，并提供 `bin/jing` 命令行工具。
- `JingCore` 原生 Swift 扫描器，覆盖用户缓存、日志、开发者产物、已下载安装包、孤立应用残留、只读空间占用指引、已安装应用清单与卸载残留。
- `Engine/` 按项执行与回执脚本，基于内置的 GPL-3.0 `tw93/Mole` 源码子集，执行前重新扫描、实时核验文件身份，并为每一项（含中断的任务）给出回执。
- 「清理」永久删除，「卸载」移入废纸篓；单一应用的 Homebrew Cask 使用 `brew uninstall --cask` 与 `brew autoremove`，支持退出或强制退出运行中的应用，授予完全磁盘访问权限后自动监测新移入废纸篓的应用。
- 与 Mole 共享状态（`~/.config/mole/whitelist`、`~/.cache/mole` 与 `~/Library/Logs/mole`）。
- 按需管理员执行（`PrivilegedAuth` 与 `Engine/privileged.sh`）：以运行进程的代码哈希核验 root 所有的应用副本，将 root 的 `PATH` 限制为系统目录，把 root 日志与缓存隔离到 root 专属目录，并以当前用户身份把日志追加到 `~/Library/Logs/mole`。
- 自动更新：在后台下载，并在退出 Jing 或窗口关闭且空闲时安装；提供稳定版、预览版和测试版通道，无遥测。
- 简体中文与英文界面。
