# AppUpdateKit

`AppUpdateKit` 是面向 macOS（macOS 14+ / Swift 6.0）桌面应用的自更新基础库与发布工具链（Swift Package + Python 3.9.6+ 标准库 CLI），同时作为所有消费仓库 `AGENTS.md` 与架构决策记录（ADR）指向的**唯一规范参考**。

仓库核心组成：
- `Package.swift` / `Sources/AppUpdateKit/`：Swift 6.0 库产物 `AppUpdateKit`（`.macOS(.v14)`）
- `docs/installer-and-downloader-spec.md`：下载器、校验器、原子替换安装器与自动更新状态机的纯文本 Clean-Room 行为规格
- `TestVectors/version-and-channel-vectors.json`：107 条跨项目版本解析、排序与频道推送测试向量
- `CLI/update_kit.py`：零第三方依赖的统一版本、Changelog、Feed、同步与巡检 CLI
- `LICENSE`：MIT License

---

## 1. 许可证与 Clean-Room 边界

- **许可证**：`AppUpdateKit` 采用 **MIT License**（见 [LICENSE](LICENSE)）。
- **单向代码流向（One-Way Flow）**：
  - `AppUpdateKit` 的代码**允许**单向流入任意许可证的消费仓库（包括 **AGPL** 仓库，如 Tivano，以及 MIT / 闭源仓库）。
  - **严禁反向回流**：不得将 AGPL 等强著佐权仓库中的源码复制、改写或移植回 `AppUpdateKit`。
- **Clean-Room 实施**：当需要对齐其他项目的既有行为时，必须先将需求沉淀为不含源码与脚本的纯文本行为规格（如 `docs/installer-and-downloader-spec.md`）与共享测试向量（`TestVectors/`），再基于规格独立实现并通过测试验证。

---

## 2. 规范版本与频道规则（Versioning & Channels）

### 2.1 发布侧严格规则（Release Side）

所有新发布的版本与构建号必须满足以下硬约束（由 `CLI/update_kit.py bump` 与 `make-feed` 强制校验）：

| 维度 | 规范 | 拒绝项 |
| :--- | :--- | :--- |
| Stable 版本号 | 严格 3 段 SemVer `X.Y.Z`（`0\|[1-9][0-9]*`） | 2 段（`0.6`）、4 段（`1.2.3.4`）、前导零（`01.2.3` / `1.02.3` / `1.2.03`）、`v` 前缀、`+metadata` |
| Prerelease 版本号 | 仅允许 `X.Y.Z-preview.N` 与 `X.Y.Z-beta.N`，且 `N >= 1` 无前导零 | `-alpha.N`、`-rc.N`、`-preview.0`、`-beta.0`、`-preview.01`、裸 `-beta`、多段预发布后缀 |
| Build 号（`CURRENT_PROJECT_VERSION` / `CFBundleVersion`） | 单调递增正整数（`>= 1`，无前导零） | `0`、`05`、负数、非数字 |
| 预发布注入方式 | `project.yml` 中 `<APP>_RELEASE_VERSION` 必须保持 `$(MARKETING_VERSION)` | 在 `project.yml` 中硬编码 `-preview.N` / `-beta.N`（预发布版本只在发布构建时注入） |
| 跨分支 Build 收敛 | 切出 Stable 前，必须确认 `CURRENT_PROJECT_VERSION` **严格大于**所有分支/频道已打过的最高 `v*` release tag build | Stable 的 build 号落后或等于历史 Preview/Beta tag 的 build 号 |

### 2.2 客户端解析与比较（Markode 兼容）

客户端解析由 `AppVersion` 实现（`AppVersion(version:build:)` 与 `AppVersion.parseClientRelease(version:build:)`），向后兼容历史线上版本：

- **宽松段数与 `v` 前缀**：接受历史 2 段版本（如 `0.6` 与 `0.6.0` 等价，经 `canonicalMarketingVersionString` 规范化为至少 3 段 `0.6.0`，`normalizedMarketing` 去除尾部 `0` 后比较）及 4 段版本（如 `1.2.3.4`），允许可选前导 `v` / `V`。
- **严格拒绝前导零与未知频道**：任意数值营销段（如 `01.2.3`、`0.06`）或数字预发布段（如 `-preview.01`、`-beta.02`）出现前导零即解析失败；仅 `stable`、`preview.N`、`beta.N`（`N >= 1`）具有非空 `channel`（`parseClientRelease` 要求 `channel != nil`）。
- **解析级 Build 宽容 vs Feed 级严格**：`AppVersion(version:build:)` 允许非负整数字符串（`build = "0"` 可解析，便于无 build 场景如 `AppVersion(string:)`），但 `UpdateFeedSelection` 与 `GitHubReleasesFeedParser` 要求候选更新的 `version.build > 0`。
- **Bundle 信息读取**：`AppVersion.fromBundleInfo(shortVersion:releaseVersion:build:)` 要求 `CFBundleShortVersionString` 不含预发布后缀；若配置了自定义 `releaseVersionInfoKey` 且非空、非未展开的 `$(...)`，其规范化营销版本必须与 `CFBundleShortVersionString` 一致。
- **全序比较（`Comparable`）**：
  1. 营销版本号按位数值比较（缺位补 `0`，因此 `0.6 == 0.6.0`，`0.9.0 < 0.10.0`）；
  2. 预发布优先级：`X.Y.Z-beta.N < X.Y.Z-preview.N < X.Y.Z`；同类预发布按整数比较序号（`beta.2 < beta.10`）；
  3. 以上均相同时，按 `build` 整数作为平局裁决（`build 2 < build 10`）。

### 2.3 Bundle ID 策略

- **单一生产 Bundle ID**：面向用户的公开 **Stable、Preview、Beta** 三个频道必须共用**同一个**生产 `CFBundleIdentifier`，确保用户在应用内切换频道或从 `beta -> preview -> stable` 毕业时原地升级，不丢失配置、权限与本地数据。
- **本地 Dev 例外**：仅当开发调试确实需要与日常生产版**并存运行（side-by-side）**时，才单独配置本地 Dev Bundle ID，且该 Dev 构建**不启用更新器**。

### 2.4 累积频道、禁止自动降级与 GitHub `prerelease` 对称校验

- **累积频道包含关系（`Stable < Preview < Beta`）**：`UpdateChannel.includes(_:)` 定义为累积集合：
  - `stable` → 仅接收 `{stable}`
  - `preview` → 接收 `{stable, preview}`
  - `beta` → 接收 `{stable, preview, beta}`
- **禁止自动降级**：`AppVersion.isEligibleUpdate(over:channel:)` 严格要求 `candidate > current && channel.includes(candidateChannel)`。用户切回更稳定频道（例如 `beta -> stable`）时不会触发降级，而是取消/清理不兼容的暂存更新，等待目标频道出现更高版本后自然毕业。
- **GitHub `prerelease` 标记对称强制校验**：`AppVersion.releaseChannel(for:isGitHubPrerelease:)` 强制版本语义与 GitHub Release 的 `prerelease` 布尔值完全对称（`draft == true` 一律忽略）：
  - `X.Y.Z`（Stable）**必须** `prerelease == false`；若误标为 `true`，拒绝推送（所有频道均不可见）。
  - `X.Y.Z-preview.N` / `X.Y.Z-beta.N`**必须** `prerelease == true`；若误标为 `false`，同样拒绝推送（所有频道均不可见）。
- **静态 Feed 仅限 Stable**：`UpdateFeedSelection.evaluateCheck` 对静态 `updates.json` 强制过滤 `feed.resolvedChannel == .stable`；即使客户端当前选择 Preview 或 Beta，静态 Feed 中出现的非 Stable 条目也一律忽略。

### 2.5 版本步进规则（家族统一）

以 Tivano 的做法为准，适用于 Hushwood 全部产品。版本号表示用户拿到的东西变了多少，build 号只表示这是第几次构建。

| 位 | 什么时候步进 | 谁决定 | 命令 |
| :--- | :--- | :--- | :--- |
| 末位 `patch`：`1.2.3` → `1.2.4` | **默认档。每次把代码改动合入 `main` 就步进一次**：修 bug、小功能、性能、文案与视觉调整都算 | 直接步进，不用问 | `bump patch` |
| 中间位 `minor`：`1.2.3` → `1.3.0` | 积累的变化已经足够多，或出现很明显的新功能、大改动（例如 Tivano 3.5 更换底座） | 维护者；Agent 可以建议，不自行步进 | `bump minor` |
| 首位 `major`：`1.2.3` → `2.0.0` | 超级大版本：框架逻辑或外观明显重做，或加入非常重磅的功能 | 维护者；Agent 不自行步进 | `bump major` |

- **发版直接用 `main` 当前的版本号**，不为发版再补一次步进；维护者要升 `minor` / `major` 时在发版前步进。如果当前版本号已经发布过，之后又有代码改动，说明漏了步进，先补 `patch`。
- **不能只升 build 就发版。** build 随每次版本步进自动 `+1`，永不回退或复用。`bump build` 只用于两种情况：同一个未发布版本代码没变，只因打包或公证失败而重打；或同一目标版本的下一个 `-preview.N` / `-beta.N`（加 `--prerelease`）。当前版本已有正式版 tag，或版本号确定后代码又改过，`bump build` 会直接报错。
- 只改文档、注释、CI 或发布脚本，不影响用户拿到的应用时，不步进。一次合并包含多项改动也只步进一次。
- 合并步进时把用户可见的变化写进 `CHANGELOG.md` 的 `## [Unreleased]`；发版时再归入正式版本段，并运行 `changelog --check`。中间没有单独发布的末位版本不必各写一段。
- 已发布的版本号与 DMG 不可变。发现问题就发更高的版本，不替换原附件。
- 只用 `bump` 改版本，不手改 `project.yml`。
- 改到安装器、更新源解析或数据迁移时，先发 `-beta.N` 或 `-preview.N`，验证过从上一个正式版升级后再发 Stable。
- 各应用不另立一套步进规则；自己的文档只写命令、同步文件等产品特有细节。

---

## 3. 更新源策略（Update Feeds Policy）

### 3.1 现有三套不兼容的 `schema_version: 1` 格式（不可破坏线上 Feed）

当前已有项目存在三种互不兼容的 `schema_version: 1` `updates.json` 结构。**既有线上 Feed 必须保持向后兼容，严禁直接破坏已分发客户端正在读取的格式：**

| Schema 标识（CLI `--schema`） | 代表项目 | 顶层结构与关键字段 | 说明 |
| :--- | :--- | :--- | :--- |
| `flat-v1` | Token Taken、Markode、**所有新 Swift 应用** | 扁平单版本对象：`schema_version: 1`, `version`, `build`, `minimum_system_version`, `download_url`, `sha256`, `size`, `notes`, `published_at`, 可选 `channel: "stable"` | **`AppUpdateKit` 原生标准格式**，仅服务 Stable |
| `tivano-v1` | Tivano | `schema_version: 1` + 类 GitHub Release 列表 `releases[]`（含 `tag_name`、`assets[].browser_download_url`、`size`、`sha256`；亦兼容旧 `channels` 映射） | 存量格式，仅作维护与巡检校验，不迁移为新项目标准 |
| `beread-v1` | BeRead | `schema_version: 1` + `latest` 对象（含 `version`、`tag_name`、`assets[].download_url`/`size`/`sha256`）+ `releases[]` 数组 | 存量格式，仅作维护与巡检校验，不迁移为新项目标准 |

### 3.2 新项目统一约定与安全约束

所有新 Swift macOS 应用及迁入 `AppUpdateKit` 的应用采用**双源协同**模型：

1. **Stable 静态 Feed（`flat-v1`）**：由 `CLI/update_kit.py make-feed` 生成并托管在静态 HTTPS 站点（支持配置多个 `staticFeedURLs` 作为镜像）。
2. **Preview / Beta 与多源兜底（GitHub Releases API）**：通过 `GitHubReleasesFeedParser` 解析 GitHub Releases JSON：
   - 资产命名格式固定为 `<assetPrefix>-<version>-<build>.dmg`（`parseAssetName`）。
   - 校验 GitHub 原生 `asset.digest`（`sha256:<64位小写hex>`）。若最新符合条件的资产尚无 `digest`，解析器返回 `pendingDigestVersions`，手动检查会在 `pendingDigestRetryDelay` 后重试一次，仍未就绪则进入 `.pendingDigest(AppVersion)` 状态而不误报“已是最新”。
3. **跨源一致性与镜像合并（`UpdateFeedSelection.newest`）**：
   - 同一 `AppVersion` 来自多个来源（如静态 Feed 与 GitHub Releases）时，必须 `sha256` 与 `size` 完全一致才会合并其 `downloadURLs`（`fallbackDownloadURLs`）并取最严格的 `minimum_system_version`；若同一版本在不同源出现**校验和或文件大小冲突**，整组候选直接丢弃。
   - 合并去重后的镜像列表优先排列 GitHub 规范下载域名（`github.com`、`objects.githubusercontent.com`、`release-assets.githubusercontent.com`），各组内保留原有相对顺序（纯非 GitHub 镜像列表保持原序）；下载阶段在仍有备用镜像时支持持续低速切换（见 `docs/installer-and-downloader-spec.md` §2.6），最后一个镜像或单源下载不因低速中断。
4. **传输安全**：
   - 仅允许 `https://` 且默认端口 `443`（`port == nil || port == 443`）；
   - 下载地址与重定向目标必须落在 `allowedDownloadHosts` 白名单内；Feed 拉取采用同源重定向锁（`OriginPinnedRedirectDelegate`）；
   - `sha256` 必须为 64 位小写十六进制，`size > 0`。

---

## 4. 同步与 Lockfile 纪律（Sync & Lockfile Discipline）

消费仓库不通过远程 SwiftPM Git URL 直接拉取，而是以**本地 Swift Package** 形式将指定 Git Tag 同步到 `<project>/Packages/AppUpdateKit`（可通过 `update-kit.json` 的 `sync.destination` 或 `--dest` 覆盖）：

```bash
python3 /path/to/app-update-kit/CLI/update_kit.py sync \
  --tag v0.2.0 \
  --repo /path/to/app-update-kit \
  --project /path/to/consumer-app
```

- **同步范围**：通过 `git archive` 从目标 Tag 提取 `Package.swift`、`LICENSE`、`README.md`、`CLI/update_kit.py`、`Sources/**`、`TestVectors/**`（拒绝非常规文件与符号链接），经临时目录原子替换目标目录并具备失败回滚。
- **无机器路径的 `lock.json`**：同步生成的 `Packages/AppUpdateKit/lock.json`（`schema_version: 1`）**仅记录**：
  ```json
  {
    "schema_version": 1,
    "tag": "v0.2.0",
    "files": {
      "CLI/update_kit.py": "<64-char-lowercase-sha256>",
      "LICENSE": "<64-char-lowercase-sha256>",
      "Package.swift": "<64-char-lowercase-sha256>"
    }
  }
  ```
  **严禁**包含本机绝对路径、仓库路径、用户名或时间戳，保证跨机器/CI 可复现。
- **防漂移保护**：每次 `sync` 前均执行 `inspect_synced_copy`；一旦检测到任何已跟踪文件被修改/删除、目录内出现未登记的新增文件或符号链接、或 `lock.json` 缺失损坏，`sync` **立即拒绝覆盖**并列出差异。消费项目**不得**在 `Packages/AppUpdateKit` 内就地打补丁——所有修改必须回到 `AppUpdateKit` 源仓库提交、打 Tag 后再同步。

---

## 5. Swift API 与强类型错误契约

### 5.1 职责边界

- `AppUpdateKit` **不包含任何面向用户的本地化文案、弹窗或 SwiftUI Settings 视图**。
- 所有状态机与错误均以强类型枚举暴露；宿主应用自行将 `UpdateCheckState`、更新阶段与 `UpdateError` 映射为本地化 UI 文案与设置界面。

### 5.2 核心公开 API

| 模块 / 文件 | 核心公开类型与职责 |
| :--- | :--- |
| `UpdateConfiguration.swift` | `UpdateConfiguration`（集中配置 `bundleIdentifier`、`teamIdentifier`、`assetPrefix`、`appBundleName`、`releaseVersionInfoKey`、`userAgentName`、`staticFeedURLs`、`githubReleasesURL`、`releasesPageURL`、`allowedDownloadHosts`、`defaultMinimumSystemVersion`、`defaultsKeys`、各类超时/轮询间隔及 `@MainActor` 门控闭包 `automaticCheckEnabled` / `automaticInstallEnabled`）；`UpdateDefaultsKeys`（支持 `.prefixed(_:)` 命名空间）；`AvailableUpdate`；`UpdateNotice`；Clean-Room 契约 `UpdateDownloadRequest`、`UpdateDownloadResult`、`UpdateDownloading`、`UpdateRelaunchMode`（`.none` / `.foreground` / `.background`）、`AppBundleInstallRequest`、`AppBundleInstallResult`、`AppBundleInstalling`。 |
| `UpdateFeed.swift` | `UpdateChannel`（`stable` / `preview` / `beta`）、`AppVersion`（解析、规范化、比较、`fromBundleInfo`、`releaseChannel`、`isEligibleUpdate`）、`UpdateFeed`（`flat-v1` 模型与 `downloadURLs` 镜像聚合）、`UpdateFeedSelection`（`newest`、`resolve`、`evaluateCheck`、URL/SHA-256 校验）、`UpdateFeedRequest`（ephemeral session 与缓存/头策略）、`GitHubRelease` / `GitHubReleasesParseResult` / `GitHubReleasesFeedParser`、`UpdateCheckOutcome` / `UpdateSourceOutcome` / `UpdateCheckEvaluation` / `UpdateSourceKind`。 |
| `ReleaseNotesDigest.swift` | `ReleaseNotesDigest` 与 `ReleaseNoteCategory`（`.newFeatures`、`.refinements`、`.bugFixes`）：双语章节切分（`hasChineseSection`、`selectedNotes`、`resolvedNotes`）、Markdown 分类摘要解析与去重（`parse`、`isStructuredOnly`）、Keep a Changelog 解析（`parseChangelog`、`entry(forVersionText:in:)`）、已安装版本匹配（`matchesInstalledVersion`）。 |
| `UpdateChecker.swift` | `@Observable @MainActor public final class UpdateChecker`：管理手动与周期检查（`start`、`stop`、`checkNow`、`channelChanged`、`fetchAndEvaluate` 静态无状态检查），维护 `UpdateCheckState`（`.idle`、`.checking`、`.upToDate`、`.available(AvailableUpdate)`、`.pendingDigest(AppVersion)`、`.failed(UpdateError)`、`.unsupported`）。仅在 Release 构建且当前应用具备有效 **Developer ID Application** 签名（`signingTeamIdentifier`）及合法 Bundle 版本时启用，`DEBUG` 构建下自动处于 `.unsupported`。 |
| `AppUpdater.swift`（配 `UpdateDownloader`、`AppBundleInstaller`） | 按 `docs/installer-and-downloader-spec.md` 实现下载、校验、安装与生命周期协调：HTTPS 白名单下载与多镜像顺序回退；`0700` 私有暂存目录复用与陈旧目录清理（同时保留 `preparing` 与 `ready` 目录）；DMG 精确字节数 + 流式 SHA-256 校验、私有挂载点只读 `hdiutil` 挂载与防取消卸载、`ditto` 提取；双层验签（`SecStaticCode` 固定 Apple 通用锚点 + `bundleIdentifier` + Developer ID OID + `teamIdentifier`、`Info.plist` 版本一致、`spctl` Gatekeeper 评估）；由 `/bin/sh` 执行的同卷备份/原子替换/失败回滚/清除 `com.apple.quarantine` 与 `install.complete` 标记；动态检查 `automaticInstallEnabled()` 控制退出安装（`installStagedOnQuit`）与空闲静默更新（10 分钟无键鼠输入 + 宿主 `canInstallSilently()`，`.background` 重启），监听 `NSWorkspace.willPowerOffNotification` 并在关机时抑制安装；手动立即更新（`installNowAndRelaunch`）采用 `.foreground` 重启并配 25 秒交接看门狗；启动时通过 `consumeLaunchMarker` 消费更新后提示并清理不匹配的旧通知。 |

### 5.3 `UpdateError` 强类型错误契约

`UpdateError: Error, Equatable, Sendable` 覆盖完整更新链路，分为五组：

- **检查与 Feed 拉取**：`unsupportedEnvironment`、`missingBundleVersion`、`invalidResponse`、`httpStatus(Int)`、`decodingFailed(String)`、`networkFailure(String)`、`pendingDigest(AppVersion)`、`allSourcesFailed([UpdateError])`、`cancelled`
- **下载**：`disallowedDownloadURL(URL)`、`disallowedRedirect(URL)`、`downloadFailed(statusCode: Int?)`、`allDownloadMirrorsFailed([UpdateError])`
- **DMG 校验与提取**：`fileSizeMismatch(expected: Int64, actual: Int64)`、`checksumMismatch(expected: String, actual: String)`、`diskImageAttachFailed(exitCode: Int32)`、`missingAppBundleInDiskImage(expectedName: String)`、`extractionFailed(exitCode: Int32)`、`verificationTimedOut`
- **签名与 Bundle 验证**：`unsignedBundle`、`invalidSigningRequirement`、`invalidCodeSignature(status: Int32)`、`gatekeeperRejected(exitCode: Int32)`、`bundleIdentifierMismatch(expected: String, actual: String?)`、`bundleVersionMismatch(expected: AppVersion, actual: AppVersion?)`
- **原子替换与重启**：`destinationNotWritable(path: String)`、`stagingFailed(String)`、`backupFailed(String)`、`swapFailed(String)`、`rollbackFailed(String)`、`relaunchTimedOut`、`installHelperFailed(exitCode: Int32)`、`ioFailure(String)`

### 5.4 安装器只依赖 macOS 自带程序

普通用户的 Mac 没有 Xcode 或命令行工具，更新流程也不能要求他们安装。

- 替换程序用 `/bin/sh` 执行，只调用 `codesign`、`ditto`、`PlistBuddy`、`mv`、`xattr`、`open` 等系统自带程序，全部写绝对路径。
- **应用运行时禁止调用 `/usr/bin/python3`、`git`、`xcrun`、`swift`、`clang` 等。** 这些路径在每台 Mac 上都存在，但没装开发者工具时只是占位程序：弹出安装提示后直接退出。检查 `/usr/bin/python3` 是否存在不能说明它可用。
- 判断一个程序是否为占位程序：`grep -qa libxcselect <路径>`，命中即不可用。`updaterCallsOnlyProgramsThatShipWithMacOS` 测试会检查库里调用的每个程序。
- 开发机都装有 Xcode，在开发机上更新成功不能证明普通用户也能更新。
- 本节只约束随应用分发的代码。`CLI/` 是开发者工具，继续使用 Python。

### 5.5 已发布客户端的更新器改不了

替换程序编译在应用里，**从旧版升到新版时，执行的是旧版的安装逻辑**，修复从再下一次更新才生效。

- `v0.1.2` 及更早版本使用 `/usr/bin/python3` 替换程序。装有开发者工具的 Mac 可以正常升级；没装的 Mac 会在应用退出后停在系统的安装提示上，应用保持旧版，需要手动重新打开。（按代码推断，尚未在没装开发者工具的 Mac 上复现。）
- 这类用户手动下载一次新版 DMG、拖入「应用程序」覆盖即可。Bundle ID 与签名不变，设置与系统权限都会保留，之后恢复自动更新。
- 首个改用新安装器的版本，要在更新说明里写明这条手动办法；旧客户端安装前会显示这段说明。
- 不要为了绕开旧安装器而改动线上更新源的格式或地址，那会让本来能正常升级的用户也收不到更新。

---

## 6. CLI 参考（`CLI/update_kit.py`）

### 6.1 运行环境与 `update-kit.json`

- **环境要求**：Python **3.9.6+** 仅使用标准库（兼容 macOS 系统自带 `/usr/bin/python3`，零外部依赖）。
- **配置发现**：各子命令默认在 `--root`（或 `--project`）下自动发现 `update-kit.json` 或 `.update-kit.json`（`schema_version: 1`），也可通过 `--config` 显式指定。

单项目 `update-kit.json` 示例：

```json
{
  "schema_version": 1,
  "name": "MyApp",
  "default_target": "macos",
  "changelog": "CHANGELOG.md",
  "sync": {
    "destination": "Packages/AppUpdateKit"
  },
  "targets": {
    "macos": {
      "label": "MyApp",
      "project_yml": "project.yml",
      "release_version_key": "MYAPP_RELEASE_VERSION",
      "git_tag_check": true,
      "swift_version_files": [
        "Sources/MyAppCLI/Version.swift"
      ]
    }
  },
  "feed": {
    "schema": "flat-v1",
    "url": "https://elijah.ac.cn/myapp/updates.json",
    "minimum_system_version": "15.0",
    "allowed_download_hosts": [
      "elijah.ac.cn",
      "github.com",
      "objects.githubusercontent.com",
      "release-assets.githubusercontent.com"
    ]
  }
}
```

多项目巡检配置（供 `status --config` 使用）支持顶层 `"projects": [{ "name", "path", "sync_destination", "feed_url" | "feed_urls", "feed_schema" }]`。

### 6.2 子命令速查

| 子命令 | 用途 | 关键参数与行为 |
| :--- | :--- | :--- |
| `bump` | 读取或递增 `project.yml` 的 `MARKETING_VERSION`、`CURRENT_PROJECT_VERSION` 及同步的 Swift CLI 版本常量 | `bump {patch\|minor\|major\|build\|X.Y.Z}` 或 `bump --show`；支持 `--target`、`--build N`、`--dry-run`、`--root`、`--config`、`--skip-git-tag-check`、`--project-yml`、`--release-version-key`、`--swift-version-file`。强制校验 3 段 `X.Y.Z`、正整数 build、`<APP>_RELEASE_VERSION == $(MARKETING_VERSION)`、Git `v*` tag 单调递增，并采用原子写入。 |
| `changelog` | 校验双语 `CHANGELOG.md` 结构或提取升级标题后的发布说明 | `changelog --check VERSION`（要求 `## [VERSION]` 同时具备非空 `### English`［`New features` / `Refinements` / `Bug fixes`］与 `### 简体中文`［`新功能` / `优化改进` / `问题修复`］且每类至少一条列表项）或 `changelog --section VERSION`（将 `###+` 标题提升一级输出到 stdout 或 `--output`）；支持 `--changelog`、`--root`、`--config`。 |
| `make-feed` | 无状态地从 Stable DMG 生成 `flat-v1` `updates.json` | 必填 `--dmg`、`--version`（严格 Stable `X.Y.Z`）、`--build`、`--base-url`（合法 HTTPS 443 且主机在白名单内）、`--output`；可选 `--notes-file`、`--minimum-system-version`（默认读取配置或 `15.0`）、`--published-at`（ISO-8601 UTC）、`--allowed-host`。自动计算 DMG 的小写 SHA-256 与字节大小。 |
| `sync` | 从基础仓库指定 Git Tag 同步 `AppUpdateKit` 至消费项目并写入无路径 `lock.json` | 必填 `--tag`、`--repo`；可选 `--project` / `--root`、`--dest`、`--config`、`--dry-run`。同步前校验本地副本完整性，若为 `modified` 则拒绝覆盖。 |
| `check-feed` | 匿名请求并校验线上 `updates.json` 可用性与 Schema | `check-feed <url>... [--schema flat-v1\|tivano-v1\|beread-v1] [--timeout 10] [--allowed-host ...] [--allow-http] [--json]`。无 Cookie/认证头，拒绝 HTTP 200 返回 HTML 首页回退页（5 MiB 读取上限），校验完整 JSON Schema。 |
| `status` | 汇总一个或多个消费项目的锁定 Tag、本地副本完整性与线上 Feed 状态 | `status [project_dir...] [--root] [--config] [--feed-url] [--schema] [--timeout] [--skip-feed] [--allow-http] [--json] [--strict]`。表格输出 `PROJECT / TAG / INTEGRITY / FEED`；`--strict` 在任意项目非 `clean` 或 Feed 为 `error` / `degraded` 时返回非零退出码。 |

---

## 7. 四项目共享测试向量基线（107 Vectors）

`TestVectors/version-and-channel-vectors.json`（`schema_version: 1`）包含 **107 条**跨项目一致性测试向量：
- `client_parse_cases`：31 条（客户端兼容解析、2/4 段、前导零与无效后缀拒绝）
- `release_strict_cases`：23 条（发布侧严格 3 段 SemVer 与正整数 build 校验）
- `ordering_cases`：18 条（跨段数、预发布优先级、数值序与 build 平局比较）
- `channel_push_cases`：35 条（累积频道过滤、禁止降级、毕业路径、静态 Feed 仅 Stable、GitHub `prerelease` 对称校验）

以下为已核验的四项目基线结果：

| 项目 | 基线结果 | 偏差摘要与处置状态 |
| :--- | :--- | :--- |
| **Markode** | **107 / 107 PASS** | 完全符合规范（客户端解析参考实现）。 |
| **Token Taken**（迁移前） | **103 / 107** | 4 项客户端前导零校验偏差；**迁移采用 `AppUpdateKit` 后全部消除**。 |
| **Tivano** | **76 / 107** | 31 项偏差：无 build 号解析与平局比较、允许前导零、预发布序号校验偏松、GitHub `prerelease` 标记非对称检查、静态 Feed 未限制为仅 Stable。**仅记录基线，未改动原项目。** |
| **BeRead** | **58 / 107** | 49 项偏差：客户端严格 3 段 SemVer 拒绝 `0.6`、忽略 build 号、二元 `include_prerelease` 模型无累积式 `preview` / `beta` 分层且无对称标记校验。**仅记录基线，未改动原项目。** |

---

## 8. 决策推翻条件与重评估 Sparkle 的触发器

### 8.1 推翻或修订本规范各决策的明确条件

只有当以下具体前提发生变化时，才应通过 ADR 修订对应策略（不得以临时便利绕过）：

- **MIT 与单向流向边界**：仅当所有消费应用均统一至同一兼容许可证、或经全部版权方重新授权时方可重新评估；否则严禁从 AGPL 仓库反向引入代码。
- **版本号与频道规则**：若新增独立发布轨道（例如长期支持分支或第四频道），或所有历史 2 段版本客户端彻底下线不再需要 `0.6 == 0.6.0` 兼容时，须先更新 `TestVectors/version-and-channel-vectors.json` 并同步升级 `AppVersion` 与 CLI 规则。
- **更新源格式（`flat-v1`）**：若需要在静态 Feed 中原生表达多架构拆分包、分阶段灰度比例或非 Stable 频道元数据，应引入 **`schema_version: 2`** 并为现有 `schema_version: 1` 保留并行兼容期，禁止原地破坏 `flat-v1` / `tivano-v1` / `beread-v1` 的既有字段语义。
- **本地同步 + `lock.json` 分发方式**：若消费项目数量扩大导致手动 `sync` 维护成本过高，且所有构建/CI 环境均可稳定离线或内网访问私有 Git/SwiftPM 注册源，可评估切换为基于固定版本 Tag 的 SwiftPM 依赖或二进制 XCFramework 分发。
- **UI 无关核心边界**：仅当全部消费应用统一采用同一设计语言、文案体系与本地化流程时，才考虑在独立可选 Target（如 `AppUpdateKitUI`）中提供默认视图；核心 `AppUpdateKit` Target 仍保持零 UI 依赖。

### 8.2 重新评估 Sparkle 的四个触发器

当前选用自研 `AppUpdateKit` 而非 Sparkle（注：**Sparkle 同样支持多频道 / channels**）的前提是无提权、非沙盒、整包 DMG 分发且自更新可靠性可控。一旦出现以下**任意一条**明确触发条件，必须停止继续扩展自研安装器并正式重新评估迁往 Sparkle：

1. **需要管理员提权安装（Administrator Authorization）**：目标安装路径或系统集成要求向普通用户请求管理员密码/授权才能完成替换。
2. **需要启用 App Sandbox**：应用需上架 Mac App Store 之外但仍强制开启 App Sandbox，或因沙盒限制无法完成进程外同卷原子替换。
3. **需要二进制差分更新（Binary Delta Updates）**：安装包体积或发版频率达到必须通过二进制补丁显著降低下载带宽与更新耗时的阶段。
4. **线上发生导致用户无法更新的事故（Field Incident）**：实际发布环境中出现更新器缺陷（如签名/挂载/替换/回滚或 Feed 逻辑故障）导致存量用户被锁死在旧版本而无法自动恢复升级。
