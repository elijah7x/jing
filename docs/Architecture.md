# Jing 架构说明

SwiftUI 界面通过 `JingModel` 管理扫描、选择、保护、提权与回执。`Packages/JingCore` 提供原生 Swift 扫描器、选择校验、应用退出、提权封装与 `MoleEngine` 进程编排。构建时将 `Engine/`、`Vendor/` 与 `LICENSE` 原样打入应用包 `Contents/Resources`，运行不依赖宿主另行安装 Mole CLI。

## 从扫描到回执

1. **清理预览**：图形端用户态清理调用 `MoleEngine.cleanFast`，由 `JingCore` 中的 Swift 扫描器（`NativeCleanScanner` 编排 `InstallerScanner`、`PurgeScanner`、`CleanUserCachesScanner`、`CleanDeveloperScanner`、`CleanAppsAndLeftoversScanner`）并行生成 7 字段 NUL 分隔账本（身份、大小 KiB、计数、大小是否已知、类别、路径、覆盖该项的父路径），同时由 `ManualStorageScanner` 生成只读空间指引；系统缓存预览（`scanCleanSystem`）经提权调用 `Engine/preview.sh clean system` 并合并至当前快照。命令行 `bin/jing clean [--full]` 则通过 `jing-plan` 调用 `Engine/preview.sh`。未知大小与零字节严格区分，已被父目录覆盖的子项不重复计量。`MolePlan` 将可重建缓存与日志标为默认推荐（`recommended`），将高重建成本开发缓存、通讯工具缓存、安装包、项目构建产物、孤立应用残留与废纸篓内容标为按需复核（`review`），仅预览类别保持只读。
2. **卸载预览**：图形端应用清单由 Swift `AppInventoryScanner` 扫描生成（缓存于 `~/Library/Caches/com.elijah7x.Jing/AppList/v1.json`，绑定 `Vendor/Mole/REVISION`、系统语言、安装包回执与 Homebrew Caskroom 指纹）；展开单个应用时由 Swift `UninstallRemnantScanner` 在读取前后校验应用包与 `Info.plist` 身份戳，识别关联文件、同应用/同家族多副本与单应用 Homebrew Cask，输出 6 字段 NUL 分隔计划。命令行 `bin/jing uninstall --list` 与 `bin/jing uninstall /path/App.app` 则分别调用 `Vendor/Mole/bin/uninstall.sh --list` 与 `Engine/preview.sh uninstall`。若目标应用正在运行，图形端可通过 `AppTerminator` 请求正常退出或按应用包路径范围强制退出后重扫。
3. **身份冻结与共享保护清单**：确认前冻结所选项目的 `FileStamp`（`dev:ino:mtime`，清理模式下普通文件附带字节大小）以及卸载目标的 `AppStamp`（应用目录、`Info.plist` 身份戳与 Bundle ID）。若父目录下存在未勾选、受保护或已拒绝的子项，父目录不可连带删除该子项。路径保护与 Mole CLI 共用 `~/.config/mole/whitelist`（`MoleWhitelist`），覆盖祖先与后代路径并在扫描和执行前重新加载。
4. **执行与禁止复用旧账本**：确认后按用户态/系统态或单应用分批，通过私有临时文件向 `Engine/clean-selected.sh` 或 `Engine/uninstall-selected.sh` 的标准输入传递 NUL 分隔的 `路径\0身份戳\0` 序列。`MoleEngine` 与 `Engine/clean-selected.sh` 均显式清除 `JING_REUSE_LEDGER` / `JING_REUSE_LEDGER_MODE`（`Engine/uninstall-selected.sh` 亦从不复用预览结果），**绝不复用任何旧预览账本**：每次执行都会在脚本内部重新运行一次实时 dry-run 预览扫描，核验候选资格、上游进程探针与删除边界守卫，并在每次删除或移入废纸篓前再次比对实时文件身份戳（`launchd` 配置与原生消息清单额外校验 SHA-256 摘要，卸载额外复核应用标识、安装目录与存活副本）。
5. **逐项回执与中断状态**：图形端清理调用 `Engine/clean-selected.sh` 执行永久删除（`MOLE_DELETE_MODE=permanent`，不可用 CoreSimulator 设备目录走 `xcrun simctl delete`），包装 `log_operation` 输出确定性的 `path\0status\0reason\0` 回执（`deleted` / `skipped` / `failed`）。图形端卸载调用 `Engine/uninstall-selected.sh` 移入废纸篓（`MOLE_DELETE_MODE=trash`，须同时满足 `_JING_CONFIRMED_TRASH_PATH` 或批量入篓确认记录与原路径消失才记为 `trashed`）；确认由单一应用 Homebrew Cask 管理的应用本体通过 `brew uninstall --cask <token>`（不带 `--zap`）卸载并在后台触发 `brew autoremove`（记为 `uninstalled`），所选关联残留仍移入废纸篓。一旦进入实际变更阶段，脚本通过信号延后与 `EXIT` trap 保证即使中途收到 `INT`、`TERM` 或 `HUP` 中断，也会输出完整回执：中断前已确认完成的项目如实标记为 `deleted` / `trashed` / `uninstalled`，尚未处理的剩余项目统一标记为 `failed`（原因为 `interrupted`）。目标原本缺失只记 `skipped`（`missing`），不计入成功；回执缺失或与请求集合不一致时，`JingModel` 将整批标为结果未确认并要求重新扫描，绝不自动重放。

## 管理员提权链路

涉及系统缓存与日志（`System`）、无写权限目录中的应用或系统级辅助文件/回执时，`Packages/JingCore/Sources/JingCore/PrivilegedAuth.swift` 通过 `/usr/bin/osascript`（`do shell script ... with administrator privileges`）按需发起单次提权：

- 不安装常驻特权辅助二进制，也不写入 `/etc/sudoers.d` 规则。
- 不将用户路径或选择内容拼接到 AppleScript 字符串中：参数与标准输入写入 `0700` 临时目录下的 `0600` 私有文件，提权包装脚本先以发起用户的 UID（`sudo -n -u "#<uid>"`）读取并校验 SHA-256 摘要。
- 不直接以 `root` 执行用户可写目录中的应用包脚本：提权包装脚本先将当前 `.app` 应用包复制到 `root` 独占的 `/private/tmp/jing-elevated.XXXXXXXXXX/Jing.app`，通过内核 `csops` 获取当前运行进程的代码哈希（`cdhash`），调用 `/usr/bin/codesign --verify --strict --arch <arch> -R='cdhash H"<hash>"'` 校验副本与运行进程一致，收紧为 `root:wheel` 所有且移除组与其他用户写权限后，才从该受信任副本内运行 `Engine/` 脚本，并通过标准输出返回 Base64 编码的回执流，退出时清理临时目录。
- 隔离 `root` 进程的文件写入与工具查找（`Engine/privileged.sh`）：所有 `root` 入口脚本（`preview.sh clean system`、`clean-selected.sh system`、`uninstall-selected.sh --privileged`）在加载任何 Mole 库前均先引入 `Engine/privileged.sh`。`root` 进程的 `PATH` 仅包含 `/usr/bin:/bin:/usr/sbin:/sbin`；Homebrew 目录（`/opt/homebrew/bin:/usr/local/bin`）仅在 `JING_USER_PATH` 中供经由 `sudo -u` 以发起用户身份启动的命令使用（探测 `brew` 可用性时同样不以 `root` 执行）。`root` 仅向 `/private/tmp/jing-elevated.*` 内由 `PrivilegedAuth` 创建的 `0700` `root` 独占状态目录（`state`，经 `JING_PRIVATE_DIR` 传入）写入日志与缓存，绝不直接写入 `$HOME`；脚本结束时，`PrivilegedAuth` 包装器以发起用户权限（`sudo -n -u "#<uid>"`）将 `mole.log`、`operations.log`、`deletions.log` 的日志行追加到 `~/Library/Logs/mole`。日志文件本身是符号链接时拒绝写入（与 Mole 一致；上级目录可以是符号链接，此时写入范围仍限于该用户自身权限）。追加失败时，这些日志行改写入系统日志（`log show --predicate 'process == "logger"'`），不会随临时目录丢失。
- 在提权卸载（`uninstall-selected.sh --privileged`）中，用户主目录内的普通文件移入废纸篓、可写父目录下的应用移入废纸篓以及 Homebrew 调用均切回 `$SUDO_USER` 身份执行，避免向 `~/.Trash` 写入 `root` 属主文件或以 `root` 运行 `brew`。

## 更新器流程

更新由 Hushwood 家族共用的 `Packages/AppUpdateKit` 实现，`Jing/JingUpdates.swift` 只提供 Jing 的配置、界面状态与文案：

- **检查更新**：自动更新默认开启（可在设置中关闭），启动后不久及运行期间每 6 小时检查一次。依次读取 GitHub Pages 与 `raw.githubusercontent.com` 上的 `updates.json`（`gh-pages` 分支，仅含稳定版），并可回退到 GitHub Releases API；预览版和测试版来自 Releases API。
- **下载与校验**：自动更新开启时在后台下载，关闭时由用户点击下载。仅允许配置中的 GitHub 域名，校验文件大小、SHA-256、Bundle Identifier、版本号与构建号、固定 Team ID（`5WF7HRPLRX`）签名和 Gatekeeper，产物暂存于 `~/Library/Application Support/Jing/Updates`。
- **安装时机**：退出 Jing 时、用户点击「重启并更新」时，或 Jing 没有可见主窗口、无任务与待查看结果且用户已离开一段时间时。正在扫描或执行清理/卸载时不会安装。
- **原子替换**：由只依赖 macOS 自带程序的 `/bin/sh` 脚本等待当前进程退出后替换应用，失败时自动恢复旧版。目标目录不可写时，界面提供「打开下载页面」。
- **版本与发布**：`JingReleaseVersion`（`JING_RELEASE_VERSION`）承载完整版本号，含 `-preview.N` / `-beta.N`；版本步进、双语更新日志校验与 `updates.json` 生成分别由 `scripts/bump_version.py`、`scripts/build_changelog.py`、`scripts/make_update_feed.py` 完成，规则见 `Packages/AppUpdateKit/README.md`。

## 实现边界

- 未复用任何闭源二进制、商业更新器或外部美术资源。
- 废纸篓监测在获得完全磁盘访问权限后自动开启（未授权时关闭），建立基线并按文件身份排除 Jing 自己移入废纸篓的应用；新移入的应用仅在用户复核确认后通过 `--trash-remnants` 将所选关联残留移入废纸篓，保留废纸篓内的应用本体，若检测到应用已放回原处、重新安装、存在其他存活副本或归属无法核实时立即跳过。
- 目录节点的 `dev:ino:mtime` 无法证明目录树深层所有文件内容在顶层时间戳未变时均未改动。缺少系统权限、运行中占用、云同步目录保护及超时会缩小实际处理范围。清理页永久删除会直接释放磁盘空间；卸载移入废纸篓的体积需在清空废纸篓后才会真正释放。
