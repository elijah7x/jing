# Jing — AGENTS.md

Jing 是面向 macOS 14+ 的开源清理与卸载工具（SwiftUI 图形端 + `bin/jing` CLI），
底层扫描与执行复用内置的开源 Mole CLI。本文档为仓库级决策与边界契约，每次会话优先遵守。

## 核心逻辑对齐契约（最高红线）

- **严格对齐上游**：Jing 的扫描、清理、卸载、残留匹配、Homebrew Cask、保护/白名单、
  权限与错误归因等核心业务逻辑，**必须严格对齐**开源 Mole CLI（`Vendor/Mole`，
  对应上游 `~/Universe/Oort/fork/Mole`）或官方 `Mole.app` 的已有逻辑。
- **严禁自立门户**：未经 Elijah 明确授权，**严禁自立门户**，严禁自行发明扫描规则、
  匹配启发式、风险分类或额外拦截门（上游已完成大量软件实测，不自行重造探索）。
- **先核证后改动**：新增或调整核心业务逻辑前，必须先核对上游源码
  （`Vendor/Mole` / `~/Universe/Oort/fork/Mole`）或官方 `Mole.app` 二进制实证；
  静态类型或字段推测不等于运行时行为一致，存疑先停下汇报。
- **共享状态兼容**：与 Mole CLI 共用 `~/.config/mole/whitelist`、`~/.cache/mole`
  及 `~/Library/Logs/mole`；清理预览须使用临时文件，不得破坏原有的 `clean-list.txt`。

## 技术栈与目录归属

- **技术栈**：macOS 14+ · Swift 6.0 · SwiftUI + AppKit · Bash · XcodeGen
  （由 `project.yml` 生成 `Jing.xcodeproj`，Bundle ID `com.elijah7x.Jing`）。
- **依赖方向**：`Jing` / `bin/jing` → `Packages/JingCore` → `Engine/` → `Vendor/Mole`（单向下沉）。
- **目录职责**：
  - `Jing/`：SwiftUI / AppKit 图形端与 `Jing.entitlements`；构建时将 `Engine/` 与 `Vendor/` 打入应用包资源。
  - `Packages/JingCore`：核心模型、选择与保护策略、`MoleEngine` 进程编排及 CLI 计划目标 `jing-plan`。
  - `bin/jing`：命令行入口，输出 JSON 预览或驱动终端交互式清理/卸载。
  - `Engine/`：桥接 `JingCore` 与 `Vendor/Mole` 的预览、身份核验及受控执行脚本
    （`preview.sh`、`clean-selected.sh`、`uninstall-selected.sh`、`match.sh`、`review.sh`）。
  - `Vendor/Mole`：内嵌的 Mole CLI 源码子集（基线见 `Vendor/Mole/REVISION`），不依赖宿主另装 `mo`。
  - `Tests/`：引擎契约、勾选执行、选择矩阵与隔离卸载回归测试。
- **协议与品牌边界**：代码遵循 `GPL-3.0-only`（`LICENSE`），严守上游商标边界（`Vendor/Mole/TRADEMARK.md`）；
  Jing 为独立开源项目，**严禁复用商业版二进制、更新器、闭源产物或官方美术资源**。

## Vendor/Mole 同步边界

- **本地唯一补丁**：`Vendor/Mole` 内唯一允许保留的本地修改为 `lib/core/file_ops.sh` 的
  `_JING_CONFIRMED_TRASH_PATH`（`mole_delete` 入口重置，仅在 `_mole_move_to_trash` 成功后置位，
  用于生成确定性废纸篓回执，区分“本次确认入篓”与“目标原本缺失”）。
- **上游同步纪律**：除上述补丁外，禁止在 `Vendor/Mole` 直接堆叠业务改动；其余变更须随
  `~/Universe/Oort/fork/Mole` 上游同步并保留该信号，快照替换与字段核验细则参考 `Vendor/README.md`。

## 构建、签名与验证红线

- **签名与 TCC 护栏**：应用启用非沙盒 + Hardened Runtime（含 Finder Apple Events 废纸篓权限）。
  Release 构建（尤其覆盖安装 `/Applications/Jing.app`）**必须显式使用 Developer ID `5WF7HRPLRX` + Hardened Runtime 签名**；
  严禁仅以 ad-hoc 签名覆盖安装，否则会导致 Full Disk Access 等 TCC 权限失效。
- **本地公证打包入口**：`scripts/release_notarize.sh`（默认 `NOTARY_PROFILE=Notarize`、`JING_TEAM_ID=5WF7HRPLRX`，产物写到仓库外 `../local-packages/`）；
  预检用 `scripts/release_notarize.sh --check-only`，正式签名/DMG/公证/装订可按需传 `--install`、`--skip-notarize` 或 `--no-wait`（详见 `--help`）。
- **常用单测与回归测试**：
  ```sh
  swift test --package-path Packages/JingCore
  swift build --package-path Packages/JingCore
  python3 Tests/engine.py
  python3 Tests/selected.py
  python3 Tests/selection_regression.py
  /bin/bash Tests/uninstall.sh
  ```
- **执行禁区**：
  - **破坏性测试隔离**：所有清理/卸载测试必须在临时 `HOME` 与模拟废纸篓内运行，**严禁指向宿主真实目录**。
  - **Git 授权边界**：未经 Elijah 明确授权，**不执行 `git commit` 或 `git push`**。
  - **前台焦点纪律**：验证默认仅运行后台编译与无头测试，**不自动拉起前台 App** 或抢占焦点。

---

文档索引：[README.md](README.md)（功能与 CLI/GUI 用法） · [docs/Architecture.md](docs/Architecture.md)（扫描到回执链路与实现边界） · [Vendor/README.md](Vendor/README.md)（Mole 子集与同步核验）
