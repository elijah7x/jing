# Jing

[English](README.md) | 简体中文

## 功能概述

Jing 是面向 macOS 的磁盘清理与应用卸载工具，提供原生 SwiftUI 与 AppKit 图形界面（`Jing.app`）及命令行入口（`bin/jing`）。

在图形应用中，`JingCore` 内的 Swift 扫描器负责扫描缓存、日志、开发构建产物、已下载安装包、孤立应用残留、已安装应用、卸载关联文件以及只读大体积空间占用指引（系统级缓存预览通过提权脚本执行）；实际删除与卸载由 `Engine/` 下的 Bash 脚本调用内置的 Mole 源码子集（`Vendor/Mole`）完成，无需在系统中另行安装 `mo`。

## 删除前须知

- **清理页执行永久删除**：在「清理」页确认后，所选文件与目录会被直接永久删除（不可用的 CoreSimulator 模拟器设备通过 `xcrun simctl delete` 移除），**不会**移入废纸篓，删除后无法从废纸篓恢复。
- **卸载页移入废纸篓（Homebrew 应用除外）**：卸载应用会将所选 `.app` 本体与关联文件移至 `~/.Trash`。若应用由单一应用的 Homebrew Cask 管理，Jing 会调用 `brew uninstall --cask <token>`（不带 `--zap`）并在随后运行 `brew autoremove` 移除应用本体，同时将用户勾选的关联文件移入废纸篓；管理多个应用的共享 Cask 不会调用 Homebrew 卸载，仅将所选 `.app` 本体移入废纸篓。
- **清理页默认勾选项**：仅默认勾选可重建的缓存与日志。重新生成代价较高的开发与包管理缓存（如 Maven、Gradle、Conda、Cargo、Go、npm、Yarn、pnpm、Bun、CocoaPods、NuGet、JetBrains、Xcode DeviceSupport 及编辑器工作区存储）、通讯应用缓存（如微信、企业微信、飞书/Lark、钉钉、QQ、Slack、Discord、Telegram、WhatsApp、Teams、Zoom）、已下载安装包（`.dmg`、`.pkg`、`.mpkg`、`.iso`、`.xip` 及安装包 `.zip`）、项目构建输出（`node_modules`、`.build`、`target`、`dist`、`venv` 等）、孤立应用残留以及废纸篓内容**均不默认勾选**。大体积手动管理项（如 iOS 备份、iCloud 云盘本地副本、虚拟机镜像、本地 AI 模型、其他系统账户目录与系统管理的索引）仅作只读空间指引展示。
- **卸载页默认勾选项**：仅默认勾选应用本体（完整卸载模式下）、可丢弃的缓存与日志，以及匹配应用自身 Bundle Identifier（或其内嵌扩展与辅助程序标识，且不含浏览器配置、共享 Group Containers、虚拟机等保留路径）的数据；其他个人数据与系统级辅助文件必须由用户手动勾选。当检测到同一应用或同一应用家族存在其他副本时，共享数据会锁定保留。
- **执行前重新扫描与文件身份核验（图形界面）**：对于在应用中确认的勾选项，按项执行脚本会在实际删除或移入废纸篓前重新运行一次预览扫描，并在逐项处理前核对实时文件身份（`设备号:inode:修改时间`；清理模式下的普通文件还会核对字节大小，应用会核对目录与 `Info.plist` 身份戳，`launchd` 配置与原生消息清单会核对 SHA-256 摘要）。若文件已变化，或所选父目录包含未勾选、受保护或已变化的子项，该项会被跳过。交互式命令行（`bin/jing clean --apply` 与 `bin/jing uninstall --apply`）则分别使用 `Engine/preview.sh` 或 Mole 自身的交互流程。
- **中断仍输出已完成回执（图形界面）**：在应用中一旦进入实际删除或移入废纸篓阶段，若操作中途被中断，Jing 仍会输出逐项回执，准确报告中断前已完成的项目，并将未处理的剩余项目标记为 `interrupted`。
- **与 Mole 共享的状态文件**：Jing 与 Mole CLI 共用 `~/.config/mole/whitelist`、`~/.cache/mole` 和 `~/Library/Logs/mole`（存在 `~/.config/mole/purge_paths` 时也会读取）。在 Jing 中添加或移除保护路径会直接修改 `~/.config/mole/whitelist`，对两者同时生效。预览扫描使用临时文件，不会覆盖原有的 `~/.config/mole/clean-list.txt`。

## 系统要求

- **操作系统**：macOS 14.0 及更高版本。
- **处理器架构**：预编译发行版仅支持 Apple Silicon（`arm64`）。
- **界面语言**：支持简体中文与英文，跟随 macOS 系统语言切换；除简体中文外的其他系统语言均显示英文。

## 下载与安装

目前尚无预编译发行版可供下载。正式发布后，经签名与公证的 Apple Silicon DMG 安装包将发布在 [GitHub Releases](https://github.com/elijah7x/jing/releases)。在此之前，请从源码构建（见[从源码构建](#从源码构建)）。

安装时请将 `Jing.app` 放入 `/Applications`（应用程序文件夹），以保证系统权限识别与应用内更新正常工作。

## 权限说明

Jing 以非沙盒模式运行并启用 Hardened Runtime，可在**设置 → 权限**中查看并授权以下三项 macOS 隐私权限：

- **完全磁盘访问（Full Disk Access）**：用于扫描受保护的应用缓存、沙盒容器、卸载残留及 `~/.Trash`（含自动监测新移入废纸篓的应用）。
- **App 管理（App Management）**：用于允许修改 `/Applications` 中的应用或将其移入废纸篓。
- **访达控制（Finder Automation）**：用于通过访达将文件移入废纸篓，从而保留废纸篓的「放回原处」信息。

部分操作需要输入**管理员密码**：扫描或清理系统缓存与日志（`System` 系统数据）、移除位于 `root` 所属或当前用户不可写目录中的应用，以及将系统级 `LaunchAgents`、`LaunchDaemons`、特权辅助工具或安装回执移入废纸篓。Jing 按需通过 macOS 原生认证弹窗（`osascript` 管理员权限）请求单次提权，不安装常驻特权辅助程序，也不写入 `sudoers` 规则。

## 使用图形界面

- **清理**：点击扫描以检查用户缓存、日志、开发构建产物、安装包、孤立残留、废纸篓内容及只读空间指引；也可按需扫描系统缓存与日志（需输入管理员密码）。展开任意分类即可查看具体路径、勾选或取消项目，或点击盾牌图标将路径加入/移出 `~/.config/mole/whitelist` 保护清单。被运行中应用占用的缓存会标明对应应用名称。确认执行后将永久删除所选项目，并展示逐项回执（`deleted`、`skipped`、`failed`）。
- **卸载**：选择已安装应用即可查看应用本体及关联文件，也可切换为仅移除资料模式以保留 `.app` 本体。若目标应用正在运行，Jing 可请求其正常退出；若仍有进程驻留，可对该应用包路径下的进程执行强制退出并重新核对。复核默认勾选的缓存、日志和自身标识数据，按需勾选其他个人数据或系统级辅助项后确认执行。授予完全磁盘访问权限后，Jing 还会监测 `~/.Trash` 中新移入的 `.app`（自动排除 Jing 自己移入的应用），支持在保留废纸篓内原应用的前提下复核并移走关联残留。

## 命令行

在源码仓库根目录以普通用户身份运行 `bin/jing`（拒绝以 `root` 身份运行）。以下只读命令均向标准输出打印 JSON、向标准错误输出诊断信息：清理预览（`clean`、`clean --full`）与单应用卸载预览（`uninstall "/Applications/Example.app"`）首次运行时会编译并运行 `jing-plan` Swift 目标，而应用清单（`uninstall --list`）与历史记录（`history`）直接调用内置的 Mole 脚本：

```sh
bin/jing clean
bin/jing clean --full
bin/jing uninstall --list
bin/jing uninstall "/Applications/Example.app"
bin/jing history --limit 10
```

交互式执行命令需要终端（`TTY`），保存的 JSON 预览结果不能用于授权删除：

| 命令 | 行为说明 |
| --- | --- |
| `bin/jing clean --apply` | 扫描用户缓存、日志与诊断报告（`~/Library/Caches`、`~/Library/Logs`、`~/Library/Logs/DiagnosticReports`），按编号选择并输入 `TRASH` 确认后移入废纸篓。与图形端「清理」页不同，此命令使用废纸篓，且不删除 `--full` 扩大范围中的其他类别。 |
| `bin/jing clean --whitelist` | 打开 Mole 交互式保护清单编辑器，编辑共享的 `~/.config/mole/whitelist`。 |
| `bin/jing uninstall --apply ["/Applications/Example.app" ...]` | 运行 Mole 交互式卸载流程（默认启用 `--keep-data` 保留个人数据；按 `D` 复核个人数据，回车确认，`Esc` 或 `Q` 取消），处理运行中应用、登录项、程序坞图标、LaunchServices 及 Homebrew Cask（`brew uninstall --cask` 与 `brew autoremove`）。 |

## 隐私、网络与更新

- **无遥测收集**：Jing 不收集任何使用统计、遥测数据或崩溃上报，也无需登录账号。
- **更新检查**：自动网络请求仅用于在启动后不久及运行期间每 6 小时检查新版本，并在有新版本时下载更新。Jing 读取 GitHub Pages（或 `raw.githubusercontent.com`）上公开的 `updates.json`，不可用时回退到 GitHub Releases API，使用不保存 Cookie 与 URL 缓存的临时会话（ephemeral `URLSession`），不发送设备标识、更新通道或使用数据。
- **由你控制**：自动更新默认开启，可在**设置 → 关于 → 更新偏好**中关闭；关闭后仅在你点击时检查、下载和安装。同一位置可切换稳定版、预览版和测试版通道。
- **校验后安装**：更新仅通过 HTTPS 从 GitHub 域名下载，依次校验文件大小、SHA-256 摘要、Bundle Identifier、版本号与构建号、Developer ID 代码签名及 Gatekeeper 评估结果，全部通过后才会替换应用。已校验的更新会在退出 Jing、点击**重启并更新**，或窗口关闭且空闲时安装，不会打断扫描、清理或卸载；替换失败时自动恢复旧版。

## 已知限制

- 预编译发行版与 `scripts/release_notarize.sh` 仅支持 Apple Silicon（`arm64`）。
- 文件身份核验（`设备号:inode:修改时间` 及普通文件大小）检查的是目标文件或目录节点本身；若目录树深层文件发生变化但未更新顶层目录修改时间，单凭节点身份戳无法证明整棵目录树内容未变。
- 缺少系统权限、应用正在运行、活跃的 SQLite 数据库或下载任务、云同步项目目录及扫描超时都会收窄实际扫描与处理范围；未发现项目不代表所有路径均成功读取。
- 需要官方专用卸载器的软件（如终端安全与管控客户端）或父目录存在可写风险的受限安装位置会标记为只读，不会自动强制移除。
- 卸载页将文件移入废纸篓不会立即释放磁盘空间，需在访达中清空废纸篓后空间才会释放。

## 移除 Jing

1. 退出 Jing，将 `/Applications/Jing.app` 移入废纸篓。
2. 按需移除 Jing 自身的偏好设置、缓存与状态文件：
   - `~/Library/Preferences/com.elijah7x.Jing.plist`
   - `~/Library/Caches/com.elijah7x.Jing`
   - `~/Library/Application Support/Jing`（已下载的更新）
   - `~/Library/Saved Application State/com.elijah7x.Jing.savedState`
3. `~/.config/mole/whitelist`、`~/.cache/mole` 和 `~/Library/Logs/mole` 与 Mole CLI 共用；仅在你不使用 `mo` 且无需保留共享保护规则、缓存与日志时再行删除。

## 与 Mole 的关系

Jing 在 `Vendor/Mole` 中内置了基于 GPL-3.0 协议的 [tw93/Mole](https://github.com/tw93/Mole) CLI 源码子集（固定于 [`Vendor/Mole/REVISION`](Vendor/Mole/REVISION) 记录的提交，详见 [`Vendor/README.md`](Vendor/README.md)）。Jing 构建于 Mole 的清理、卸载与路径保护规则之上，并加入了自有的 Swift 扫描器、按项执行与回执脚本、提权封装及 macOS 原生图形界面；并非所有扫描或分类规则都直接来自上游 Mole CLI。

「Mole」名称与 Mole 标识是 Mole 项目的商标（详见 [`Vendor/Mole/TRADEMARK.md`](Vendor/Mole/TRADEMARK.md)）。Jing 是独立的开源项目，与 Mole 无隶属关系，亦未获其背书。

## 从源码构建

- 构建 `Jing.app` 需要 **Xcode 26**（含 macOS 26 SDK 与 Swift 6 工具链）：窗口背景与权限引导面板编译时调用了 SwiftUI 的 `glassEffect` API（`#available(macOS 26.0, *)`），运行时仍向下兼容 macOS 14.0 及更高版本。
- 直接在 Xcode 中打开仓库已提交的 `Jing.xcodeproj`，选择 `Jing` scheme 即可构建；仅在修改 `project.yml` 需要重新生成工程文件时才需使用 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`xcodegen generate`）。
- **代码签名**：自行编译时，请在 Xcode 中使用你自己的签名身份（如 Apple Development 或 Developer ID 证书）进行签名。若不固定签名身份，每次重新编译后 macOS 隐私权限（完全磁盘访问、App 管理、访达控制）可能会重置；同时，需要管理员权限的操作要求运行在已签名的 `.app` 应用包内，以便校验应用包签名与运行进程的代码哈希一致（`Packages/JingCore/Sources/JingCore/PrivilegedAuth.swift`）。

## 测试

在仓库根目录运行 Swift 包测试、Shell 语法检查及隔离回归测试：

```sh
swift test --package-path Packages/JingCore
swift build --package-path Packages/JingCore
for file in bin/jing Engine/*.sh scripts/*.sh Tests/*.sh; do /bin/bash -n "$file" || exit 1; done
python3 Tests/engine.py
python3 Tests/selection_regression.py
python3 Tests/selected.py
python3 Tests/clean_interrupt.py
python3 Tests/uninstall_interrupt.py
/bin/bash Tests/uninstall.sh
/bin/bash Tests/privileged.sh
```

所有涉及删除或卸载的集成测试均在临时 `HOME` 与模拟废纸篓目录中运行，并禁用提权（`MOLE_TEST_NO_AUTH=1`），不会触碰宿主真实个人目录、已安装应用或 Homebrew 环境。`Tests/privileged.sh` 无需 `root` 权限即可运行，用于验证提权入口脚本始终保持文件私有且仅启动系统工具。

## 许可证

Jing 采用 [`GPL-3.0-only`](LICENSE) 许可证开源。`Vendor/Mole` 中内置的 Mole CLI 文件遵循 [`GPL-3.0`](Vendor/Mole/LICENSE) 许可证，并受 [`Vendor/Mole/TRADEMARK.md`](Vendor/Mole/TRADEMARK.md) 商标条款约束。

架构细节见 [`docs/Architecture.md`](docs/Architecture.md)，贡献指南见 [`CONTRIBUTING.md`](CONTRIBUTING.md)，安全漏洞上报方式见 [`SECURITY.md`](SECURITY.md)。
