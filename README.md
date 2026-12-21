# Jing

优雅、略带禅意的 macOS 清理与卸载工具。图形端用 SwiftUI 和 AppKit，命令行入口为 `bin/jing`。两者通过 JingCore 和内置的 Mole 脚本扫描文件。

需要 macOS 14+ 和支持 Swift 6 的开发工具。首次查询计划会本地编译 Swift 命令行程序。仓库已包含 [Mole CLI 的源代码子集](Vendor/README.md)，无需另装 mo。

## 图形端

使用 XcodeGen 生成工程并打开 Jing.xcodeproj，选择 Jing scheme。构建时把 Engine 和 Vendor 作为资源目录完整复制到应用包。默认使用非沙盒方式运行，启用 Hardened Runtime，访达自动化权限仅用于废纸篓操作。

- 清理页先扫描，展开分类调整选择或保护单项。只有低风险日志默认勾选。敏感位置和缺少处理规则的类别保留为只读。
- 卸载页点击应用查看关联文件。取消选择应用本体可仅处理关联文件，个人资料需要单独复核。共享数据、需要管理员权限或专用卸载器的应用、Homebrew 管理的应用暂不自动处理。
- 图形端执行前重新扫描并核对文件身份，只尝试移入废纸篓。结果逐项显示，已成功项目不重试。应用自身的路径保护保存在 Jing 的本地偏好中。卸载页可手动开启废纸篓监听。仅对开启后新移入的应用提供残留复核。选择关联资料并确认后才会尝试移入废纸篓，原应用留在废纸篓内。
- 终端的交互式卸载流程拥有更广泛的操作范围，见下文。

## 命令行预览

在仓库根目录执行。标准输出为 JSON，扫描进度和诊断走标准错误。应用路径应使用清单中的原始绝对路径。

```sh
bin/jing clean
bin/jing clean --full
bin/jing uninstall --list
bin/jing uninstall "/Applications/Example.app"
bin/jing history --limit 10
```

- 默认清理扫描用户缓存和日志。扩大范围会经过上游的浏览器、开发工具、应用残留等扫描步骤。它不主动提权。权限、运行状态、超时和上游规则会影响覆盖范围。没有发现项目不表示每个位置都能读取。
- 卸载预览会识别应用、缓存、日志、设置、容器和其他关联项。系统级残留只展示。检测到同标识的其他副本，或不能确认副本状态时，会收窄到应用本体。
- 结果包含按类别列出的项目、已知容量和未知大小数量。policy 表示建议，availability 表示当前处理条件。体积来自上游估算，移入废纸篓不等于释放空间。

## 执行前请核对

以下命令需要交互式终端。每次都会重新发现并展示本次要处理的对象，JSON 预览文件不能授权写入。

| 命令 | 实际行为 |
| --- | --- |
| `bin/jing clean --apply` | 只接受本次扫描列出的用户缓存、日志及诊断报告编号。输入 TRASH 确认后逐个移入废纸篓，不能移动就保留。不会清空废纸篓。扩大扫描范围的其他项目目前只预览 |
| `bin/jing clean --whitelist` | 打开上游的保护清单编辑器，保存会影响已安装的 Mole |
| `bin/jing uninstall --apply` | 使用上游交互选择器。可在命令后追加一个或多个清单中的完整 .app 路径。默认保留个人资料，按 D 复核。回车执行，Esc 或 Q 取消 |

卸载会按上游流程处理运行中的应用、登录项、服务、Dock 和 LaunchServices，可能终止应用或请求管理权限。Homebrew Cask 交由 brew uninstall 处理，上游还可能运行 brew autoremove。这些操作无法保证通过废纸篓撤销。先保存工作再确认。

与命令行版共用 `~/.config/mole/whitelist`、`~/.cache/mole` 和 `~/Library/Logs/mole`。预览不删除候选文件，但可能更新扫描缓存和日志。Jing 的清理预览使用临时文件，保留原有 clean-list.txt。

## 后台验证

```sh
swift test --package-path Packages/JingCore
swift build --package-path Packages/JingCore
python3 Tests/engine.py
python3 Tests/selected.py
python3 Tests/selection_regression.py
/bin/bash Tests/uninstall.sh
```

集成测试自行创建临时 HOME 和模拟废纸篓。卸载执行测试隔离系统服务，不能代替真实授权、Homebrew 和系统扩展测试。

[架构与差距](docs/Architecture.md) · [GPL-3.0-only](LICENSE)
