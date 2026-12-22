# Jing — AGENTS.md

Jing 是面向 macOS 14+ 的开源清理与卸载工具（SwiftUI 图形端 + `bin/jing` CLI），
图形端预览由 `JingCore` 原生 Swift 扫描器（及提权系统预览脚本）生成，受控执行与终端交互基于内置的开源 Mole CLI 子集（`Vendor/Mole`）。本文档为仓库级决策与贡献/Agent 边界契约，每次会话优先遵守。

## 核心逻辑对齐契约（最高红线）

- **严格对齐上游**：Jing 的清理、卸载、残留匹配、Homebrew Cask、保护/白名单、
  权限与错误归因等核心业务逻辑，**必须严格对齐**开源 `tw93/Mole`（内置于 `Vendor/Mole`，
  基线提交见 `Vendor/Mole/REVISION`）的已有规则与保护边界。
- **严禁自立门户**：未经维护者明确授权，**严禁自立门户**，严禁自行发明破坏性扫描规则、
  匹配启发式、风险分类或绕过上游保护机制的删除逻辑。
- **先核证后改动**：新增或调整核心业务逻辑前，必须先核对 `Vendor/Mole`（对应 `tw93/Mole` 在 `Vendor/Mole/REVISION` 的源码）及现有测试契约；存疑先停下汇报。
- **共享状态兼容**：与 Mole CLI 共用 `~/.config/mole/whitelist`、`~/.cache/mole`
  及 `~/Library/Logs/mole`（并兼容读取 `~/.config/mole/purge_paths`）；清理预览须使用临时文件，不得破坏原有的 `clean-list.txt`。

## 技术栈与目录归属

- **技术栈**：macOS 14+ · Swift 6.0 · SwiftUI + AppKit · Bash（兼容 macOS `/bin/bash` 3.2）· Xcode 26
  （因 `#available(macOS 26.0, *)` 下的 `glassEffect` 需 macOS 26 SDK 编译；仓库已直接提交 `Jing.xcodeproj`，仅修改 `project.yml` 时需用 XcodeGen 重新生成；Bundle ID `com.elijah7x.Jing`）。
- **依赖方向**：`Jing` / `bin/jing` → `Packages/JingCore` → `Engine/` → `Vendor/Mole`（单向下沉）。
- **目录职责**：
  - `Jing/`：SwiftUI / AppKit 图形端、`Jing/Localizable.xcstrings` 与 `Jing/InfoPlist.xcstrings` 本地化资源及 `Jing.entitlements`；构建时将 `Engine/`、`Vendor/` 与 `LICENSE` 打入应用包资源。
  - `Packages/JingCore`：核心模型、Swift 扫描器（清理、应用清单、卸载残留、只读空间占用指引）、选择与白名单保护策略、应用退出（`AppTerminator`）、管理员提权（`PrivilegedAuth`）、`MoleEngine` 进程编排及 CLI 计划目标 `jing-plan`。
  - `Packages/AppUpdateKit`：由上游同步的共享更新器与版本工具（配置见 `update-kit.json`，Jing 接入层为 `Jing/JingUpdates.swift`）；**禁止就地修改**，须在上游改完后按标签重新同步（见 `Packages/AppUpdateKit/README.md`）。
  - `bin/jing`：命令行入口，输出 JSON 预览或驱动终端交互式清理/卸载。
  - `Engine/`：桥接 `JingCore` 与 `Vendor/Mole` 的预览、提权环境隔离、运行态/项目产物/安装包桥接、实时重扫身份核验及受控执行脚本
    （`preview.sh`、`clean-selected.sh`、`uninstall-selected.sh`、`privileged.sh`、`running-bridge.sh`、`purge-bridge.sh`、`installer-bridge.sh`、`match.sh`、`review.sh`）；其中 `privileged.sh` 由所有 `root` 入口脚本在加载 Mole 库前引入，收紧 `root` 的 `PATH` 为系统目录并将日志与缓存隔离到 `root` 独占状态目录。
  - `Vendor/Mole`：内嵌的 `tw93/Mole` CLI 源码子集（基线见 `Vendor/Mole/REVISION`），不依赖宿主另装 `mo`。
  - `Tests/`：引擎契约、勾选执行、选择矩阵、中断回执、隔离卸载与提权环境隔离回归测试。
- **协议与品牌边界**：代码遵循 `GPL-3.0-only`（`LICENSE`），严守上游商标边界（`Vendor/Mole/TRADEMARK.md`）；
  Jing 为独立开源项目，与 Mole 无隶属或背书关系，**严禁复用商业版二进制、更新器、闭源产物或官方美术资源**。

## 本地化契约

- **中文作 Key、英文入表**：Swift 源码使用简体中文文案作为本地化 Key（`project.yml` 中 `developmentLanguage` 为 `en`）；界面英文翻译维护在 `Jing/Localizable.xcstrings`，`Info.plist` 文案维护在 `Jing/InfoPlist.xcstrings`。系统语言为简体中文时显示中文，其他系统语言统一显示英文。`JingCore` 中的本地化字符串同样在主应用的资源目录中查找，须手动添加到 `Jing/Localizable.xcstrings`。
- **禁止比较展示文本**：所有业务判断、分组路由、过滤条件与错误归因必须使用稳定的枚举、标识符或协议字段，**严禁在代码逻辑中比较面向用户的显示文案**。

## Vendor/Mole 同步边界

- **本地唯一补丁**：`Vendor/Mole` 内唯一允许保留的本地修改为 `lib/core/file_ops.sh` 的
  `_JING_CONFIRMED_TRASH_PATH`（`mole_delete` 入口重置，仅在 `_mole_move_to_trash` 成功后置位，
  用于生成确定性废纸篓回执，区分“本次确认入篓”与“目标原本缺失”）。
- **上游同步纪律**：除上述补丁外，禁止在 `Vendor/Mole` 直接堆叠业务改动；升级 `Vendor/Mole/REVISION` 快照时，必须保留该补丁，并**同步复核 `Packages/JingCore` 中对应规则的 Swift 移植实现与 `Engine/` 桥接脚本**（细则见 `Vendor/README.md`）。

## 构建、签名与验证红线

- **签名与 TCC 护栏**：应用启用非沙盒 + Hardened Runtime（含 Finder Apple Events 废纸篓权限）。
  本地开发构建应使用开发者自己的固定签名身份，否则重编后 Full Disk Access 等 TCC 权限可能重置，且管理员提权（`PrivilegedAuth` 校验运行进程 `cdhash`）要求已签名的 `.app` 应用包。
  正式 Release 分发构建（尤其覆盖安装 `/Applications/Jing.app`）**必须显式使用 Developer ID `5WF7HRPLRX` + Hardened Runtime 签名**；严禁以未签名或 ad-hoc 签名覆盖安装正式应用。
- **本地公证打包入口**：`scripts/release_notarize.sh`（默认 `NOTARY_PROFILE=Notarize`、`JING_TEAM_ID=5WF7HRPLRX`，产物写到仓库外 `../local-packages/`）；
  预检用 `scripts/release_notarize.sh --check-only`，正式签名/DMG/公证/装订可按需传 `--install`、`--skip-notarize` 或 `--no-wait`（详见 `--help`）。
- **版本步进（Hushwood 家族统一）**：
  - 末位（`patch`）：默认档。每次把代码改动合入 `main` 就步进一次（`python3 scripts/bump_version.py patch`），修 bug、小功能、优化都算；只改文档、CI 或脚本不步进。
  - 中间位（`minor`）：积累的变化足够多，或有很明显的新功能、大改动时步进。首位（`major`）：框架逻辑或外观明显重做，或加入非常重磅的功能。这两档由维护者决定，Agent 只建议，不自行步进。
  - 发版直接用 `main` 当前版本号，已发布的版本号不复用。**不能只升 build 就发版**：`build` 随版本自动递增，单独升 `build` 只用于代码没变、因打包或公证失败而重打同一个未发布版本，或同一目标版本的下一个预发布包。
- **更新日志与预发布**：更新日志须中英双语，用 `python3 scripts/build_changelog.py --check <版本号|Unreleased>` 校验；预览版与测试版打包传 `--release-version X.Y.Z-preview.N` 或 `-beta.N`。
- **常用单测与回归测试**：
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
- **执行禁区**：
  - **破坏性测试隔离**：所有清理/卸载测试必须在临时 `HOME` 与模拟废纸篓内运行（并设置 `MOLE_TEST_NO_AUTH=1`），**严禁指向宿主真实目录**。
  - **Git 授权边界**：未经维护者明确授权，**不执行 `git commit` 或 `git push`**。
  - **前台焦点纪律**：验证默认仅运行后台编译与无头测试，**不自动拉起前台 App** 或抢占焦点。

---

文档索引：[README.md](README.md) / [README.zh-CN.md](README.zh-CN.md)（功能与 CLI/GUI 用法） · [docs/Architecture.md](docs/Architecture.md)（扫描、执行、提权与更新架构） · [Vendor/README.md](Vendor/README.md)（Mole 子集与同步核验）
