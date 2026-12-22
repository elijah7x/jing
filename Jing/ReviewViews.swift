import Accessibility
import AppKit
import Darwin
import JingCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Domain Enums & View Models

enum JingConfirmIntent: String, Identifiable {
    case apply
    case retry
    var id: String { rawValue }
}

enum CleanRowFilter: String, CaseIterable, Identifiable, Hashable {
    case all
    case recommended
    case selected
    case blocked
    var title: String {
        switch self {
        case .all: String(localized: "全部")
        case .recommended: String(localized: "推荐")
        case .selected: String(localized: "已选")
        case .blocked: String(localized: "只读保护")
        }
    }
    var id: String { rawValue }
}

enum UninstallSortField: String, CaseIterable, Identifiable, Hashable {
    case size
    case name
    var title: String {
        switch self {
        case .size: String(localized: "按体积")
        case .name: String(localized: "按名称")
        }
    }
    var id: String { rawValue }
}

enum UninstallMode: String, CaseIterable, Identifiable, Hashable {
    case full
    case dataOnly
    var title: String {
        switch self {
        case .full: String(localized: "完整卸载")
        case .dataOnly: String(localized: "仅移除资料（保留应用）")
        }
    }
    var id: String { rawValue }
}

enum CleanGroupPolicy: Equatable {
    case recommended
    case review
    case blocked
}

enum ReceiptCategory: String, CaseIterable, Identifiable {
    case failed
    case skipped
    case deleted
    case uninstalled
    case trashed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .failed: String(localized: "失败")
        case .skipped: String(localized: "已跳过")
        case .deleted: String(localized: "已删除")
        case .uninstalled: String(localized: "已卸载")
        case .trashed: String(localized: "已移入")
        }
    }

    var iconName: String {
        switch self {
        case .failed: "exclamationmark.triangle.fill"
        case .skipped: "arrow.uturn.right.circle.fill"
        case .deleted: "checkmark.circle.fill"
        case .uninstalled: "checkmark.circle.fill"
        case .trashed: "checkmark.circle.fill"
        }
    }

    static func from(_ item: JingResult) -> ReceiptCategory {
        switch item.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "deleted":
            return .deleted
        case "trashed":
            return .trashed
        case "uninstalled":
            return .uninstalled
        case "skipped":
            return .skipped
        case "failed":
            return .failed
        default:
            return item.success ? .trashed : .failed
        }
    }
}

enum ReceiptFilterTab: String, Identifiable {
    case all
    case failed
    case skipped
    case deleted
    case uninstalled
    case trashed

    var id: String { rawValue }
}

struct ReceiptReasonGroup: Identifiable {
    let id: String
    let category: ReceiptCategory
    let reasonTitle: String
    let items: [JingResult]
    let retryableCount: Int
}

struct CleanGroupSection: Identifiable {
    let id: JingGroup
    var title: String { id.title }
    var subtitle: String { JingFormat.groupSubtitle(for: id, policy: policy) }
    let policy: CleanGroupPolicy
    let rows: [JingRow]
    let totalBytes: Int64
    let unknownCount: Int
    let selectableCount: Int
    let recommendedCount: Int
    let selectedCount: Int
    let selectedBytes: Int64
}

/// Selection-independent part of a clean group: computed once per scan result.
struct CleanSectionBase: Identifiable {
    let id: JingGroup
    let policy: CleanGroupPolicy
    let rows: [JingRow]
    let selectablePaths: Set<String>
    let totalBytes: Int64
    let unknownCount: Int
    let recommendedCount: Int

    static func build(from rows: [JingRow]) -> [CleanSectionBase] {
        var bucketOrder: [JingGroup] = []
        var buckets: [JingGroup: [JingRow]] = [:]
        for row in rows {
            let key = row.group
            if buckets[key] == nil {
                bucketOrder.append(key)
            }
            buckets[key, default: []].append(row)
        }

        let sections: [CleanSectionBase] = bucketOrder.compactMap { key in
            guard let rawRows = buckets[key], !rawRows.isEmpty else { return nil }
            let sortedRows = rawRows.sorted { lhs, rhs in
                if lhs.blocked != rhs.blocked { return !lhs.blocked }
                let lb = lhs.bytes ?? -1
                let rb = rhs.bytes ?? -1
                if lb != rb { return lb > rb }
                return lhs.path < rhs.path
            }
            let counted = sortedRows.filter { !$0.blocked || $0.isRunningLocked }
            let uncoveredAll = JingFormat.filterUncoveredPaths(Set(counted.map(\.path)))
            var totalBytes: Int64 = 0
            var unknown = 0
            for row in counted where uncoveredAll.contains(row.path) {
                if let b = row.bytes {
                    totalBytes = Int64.max - totalBytes >= b ? totalBytes + b : Int64.max
                } else {
                    unknown += 1
                }
            }
            let selectable = sortedRows.filter { !$0.blocked }
            let safeRecommended = JingFormat.safeRecommendedBatch(sortedRows)

            let policy: CleanGroupPolicy
            if selectable.isEmpty {
                policy = .blocked
            } else if !safeRecommended.isEmpty && safeRecommended.count == selectable.count {
                policy = .recommended
            } else {
                policy = .review
            }

            return CleanSectionBase(
                id: key,
                policy: policy,
                rows: sortedRows,
                selectablePaths: Set(selectable.map(\.path)),
                totalBytes: totalBytes,
                unknownCount: unknown,
                recommendedCount: safeRecommended.count
            )
        }

        return sections.sorted { lhs, rhs in
            let lr = JingFormat.cleanGroupRank(lhs.id)
            let rr = JingFormat.cleanGroupRank(rhs.id)
            if lr != rr {
                return lr < rr
            }
            if lhs.totalBytes != rhs.totalBytes {
                return lhs.totalBytes > rhs.totalBytes
            }
            return lhs.id.rawValue.localizedStandardCompare(rhs.id.rawValue) == .orderedAscending
        }
    }

    /// Cheap per-render projection: only selection-dependent numbers are computed here.
    func section(selected: Set<String>) -> CleanGroupSection {
        let selectedRows = rows.filter { selectablePaths.contains($0.path) && selected.contains($0.path) }
        let uncoveredSelected = JingFormat.filterUncoveredPaths(Set(selectedRows.map(\.path)))
        var selBytes: Int64 = 0
        for row in selectedRows where uncoveredSelected.contains(row.path) {
            if let b = row.bytes {
                selBytes = Int64.max - selBytes >= b ? selBytes + b : Int64.max
            }
        }
        return CleanGroupSection(
            id: id,
            policy: policy,
            rows: rows,
            totalBytes: totalBytes,
            unknownCount: unknownCount,
            selectableCount: selectablePaths.count,
            recommendedCount: recommendedCount,
            selectedCount: selectedRows.count,
            selectedBytes: selBytes
        )
    }
}

/// Everything derived from one clean scan result, rebuilt only when `cleanRows` changes.
struct CleanScanIndex {
    let uniqueRows: [JingRow]
    let overview: CleanScanOverview
    let sections: [CleanSectionBase]

    static let empty = CleanScanIndex(rows: [])

    init(rows: [JingRow]) {
        let unique = JingFormat.uniqueRows(rows)
        uniqueRows = unique
        overview = JingFormat.cleanOverview(rows: unique)
        sections = CleanSectionBase.build(from: unique)
    }
}

struct JingSelectionSummary {
    let count: Int
    let knownBytes: Int64
    let unknownCount: Int
    let samplePaths: [String]
    let affectedApps: [JingAppInfo]
    let appBundleCount: Int
    let dataRowCount: Int
    var homebrewBundleCount: Int = 0

    var isEmpty: Bool { count == 0 }

    var formattedBytes: String {
        if knownBytes == 0 && unknownCount > 0 {
            return String(localized: "大小待定")
        }
        let base = JingFormat.bytes(knownBytes)
        if unknownCount > 0 {
            return String(localized: "\(base)（另 \(unknownCount) 项大小未知）")
        }
        return base
    }
}

struct CleanScanOverview {
    let reclaimableCount: Int
    let reclaimableBytes: Int64
    let runningLockedCount: Int
    let runningLockedBytes: Int64
    let recommendedBytes: Int64
    let reviewBytes: Int64
    let protectedBytes: Int64
    let unknownCount: Int
    let blockedCount: Int
    let groupCount: Int
}

// MARK: - Palette Tokens (Delegated to JingTheme · 雅黑 ink-led, amber for status only)

enum JingPalette {
    static func inkPrimary(_ scheme: ColorScheme) -> Color {
        JingTheme.inkPrimary(scheme)
    }

    static func inkSecondary(_ scheme: ColorScheme) -> Color {
        JingTheme.inkSecondary(scheme)
    }

    static func inkTertiary(_ scheme: ColorScheme) -> Color {
        JingTheme.inkTertiary(scheme)
    }

    /// 雅黑 control contract: checked boxes, focus rings and selection all resolve to ink, never accent blue.
    static func inkControlFill(_ scheme: ColorScheme) -> Color {
        JingTheme.inkControlFill(scheme)
    }

    static func inkControlForeground(_ scheme: ColorScheme) -> Color {
        JingTheme.inkControlForeground(scheme)
    }

    static func inkFocusBorder(_ scheme: ColorScheme) -> Color {
        JingTheme.inkFocusBorder(scheme)
    }

    static func amberAccent(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(.sRGB, red: 238 / 255.0, green: 188 / 255.0, blue: 110 / 255.0)
            : Color(.sRGB, red: 204 / 255.0, green: 146 / 255.0, blue: 60 / 255.0)
    }

    static func amberText(_ scheme: ColorScheme) -> Color {
        JingTheme.amberText(scheme)
    }

    static func amberFill(_ scheme: ColorScheme) -> Color {
        JingTheme.amberBg(scheme)
    }

    static func amberBorder(_ scheme: ColorScheme) -> Color {
        JingTheme.amberBorder(scheme)
    }

    static func trayFill(_ scheme: ColorScheme) -> Color {
        JingTheme.trayFill(scheme)
    }

    static func trayBorder(_ scheme: ColorScheme) -> Color {
        JingTheme.trayBorder(scheme)
    }

    static func rowHover(_ scheme: ColorScheme) -> Color {
        JingTheme.rowHover(scheme)
    }

    static func rowSelected(_ scheme: ColorScheme) -> Color {
        JingTheme.rowSelected(scheme)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        JingTheme.hairline(scheme)
    }

    /// Unchecked box outline: at least 3:1 against trays and hovered rows.
    static func checkboxBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(.sRGB, red: 178 / 255.0, green: 190 / 255.0, blue: 204 / 255.0, opacity: 0.62)
            : Color(.sRGB, red: 92 / 255.0, green: 106 / 255.0, blue: 122 / 255.0, opacity: 0.84)
    }

    static func canvasDivider(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.06)
            : Color(.sRGB, red: 112 / 255.0, green: 126 / 255.0, blue: 142 / 255.0, opacity: 0.08)
    }

    static func pillFill(_ scheme: ColorScheme) -> Color {
        JingTheme.pillFill(scheme)
    }

    static func pillBorder(_ scheme: ColorScheme) -> Color {
        JingTheme.pillBorder(scheme)
    }

    static func actionBarFill(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: scheme == .dark
                ? [
                    Color(.sRGB, red: 28 / 255.0, green: 34 / 255.0, blue: 42 / 255.0, opacity: 0.20),
                    Color(.sRGB, red: 22 / 255.0, green: 27 / 255.0, blue: 34 / 255.0, opacity: 0.42)
                ]
                : [
                    Color(.sRGB, red: 248 / 255.0, green: 251 / 255.0, blue: 254 / 255.0, opacity: 0.18),
                    Color(.sRGB, red: 242 / 255.0, green: 247 / 255.0, blue: 252 / 255.0, opacity: 0.38)
                ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func sheetFill(_ scheme: ColorScheme) -> Color {
        Color.white.opacity(scheme == .dark ? 0.02 : 0.22)
    }

    static func sheetBorder(_ scheme: ColorScheme) -> Color {
        JingTheme.windowRim(scheme)
    }
}

// MARK: - Helpers & Formatters

@MainActor
func runAnimated(_ animation: Animation, reduceMotion: Bool, _ updates: () -> Void) {
    if reduceMotion {
        updates()
    } else {
        withAnimation(animation) {
            updates()
        }
    }
}

func pathStillExists(_ path: String) -> Bool {
    guard !path.isEmpty else { return false }
    var st = stat()
    return lstat(path, &st) == 0
}

/// File checks can block on slow volumes, so views load them off the main actor, never inside `body`.
func existingPaths(among paths: [String]) async -> Set<String> {
    await Task.detached(priority: .utility) {
        Set(paths.filter { pathStillExists($0) })
    }.value
}

@MainActor
func announceForAccessibility(_ text: String) {
    AccessibilityNotification.Announcement(text).post()
}

/// Keeps the last derived value so a re-render with the same inputs costs one comparison
/// (constant time while the underlying collections share storage).
@MainActor
final class RenderMemo<Key: Equatable, Value> {
    private var entry: (key: Key, value: Value)?

    func value(for key: Key, compute: () -> Value) -> Value {
        if let entry, entry.key == key { return entry.value }
        let value = compute()
        entry = (key, value)
        return value
    }
}

@MainActor
func copyTextToPasteboard(_ text: String) {
    let pb = NSPasteboard.general
    _ = pb.clearContents()
    _ = pb.setString(text, forType: .string)
}

@MainActor
func locateSurvivingFile(_ path: String) {
    guard pathStillExists(path) else { return }
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
}

@MainActor
func revealPathInFinder(_ path: String) {
    if pathStillExists(path) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    } else {
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty, pathStillExists(parent) {
            _ = NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: parent)
        }
    }
}

enum JingFormat {
    /// "A, B, and C" in the interface language, which can differ from the system's.
    static func list(_ names: [String]) -> String {
        let formatter = ListFormatter()
        formatter.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    static func bytes(_ value: Int64?) -> String {
        guard let value else { return String(localized: "大小未知") }
        if value <= 0 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func parseSize(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower == "0" || lower == "0 b" || lower == "zero kb" || lower == "empty" {
            return 0
        }
        let normalized = trimmed.replacingOccurrences(of: ",", with: "")
        var numberPart = ""
        var unitPart = ""
        var hitUnit = false
        for ch in normalized {
            if !hitUnit && (ch.isNumber || ch == ".") {
                numberPart.append(ch)
            } else if !ch.isWhitespace {
                hitUnit = true
                unitPart.append(ch)
            }
        }
        guard let number = Double(numberPart), number >= 0 else { return nil }
        let multiplier: Double
        switch unitPart.lowercased() {
        case "", "b", "byte", "bytes":
            multiplier = 1
        case "k", "kb", "kib":
            multiplier = 1_024
        case "m", "mb", "mib":
            multiplier = 1_048_576
        case "g", "gb", "gib":
            multiplier = 1_073_741_824
        case "t", "tb", "tib":
            multiplier = 1_099_511_627_776
        default:
            return nil
        }
        let product = number * multiplier
        guard product.isFinite, product < Double(Int64.max) else { return nil }
        return Int64(product)
    }

    static func prettyPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    static func displayTitle(for row: JingRow) -> String {
        let trimmed = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let last = (row.path as NSString).lastPathComponent
        return last.isEmpty ? row.path : last
    }

    static let cleanGroupOrder: [JingGroup] = [
        .caches,
        .communication,
        .developer,
        .ai,
        .installers,
        .leftovers,
        .trash,
        .system,
        .largeFiles
    ]

    static func cleanGroupRank(_ title: JingGroup) -> Int {
        cleanGroupOrder.firstIndex(of: title) ?? cleanGroupOrder.count
    }

    static func groupSubtitle(for title: JingGroup, policy: CleanGroupPolicy) -> String {
        switch title {
        case .caches:
            return String(localized: "应用与浏览器的缓存及旧日志，清理后保留登录状态")
        case .communication:
            return String(localized: "聊天应用的图片与临时缓存，清理后旧文件需重新加载")
        case .developer:
            return String(localized: "Xcode、包管理与构建缓存，下次编译会自动重建")
        case .ai:
            return String(localized: "AI 客户端与本地工具缓存，不影响对话与模型")
        case .installers:
            return String(localized: "已下载的安装包与磁盘映像，默认未选，确认后永久删除")
        case .leftovers:
            return String(localized: "已卸载应用遗留的配置与缓存，默认未选")
        case .trash:
            return String(localized: "废纸篓内的全部文件，清理后无法找回")
        case .system:
            return String(localized: "系统级缓存、诊断日志与更新残留")
        case .largeFiles:
            return String(localized: "仅展示空间占用，需前往对应目录自行处理")
        default:
            switch policy {
            case .recommended:
                return String(localized: "可重建的缓存与日志")
            case .blocked:
                return String(localized: "受保护项目，仅展示")
            case .review:
                return String(localized: "按需勾选后清理")
            }
        }
    }

    // MARK: Friendly Clean Titles (presentation only — never alters paths or Mole decisions)

    private static let genericCacheLeaves: Set<String> = [
        "cache", "caches", "default", "code cache", "gpucache", "shadercache", "dawncache"
    ]

    /// Structural path components that say nothing about which app owns a cache.
    private static let structuralComponents: Set<String> = [
        "library", "caches", "cache", "data", "containers", "group containers", "application support",
        "default", "user data", "chromium", "versions", "current", "contents", "frameworks",
        "resources", "tmp", "temp", "logs", "crx_cache", "code cache", "gpucache", "shadercache", "dawncache"
    ]

    private static func isHexHashLike(_ text: String, minimumLength: Int) -> Bool {
        guard text.count >= minimumLength else { return false }
        return text.allSatisfy { $0.isHexDigit }
    }

    private static func isUUIDLike(_ text: String) -> Bool {
        UUID(uuidString: text) != nil
    }

    private static func prettyComponent(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("@") { name.removeFirst() }
        for suffix in [".app", ".framework", ".ShipIt", "-updater"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        return name.isEmpty ? raw : name
    }

    /// Nearest ancestor component (excluding the leaf) that actually names something.
    private static func meaningfulAncestor(of path: String) -> String? {
        let components = path.split(separator: "/").map(String.init)
        guard components.count > 1 else { return nil }
        for component in components.dropLast().reversed() {
            let lowered = component.lowercased()
            if structuralComponents.contains(lowered) { continue }
            if isHexHashLike(component, minimumLength: 16) || isUUIDLike(component) { continue }
            if component.first?.isNumber == true { continue }
            if NSHomeDirectory().hasSuffix("/" + component) { return nil }
            return prettyComponent(component)
        }
        return nil
    }

    static func friendlyCleanTitle(for row: JingRow) -> String {
        let base = displayTitle(for: row)
        if row.reason == "installer" || row.group == .installers { return base }
        let path = row.path
        let leaf = (path as NSString).lastPathComponent
        let parentPath = (path as NSString).deletingLastPathComponent
        let parent = (parentPath as NSString).lastPathComponent
        if row.reason == "purge" {
            return "\(parent) · \(leaf)"
        }
        // Only reword raw leaf names; titles Mole already humanized stay untouched.
        guard !leaf.isEmpty, base == leaf else { return base }

        let loweredLeaf = leaf.lowercased()

        // GoogleUpdater component cache: crx_cache/<long hex hash>
        if path.contains("/GoogleUpdater/crx_cache/"), isHexHashLike(leaf, minimumLength: 20) {
            return String(localized: "GoogleUpdater 更新缓存")
        }

        // Superseded framework version inside an app bundle: X.app/Contents/Frameworks/…/Versions/<n>
        if path.contains(".app/Contents/Frameworks/"), path.contains("/Versions/"), leaf.first?.isNumber == true,
           let appComponent = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(localized: "\(prettyComponent(String(appComponent))) 旧版本 (\(leaf))")
        }

        // Electron / Sparkle updater payloads.
        if parent.hasSuffix("-updater") && (loweredLeaf == "pending" || loweredLeaf == "update.zip" || loweredLeaf.hasSuffix(".zip")) {
            return String(localized: "更新安装包残留")
        }
        if leaf.hasSuffix("-updater") || leaf.hasSuffix(".ShipIt") {
            return String(localized: "\(prettyComponent(leaf)) 更新缓存")
        }
        if loweredLeaf == "pending" || loweredLeaf == "update.zip" {
            let owner = path.split(separator: "/").last(where: { $0.hasSuffix("-updater") }).map(String.init) ?? parent
            return String(localized: "\(prettyComponent(owner)) 更新缓存")
        }
        if path.contains("-updater/"),
           let owner = path.split(separator: "/").last(where: { $0.hasSuffix("-updater") }) {
            return String(localized: "\(prettyComponent(String(owner))) 更新缓存")
        }

        // Generic Chromium / container cache leaves: name them after their owner.
        if genericCacheLeaves.contains(loweredLeaf), let owner = meaningfulAncestor(of: path) {
            if loweredLeaf == "cache" || loweredLeaf == "caches" || loweredLeaf == "default" {
                return String(localized: "\(owner) 缓存")
            }
            return "\(owner) \(leaf)"
        }

        // Opaque hash / UUID leaves.
        if isHexHashLike(leaf, minimumLength: 32) || isUUIDLike(leaf), let owner = meaningfulAncestor(of: path) {
            return String(localized: "\(owner) 缓存")
        }

        return base
    }

    static func requiresAdmin(_ row: JingRow) -> Bool {
        let lowered = row.reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "system", "adminrequired", "admin_required", "admin", "root":
            return true
        default:
            return false
        }
    }

    static func isPersonalDataRow(_ row: JingRow) -> Bool {
        if requiresAdmin(row) || row.group == .helper {
            return false
        }
        let lowered = row.reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "personaldata", "personal_data":
            return true
        default:
            return !row.blocked && !row.recommended
        }
    }

    static func blockingAppTitle(_ name: String) -> String {
        switch name {
        case "飞书": String(localized: "飞书")
        case "微信": String(localized: "微信")
        case "企业微信": String(localized: "企业微信")
        case "钉钉", "DingTalk": String(localized: "钉钉")
        case "腾讯会议", "WeMeet": String(localized: "腾讯会议")
        case "Baidu Netdisk": String(localized: "百度网盘")
        case "QQ Browser": String(localized: "QQ 浏览器")
        case "Simulator": String(localized: "模拟器")
        default: name
        }
    }

    static func reasonTitle(_ code: String) -> String {
        switch code {
        case "userProtected": String(localized: "已加入保护清单")
        case "relatedProtected": String(localized: "关联路径已保护")
        case "shared": String(localized: "共享数据")
        case "alreadyTrashed": String(localized: "已在废纸篓，保留本体")
        case "userDenied": String(localized: "当前用户无权清理")
        case "identityChanged": String(localized: "身份已变化，请重扫")
        case "personalData": String(localized: "个人数据")
        case "sharedDataKept": String(localized: "保留共享数据")
        default: code
        }
    }

    static func cleanRowReasonText(for row: JingRow) -> String {
        let trimmed = row.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "log", "logs":
            return String(localized: "应用日志，删除后会自动重建")
        case "cache", "caches":
            return row.recommended ? String(localized: "可重建缓存 · 默认勾选") : String(localized: "可重建缓存 · 按需复核")
        case "trash":
            return String(localized: "废纸篓项目 · 默认不勾选，确认后将永久删除")
        case "leftover", "leftovers", "orphan", "orphans":
            return String(localized: "孤立应用残留 · 默认不勾选，请按需复核")
        case "protected", "whitelist", "whitelisted":
            return String(localized: "硬保护路径 · 仅只读展示")
        case "previewonly", "preview_only":
            return String(localized: "仅只读预览 · 不支持直接处理")
        case "officialuninstaller", "official_uninstaller":
            return String(localized: "需使用官方专用卸载器，不支持直接移入废纸篓")
        case "manualremoval", "manual_removal":
            return String(localized: "此安装位置受限或需手动卸载，不支持直接移入废纸篓")
        case "permissiondenied", "permission_denied", "eacces", "eperm", "denied":
            return String(localized: "系统隐私权限拒绝访问，请确认完全磁盘访问或访达权限后重试")
        case "system":
            return row.blocked ? String(localized: "系统受限项 · 仅只读预览") : String(localized: "系统缓存与日志 · 需管理员权限")
        case "adminrequired", "admin_required", "admin", "root":
            return row.blocked ? String(localized: "需管理员权限 · 仅只读展示") : String(localized: "需管理员权限")
        case "running", "in_use", "inuse", "active":
            return String(localized: "正在运行 · 退出后可移除")
        case "manualreview", "manual_review", "review":
            return String(localized: "按需复核 · 默认不勾选")
        case "personaldata", "personal_data":
            return row.recommended
                ? String(localized: "应用自身标识的资料 · 默认勾选，取消勾选则保留")
                : String(localized: "个人资料 · 默认未选，确认不再需要后再勾选")
        case "shareddatakept", "shared_data_kept":
            return String(localized: "多副本或共享资料 · 默认保留")
        case "homebrew":
            return String(localized: "由 Homebrew 管理 · 卸载时调用 brew uninstall --cask")
        case "recommended", "disposable", "immediate":
            return row.recommended ? String(localized: "安全可重建残留 · 默认勾选") : String(localized: "按需复核")
        case "":
            return row.blocked ? String(localized: "受保护项 · 仅只读展示") : (row.recommended ? String(localized: "可重建缓存或日志") : String(localized: "建议按需复核"))
        default:
            return reasonTitle(trimmed)
        }
    }

    /// Blocked reasons that only repeat what the section header or inline status already says.
    static func isRedundantBlockedReason(_ row: JingRow) -> Bool {
        switch row.reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "protected", "whitelist", "whitelisted", "system",
             "adminrequired", "admin_required", "admin", "root", "homebrew",
             "manualreview", "manual_review", "review", "recommended", "disposable", "immediate":
            return true
        default:
            return false
        }
    }

    static func protectActionTitle(isProtected: Bool) -> String {
        isProtected ? String(localized: "移出保护清单") : String(localized: "加入保护清单")
    }

    /// Concise status badge for a blocked row so distinct block reasons (e.g. stale identity, permission) are never flattened into "受保护".
    static func blockedMicroStatus(for row: JingRow, isUserProtected: Bool) -> (label: String, isWarning: Bool) {
        let trimmed = row.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == "running" {
            return (String(localized: "使用中"), true)
        }
        if isUserProtected || trimmed == "userProtected" {
            return (String(localized: "已加入保护清单"), false)
        }
        if trimmed == "identityChanged" {
            return (String(localized: "需重新扫描"), true)
        }
        if lowered == "permissiondenied" || lowered == "permission_denied" {
            return (String(localized: "无访问权限"), true)
        }
        if lowered == "previewonly" || lowered == "preview_only" {
            return (String(localized: "仅展示"), false)
        }
        if lowered == "manualreview" || lowered == "manual_review" || lowered == "manualremoval" {
            return (String(localized: "需手动处理"), false)
        }
        if lowered == "officialuninstaller" {
            return (String(localized: "需官方卸载"), false)
        }
        if trimmed == "shared" {
            return (String(localized: "共享数据"), false)
        }
        if trimmed == "relatedProtected" {
            return (String(localized: "关联路径已保护"), false)
        }
        if trimmed == "alreadyTrashed" {
            return (String(localized: "已在废纸篓"), false)
        }
        return (String(localized: "受保护"), false)
    }

    /// Actionable third-line hint shown only on blocked rows where the user needs to know why or how to recover.
    static func blockedActionableHint(for row: JingRow, isUserProtected: Bool) -> (text: String, isWarning: Bool)? {
        guard row.blocked else { return nil }
        let trimmed = row.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if isUserProtected || trimmed == "userProtected" || trimmed == "alreadyTrashed" {
            return nil
        }
        if trimmed == "identityChanged" {
            return (String(localized: "文件自扫描后已变动，请重新扫描后再勾选"), true)
        }
        if lowered == "running" {
            if let app = row.blockingAppName, !app.isEmpty {
                return (String(localized: "退出 \(blockingAppTitle(app)) 后重新扫描即可清理"), true)
            }
            return (String(localized: "对应应用正在使用，退出后重新扫描即可清理"), true)
        }
        if lowered == "permissiondenied" || lowered == "permission_denied" {
            return (String(localized: "权限不足，可在设置中开启完全磁盘访问后重扫"), true)
        }
        if lowered == "previewonly" || lowered == "preview_only" {
            return (String(localized: "需前往对应目录手动处理"), false)
        }
        if lowered == "manualreview" || lowered == "manual_review" || lowered == "manualremoval" {
            return (String(localized: "不在自动清理范围内，请前往访达手动处理"), false)
        }
        if lowered == "officialuninstaller" {
            return (String(localized: "请使用该应用自带卸载器移除"), false)
        }
        if trimmed == "relatedProtected" {
            return (String(localized: "受上级目录或保护清单保护"), false)
        }
        if trimmed == "shared" {
            return (String(localized: "与其他已安装副本共用，已自动保护"), false)
        }
        if trimmed.isEmpty || lowered == "protected" || lowered == "whitelist" || lowered == "whitelisted" || lowered == "blocked" {
            return nil
        }
        if isRedundantBlockedReason(row) { return nil }
        return (reasonTitle(trimmed), false)
    }

    static func resultReason(_ raw: String, category: ReceiptCategory) -> (id: String, title: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            switch category {
            case .deleted: return ("deleted", String(localized: "已永久删除"))
            case .uninstalled: return ("uninstalled", String(localized: "已通过 Homebrew 卸载"))
            case .trashed: return ("trashed", String(localized: "已移入废纸篓"))
            case .skipped: return ("skipped", String(localized: "已按安全规则跳过"))
            case .failed: return ("failed", String(localized: "未能完成移除操作"))
            }
        }
        switch trimmed.lowercased() {
        case "parentdeleted":
            return ("parentdeleted", String(localized: "已随上级目录永久删除"))
        case "parenttrashed":
            return ("parenttrashed", String(localized: "已随上级目录移入废纸篓"))
        case "unconfirmed":
            return ("unconfirmed", String(localized: "结果未确认，请重新扫描"))
        case "brewuninstalled":
            return ("brewuninstalled", String(localized: "已通过 Homebrew 卸载（brew uninstall --cask）"))
        case "brewneedsadmin":
            return ("brewneedsadmin", String(localized: "此 Homebrew 应用卸载需要管理员密码，请在终端执行 brew uninstall --cask"))
        case "brewtimeout":
            return category == .skipped
                ? ("brewtimeout", String(localized: "因 Homebrew 卸载超时，已保留关联文件"))
                : ("brewtimeout", String(localized: "Homebrew 卸载超时，未执行手动删除，请在终端检查 brew 状态"))
        case "brewfailed":
            return category == .skipped
                ? ("brewfailed", String(localized: "因 Homebrew 卸载未成功，已保留关联文件"))
                : ("brewfailed", String(localized: "Homebrew 卸载失败，应用仍由 Homebrew 管理，未手动移入废纸篓"))
        case "brewstateunknown":
            return category == .skipped
                ? ("brewstateunknown", String(localized: "因无法确认 Homebrew 状态，已保留关联文件"))
                : ("brewstateunknown", String(localized: "Homebrew 卸载失败且无法确认包状态，已保留应用"))
        case "deleted":
            return ("deleted", String(localized: "已永久删除"))
        case "trashed":
            return ("trashed", String(localized: "已移入废纸篓"))
        case "ok", "done", "success", "removed":
            return category == .deleted ? ("deleted", String(localized: "已永久删除")) : ("trashed", String(localized: "已移入废纸篓"))
        case "covered":
            return category == .deleted ? ("coveredDeleted", String(localized: "已随上级目录一并永久删除")) : ("coveredTrashed", String(localized: "已随上级目录一并移入废纸篓"))
        case "duplicate", "duplicates":
            return ("duplicate", String(localized: "重复目标路径，已合并跳过"))
        case "permissiondenied", "permission_denied", "eacces", "eperm", "denied":
            return ("permissiondenied", String(localized: "系统隐私权限拒绝访问，请确认完全磁盘访问或访达权限后重试"))
        case "authcancelled", "auth_cancelled":
            return ("authcancelled", String(localized: "已取消管理员授权"))
        case "adminrequired", "admin_required", "permission":
            return ("adminrequired", String(localized: "归系统或其他用户所有或父目录不可写，需管理员权限，已保留"))
        case "trashunavailable", "trash_unavailable":
            return ("trashunavailable", String(localized: "无法访问废纸篓，请检查磁盘与废纸篓权限"))
        case "delete_failed", "deletefailed":
            return ("delete_failed", String(localized: "永久删除失败"))
        case "running", "busy", "in_use", "live-cache":
            return category == .skipped
                ? ("running", String(localized: "应用或缓存正在使用中，已跳过"))
                : ("running", String(localized: "项目正在使用中，请退出相关应用后重试"))
        case "protected", "blocked", "whitelisted":
            return ("protected", String(localized: "命中安全规则或保护清单，已保留"))
        case "shared", "shared-owner", "owner-unknown":
            return ("shared", String(localized: "多应用或多副本共享数据，已保留"))
        case "changed", "identity_changed", "mismatch":
            return ("changed", String(localized: "扫描后仍有程序在写入，为安全起见已保留"))
        case "interrupted":
            return ("interrupted", String(localized: "本次操作中断，未处理"))
        case "not_found", "missing", "enoent":
            return ("not_found", String(localized: "原路径已不存在"))
        case "officialuninstaller", "official_uninstaller":
            return ("officialuninstaller", String(localized: "需使用官方专用卸载器，不支持直接移入废纸篓"))
        case "manualremoval", "manual_removal":
            return ("manualremoval", String(localized: "此安装位置受限或需手动卸载，不支持直接移入废纸篓"))
        case "unsupported", "homebrew":
            return ("unsupported", String(localized: "需专用卸载器或包管理器处理，不支持直接移入废纸篓"))
        case "unselected_child", "partial":
            return ("unselected_child", String(localized: "包含未勾选或受保护子项，已跳过父目录"))
        case "error", "failed", "timeout":
            return ("error", String(localized: "移除失败"))
        default:
            return ("raw:" + trimmed, trimmed)
        }
    }

    static func uniqueRows(_ rows: [JingRow]) -> [JingRow] {
        var seen = Set<String>()
        var output: [JingRow] = []
        output.reserveCapacity(rows.count)
        for row in rows where seen.insert(row.path).inserted {
            output.append(row)
        }
        return output
    }

    /// Ancestors of `path` (excluding itself), nearest first. "/a/b/c" → "/a/b", "/a", "/".
    static func ancestors(of path: String) -> [String] {
        var output: [String] = []
        var current = Substring(path)
        while let slash = current.lastIndex(of: "/") {
            if slash == current.startIndex {
                if current.count > 1 { output.append("/") }
                break
            }
            current = current[..<slash]
            output.append(String(current))
        }
        return output
    }

    /// Drops paths already covered by a selected ancestor. O(n · depth) via ancestor lookups.
    static func filterUncoveredPaths(_ paths: Set<String>) -> Set<String> {
        guard paths.count > 1 else { return paths }
        var kept = Set<String>()
        kept.reserveCapacity(paths.count)
        for candidate in paths where !ancestors(of: candidate).contains(where: paths.contains) {
            kept.insert(candidate)
        }
        return kept
    }

    static func isManualReviewPersonalData(_ row: JingRow) -> Bool {
        if !row.recommended { return true }
        let lowered = row.reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "personaldata", "personal_data",
             "manualreview", "manual_review", "review":
            return true
        default:
            return false
        }
    }

    static func safeRecommendedBatch(_ rows: [JingRow]) -> [JingRow] {
        safeBatch(rows) { $0.blocked || !$0.recommended }
    }

    /// Rows that are themselves acceptable and have no offending descendant. O(n · depth).
    private static func safeBatch(_ rows: [JingRow], offending: (JingRow) -> Bool) -> [JingRow] {
        var taintedAncestors = Set<String>()
        for row in rows where offending(row) {
            for ancestor in ancestors(of: row.path) {
                if !taintedAncestors.insert(ancestor).inserted { break }
            }
        }
        return rows
            .filter { !offending($0) && !taintedAncestors.contains($0.path) }
            .sorted { $0.path.count < $1.path.count }
    }

    static func safeSelectableBatch(_ rows: [JingRow]) -> [JingRow] {
        safeBatch(rows) { $0.blocked }
    }

    static func cleanOverview(rows: [JingRow]) -> CleanScanOverview {
        let unique = uniqueRows(rows)
        let reclaimable = unique.filter { !$0.blocked }
        let blocked = unique.filter(\.blocked)
        let uncoveredReclaimable = filterUncoveredPaths(Set(reclaimable.map(\.path)))
        let uncoveredBlocked = filterUncoveredPaths(Set(blocked.map(\.path)))

        var totalBytes: Int64 = 0
        var recBytes: Int64 = 0
        var revBytes: Int64 = 0
        var unknown = 0

        for row in reclaimable where uncoveredReclaimable.contains(row.path) {
            if let b = row.bytes {
                totalBytes = Int64.max - totalBytes >= b ? totalBytes + b : Int64.max
                if row.recommended {
                    recBytes = Int64.max - recBytes >= b ? recBytes + b : Int64.max
                } else {
                    revBytes = Int64.max - revBytes >= b ? revBytes + b : Int64.max
                }
            } else {
                unknown += 1
            }
        }

        var protBytes: Int64 = 0
        var runningLockedCount = 0
        var runningLockedBytes: Int64 = 0
        for row in blocked where uncoveredBlocked.contains(row.path) {
            if row.isRunningLocked {
                runningLockedCount += 1
                let bytes = row.bytes ?? 0
                runningLockedBytes += min(bytes, Int64.max - runningLockedBytes)
            }
            if let b = row.bytes {
                protBytes = Int64.max - protBytes >= b ? protBytes + b : Int64.max
            }
        }

        let groups = Set(unique.map { $0.group })
        return CleanScanOverview(
            reclaimableCount: uncoveredReclaimable.count,
            reclaimableBytes: totalBytes,
            runningLockedCount: runningLockedCount,
            runningLockedBytes: runningLockedBytes,
            recommendedBytes: recBytes,
            reviewBytes: revBytes,
            protectedBytes: protBytes,
            unknownCount: unknown,
            blockedCount: blocked.count,
            groupCount: groups.count
        )
    }

    static func cleanSelectionSummary(rows: [JingRow], selected: Set<String>) -> JingSelectionSummary {
        let unique = uniqueRows(rows)
        let matched = unique.filter { selected.contains($0.path) && !$0.blocked }
        let uncovered = filterUncoveredPaths(Set(matched.map(\.path)))
        let effectiveRows = matched.filter { uncovered.contains($0.path) }
        var total: Int64 = 0
        var unknown = 0
        for row in effectiveRows {
            if let b = row.bytes {
                total = Int64.max - total >= b ? total + b : Int64.max
            } else {
                unknown += 1
            }
        }
        return JingSelectionSummary(
            count: effectiveRows.count,
            knownBytes: total,
            unknownCount: unknown,
            samplePaths: effectiveRows.prefix(6).map(\.path),
            affectedApps: [],
            appBundleCount: 0,
            dataRowCount: effectiveRows.count
        )
    }

    static func uninstallSelectionSummary(
        apps: [JingAppInfo],
        trashApps: [JingAppInfo],
        details: [String: [JingRow]],
        selected: Set<String>
    ) -> JingSelectionSummary {
        let allApps = trashApps + apps
        var uniqueApps: [JingAppInfo] = []
        var seenAppPaths = Set<String>()
        for app in allApps where seenAppPaths.insert(app.path).inserted {
            uniqueApps.append(app)
        }
        let appPathsSet = seenAppPaths

        var rowsByPath: [String: JingRow] = [:]
        for app in uniqueApps {
            if let rows = details[app.path] {
                for row in rows where rowsByPath[row.path] == nil {
                    rowsByPath[row.path] = row
                }
            }
        }
        for (_, rows) in details {
            for row in rows where rowsByPath[row.path] == nil {
                rowsByPath[row.path] = row
            }
        }

        let knownUninstallPaths = Set(rowsByPath.keys).union(appPathsSet)
        let activePaths = selected.intersection(knownUninstallPaths)
        let uncovered = filterUncoveredPaths(activePaths)

        var total: Int64 = 0
        var unknown = 0
        var bundleCount = 0
        var homebrewCount = 0
        var dataCount = 0

        for path in uncovered {
            if appPathsSet.contains(path) {
                bundleCount += 1
                if details[path]?.first?.reason == "homebrew" || rowsByPath[path]?.reason == "homebrew" {
                    homebrewCount += 1
                }
            } else {
                dataCount += 1
            }
            if let row = rowsByPath[path] {
                if let b = row.bytes {
                    total = Int64.max - total >= b ? total + b : Int64.max
                } else {
                    unknown += 1
                }
            } else if let app = uniqueApps.first(where: { $0.path == path }),
                      let parsed = parseSize(app.size) {
                total = Int64.max - total >= parsed ? total + parsed : Int64.max
            } else {
                unknown += 1
            }
        }

        let affected = uniqueApps.filter { app in
            if activePaths.contains(app.path) { return true }
            if let rows = details[app.path] {
                return rows.contains { activePaths.contains($0.path) }
            }
            return false
        }

        let orderedSamples = uncovered.sorted { lhs, rhs in
            let lIsApp = appPathsSet.contains(lhs)
            let rIsApp = appPathsSet.contains(rhs)
            if lIsApp != rIsApp { return lIsApp }
            return lhs < rhs
        }

        return JingSelectionSummary(
            count: uncovered.count,
            knownBytes: total,
            unknownCount: unknown,
            samplePaths: Array(orderedSamples.prefix(6)),
            affectedApps: affected,
            appBundleCount: bundleCount,
            dataRowCount: dataCount,
            homebrewBundleCount: homebrewCount
        )
    }

    static func groupResultsByReason(_ results: [JingResult]) -> [ReceiptReasonGroup] {
        var groups: [ReceiptReasonGroup] = []
        for category in [ReceiptCategory.failed, .skipped, .deleted, .uninstalled, .trashed] {
            let matching = results.filter { ReceiptCategory.from($0) == category }
            guard !matching.isEmpty else { continue }

            var order: [String] = []
            var buckets: [String: [JingResult]] = [:]
            for item in matching {
                let key = resultReason(item.reason, category: category).id
                if buckets[key] == nil {
                    order.append(key)
                }
                buckets[key, default: []].append(item)
            }

            let categoryGroups = order.compactMap { key -> ReceiptReasonGroup? in
                guard let items = buckets[key], let first = items.first else { return nil }
                let retryCount = items.filter(\.retryable).count
                return ReceiptReasonGroup(
                    id: "\(category.rawValue)::\(key)",
                    category: category,
                    reasonTitle: resultReason(first.reason, category: category).title,
                    items: items,
                    retryableCount: retryCount
                )
            }
            .sorted { lhs, rhs in
                if lhs.retryableCount != rhs.retryableCount {
                    return lhs.retryableCount > rhs.retryableCount
                }
                return lhs.items.count > rhs.items.count
            }

            groups.append(contentsOf: categoryGroups)
        }
        return groups
    }
}

// MARK: - Bounded App Icon Cache (countLimit = 128)

@MainActor
enum AppIconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let store = NSCache<NSString, NSImage>()
        store.countLimit = 128
        return store
    }()

    static func cachedIcon(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    static func icon(for path: String) -> NSImage {
        if let existing = cachedIcon(for: path) { return existing }
        let icon: NSImage
        if pathStillExists(path) {
            icon = NSWorkspace.shared.icon(forFile: path)
        } else {
            icon = NSWorkspace.shared.icon(for: .applicationBundle)
        }
        icon.size = NSSize(width: 64, height: 64)
        cache.setObject(icon, forKey: path as NSString)
        return icon
    }

    // The worker hands ownership to the main actor and never touches the image again.
    private struct LoadedIcon: @unchecked Sendable {
        let image: NSImage
    }

    static func load(for path: String) async -> NSImage {
        if let icon = cachedIcon(for: path) { return icon }
        let loaded: LoadedIcon = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let icon = access(path, F_OK) == 0
                    ? NSWorkspace.shared.icon(forFile: path)
                    : NSWorkspace.shared.icon(for: .applicationBundle)
                continuation.resume(returning: LoadedIcon(image: icon))
            }
        }
        if let icon = cachedIcon(for: path) { return icon }
        loaded.image.size = NSSize(width: 64, height: 64)
        cache.setObject(loaded.image, forKey: path as NSString)
        return loaded.image
    }
}

private struct AsyncAppIconContent<Content: View>: View {
    let path: String
    @ViewBuilder let content: (NSImage?) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loaded: (path: String, image: NSImage)?

    var body: some View {
        let image = loaded?.path == path ? loaded?.image : AppIconCache.cachedIcon(for: path)
        content(image)
            .task(id: path) {
                guard image == nil else { return }
                let icon = await AppIconCache.load(for: path)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    loaded = (path, icon)
                }
            }
    }
}

private struct AsyncAppIconView: View {
    let path: String
    let size: CGFloat
    let cornerRadius: CGFloat
    let dimmed: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        AsyncAppIconContent(path: path) { image in
            if let image {
                Image(nsImage: image).resizable().scaledToFit().transition(.opacity)
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(JingPalette.inkSecondary(scheme).opacity(0.09))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .opacity(dimmed ? 0.72 : 1)
    }
}

// MARK: - Shared Controls

struct JingCircleIconButton: View {
    let systemImage: String
    let label: String
    var size: CGFloat = 26
    var action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(size <= 24 ? JingType.micro : JingType.secondary)
                .foregroundStyle(
                    JingPalette.inkSecondary(scheme)
                        .opacity(isEnabled ? (hovering ? 1.0 : 0.78) : 0.35)
                )
                .frame(width: size, height: size)
                .background(
                    Circle().fill(
                        hovering && isEnabled
                            ? JingPalette.rowHover(scheme)
                            : JingPalette.pillFill(scheme).opacity(0.75)
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .onHover { hovering = $0 }
    }
}

enum CheckVisualState {
    case unchecked
    case checked
    case mixed
    case locked

    var accessibilityText: String {
        switch self {
        case .checked: String(localized: "已勾选")
        case .mixed: String(localized: "部分勾选")
        case .unchecked: String(localized: "未勾选")
        case .locked: String(localized: "受保护不可勾选")
        }
    }
}

struct JingCheckButton: View {
    let state: CheckVisualState
    let accessibilityTitle: String
    /// 16 for L1 group headers, 14.5 for L2 child rows. Hit box stays 22×22 either way.
    var size: CGFloat = 16
    var action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    private var cornerRadius: CGFloat { size >= 16 ? 5 : 4.5 }
    private var glyphSize: CGFloat { size >= 16 ? 9.5 : 8.5 }

    var body: some View {
        Button(action: action) {
            ZStack {
                switch state {
                case .locked:
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .frame(width: size, height: size)
                case .unchecked:
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(scheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.5))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(JingPalette.checkboxBorder(scheme), lineWidth: 1.15)
                        )
                        .frame(width: size, height: size)
                case .checked, .mixed:
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(JingPalette.inkControlFill(scheme))
                        .frame(width: size, height: size)
                    Image(systemName: state == .checked ? "checkmark" : "minus")
                        .font(.system(size: glyphSize, weight: .semibold))
                        .foregroundStyle(JingPalette.inkControlForeground(scheme))
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state == .locked || !isEnabled)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(state.accessibilityText)
        .accessibilityAddTraits(state == .checked ? .isSelected : [])
    }
}

/// Quiet 24×24 trailing row action (保护 / 访达 / 复制). Rows reserve its slot permanently and only
/// ink it in on hover or keyboard focus, so nothing shifts horizontally. The control itself always
/// stays enabled: Tab and assistive technology reach it without a pointer.
struct JingRowIconButton: View {
    let systemImage: String
    let label: String
    var activeTint: Color? = nil
    var visible: Bool = true
    var action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var foreground: Color {
        guard visible || hovering || focused else { return .clear }
        if let activeTint { return activeTint }
        return hovering && isEnabled ? JingPalette.inkPrimary(scheme) : JingPalette.inkTertiary(scheme)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(JingType.rowTitle)
                .foregroundStyle(foreground)
                .frame(width: 24, height: 24)
                .background(
                    Circle().fill(hovering && isEnabled ? JingPalette.rowHover(scheme) : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .opacity(isEnabled ? 1 : 0.4)
        .help(label)
        .accessibilityLabel(label)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
    }
}

/// One spoken element per file row: name and size, check state, path, and every row action.
private struct RowAccessibility: ViewModifier {
    let title: String
    let bytes: Int64?
    let path: String
    let state: CheckVisualState
    let isUserProtected: Bool
    let requiresAdmin: Bool
    let note: String?
    /// Nil when the row cannot be added to or removed from the 保护清单.
    let protectTitle: String?
    let onProtect: () -> Void

    private var spokenState: String {
        [
            state.accessibilityText,
            isUserProtected ? String(localized: "已加入保护清单") : nil,
            requiresAdmin ? String(localized: "需管理员权限") : nil,
            note
        ].compactMap { $0 }.joined(separator: String(localized: "，"))
    }

    func body(content: Content) -> some View {
        content
            .accessibilityLabel("\(title)，\(JingFormat.bytes(bytes))")
            .accessibilityValue(spokenState)
            .accessibilityHint(JingFormat.prettyPath(path))
            .accessibilityAddTraits(state == .checked ? .isSelected : [])
            .accessibilityActions {
                Button(String(localized: "在访达中显示")) { revealPathInFinder(path) }
                Button(String(localized: "复制路径")) { copyTextToPasteboard(path) }
                if let protectTitle {
                    Button(protectTitle) { onProtect() }
                }
            }
    }
}

private struct CapsuleSearchField: View {
    let placeholder: String
    @Binding var text: String
    var focusBinding: FocusState<Bool>.Binding
    var minWidth: CGFloat? = nil
    /// When set, Escape and the trailing ✕ (once the field is empty) collapse the field instead of only clearing it.
    var onEscape: (() -> Void)? = nil
    var autoFocus: Bool = false

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(JingType.caption)
                .foregroundStyle(JingPalette.inkTertiary(scheme))

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(JingType.secondary)
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .focused(focusBinding)
                .frame(minWidth: minWidth)
                .onExitCommand {
                    if let onEscape {
                        onEscape()
                    } else {
                        text = ""
                    }
                }

            if !text.isEmpty || onEscape != nil {
                Button {
                    if !text.isEmpty {
                        text = ""
                        focusBinding.wrappedValue = true
                    } else {
                        onEscape?()
                    }
                } label: {
                    Image(systemName: text.isEmpty ? "xmark" : "xmark.circle.fill")
                        .font(.system(size: text.isEmpty ? 9.5 : 11.5, weight: text.isEmpty ? .medium : .regular))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(text.isEmpty ? String(localized: "收起筛选") : String(localized: "清空"))
                .accessibilityLabel(text.isEmpty ? String(localized: "收起筛选") : String(localized: "清空搜索"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            Capsule()
                .fill(focusBinding.wrappedValue
                    ? (scheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.86))
                    : JingPalette.pillFill(scheme))
                .overlay(
                    Capsule()
                        .strokeBorder(
                            focusBinding.wrappedValue
                                ? JingPalette.inkFocusBorder(scheme)
                                : JingPalette.pillBorder(scheme),
                            lineWidth: 1
                        )
                )
        )
        .onAppear {
            guard autoFocus else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(35))
                focusBinding.wrappedValue = true
            }
        }
    }
}

// MARK: - Clean Workspace View

struct CleanWorkspaceView: View {
    let model: JingModel
    let permissions: PermissionCompanionController
    @Binding var searchText: String
    @Binding var filter: CleanRowFilter
    @Binding var expandedGroups: Set<JingGroup>
    let onRequestApply: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var searchExpanded = false
    @State private var manualStorageExpanded = false

    private var uniqueCleanRows: [JingRow] {
        model.cleanIndex.uniqueRows
    }

    private var overview: CleanScanOverview {
        model.cleanIndex.overview
    }

    /// Everything the detail stage derives from the scan, selection and filter.
    private struct Derived {
        let summary: JingSelectionSummary
        let sections: [CleanGroupSection]
        let blockingApps: [String]
    }

    private struct DerivedKey: Equatable {
        let rows: [JingRow]
        let selected: Set<String>
        let filter: CleanRowFilter
        let query: String
    }

    @State private var derivedMemo = RenderMemo<DerivedKey, Derived>()

    private var derived: Derived {
        let key = DerivedKey(rows: uniqueCleanRows, selected: model.selected, filter: filter, query: trimmedQuery)
        return derivedMemo.value(for: key) {
            Derived(
                summary: JingFormat.cleanSelectionSummary(rows: key.rows, selected: key.selected),
                sections: filteredSections(selected: key.selected, query: key.query),
                blockingApps: model.runningBlockingApps
            )
        }
    }

    var body: some View {
        if !model.cleanScanned && model.busy {
            scanningStage
        } else if !model.cleanScanned {
            idleStage
        } else if overview.reclaimableCount == 0 && overview.runningLockedCount == 0 {
            spotlessStage
        } else {
            detailWorkspace
        }
    }

    // MARK: Scan Completeness

    private static var scanAreas: [(issue: CleanScanIssue, name: String)] { [
        (.projectScan, String(localized: "项目构建产物")),
        (.appInventory, String(localized: "应用清单")),
        (.processState, String(localized: "运行中的应用")),
        (.unreadable, String(localized: "部分无权访问的目录")),
        (.whitelist, String(localized: "保护清单规则"))
    ] }

    /// Unreadable folders are already explained by the permission line while Full Disk Access is off.
    private var incompleteAreas: [String] {
        Self.scanAreas
            .filter { model.cleanScanIssues.contains($0.issue) }
            .filter { $0.issue != .unreadable || permissions.fullDiskAccessGranted }
            .map { $0.name }
    }

    private var scanIncomplete: Bool {
        !permissions.fullDiskAccessGranted || !model.cleanScanIssues.isEmpty
    }

    @ViewBuilder
    private func scanCompletenessLines(offersRescan: Bool) -> some View {
        let areas = incompleteAreas
        if !permissions.fullDiskAccessGranted {
            scanCompletenessLine(String(localized: "未开启完全磁盘访问，结果不完整")) {
                JingCapsuleButton(String(localized: "开启权限"), scale: .small) {
                    model.openPermissions(.fullDiskAccess)
                }
            }
        }
        if !areas.isEmpty {
            let areaNames = JingFormat.list(areas)
            scanCompletenessLine(String(localized: "\(areaNames)未能完整读取，结果不完整")) {
                if offersRescan {
                    JingCapsuleButton(String(localized: "重新扫描"), scale: .small, disabled: model.busy) {
                        model.scanClean()
                    }
                }
            }
        }
    }

    private func scanCompletenessLine<Action: View>(
        _ text: String,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .font(JingType.secondary)
                .foregroundStyle(JingPalette.amberText(scheme))
                .accessibilityHidden(true)
            Text(text)
                .font(JingType.secondary)
                .foregroundStyle(JingPalette.amberText(scheme))
                .lineLimit(2)
            action()
        }
    }

    // MARK: Idle Stage

    private var idleStage: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 20)

            KaresansuiCleanHeroView(phase: .idle)
                .frame(width: 280, height: 168)

            HStack(spacing: 6) {
                Text(String(localized: "拂去缓存与陈旧日志，留白磁盘空间"))
                    .font(JingType.groupTitle.weight(.regular))
                    .tracking(0.3)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.86))
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)

                ZenBrushCitationButton(
                    permissions.fullDiskAccessGranted
                        ? String(localized: "扫描只读取缓存、日志、孤立残留与废纸篓，不改动文件；默认预选可重建项，确认后才会删除。")
                        : String(localized: "扫描只读取缓存、日志、孤立残留与废纸篓，不改动文件；默认预选可重建项，确认后才会删除。当前未开启完全磁盘访问，部分受保护的容器缓存会被跳过。")
                )
            }
            .zIndex(30)

            Text(String(localized: "清理会直接删除文件，不经过废纸篓，无法撤销"))
                .font(JingType.secondary)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)

            JingCapsuleButton(String(localized: "开始扫描"), scale: .large, prominent: true) {
                model.scanClean()
            }
            .keyboardShortcut(.return, modifiers: [])
            .padding(.top, 4)

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Scanning Stage

    private var scanningStage: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 20)

            KaresansuiCleanHeroView(phase: .scanning)
                .frame(width: 280, height: 168)

            Text(model.progress == .idle ? String(localized: "正在轻扫缓存与旧日志…") : model.progress.text)
                .font(JingType.sectionTitle.weight(.regular))
                .tracking(0.2)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 420)

            ZenInkSweepIndicator(width: 196)
                .padding(.vertical, 2)

            if !model.writing {
                JingCapsuleButton(String(localized: "取消扫描")) {
                    model.cancel()
                }
                .keyboardShortcut(.cancelAction)
                .padding(.top, 4)
            }

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Spotless Stage

    private var spotlessStage: some View {
        let manualItems = model.manualStorageItems
        return ScrollView {
            VStack(spacing: 14) {
                Spacer(minLength: manualItems.isEmpty ? 96 : 32)

                KaresansuiCleanHeroView(phase: scanIncomplete ? .idle : .spotless)
                    .frame(width: 280, height: 168)

                HStack(spacing: 6) {
                    Text(
                        scanIncomplete
                            ? String(localized: "已扫描的范围内未发现可清理项目")
                            : String(localized: "当前洁净无尘，无需清理")
                    )
                        .font(JingType.groupTitle.weight(.regular))
                        .tracking(0.3)
                        .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.86))
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)

                    ZenBrushCitationButton(
                        {
                            if scanIncomplete {
                                return overview.blockedCount > 0
                                    ? String(localized: "未发现可清理的缓存与日志残留，另有 \(overview.blockedCount) 项核心资料处于只读保护。本次扫描未覆盖全部范围，不代表没有其他可清理内容。")
                                    : String(localized: "未发现可清理的缓存与日志残留。本次扫描未覆盖全部范围，不代表没有其他可清理内容。")
                            }
                            return overview.blockedCount > 0
                                ? String(localized: "未发现可清理的缓存与日志残留，另有 \(overview.blockedCount) 项核心资料处于只读保护。")
                                : String(localized: "未发现可清理的缓存与日志残留。")
                        }()
                    )
                }
                .zIndex(30)

                scanCompletenessLines(offersRescan: false)

                if model.busy && !model.writing {
                    HStack(spacing: 10) {
                        ZenInkRippleSpinner(size: 14)
                        Text(model.progress == .idle ? String(localized: "正在扫描系统数据…") : model.progress.text)
                            .font(JingType.rowTitle)
                            .foregroundStyle(JingPalette.inkSecondary(scheme))
                            .lineLimit(2)
                            .minimumScaleFactor(0.9)
                        JingCapsuleButton(String(localized: "取消"), scale: .small) {
                            model.cancel()
                        }
                    }
                    .padding(.top, 4)
                } else {
                    HStack(spacing: 10) {
                        JingCapsuleButton(String(localized: "重新扫描"), disabled: model.busy) {
                            model.scanClean()
                        }

                        if !model.systemCleanScanned {
                            JingCapsuleButton(String(localized: "扫描系统数据"), disabled: model.busy) {
                                model.scanCleanSystem()
                            }
                            .help(String(localized: "按需扫描系统级缓存与日志，需管理员授权"))
                        }
                    }
                    .padding(.top, 4)
                }

                if !manualItems.isEmpty {
                    manualStorageTray(manualItems)
                        .frame(maxWidth: 880)
                        .padding(.top, 20)
                }

                Spacer(minLength: 24)
            }
            .padding(.horizontal, 36)
            .padding(.bottom, 52)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Clean Detail Workspace (Direct Entry)

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func filteredSections(selected: Set<String>, query: String) -> [CleanGroupSection] {
        guard filter != .all || !query.isEmpty else {
            return model.cleanIndex.sections.map { $0.section(selected: selected) }
        }
        let matching = uniqueCleanRows.filter { row in
            switch filter {
            case .all: break
            case .recommended:
                if row.blocked || !row.recommended { return false }
            case .selected:
                if row.blocked || !selected.contains(row.path) { return false }
            case .blocked:
                if !row.blocked { return false }
            }
            guard !query.isEmpty else { return true }
            let groupName = row.group.title
            return row.title.localizedCaseInsensitiveContains(query)
                || JingFormat.friendlyCleanTitle(for: row).localizedCaseInsensitiveContains(query)
                || row.path.localizedCaseInsensitiveContains(query)
                || groupName.localizedCaseInsensitiveContains(query)
                || JingFormat.reasonTitle(row.reason).localizedCaseInsensitiveContains(query)
        }
        return CleanSectionBase.build(from: matching).map { $0.section(selected: selected) }
    }

    private var filteredManualStorageItems: [ManualStorageItem] {
        guard filter == .all else { return [] }
        let query = trimmedQuery
        if query.isEmpty || String(localized: "手动管理").localizedCaseInsensitiveContains(query) {
            return model.manualStorageItems
        }
        return model.manualStorageItems.filter { item in
            item.title.localizedCaseInsensitiveContains(query)
                || item.guidance.localizedCaseInsensitiveContains(query)
                || item.path.localizedCaseInsensitiveContains(query)
        }
    }

    private var showsSystemDataRow: Bool {
        guard model.cleanScanned && !model.systemCleanScanned else { return false }
        guard filter == .all else { return false }
        let query = trimmedQuery
        if query.isEmpty { return true }
        return String(localized: "系统数据").localizedCaseInsensitiveContains(query)
            || String(localized: "系统缓存、诊断日志与更新残留，按需授权后扫描").localizedCaseInsensitiveContains(query)
            || "system".localizedCaseInsensitiveContains(query)
            || "/library".localizedCaseInsensitiveContains(query)
    }

    private var detailWorkspace: some View {
        let derived = self.derived
        let sections = derived.sections
        let manualItems = filteredManualStorageItems
        let autoExpandAll = filter != .all || !trimmedQuery.isEmpty

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    cleanDetailHeader(derived)

                    if sections.isEmpty && !showsSystemDataRow && manualItems.isEmpty {
                        ZenTray(cornerRadius: 14) {
                            VStack(spacing: 12) {
                                Text(String(localized: "没有匹配的项目"))
                                    .font(JingType.body)
                                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                                JingCapsuleButton(String(localized: "清除筛选"), scale: .small) {
                                    filter = .all
                                    searchText = ""
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                            .padding(.horizontal, 20)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            if !sections.isEmpty {
                                HStack(spacing: 0) {
                                    Spacer()
                                    JingQuietTextButton(String(localized: "全选"), subdued: true, disabled: model.busy) { model.selectAllClean() }
                                    footerDot
                                    JingQuietTextButton(String(localized: "全不选"), subdued: true, disabled: model.busy || derived.summary.isEmpty) { model.deselectAllClean() }
                                    footerDot
                                    JingQuietTextButton(String(localized: "推荐"), subdued: true, disabled: model.busy) { model.selectOnlyRecommendedClean() }
                                }
                                .padding(.horizontal, 4)
                            }

                            LazyVStack(spacing: 12) {
                                ForEach(sections) { section in
                                    let isExpanded = autoExpandAll || expandedGroups.contains(section.id)
                                    CleanGroupTray(
                                        section: section,
                                        expanded: isExpanded,
                                        selectedPaths: model.selected,
                                        busy: model.busy,
                                        isUserProtected: { model.isProtectedByUser($0) },
                                        onToggleExpand: {
                                            // Large groups toggle instantly; animating hundreds of row insertions stalls layout.
                                            runAnimated(.easeInOut(duration: 0.2), reduceMotion: reduceMotion || section.rows.count > 40) {
                                                if expandedGroups.contains(section.id) {
                                                    expandedGroups.remove(section.id)
                                                } else {
                                                    expandedGroups.insert(section.id)
                                                }
                                            }
                                        },
                                        onToggleGroupSelect: {
                                            toggleCleanSection(section)
                                        },
                                        onToggleRow: { row in
                                            model.toggle(row)
                                        },
                                        onProtectRow: { row in
                                            model.protect(row)
                                        }
                                    )
                                }

                                if showsSystemDataRow {
                                    systemDataTrayRow
                                }

                                if !manualItems.isEmpty {
                                    manualStorageTray(manualItems)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: 880, alignment: .leading)
                .padding(.horizontal, 36)
                .padding(.top, 18)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            cleanStickyFooter(derived.summary)
        }
        .padding(.top, 16)
        .onReceive(NotificationCenter.default.publisher(for: .jingTriggerSearch)) { _ in
            runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                searchExpanded = true
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(35))
                searchFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .jingTriggerRescan)) { _ in
            guard !model.busy else { return }
            model.scanClean()
        }
    }

    // MARK: Header (headline · one quiet meta line · collapsible search + rescan)

    private func cleanMetaLine(_ derived: Derived) -> String {
        let selectedBytes = derived.summary.knownBytes
        var parts: [String] = []
        if selectedBytes > 0 {
            parts.append(String(localized: "已选 \(JingFormat.bytes(selectedBytes))"))
            if let available = model.availableDiskBytes {
                parts.append(String(localized: "清理后可用 \(JingFormat.bytes(available + selectedBytes))"))
            }
            parts.append(String(localized: "确认后直接删除"))
        } else {
            parts.append(String(localized: "勾选所需项目后清理"))
            if let available = model.availableDiskBytes {
                parts.append(String(localized: "当前磁盘可用 \(JingFormat.bytes(available))"))
            }
        }
        let apps = derived.blockingApps
        if !apps.isEmpty {
            let names = JingFormat.list(apps.prefix(3).map(JingFormat.blockingAppTitle))
            parts.append(apps.count <= 3 ? String(localized: "\(names) 占用缓存") : String(localized: "\(names) 等 \(apps.count) 个应用占用缓存"))
        }
        return parts.joined(separator: " · ")
    }

    private func cleanDetailHeader(_ derived: Derived) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            cleanHeadlineRow(derived)
            scanCompletenessLines(offersRescan: true)
        }
    }

    private func cleanHeadlineRow(_ derived: Derived) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "可清理 \(JingFormat.bytes(overview.reclaimableBytes))"))
                    .font(JingType.display)
                    .foregroundStyle(JingPalette.inkPrimary(scheme))
                    .monospacedDigit()
                    .accessibilityAddTraits(.isHeader)

                Text(cleanMetaLine(derived))
                    .font(JingType.rowTitle)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                if searchExpanded || !searchText.isEmpty {
                    CapsuleSearchField(
                        placeholder: String(localized: "筛选名称或路径…"),
                        text: $searchText,
                        focusBinding: $searchFocused,
                        onEscape: { collapseSearch() },
                        autoFocus: searchExpanded && searchText.isEmpty
                    )
                    .frame(width: 220)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    JingCircleIconButton(systemImage: "magnifyingglass", label: String(localized: "筛选 (⌘F)"), size: 28) {
                        runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                            searchExpanded = true
                        }
                    }
                    .transition(.opacity)
                }

                JingCircleIconButton(systemImage: "arrow.clockwise", label: String(localized: "重新扫描 (⌘R)"), size: 28) {
                    model.scanClean()
                }
                .disabled(model.busy)
            }
        }
        .onChange(of: searchFocused) { _, focused in
            if !focused && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                collapseSearch()
            }
        }
    }

    private func collapseSearch() {
        runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
            searchText = ""
            searchFocused = false
            searchExpanded = false
        }
    }

    // MARK: System Data (unscanned) — sits in the group list as a sibling tray

    private func manualStorageTray(_ items: [ManualStorageItem]) -> some View {
        let searching = !trimmedQuery.isEmpty
        let expanded = searching || manualStorageExpanded
        let totalManualBytes = items.reduce(Int64.zero) { $0 + $1.bytes }
        let hasPartial = items.contains(where: \.isPartial)

        return ZenTray(padding: 0, cornerRadius: 14) {
            VStack(spacing: 0) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        manualStorageExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "tray")
                            .font(.system(size: 14))
                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                            .frame(width: 18, height: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(String(localized: "手动管理"))
                                .font(JingType.groupTitle)
                                .foregroundStyle(JingPalette.inkPrimary(scheme))
                            Text(String(localized: "仅统计大体积空间占用，Jing 不会自动清理，可直达访达或系统设置处理"))
                                .font(JingType.secondary)
                                .foregroundStyle(JingPalette.inkTertiary(scheme))
                                .lineLimit(2)
                                .minimumScaleFactor(0.9)
                        }
                        Spacer(minLength: 8)
                        Text(JingFormat.bytes(totalManualBytes) + (hasPartial ? "+" : ""))
                            .font(JingType.secondary)
                            .monospacedDigit()
                            .foregroundStyle(JingPalette.inkSecondary(scheme))
                            .fixedSize()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 14)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 15)
                    .frame(minHeight: 62)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(searching)
                .accessibilityLabel(hasPartial
                    ? String(localized: "手动管理，仅展示，共 \(JingFormat.bytes(totalManualBytes))以上")
                    : String(localized: "手动管理，仅展示，共 \(JingFormat.bytes(totalManualBytes))"))
                .accessibilityValue(expanded ? String(localized: "已展开") : String(localized: "已收起"))

                if expanded {
                    LazyVStack(spacing: 2) {
                        ForEach(items) { item in
                            ManualStorageRow(model: model, item: item)
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                }
            }
        }
    }

    private var systemDataTrayRow: some View {
        ZenTray(padding: 0, cornerRadius: 14) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                    .frame(width: 22, height: 22)

                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "系统数据"))
                        .font(JingType.groupTitle)
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                    Text(String(localized: "系统缓存、诊断日志与更新残留，按需授权后扫描"))
                        .font(JingType.secondary)
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)
                }

                Spacer(minLength: 8)

                if model.busy && !model.writing {
                    HStack(spacing: 8) {
                        ZenInkRippleSpinner(size: 14)
                        Text(String(localized: "正在扫描…"))
                            .font(JingType.secondary)
                            .foregroundStyle(JingPalette.inkSecondary(scheme))
                        JingCapsuleButton(String(localized: "取消"), scale: .small) {
                            model.cancel()
                        }
                    }
                } else {
                    JingCapsuleButton(String(localized: "扫描系统数据"), scale: .small, disabled: model.busy) {
                        model.scanCleanSystem()
                    }
                    .help(String(localized: "需管理员授权，仅在扫描与清理时临时请求"))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .frame(minHeight: 62)
        }
    }

    // MARK: Sticky Footer

    private func cleanApplyButtonTitle(_ summary: JingSelectionSummary) -> String {
        if summary.isEmpty {
            return String(localized: "永久删除")
        }
        if summary.knownBytes == 0 && summary.unknownCount > 0 {
            return String(localized: "永久删除（\(summary.count) 项）")
        }
        return String(localized: "永久删除 \(JingFormat.bytes(summary.knownBytes))")
    }

    private var footerDot: some View {
        Text("·")
            .font(JingType.secondary)
            .foregroundStyle(JingPalette.inkTertiary(scheme).opacity(0.7))
            .accessibilityHidden(true)
    }

    private func cleanStickyFooter(_ summary: JingSelectionSummary) -> some View {
        HStack(spacing: 14) {
            if !summary.isEmpty {
                Text(String(localized: "已选 \(summary.count) 项"))
                    .font(JingType.secondary)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
            }

            Spacer(minLength: 12)

            JingDestructiveHoverButton(
                cleanApplyButtonTitle(summary),
                scale: .large,
                prominent: true,
                disabled: summary.isEmpty || model.busy
            ) {
                onRequestApply()
            }
        }
        .padding(.leading, 236)
        .padding(.trailing, 28)
        .frame(minHeight: 60)
        .background(JingPalette.actionBarFill(scheme))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(JingTheme.settingsHairline(scheme))
                .frame(height: 0.5)
        }
    }

    private func toggleCleanSection(_ section: CleanGroupSection) {
        guard !model.busy else { return }
        let candidates = section.policy == .recommended
            ? JingFormat.safeRecommendedBatch(section.rows)
            : JingFormat.safeSelectableBatch(section.rows)
        let candidatePaths = Set(candidates.map(\.path))
        let currentlySelected = Set(section.rows.filter { model.selected.contains($0.path) }.map(\.path))

        var next = model.selected
        if !candidatePaths.isEmpty && candidatePaths.isSubset(of: currentlySelected) {
            next.subtract(currentlySelected)
        } else if candidatePaths.isEmpty && !currentlySelected.isEmpty {
            next.subtract(currentlySelected)
        } else {
            next.formUnion(candidatePaths)
        }
        model.setChoicesForPage(.clean, next)
    }
}

// MARK: - Clean Group Tray (L1)

private struct CleanGroupTray: View {
    let section: CleanGroupSection
    let expanded: Bool
    let selectedPaths: Set<String>
    let busy: Bool
    let isUserProtected: (JingRow) -> Bool
    let onToggleExpand: () -> Void
    let onToggleGroupSelect: () -> Void
    let onToggleRow: (JingRow) -> Void
    let onProtectRow: (JingRow) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var headerHover = false

    private var groupCheckState: CheckVisualState {
        if section.selectableCount == 0 { return .locked }
        if section.selectedCount == 0 { return .unchecked }
        if section.selectedCount >= section.selectableCount { return .checked }
        return .mixed
    }

    private var accessibilitySummary: String {
        if section.policy == .blocked {
            return String(localized: "\(section.title)，仅展示，共 \(JingFormat.bytes(section.totalBytes))")
        }
        return String(localized: "\(section.title)，已选 \(JingFormat.bytes(section.selectedBytes))，共 \(JingFormat.bytes(section.totalBytes))")
    }

    @ViewBuilder
    private var trailingSize: some View {
        if section.policy == .blocked {
            Text(section.rows.contains(where: \.isRunningLocked) ? "0 B / \(JingFormat.bytes(section.totalBytes))" : String(localized: "仅展示"))
                .font(JingType.body)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
                .monospacedDigit()
        } else if section.totalBytes > 0 && section.selectedBytes == section.totalBytes {
            Text(JingFormat.bytes(section.totalBytes))
                .font(JingType.body.weight(.medium))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .monospacedDigit()
        } else if section.selectedBytes > 0 {
            Text("\(JingFormat.bytes(section.selectedBytes)) / \(JingFormat.bytes(section.totalBytes))")
                .font(JingType.body.weight(.medium))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .monospacedDigit()
        } else {
            Text("0 B / \(JingFormat.bytes(section.totalBytes))")
                .font(JingType.body)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
                .monospacedDigit()
        }
    }

    var body: some View {
        ZenTray(padding: 0, cornerRadius: 14) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    JingCheckButton(
                        state: groupCheckState,
                        accessibilityTitle: String(localized: "选择分组 \(section.title)")
                    ) {
                        onToggleGroupSelect()
                    }
                    .disabled(busy || section.selectableCount == 0)

                    Button(action: onToggleExpand) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(section.title)
                                        .font(JingType.groupTitle)
                                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                                        .lineLimit(2)
                                        .minimumScaleFactor(0.9)

                                    if section.policy == .blocked {
                                        Text(String(localized: "只读"))
                                            .font(JingType.micro)
                                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                                    }
                                }

                                Text(section.subtitle)
                                    .font(JingType.secondary)
                                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                                    .lineLimit(2)
                                    .minimumScaleFactor(0.9)
                            }

                            Spacer(minLength: 8)

                            trailingSize
                                .fixedSize()

                            Image(systemName: "chevron.right")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(JingPalette.inkTertiary(scheme))
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                                .frame(width: 14)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(accessibilitySummary)
                    .accessibilityValue(expanded ? String(localized: "已展开") : String(localized: "已收起"))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 15)
                .frame(minHeight: 62)
                .background(headerHover ? JingPalette.rowHover(scheme).opacity(0.6) : Color.clear)
                .onHover { headerHover = $0 }

                if expanded {
                    LazyVStack(spacing: 2) {
                        ForEach(section.rows) { row in
                            CleanItemRowView(
                                row: row,
                                isSelected: selectedPaths.contains(row.path),
                                busy: busy,
                                isUserProtected: isUserProtected(row),
                                onToggle: { onToggleRow(row) },
                                onProtect: { onProtectRow(row) }
                            )
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                }
            }
        }
    }
}

private struct ManualStorageRow: View {
    let model: JingModel
    let item: ManualStorageItem
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    @State private var exists = true

    private var actionTitle: String {
        switch item.action {
        case .revealInFinder: String(localized: "在访达显示")
        case .openICloudSettings: String(localized: "iCloud 设置")
        case .openUsersSettings: String(localized: "用户设置")
        case .openStorageSettings: String(localized: "储存空间")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(JingPalette.inkPrimary(scheme).opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.path)
                Text(item.isPartial ? String(localized: "\(item.guidance)（目录较大，当前为下限估算）") : item.guidance)
                    .font(.system(size: 11))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
                    .help(item.isPartial ? String(localized: "\(item.guidance)（目录较大，当前为下限估算）") : item.guidance)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(JingFormat.bytes(item.bytes) + (item.isPartial ? "+" : ""))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .fixedSize()
            HStack(spacing: 6) {
                if item.action != .revealInFinder && exists {
                    JingRowIconButton(systemImage: "folder", label: String(localized: "在访达中显示")) {
                        model.revealManualStorageInFinder(item)
                    }
                }
                JingCapsuleButton(actionTitle, scale: .small) {
                    model.performManualStorageAction(item)
                }
            }
            .frame(minWidth: 142, alignment: .trailing)
        }
        .padding(.leading, 46)
        .padding(.trailing, 18)
        .padding(.vertical, 8)
        .frame(minHeight: 46)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hovering ? JingPalette.rowHover(scheme) : Color.clear)
                .padding(.horizontal, 8)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button(String(localized: "在访达中显示")) { model.revealManualStorageInFinder(item) }
                .disabled(!exists)
            Button(String(localized: "复制路径")) { copyTextToPasteboard(item.path) }
        }
        .task(id: item.path) {
            exists = await !existingPaths(among: [item.path]).isEmpty
        }
    }
}

// MARK: - Clean Item Row (L2: lighter, smaller, two lines)

private struct CleanItemRowView: View {
    let row: JingRow
    let isSelected: Bool
    let busy: Bool
    let isUserProtected: Bool
    let onToggle: () -> Void
    let onProtect: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var canToggleProtect: Bool {
        !row.blocked || isUserProtected || row.reason == "userProtected"
    }

    private var isInstaller: Bool {
        row.group == .installers || row.reason == "installer"
    }

    private var blockedHint: (text: String, isWarning: Bool)? {
        JingFormat.blockedActionableHint(for: row, isUserProtected: isUserProtected)
    }

    @ViewBuilder
    private var microStatus: some View {
        if isUserProtected {
            Text(String(localized: "已加入保护清单"))
                .font(JingType.micro)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
        } else if !row.blocked && row.reason == "purge" {
            Text(String(localized: "项目产物"))
                .font(JingType.micro)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
        } else if !row.blocked && JingFormat.requiresAdmin(row) {
            Text(String(localized: "需管理员权限"))
                .font(JingType.micro)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
        } else if row.blocked {
            let status = JingFormat.blockedMicroStatus(for: row, isUserProtected: isUserProtected)
            Text(status.label)
                .font(JingType.micro)
                .foregroundStyle(status.isWarning ? JingPalette.amberText(scheme) : JingPalette.inkTertiary(scheme))
        }
    }

    private func rowText(title: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(JingType.rowTitle)
                    .foregroundStyle(
                        row.blocked
                            ? JingPalette.inkTertiary(scheme)
                            : JingPalette.inkPrimary(scheme).opacity(0.88)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !isInstaller {
                    microStatus
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            Text(JingFormat.prettyPath(row.path))
                .font(JingType.monoPath)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)

            if !isInstaller, let hint = blockedHint {
                Text(hint.text)
                    .font(JingType.micro)
                    .foregroundStyle(hint.isWarning ? JingPalette.amberText(scheme) : JingPalette.inkTertiary(scheme))
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    var body: some View {
        let title = JingFormat.friendlyCleanTitle(for: row)

        HStack(spacing: 12) {
            JingCheckButton(
                state: row.blocked ? .locked : (isSelected ? .checked : .unchecked),
                accessibilityTitle: title,
                size: 14.5
            ) {
                onToggle()
            }
            .disabled(busy || row.blocked)
            .accessibilityHidden(true)

            Group {
                if row.blocked {
                    rowText(title: title)
                        .accessibilityElement(children: .ignore)
                } else {
                    Button(action: onToggle) {
                        rowText(title: title)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
            .modifier(RowAccessibility(
                title: title,
                bytes: row.bytes,
                path: row.path,
                state: row.blocked ? .locked : (isSelected ? .checked : .unchecked),
                isUserProtected: isUserProtected,
                requiresAdmin: !row.blocked && JingFormat.requiresAdmin(row),
                note: blockedHint?.text,
                protectTitle: canToggleProtect && !busy ? JingFormat.protectActionTitle(isProtected: isUserProtected) : nil,
                onProtect: onProtect
            ))

            HStack(spacing: 6) {
                Text(JingFormat.bytes(row.bytes))
                    .font(JingType.secondary)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .frame(minWidth: 64, alignment: .trailing)
                    .accessibilityHidden(true)

                // Fixed-width icon slots: always laid out, only faded in, so nothing shifts on hover.
                HStack(spacing: 2) {
                    if canToggleProtect {
                        JingRowIconButton(
                            systemImage: isUserProtected ? "shield.fill" : "shield",
                            label: JingFormat.protectActionTitle(isProtected: isUserProtected),
                            activeTint: isUserProtected ? JingPalette.inkPrimary(scheme).opacity(0.76) : nil,
                            visible: hovering || isUserProtected
                        ) {
                            onProtect()
                        }
                        .disabled(busy)
                    } else {
                        Color.clear.frame(width: 24, height: 24)
                    }

                    JingRowIconButton(
                        systemImage: "folder",
                        label: String(localized: "在访达中显示"),
                        visible: hovering
                    ) {
                        revealPathInFinder(row.path)
                    }
                }
            }
        }
        .padding(.leading, 46)
        .padding(.trailing, 18)
        .padding(.vertical, 8)
        .frame(minHeight: 46)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hovering && !row.blocked ? JingPalette.rowHover(scheme) : Color.clear)
                .padding(.horizontal, 8)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        .contextMenu {
            Button(String(localized: "在访达中显示")) {
                revealPathInFinder(row.path)
            }
            Button(String(localized: "复制路径")) {
                copyTextToPasteboard(row.path)
            }
            if canToggleProtect {
                Divider()
                Button(JingFormat.protectActionTitle(isProtected: isUserProtected)) {
                    onProtect()
                }
                .disabled(busy)
            }
        }
    }
}

// MARK: - Quiet Row Actions

/// Borderless text action (e.g. 全选), ink-toned with a soft hover wash.
struct JingQuietTextButton: View {
    private let title: String
    private let subdued: Bool
    private let disabled: Bool
    private let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    init(_ title: String, subdued: Bool = false, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.subdued = subdued
        self.disabled = disabled
        self.action = action
    }

    private var restingColor: Color {
        subdued ? JingPalette.inkTertiary(scheme) : JingPalette.inkSecondary(scheme)
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(JingType.secondary)
                .foregroundStyle(hovered && !disabled ? JingPalette.inkPrimary(scheme) : restingColor)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, subdued ? 6 : 8)
                .frame(minHeight: 22)
                .background(Capsule().fill(hovered && !disabled && !subdued ? JingPalette.rowHover(scheme) : Color.clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1.0)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
    }
}

/// Low-frequency "show in Finder" affordance; stays invisible until its owner is hovered.
struct JingRevealButton: View {
    let path: String
    let visible: Bool
    var label: String = String(localized: "在访达中显示")

    var body: some View {
        JingRowIconButton(systemImage: "folder", label: label, visible: visible) {
            revealPathInFinder(path)
        }
    }
}

// MARK: - Uninstall Workspace View

struct UninstallWorkspaceView: View {
    let model: JingModel
    @Binding var showingDetail: Bool
    @Binding var selectedAppPath: String?
    @Binding var searchText: String
    @Binding var sortField: UninstallSortField
    @Binding var modeByApp: [String: UninstallMode]
    let onRequestApply: () -> Void

    private struct PendingAppDrop: Equatable {
        let path: String
        let resolvedPath: String
        let bundleID: String?
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var isDropTargeted = false
    @State private var pendingAppDrop: PendingAppDrop?

    /// Filtered and sorted app lists plus one total per app, shared by the list and the detail pane.
    private struct AppLists {
        let installed: [JingAppInfo]
        let trash: [JingAppInfo]
        let bytes: [String: Int64]
    }

    private struct AppListsKey: Equatable {
        let apps: [JingAppInfo]
        let trashApps: [JingAppInfo]
        let details: [String: [JingRow]]
        let query: String
        let sortField: UninstallSortField
    }

    @State private var appListsMemo = RenderMemo<AppListsKey, AppLists>()

    private var appLists: AppLists {
        let key = AppListsKey(
            apps: model.apps,
            trashApps: model.trashApps,
            details: model.details,
            query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
            sortField: sortField
        )
        return appListsMemo.value(for: key) { Self.buildAppLists(key) }
    }

    private static func buildAppLists(_ key: AppListsKey) -> AppLists {
        var bytes: [String: Int64] = [:]
        for app in key.apps + key.trashApps {
            bytes[app.path] = totalBytes(for: app, rows: key.details[app.path] ?? [])
        }
        func matches(_ app: JingAppInfo) -> Bool {
            key.query.isEmpty
                || app.name.localizedCaseInsensitiveContains(key.query)
                || app.bundleID.localizedCaseInsensitiveContains(key.query)
                || app.path.localizedCaseInsensitiveContains(key.query)
        }
        let installed = key.apps.filter(matches).sorted { lhs, rhs in
            if key.sortField == .size {
                let lb = bytes[lhs.path] ?? 0
                let rb = bytes[rhs.path] ?? 0
                if lb != rb { return lb > rb }
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return AppLists(installed: installed, trash: key.trashApps.filter(matches), bytes: bytes)
    }

    /// Row partition and selection totals for the active app, shared by the detail pane and the footer.
    private struct SelectionDigest {
        let appRows: [JingRow]
        let remnantRows: [JingRow]
        let personalRows: [JingRow]
        let restrictedRows: [JingRow]
        let selectedCount: Int
        let selectedBytes: Int64
        let unselectedPersonalCount: Int
        let hasAppSelected: Bool
        let hasRemnantSelected: Bool
        let hasPersonalSelected: Bool
    }

    private struct SelectionKey: Equatable {
        let appPath: String
        let rows: [JingRow]
        let selected: Set<String>
    }

    @State private var selectionMemo = RenderMemo<SelectionKey, SelectionDigest>()

    private func selectionDigest(for app: JingAppInfo) -> SelectionDigest {
        let key = SelectionKey(appPath: app.path, rows: model.details[app.path] ?? [], selected: model.selected)
        // Protection changes always rebuild the rows, so `rows` also covers `isProtectedByUser`.
        return selectionMemo.value(for: key) {
            var appRows: [JingRow] = []
            var remnantRows: [JingRow] = []
            var personalRows: [JingRow] = []
            var restrictedRows: [JingRow] = []
            for row in key.rows {
                if row.path == key.appPath || row.group == .app {
                    appRows.append(row)
                } else if isUninstallPersonalRow(row, appPath: key.appPath) {
                    personalRows.append(row)
                } else if !row.blocked || model.isProtectedByUser(row) {
                    remnantRows.append(row)
                } else {
                    restrictedRows.append(row)
                }
            }
            func isSelected(_ row: JingRow) -> Bool {
                !row.blocked && key.selected.contains(row.path)
            }
            let selectedRows = key.rows.filter(isSelected)
            let uncovered = JingFormat.filterUncoveredPaths(Set(selectedRows.map(\.path)))
            return SelectionDigest(
                appRows: appRows,
                remnantRows: remnantRows,
                personalRows: personalRows,
                restrictedRows: restrictedRows,
                selectedCount: uncovered.count,
                selectedBytes: selectedRows
                    .filter { uncovered.contains($0.path) }
                    .compactMap(\.bytes)
                    .reduce(0, +),
                unselectedPersonalCount: personalRows.filter { !$0.blocked && !isSelected($0) }.count,
                hasAppSelected: appRows.contains(where: isSelected),
                hasRemnantSelected: remnantRows.contains(where: isSelected),
                hasPersonalSelected: personalRows.contains(where: isSelected)
            )
        }
    }

    private func resolveActiveApp(trash: [JingAppInfo], installed: [JingAppInfo]) -> JingAppInfo? {
        if let path = selectedAppPath {
            if let trashed = model.trashApps.first(where: { $0.path == path }) { return trashed }
            if let installed = model.apps.first(where: { $0.path == path }) { return installed }
        }
        return trash.first ?? installed.first ?? model.trashApps.first ?? model.apps.first
    }

    private enum Stage { case sanctuary, loading, detail }

    private var stage: Stage {
        guard showingDetail else { return .sanctuary }
        if !model.apps.isEmpty || !model.trashApps.isEmpty { return .detail }
        return model.appListLoading ? .loading : .sanctuary
    }

    var body: some View {
        ZStack {
            switch stage {
            case .loading: loadingStage.transition(.opacity)
            case .sanctuary: sanctuaryView.transition(.opacity)
            case .detail: splitMasterDetailView.transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: stage)
        .onChange(of: model.appListGeneration) { resolvePendingDrop() }
        .onChange(of: model.appListLoading) { resolvePendingDrop() }
        .onChange(of: model.appListRefreshing) { resolvePendingDrop() }
        .onChange(of: model.writing) { _, writing in
            if writing { pendingAppDrop = nil }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            model.refreshRunningApps()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            model.refreshRunningState()
        }
    }

    private func resolvePendingDrop() {
        guard !model.writing, let drop = pendingAppDrop else { return }
        if let match = resolveDroppedApp(path: drop.path, resolvedPath: drop.resolvedPath, bundleID: drop.bundleID) {
            pendingAppDrop = nil
            showingDetail = true
            selectApp(match.app, inTrash: match.inTrash)
        } else if !model.appListLoading && !model.appListRefreshing {
            pendingAppDrop = nil
            model.message = JingBannerMessage(String(localized: "未能匹配拖入的应用（仅支持已安装应用目录或废纸篓中的唯一应用）。"))
        }
    }

    private var loadingStage: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 20)
            SingingBowlUninstallHeroView(hasTrashedAlert: !model.trashApps.isEmpty, isLoading: true)
            Text(String(localized: "正在读取已安装应用…"))
                .font(JingType.sectionTitle.weight(.regular))
                .tracking(0.2)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
            ZenInkSweepIndicator(width: 196)
                .padding(.vertical, 2)
            JingCapsuleButton(String(localized: "取消")) {
                pendingAppDrop = nil
                showingDetail = false
                model.cancelAppList()
            }
            .keyboardShortcut(.cancelAction)
            .padding(.top, 4)
            Spacer(minLength: 24)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Empty / Sanctuary Stage

    private var sanctuaryView: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 20)

            SingingBowlUninstallHeroView(hasTrashedAlert: !model.trashApps.isEmpty)
                .frame(width: 280, height: 168)

            HStack(spacing: 6) {
                Text(String(localized: "连同散落缓存与容器残留，将应用归入废纸篓"))
                    .font(JingType.groupTitle.weight(.regular))
                    .tracking(0.3)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.86))
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)

                ZenBrushCitationButton(String(localized: "按应用本体、关联残留与个人资料分别列出。应用自身标识的资料默认勾选，其他个人资料默认不选、保留原位；应用移入废纸篓后，会自动提示它留下的残留。"))
            }
            .zIndex(30)

            JingCapsuleButton(String(localized: "扫描应用"), scale: .large, prominent: true, disabled: model.writing) {
                showingDetail = true
                if model.apps.isEmpty { model.loadApps() }
            }
            .padding(.top, 4)

            if let firstTrash = model.trashApps.first {
                Button {
                    showingDetail = true
                    selectApp(firstTrash, inTrash: true)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(JingPalette.amberAccent(scheme))
                            .frame(width: 6, height: 6)
                        Text(String(localized: "刚移入废纸篓：\(firstTrash.name) · 有残留可清理"))
                            .font(JingType.secondary)
                            .foregroundStyle(JingPalette.amberText(scheme))
                            .lineLimit(2)
                            .minimumScaleFactor(0.9)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(JingPalette.amberFill(scheme))
                            .overlay(
                                Capsule()
                                    .strokeBorder(JingPalette.amberBorder(scheme), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.writing)
                .padding(.top, 2)
            }

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(JingPalette.inkFocusBorder(scheme), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .padding(14)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleAppDrop(providers: providers)
        }
    }

    // MARK: Two-Column Master-Detail Split

    private var splitMasterDetailView: some View {
        let lists = appLists
        let trashList = lists.trash
        let installedList = lists.installed
        let active = resolveActiveApp(trash: trashList, installed: installedList)
        let isTrashed = model.trashApps.contains { $0.path == active?.path }

        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                leftAppListPane(lists: lists, active: active)
                    .disabled(model.writing)
                    .frame(width: 264)

                Rectangle()
                    .fill(JingTheme.settingsHairline(scheme))
                    .frame(width: 0.5)

                rightAnatomyPane(
                    active: active,
                    isTrashed: isTrashed,
                    totalBytes: active.flatMap { lists.bytes[$0.path] } ?? 0
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            uninstallStickyFooter(currentApp: active, activeAppIsTrashed: isTrashed)
        }
        .onChange(of: active?.path, initial: true) {
            guard showingDetail, pendingAppDrop == nil, !model.writing, let active else { return }
            selectApp(active, inTrash: isTrashed)
        }
        .padding(.top, 14)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { handleAppDrop(providers: $0) }
        .onReceive(NotificationCenter.default.publisher(for: .jingTriggerSearch)) { _ in
            searchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .jingTriggerRescan)) { _ in
            guard !model.writing else { return }
            model.loadApps(force: true)
        }
    }

    private func leftAppListPane(lists: AppLists, active: JingAppInfo?) -> some View {
        let trashList = lists.trash
        let installedList = lists.installed
        return VStack(spacing: 10) {
            HStack(spacing: 6) {
                CapsuleSearchField(
                    placeholder: String(localized: "搜索应用或 Bundle ID..."),
                    text: $searchText,
                    focusBinding: $searchFocused
                )

                JingCircleIconButton(
                    systemImage: "arrow.uturn.backward",
                    label: String(localized: "返回卸载首页"),
                    size: 26
                ) {
                    runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                        showingDetail = false
                    }
                }
            }

            JingSegmentedPicker(
                selection: $sortField,
                options: UninstallSortField.allCases.map { ($0, $0.title) }
            )
            .frame(maxWidth: .infinity)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if !trashList.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(String(localized: "废纸篓新移入 · 有残留可清理"))
                                .font(JingType.micro.weight(.medium))
                                .foregroundStyle(JingPalette.amberText(scheme))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .accessibilityAddTraits(.isHeader)

                            ForEach(trashList) { app in
                                UninstallAppListRow(
                                    app: app,
                                    inTrash: true,
                                    isSelected: active?.path == app.path,
                                    isRunning: isAppRunning(app),
                                    isHomebrew: isAppHomebrew(app),
                                    displaySize: formattedSize(for: app, total: lists.bytes[app.path] ?? 0)
                                ) {
                                    selectApp(app, inTrash: true)
                                }
                            }
                        }
                        .padding(4)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(JingPalette.amberFill(scheme))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(JingPalette.amberBorder(scheme), lineWidth: 1)
                                )
                        )
                    }

                    HStack {
                        Text(String(localized: "已安装应用"))
                            .font(JingType.micro.weight(.medium))
                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        if model.appListRefreshing || model.appListLoading {
                            ZenInkRippleSpinner(size: 13)
                        }
                        JingCircleIconButton(
                            systemImage: "arrow.clockwise",
                            label: String(localized: "刷新应用列表"),
                            size: 22
                        ) {
                            model.loadApps(force: true)
                        }
                        .disabled(model.writing)
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 2)

                    if installedList.isEmpty {
                        Text(String(localized: "无匹配应用"))
                            .font(JingType.secondary)
                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 18)
                    }
                    ForEach(installedList) { app in
                        UninstallAppListRow(
                            app: app,
                            inTrash: false,
                            isSelected: active?.path == app.path,
                            isRunning: isAppRunning(app),
                            isHomebrew: isAppHomebrew(app),
                            displaySize: formattedSize(for: app, total: lists.bytes[app.path] ?? 0)
                        ) {
                            selectApp(app, inTrash: false)
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: Right Detail Pane

    @ViewBuilder
    private func rightAnatomyPane(active: JingAppInfo?, isTrashed: Bool, totalBytes: Int64) -> some View {
        if let app = active {
            let digest = selectionDigest(for: app)
            let appRows = digest.appRows
            let safeRemnantRows = digest.remnantRows
            let personalDataRows = digest.personalRows
            let restrictedRows = digest.restrictedRows
            let isHomebrew = isAppHomebrew(app)
            let isRunning = isAppRunning(app)
            let currentMode = resolvedMode(for: app, inTrash: isTrashed)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    UninstallAnatomyHeader(
                        app: app,
                        selectedBytes: digest.selectedBytes,
                        totalBytes: totalBytes,
                        hasAppSelected: digest.hasAppSelected,
                        hasRemnantSelected: digest.hasRemnantSelected,
                        hasPersonalSelected: digest.hasPersonalSelected,
                        isTrashed: isTrashed
                    )

                    // Mode bar
                    HStack(spacing: 10) {
                        if isTrashed {
                            JingTag(String(localized: "原应用已在废纸篓 · 仅处理关联残留"), style: .amber)
                        } else {
                            let modeBinding = Binding<UninstallMode>(
                                get: { currentMode },
                                set: { newMode in
                                    applyModeChange(newMode, for: app, inTrash: isTrashed)
                                }
                            )
                            JingSegmentedPicker(
                                selection: modeBinding,
                                options: UninstallMode.allCases.map { ($0, $0.title) }
                            )
                            .disabled(model.writing || model.inspectingAppPaths.contains(app.path))
                        }
                        Spacer()
                    }

                    // Inline safety notices
                    if isRunning || model.quittingAppID == app.path {
                        runningAppInlineBanner(for: app, inTrash: isTrashed)
                    }

                    if isHomebrew {
                        anatomyInlineBanner(
                            text: String(localized: "由 Homebrew 管理 · 应用本体由 brew uninstall --cask 直接卸载，不进入废纸篓；所选残留移入废纸篓"),
                            isAmber: false,
                            actionTitle: nil,
                            action: nil
                        )
                    }

                    // Anatomy sections or loading tray
                    if model.details[app.path] == nil {
                        JingFlatSettingsTray {
                            HStack(spacing: 10) {
                                if model.inspectingAppPaths.contains(app.path) {
                                    ZenInkRippleSpinner(size: 15)
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(String(localized: "正在核对 \(app.name) 的关联文件…"))
                                            .font(JingType.body)
                                            .foregroundStyle(JingPalette.inkSecondary(scheme))
                                        ZenInkSweepIndicator(width: 160)
                                    }
                                    Spacer()
                                    JingCapsuleButton(String(localized: "取消"), scale: .small) {
                                        model.cancelInspection(app.path)
                                    }
                                } else {
                                    let failure = model.inspectionErrors[app.path]
                                    Text(failure?.text ?? String(localized: "尚未核对 \(app.name) 的关联文件"))
                                        .font(JingType.body)
                                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                    if failure?.recovery == .permissions {
                                        JingCapsuleButton(String(localized: "权限设置"), scale: .small) {
                                            model.openPermissions(.fullDiskAccess)
                                        }
                                    }
                                    JingCapsuleButton(String(localized: "立即核对"), scale: .small, disabled: model.writing) {
                                        reInspectApp(app, inTrash: isTrashed)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 18)
                        }
                    } else {
                        if !appRows.isEmpty {
                            anatomySection(
                                title: String(localized: "应用本体"),
                                note: nil,
                                rows: appRows,
                                app: app,
                                isAppBundleSection: true,
                                isRunning: isRunning,
                                mode: currentMode,
                                isTrashed: isTrashed
                            )
                        }

                        if !safeRemnantRows.isEmpty {
                            let hasHelperRows = safeRemnantRows.contains {
                                $0.group == .helper || JingFormat.requiresAdmin($0)
                            }
                            anatomySection(
                                title: String(localized: "关联残留"),
                                note: hasHelperRows ? String(localized: "系统辅助项默认未选，需管理员权限") : String(localized: "可安全重建"),
                                rows: safeRemnantRows,
                                app: app,
                                isAppBundleSection: false,
                                isRunning: isRunning,
                                mode: currentMode,
                                isTrashed: isTrashed
                            )
                        }

                        if !personalDataRows.isEmpty {
                            anatomySection(
                                title: String(localized: "个人资料"),
                                note: String(localized: "默认只选应用自身标识的资料，未勾选的保留原位"),
                                rows: personalDataRows,
                                app: app,
                                isAppBundleSection: false,
                                isRunning: isRunning,
                                mode: currentMode,
                                isTrashed: isTrashed
                            )
                        }

                        if !restrictedRows.isEmpty {
                            anatomySection(
                                title: String(localized: "系统与受限项"),
                                note: String(localized: "仅展示"),
                                rows: restrictedRows,
                                app: app,
                                isAppBundleSection: false,
                                isRunning: isRunning,
                                mode: currentMode,
                                isTrashed: isTrashed
                            )
                        }
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 16)
                .padding(.bottom, 32)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.details[app.path] != nil)
            }
        } else {
            VStack(spacing: 10) {
                Text(String(localized: "点按左侧列表中的应用，查看关联文件"))
                    .font(JingType.sectionTitle.weight(.regular))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func uninstallStickyFooter(currentApp: JingAppInfo?, activeAppIsTrashed: Bool) -> some View {
        let activeQuitting = currentApp.map { model.quittingAppID == $0.path } ?? false
        let activeRunning = currentApp.map { isAppRunning($0) } ?? false

        let digest = currentApp.map { selectionDigest(for: $0) }
        let selectedCount = digest?.selectedCount ?? 0
        let keptPersonal = digest?.unselectedPersonalCount ?? 0
        let removesApp = currentApp.map {
            resolvedMode(for: $0, inTrash: activeAppIsTrashed) == .full && digest?.hasAppSelected == true
        } ?? false
        let usesHomebrew = removesApp && (currentApp.map { isAppHomebrew($0) } ?? false)
        let applyDisabled = selectedCount == 0 || model.busy || currentApp?.path != model.activeUninstallAppPath
        let selectionTitle = keptPersonal > 0
            ? String(localized: "已选 \(selectedCount) 项 · 保留 \(keptPersonal) 项个人资料")
            : String(localized: "已选 \(selectedCount) 项")

        return HStack(spacing: 14) {
            if let app = currentApp, activeRunning || activeQuitting {
                let lingering = model.quitFailedNames[app.path] ?? []
                Text(
                    activeQuitting
                        ? String(localized: "正在退出 \(app.name)…")
                        : (!lingering.isEmpty
                            ? String(localized: "\(app.name) 仍在运行 · 可在上方强制退出")
                            : String(localized: "\(app.name) 正在运行 · 退出后自动重新核对"))
                )
                .font(JingType.secondary)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .lineLimit(2)
                .minimumScaleFactor(0.9)
            } else if selectedCount == 0 {
                Text(String(localized: "勾选需要移除的项目"))
                    .font(JingType.secondary)
                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(JingFormat.bytes(digest?.selectedBytes ?? 0))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .monospacedDigit()

                    Text(selectionTitle)
                        .font(JingType.secondary)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .monospacedDigit()
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)
                }
            }

            Spacer(minLength: 12)

            if let app = currentApp, activeRunning || activeQuitting {
                JingCapsuleButton(
                    activeQuitting ? String(localized: "正在退出…") : String(localized: "退出应用以继续卸载"),
                    scale: .large,
                    prominent: true,
                    disabled: activeQuitting || model.busy
                ) {
                    quitApp(app, inTrash: activeAppIsTrashed, force: false)
                }
            } else if usesHomebrew {
                JingDestructiveHoverButton(
                    String(localized: "通过 Homebrew 卸载"),
                    scale: .large,
                    prominent: true,
                    disabled: applyDisabled
                ) {
                    onRequestApply()
                }
            } else {
                JingCapsuleButton(
                    removesApp || currentApp == nil ? String(localized: "移入废纸篓") : String(localized: "将所选资料移入废纸篓"),
                    scale: .large,
                    prominent: true,
                    disabled: applyDisabled
                ) {
                    onRequestApply()
                }
            }
        }
        .padding(.leading, 236)
        .padding(.trailing, 28)
        .frame(minHeight: 60)
        .background(JingPalette.actionBarFill(scheme))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(JingTheme.settingsHairline(scheme))
                .frame(height: 0.5)
        }
    }

    private func runningAppInlineBanner(for app: JingAppInfo, inTrash: Bool) -> some View {
        let isQuitting = model.quittingAppID == app.path
        let lingering = model.quitFailedNames[app.path] ?? []

        // Three buttons leave no room for the text beside them.
        let layout = lingering.isEmpty
            ? AnyLayout(HStackLayout(spacing: 12))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))

        return layout {
            HStack(spacing: 12) {
            if isQuitting { ZenInkRippleSpinner(size: 13) }
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    isQuitting
                        ? String(localized: "正在请求退出 \(app.name)，退出后将自动重新核对…")
                        : (!lingering.isEmpty
                            ? String(localized: "\(app.name) 仍在运行，常规退出未完成")
                            : String(localized: "\(app.name) 正在运行，请先退出应用后继续卸载"))
                )
                .font(JingType.rowTitle.weight(lingering.isEmpty ? .regular : .medium))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .fixedSize(horizontal: false, vertical: true)

                if !lingering.isEmpty {
                    let processes = JingFormat.list(lingering)
                    Text(String(localized: "驻留进程：\(processes)。请先保存未完成工作，或选择强制退出。"))
                        .font(JingType.caption)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                JingCapsuleButton(String(localized: "重新核对"), scale: .small, disabled: model.writing) {
                    reInspectApp(app, inTrash: inTrash)
                }

                JingCapsuleButton(
                    isQuitting ? String(localized: "正在退出…") : String(localized: "退出应用"),
                    scale: .small,
                    prominent: true,
                    disabled: model.busy
                ) {
                    quitApp(app, inTrash: inTrash, force: false)
                }

                if !lingering.isEmpty {
                    JingDestructiveHoverButton(String(localized: "强制退出"), scale: .small, disabled: model.busy) {
                        quitApp(app, inTrash: inTrash, force: true)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(JingPalette.amberFill(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(JingPalette.amberBorder(scheme), lineWidth: 1)
                )
        )
    }

    private func anatomyInlineBanner(
        text: String,
        isAmber: Bool,
        actionTitle: String?,
        action: (() -> Void)?
    ) -> some View {
        HStack(spacing: 12) {
            Text(text)
                .font(JingType.secondary)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if let actionTitle, let action {
                JingCapsuleButton(actionTitle, scale: .small, disabled: model.writing) {
                    action()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(isAmber ? JingPalette.amberFill(scheme) : JingTheme.settingsTrayFill(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(
                            isAmber ? JingPalette.amberBorder(scheme) : JingTheme.settingsHairline(scheme),
                            lineWidth: isAmber ? 1 : 0.5
                        )
                )
        )
    }

    private func anatomySection(
        title: String,
        note: String?,
        rows: [JingRow],
        app: JingAppInfo,
        isAppBundleSection: Bool,
        isRunning: Bool,
        mode: UninstallMode,
        isTrashed: Bool
    ) -> some View {
        let modeLocksAppBundle = isAppBundleSection && (mode == .dataOnly || isTrashed)
        let selectablePaths = Set(
            rows.filter { !($0.blocked || modeLocksAppBundle) }.map(\.path)
        )
        let allSelected = !selectablePaths.isEmpty && selectablePaths.isSubset(of: model.selected)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(JingType.sectionTitle)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .accessibilityAddTraits(.isHeader)

                if let note {
                    Text(note)
                        .font(JingType.caption)
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)
                }

                Spacer(minLength: 8)

                if selectablePaths.count >= 2 {
                    JingQuietTextButton(allSelected ? String(localized: "取消全选") : String(localized: "全选"), subdued: true, disabled: model.writing) {
                        var next = model.selected
                        if allSelected {
                            next.subtract(selectablePaths)
                        } else {
                            next.formUnion(selectablePaths)
                        }
                        model.setChoicesForPage(.uninstall, next)
                    }
                }
            }
            .padding(.horizontal, 4)

            JingFlatSettingsTray(cornerRadius: 14) {
                VStack(spacing: 2) {
                    ForEach(rows) { row in
                        let effectiveLocked = row.blocked || modeLocksAppBundle
                        // A block, a running warning, or the reason behind a personal item earns a third line.
                        let reasonText: String? = {
                            if isAppBundleSection && isRunning {
                                return String(localized: "应用正在运行，退出后可移入废纸篓")
                            }
                            if isAppBundleSection && mode == .dataOnly && !isTrashed && !row.blocked {
                                return String(localized: "仅移除资料，保留应用本体")
                            }
                            if row.blocked {
                                guard !model.isProtectedByUser(row),
                                      !JingFormat.isRedundantBlockedReason(row) else { return nil }
                                return JingFormat.cleanRowReasonText(for: row)
                            }
                            return isUninstallPersonalRow(row, appPath: app.path)
                                ? JingFormat.cleanRowReasonText(for: row)
                                : nil
                        }()

                        UninstallAnatomyRowView(
                            row: row,
                            title: isAppBundleSection ? (app.path as NSString).lastPathComponent : JingFormat.friendlyCleanTitle(for: row),
                            reasonText: reasonText,
                            isLocked: effectiveLocked,
                            isSelected: !effectiveLocked && model.selected.contains(row.path),
                            isAppBundle: isAppBundleSection,
                            isRunningTag: isAppBundleSection && isRunning,
                            isUserProtected: model.isProtectedByUser(row),
                            busy: model.writing,
                            onToggle: {
                                guard !effectiveLocked else { return }
                                model.toggle(row)
                            },
                            onProtect: {
                                model.protect(row)
                            }
                        )
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    // MARK: Uninstall Selection & State Helpers

    private func isUninstallPersonalRow(_ row: JingRow, appPath: String) -> Bool {
        guard row.path != appPath, row.group != .app else { return false }
        if JingFormat.isPersonalDataRow(row) { return true }
        if model.isProtectedByUser(row) {
            return row.group != .cache && row.group != .log && row.group != .helper
        }
        return false
    }

    private func isAppRunning(_ app: JingAppInfo) -> Bool {
        model.isAppLiveRunning(app)
    }

    private func quitApp(_ app: JingAppInfo, inTrash: Bool, force: Bool) {
        guard !model.writing else { return }
        let keepBundle = inTrash || (modeByApp[app.path] == .dataOnly)
        model.quitAndReinspect(app, force: force, keepAppBundle: keepBundle)
    }

    private func isAppHomebrew(_ app: JingAppInfo) -> Bool {
        model.details[app.path]?.first?.reason == "homebrew"
    }

    private static func totalBytes(for app: JingAppInfo, rows: [JingRow]) -> Int64 {
        if !rows.isEmpty {
            let uncovered = JingFormat.filterUncoveredPaths(Set(rows.map(\.path)))
            var sum: Int64 = 0
            for row in rows where uncovered.contains(row.path) {
                if let b = row.bytes {
                    sum = Int64.max - sum >= b ? sum + b : Int64.max
                }
            }
            if sum > 0 { return sum }
        }
        return JingFormat.parseSize(app.size) ?? 0
    }

    private func formattedSize(for app: JingAppInfo, total: Int64) -> String {
        if total > 0 {
            return JingFormat.bytes(total)
        }
        let raw = app.size.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty || raw == "--" ? String(localized: "待核对") : JingFormat.bytes(nil)
    }

    private func resolvedMode(for app: JingAppInfo, inTrash: Bool) -> UninstallMode {
        if inTrash { return .dataOnly }
        return modeByApp[app.path] ?? .full
    }

    private func selectApp(_ app: JingAppInfo, inTrash: Bool) {
        guard !model.writing else { return }
        pendingAppDrop = nil
        selectedAppPath = app.path
        let keepBundle = inTrash || (modeByApp[app.path] == .dataOnly)
        model.selectUninstallApp(app, inTrash: inTrash, keepAppBundle: keepBundle)
    }

    private func reInspectApp(_ app: JingAppInfo, inTrash: Bool) {
        guard !model.writing else { return }
        let keepBundle = inTrash || (modeByApp[app.path] == .dataOnly)
        model.reinspectUninstallApp(app, inTrash: inTrash, keepAppBundle: keepBundle)
    }

    private func handleAppDrop(providers: [NSItemProvider]) -> Bool {
        guard !model.writing else { return false }
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSURL.self) }) else {
            return false
        }
        let onResolved: @MainActor (URL) -> Void = { fileURL in
            let rawPath = fileURL.path
            let normalizedPath = rawPath.count > 1 && rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
            let resolvedPath = fileURL.resolvingSymlinksInPath().path
            let droppedBundleID = Bundle(url: fileURL)?.bundleIdentifier
            openDroppedApp(path: normalizedPath, resolvedPath: resolvedPath, bundleID: droppedBundleID)
        }
        _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
            guard let nsURL = object as? NSURL,
                  let fileURL = (nsURL as URL).standardizedFileURL as URL?,
                  fileURL.isFileURL,
                  fileURL.pathExtension.lowercased() == "app" else { return }
            Task { @MainActor in
                onResolved(fileURL)
            }
        }
        return true
    }

    private func resolveDroppedApp(
        path: String,
        resolvedPath: String,
        bundleID: String?
    ) -> (app: JingAppInfo, inTrash: Bool)? {
        func pathMatches(_ app: JingAppInfo) -> Bool {
            if app.path == path || app.path == resolvedPath { return true }
            let appResolved = URL(fileURLWithPath: app.path).resolvingSymlinksInPath().path
            return appResolved == path || appResolved == resolvedPath
        }

        // 1. Exact or symlink-resolved path match always wins over bundle ID
        if let installed = model.apps.first(where: pathMatches) {
            return (installed, false)
        }
        if let trashed = model.trashApps.first(where: pathMatches) {
            return (trashed, true)
        }

        // 2. Fall back to bundle ID ONLY when it uniquely identifies a single app across both lists
        if let bundleID, !bundleID.isEmpty {
            var candidates: [(app: JingAppInfo, inTrash: Bool)] = []
            for app in model.apps where app.bundleID == bundleID {
                candidates.append((app, false))
            }
            for app in model.trashApps where app.bundleID == bundleID {
                candidates.append((app, true))
            }
            if candidates.count == 1 {
                return candidates[0]
            }
        }
        return nil
    }

    private func openDroppedApp(path: String, resolvedPath: String, bundleID: String?) {
        guard !model.writing else { return }

        if let match = resolveDroppedApp(path: path, resolvedPath: resolvedPath, bundleID: bundleID) {
            pendingAppDrop = nil
            showingDetail = true
            selectApp(match.app, inTrash: match.inTrash)
            return
        }

        pendingAppDrop = PendingAppDrop(path: path, resolvedPath: resolvedPath, bundleID: bundleID)
        showingDetail = true
        model.loadApps(force: true)
    }

    private func applyModeChange(_ newMode: UninstallMode, for app: JingAppInfo, inTrash: Bool) {
        guard !inTrash, !model.writing else { return }
        modeByApp[app.path] = newMode
        model.setKeepBundle(newMode == .dataOnly, for: app.path)
        guard let rows = model.details[app.path] else { return }
        var next = model.selected
        if newMode == .dataOnly {
            next.remove(app.path)
        } else if let appRow = rows.first(where: { $0.path == app.path }), !appRow.blocked {
            next.insert(app.path)
        }
        model.setChoicesForPage(.uninstall, next)
    }
}

/// Own view so hovering the header never re-evaluates the list, the detail pane or the footer.
private struct UninstallAnatomyHeader: View {
    let app: JingAppInfo
    let selectedBytes: Int64
    let totalBytes: Int64
    let hasAppSelected: Bool
    let hasRemnantSelected: Bool
    let hasPersonalSelected: Bool
    let isTrashed: Bool

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        JingFlatSettingsTray {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)
                        .accessibilityAddTraits(.isHeader)

                    Text(String(localized: "已选 \(JingFormat.bytes(selectedBytes)) / 总占 \(JingFormat.bytes(totalBytes > 0 ? totalBytes : nil))"))
                        .font(JingType.rowTitle)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .monospacedDigit()

                    HStack(spacing: 6) {
                        Text(app.bundleID == "unknown" ? JingFormat.prettyPath(app.path) : "\(JingFormat.prettyPath(app.path)) · \(app.bundleID)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(app.path)

                        JingRevealButton(path: app.path, visible: hovering, label: String(localized: "在访达中显示应用"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                AsyncAppIconContent(path: app.path) { icon in
                    AppRippleAnatomyDiagram(
                        appIcon: icon,
                        fallbackTitle: app.name,
                        hasApp: hasAppSelected,
                        hasCache: hasRemnantSelected,
                        hasPersonal: hasPersonalSelected,
                        isTrashed: isTrashed
                    )
                }
                .frame(width: AppRippleAnatomyDiagram.size.width, height: AppRippleAnatomyDiagram.size.height)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .onHover { hovering = $0 }
    }
}

private struct UninstallAppListRow: View {
    let app: JingAppInfo
    let inTrash: Bool
    let isSelected: Bool
    let isRunning: Bool
    let isHomebrew: Bool
    let displaySize: String
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                AsyncAppIconView(path: app.path, size: 32, cornerRadius: 8, dimmed: inTrash)

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(JingType.body.weight(isSelected ? .medium : .regular))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)

                    HStack(spacing: 6) {
                        if inTrash {
                            JingTag(String(localized: "废纸篓"), style: .amber)
                        } else if isRunning {
                            JingTag(String(localized: "运行中"), style: .amber)
                        } else if isHomebrew {
                            JingTag("Homebrew", style: .neutral)
                        }

                        Spacer(minLength: 4)

                        Text(displaySize)
                            .font(JingType.caption)
                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                            .monospacedDigit()
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isSelected ? JingPalette.rowSelected(scheme) : (hovering ? JingPalette.rowHover(scheme) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering = $0 }
    }
}

private struct UninstallAnatomyRowView: View {
    let row: JingRow
    let title: String
    let reasonText: String?
    let isLocked: Bool
    let isSelected: Bool
    let isAppBundle: Bool
    let isRunningTag: Bool
    let isUserProtected: Bool
    let busy: Bool
    let onToggle: () -> Void
    let onProtect: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var canToggleProtect: Bool {
        !isAppBundle && (!row.blocked || isUserProtected || row.reason == "userProtected")
    }

    @ViewBuilder
    private var microStatus: some View {
        if isRunningTag {
            Text(String(localized: "运行中"))
                .font(JingType.micro)
                .foregroundStyle(JingPalette.amberText(scheme))
        } else if isUserProtected {
            Text(String(localized: "已加入保护清单"))
                .font(JingType.micro)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
        } else if !isLocked && JingFormat.requiresAdmin(row) {
            Text(String(localized: "需管理员权限"))
                .font(JingType.micro)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
        } else if row.blocked {
            let status = JingFormat.blockedMicroStatus(for: row, isUserProtected: isUserProtected)
            Text(status.label)
                .font(JingType.micro)
                .foregroundStyle(status.isWarning ? JingPalette.amberText(scheme) : JingPalette.inkTertiary(scheme))
        } else if isAppBundle {
            Text(row.reason == "homebrew" ? String(localized: "应用本体 · Homebrew") : String(localized: "应用本体"))
                .font(JingType.micro)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
        }
    }

    private func rowText(title: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(JingType.rowTitle)
                    .foregroundStyle(
                        isLocked
                            ? JingPalette.inkTertiary(scheme)
                            : JingPalette.inkPrimary(scheme).opacity(0.88)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)

                microStatus
                    .lineLimit(1)
                    .fixedSize()
            }

            Text(JingFormat.prettyPath(row.path))
                .font(JingType.monoPath)
                .foregroundStyle(JingPalette.inkTertiary(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)

            if let reasonText {
                Text(reasonText)
                    .font(JingType.micro)
                    .foregroundStyle(
                        isRunningTag ? JingPalette.amberText(scheme) : JingPalette.inkTertiary(scheme)
                    )
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    var body: some View {
        HStack(spacing: 12) {
            JingCheckButton(
                state: isLocked ? .locked : (isSelected ? .checked : .unchecked),
                accessibilityTitle: title,
                size: 14.5
            ) {
                onToggle()
            }
            .disabled(busy || isLocked)
            .accessibilityHidden(true)

            Group {
                if isLocked {
                    rowText(title: title)
                        .accessibilityElement(children: .ignore)
                } else {
                    Button(action: onToggle) {
                        rowText(title: title)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
            .modifier(RowAccessibility(
                title: title,
                bytes: row.bytes,
                path: row.path,
                state: isLocked ? .locked : (isSelected ? .checked : .unchecked),
                isUserProtected: isUserProtected,
                requiresAdmin: !isLocked && JingFormat.requiresAdmin(row),
                note: reasonText,
                protectTitle: canToggleProtect && !busy ? JingFormat.protectActionTitle(isProtected: isUserProtected) : nil,
                onProtect: onProtect
            ))

            HStack(spacing: 6) {
                Text(JingFormat.bytes(row.bytes))
                    .font(JingType.secondary)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .frame(minWidth: 64, alignment: .trailing)
                    .accessibilityHidden(true)

                HStack(spacing: 2) {
                    if canToggleProtect {
                        JingRowIconButton(
                            systemImage: isUserProtected ? "shield.fill" : "shield",
                            label: JingFormat.protectActionTitle(isProtected: isUserProtected),
                            activeTint: isUserProtected ? JingPalette.inkPrimary(scheme).opacity(0.76) : nil,
                            visible: hovering || isUserProtected
                        ) {
                            onProtect()
                        }
                        .disabled(busy)
                    } else {
                        Color.clear.frame(width: 24, height: 24)
                    }

                    JingRowIconButton(
                        systemImage: "folder",
                        label: String(localized: "在访达中显示"),
                        visible: hovering
                    ) {
                        revealPathInFinder(row.path)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 46)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hovering && !isLocked ? JingPalette.rowHover(scheme) : Color.clear)
                .padding(.horizontal, 6)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        .contextMenu {
            Button(String(localized: "在访达中显示")) {
                revealPathInFinder(row.path)
            }
            Button(String(localized: "复制路径")) {
                copyTextToPasteboard(row.path)
            }
            if canToggleProtect {
                Divider()
                Button(JingFormat.protectActionTitle(isProtected: isUserProtected)) {
                    onProtect()
                }
                .disabled(busy)
            }
        }
    }
}

// MARK: - Full-Canvas Zen Execution Stage

struct ExecutionFullCanvasStage: View {
    let page: JingPage
    let hasTrashedAlert: Bool
    let progress: JingProgress

    @Environment(\.colorScheme) private var scheme

    private var headlineTitle: String {
        switch progress {
        case .deleting: String(localized: "正在永久清理…")
        case .uninstalling: String(localized: "正在执行卸载…")
        case .validating: progress.text
        default: page == .clean ? String(localized: "正在永久清理…") : String(localized: "正在移入废纸篓…")
        }
    }

    private var stepLine: String {
        showsSecondaryNote ? progress.text : String(localized: "请稍候，完成后将显示处理结果")
    }

    private var showsSecondaryNote: Bool {
        progress != .idle && progress != .validating
    }

    var body: some View {
        ZStack {
            VStack(spacing: 16) {
                Spacer(minLength: 20)

                Group {
                    switch page {
                    case .clean:
                        KaresansuiCleanHeroView(phase: .scanning)
                    case .uninstall:
                        SingingBowlUninstallHeroView(hasTrashedAlert: hasTrashedAlert, isLoading: true)
                    }
                }
                .frame(width: 280, height: 168)

                Text(headlineTitle)
                    .font(JingType.sheetTitle)
                    .tracking(0.2)
                    .foregroundStyle(JingPalette.inkPrimary(scheme))

                ZenInkSweepIndicator(width: 220)
                    .padding(.vertical, 2)

                VStack(spacing: 6) {
                    Text(stepLine)
                        .font(JingType.rowTitle)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 420)

                    if showsSecondaryNote {
                        Text(String(localized: "请稍候，完成后将显示处理结果"))
                            .font(JingType.caption)
                            .foregroundStyle(JingPalette.inkTertiary(scheme))
                    }
                }

                Spacer(minLength: 24)
            }
            .padding(.horizontal, 40)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .topLeading) {
            CalligraphicJingSignatureView(page: page)
                .padding(.top, 42)
                .padding(.leading, 24)
                .allowsHitTesting(false)
        }
        .onAppear {
            announceForAccessibility(String(localized: "已开始处理，请稍候，完成后会读出结果"))
        }
    }
}

// MARK: - In-Window Frosted Confirm Sheet & Results Receipt Overlay

struct ConfirmActionSheet: View {
    let intent: JingConfirmIntent
    let page: JingPage
    let summary: JingSelectionSummary
    let keptPersonalCount: Int
    let selectedPersonalCount: Int
    var requiresAdminAuth: Bool = false
    let retryableResults: [JingResult]
    let busy: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    private var titleText: String {
        switch intent {
        case .retry:
            return String(localized: "确认重试 \(retryableResults.count) 个项目")
        case .apply:
            switch page {
            case .clean:
                return String(localized: "确认永久删除")
            case .uninstall:
                if let single = summary.affectedApps.first, summary.affectedApps.count == 1 {
                    return summary.appBundleCount > 0 ? String(localized: "确认卸载 \(single.name)") : String(localized: "确认将 \(single.name) 的所选资料移入废纸篓")
                }
                return summary.appBundleCount > 0 ? String(localized: "确认移除 \(summary.appBundleCount) 个应用") : String(localized: "确认将所选资料移入废纸篓")
            }
        }
    }

    private var previewPaths: [String] {
        intent == .retry ? Array(retryableResults.prefix(5).map(\.path)) : Array(summary.samplePaths.prefix(5))
    }

    private var totalCount: Int {
        intent == .retry ? retryableResults.count : summary.count
    }

    private var isHomebrewUninstall: Bool {
        page == .uninstall && (intent == .retry ? retryableResults.contains(where: \.homebrew) : summary.homebrewBundleCount > 0)
    }

    private var confirmButtonTitle: String {
        switch intent {
        case .retry:
            return String(localized: "确认重试（\(retryableResults.count)）")
        case .apply:
            if page == .clean {
                return String(localized: "永久删除")
            }
            return isHomebrewUninstall ? String(localized: "通过 Homebrew 卸载") : String(localized: "确认移入废纸篓")
        }
    }

    private var homebrewApplySummaryText: String {
        let trashedCount = max(0, summary.count - summary.homebrewBundleCount)
        if summary.appBundleCount == summary.homebrewBundleCount && summary.dataRowCount > 0 {
            return String(localized: "即将通过 Homebrew 卸载应用本体，并将所选 \(summary.dataRowCount) 项残留移入废纸篓（共涉及 \(summary.formattedBytes)，废纸篓内文件清空后释放空间）。")
        }
        if trashedCount == 0 {
            return String(localized: "即将通过 Homebrew 直接卸载应用本体，预计释放 \(summary.formattedBytes)。")
        }
        return String(localized: "即将通过 Homebrew 卸载 \(summary.homebrewBundleCount) 个应用本体，并将其余 \(trashedCount) 项移入废纸篓（共涉及 \(summary.formattedBytes)，废纸篓内文件清空后释放空间）。")
    }

    private var safetyNoticeText: String {
        if page == .clean {
            return String(localized: "清理前会自动核对路径安全，确认后将直接删除，不经过废纸篓，无法撤销。")
        }
        if isHomebrewUninstall {
            return String(localized: "卸载前会自动核对路径安全，由 Homebrew 管理的应用会直接卸载，不进入废纸篓；随后的 brew autoremove 可能一并移除其他软件不再需要的依赖。其他所选项目移入废纸篓，清空废纸篓前可取回。")
        }
        return String(localized: "卸载前会自动核对路径安全，所选项目将移入废纸篓，清空废纸篓前可取回。")
    }

    private var neutralNoticeBackground: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(JingTheme.settingsTrayFill(scheme))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(JingTheme.settingsHairline(scheme), lineWidth: 0.5)
            )
    }

    /// Cleaning deletes in place and Homebrew removes the app itself; neither can be taken back from the Trash.
    private var isIrreversible: Bool {
        page == .clean || isHomebrewUninstall
    }

    /// Destructive confirmations never bind Return, so a stray keypress cannot delete or trash files.
    @ViewBuilder
    private var confirmButton: some View {
        let disabled = busy || totalCount == 0
        if isIrreversible {
            JingDestructiveHoverButton(
                confirmButtonTitle,
                scale: .regular,
                prominent: true,
                irreversible: true,
                disabled: disabled,
                action: onConfirm
            )
        } else {
            JingCapsuleButton(
                confirmButtonTitle,
                scale: .regular,
                prominent: true,
                disabled: disabled,
                action: onConfirm
            )
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            if intent == .retry {
                Text(
                    page == .clean
                        ? String(localized: "将再次删除 \(retryableResults.count) 个可重试项目，请先退出占用它们的应用。")
                        : isHomebrewUninstall
                        ? String(localized: "将重试 \(retryableResults.count) 个项目：由 Homebrew 管理的应用会直接卸载，不进入废纸篓；其他项目移入废纸篓。请先退出占用它们的应用。")
                        : String(localized: "将再次把 \(retryableResults.count) 个可重试项目移入废纸篓，请先退出占用它们的应用。")
                )
                    .font(JingType.body)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            } else if page == .clean {
                Text(String(localized: "将永久删除 \(summary.count) 项。大小：\(summary.formattedBytes)。"))
                    .font(JingType.body)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
            } else if isHomebrewUninstall {
                Text(homebrewApplySummaryText)
                    .font(JingType.body)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(String(localized: "将 \(summary.count) 项（共 \(summary.formattedBytes)）移入废纸篓，清空废纸篓后释放空间。"))
                    .font(JingType.body)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !previewPaths.isEmpty {
                ZenTray(cornerRadius: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(previewPaths, id: \.self) { path in
                            Text(JingFormat.prettyPath(path))
                                .font(JingType.monoPath)
                                .foregroundStyle(JingPalette.inkSecondary(scheme))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if totalCount > previewPaths.count {
                            Text(String(localized: "另有 \(totalCount - previewPaths.count) 项"))
                                .font(JingType.micro)
                                .foregroundStyle(JingPalette.inkTertiary(scheme))
                                .monospacedDigit()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }

            Text(safetyNoticeText)
                .font(JingType.secondary)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(neutralNoticeBackground)

            if requiresAdminAuth {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(JingType.secondary)
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .padding(.top, 1)

                    Text(String(localized: "包含需管理员权限的项目，确认后会请求 macOS 授权。"))
                        .font(JingType.secondary)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(neutralNoticeBackground)
            }

            if selectedPersonalCount > 0 {
                Text(String(localized: "包含 \(selectedPersonalCount) 项个人资料，将一并移入废纸篓。"))
                    .font(JingType.secondary.weight(.medium))
                    .foregroundStyle(JingPalette.inkPrimary(scheme))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(JingPalette.amberFill(scheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(JingPalette.amberBorder(scheme), lineWidth: 0.5)
                            )
                    )
            }

            if keptPersonalCount > 0 {
                Text(String(localized: "未勾选的 \(keptPersonalCount) 项个人资料将保留原位。"))
                    .font(JingType.secondary)
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(neutralNoticeBackground)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(titleText)
                .font(JingType.sheetTitle)
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            // Scrolls only when the window is too short for every notice.
            ViewThatFits(in: .vertical) {
                details
                ScrollView { details }
            }

            HStack(spacing: 10) {
                Spacer()
                JingCapsuleButton(String(localized: "取消")) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                confirmButton
            }
            .padding(.top, 6)
        }
        .padding(24)
        .frame(width: 424)
        .background {
            ZStack {
                if reduceTransparency {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(JingTheme.solidCanvasFallback(scheme))
                } else {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(.regularMaterial)
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(JingTheme.modalCardTint(scheme))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(JingTheme.modalCardBorder(scheme), lineWidth: 1)
            )
        }
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.36 : 0.11), radius: 28, y: 10)
    }
}

struct ResultsReceiptOverlay: View {
    let results: [JingResult]
    let message: String?
    let busy: Bool
    let writing: Bool
    let progress: JingProgress
    let appliedBytes: Int64
    let fullDiskAccessGranted: Bool
    let onRequestRetry: () -> Void
    let onRescan: () -> Void
    let onOpenPermissions: () -> Void
    let onCancelBusy: () -> Void
    let onDismissMessage: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @State private var activeTab: ReceiptFilterTab = .all
    @State private var copiedToken: String?
    @State private var survivingPaths: Set<String> = []

    private var deletedItems: [JingResult] {
        results.filter { ReceiptCategory.from($0) == .deleted }
    }

    private var uninstalledItems: [JingResult] {
        results.filter { ReceiptCategory.from($0) == .uninstalled }
    }

    private var trashedItems: [JingResult] {
        results.filter { ReceiptCategory.from($0) == .trashed }
    }

    private var skippedItems: [JingResult] {
        results.filter { ReceiptCategory.from($0) == .skipped }
    }

    private var failedItems: [JingResult] {
        results.filter { ReceiptCategory.from($0) == .failed }
    }

    private var retryableItems: [JingResult] {
        results.filter(\.retryable)
    }

    private var visibleResults: [JingResult] {
        switch activeTab {
        case .all: return results
        case .failed: return failedItems
        case .skipped: return skippedItems
        case .deleted: return deletedItems
        case .uninstalled: return uninstalledItems
        case .trashed: return trashedItems
        }
    }

    private var reasonGroups: [ReceiptReasonGroup] {
        JingFormat.groupResultsByReason(visibleResults)
    }

    private var inFlight: Bool {
        writing && results.isEmpty
    }

    private var allSucceeded: Bool {
        !results.isEmpty && failedItems.isEmpty && skippedItems.isEmpty
    }

    private var headlineTitle: String {
        if inFlight {
            switch progress {
            case .deleting: return String(localized: "正在永久清理…")
            case .uninstalling: return String(localized: "正在执行卸载…")
            default: return String(localized: "正在移入废纸篓…")
            }
        }
        if !failedItems.isEmpty {
            return String(localized: "处理结束，\(failedItems.count) 项未成功")
        }
        if !skippedItems.isEmpty {
            if !deletedItems.isEmpty {
                return String(localized: "已永久删除 \(deletedItems.count) 项，\(skippedItems.count) 项按规则跳过")
            }
            if !uninstalledItems.isEmpty && !trashedItems.isEmpty {
                return String(localized: "已通过 Homebrew 卸载 \(uninstalledItems.count) 项、移入废纸篓 \(trashedItems.count) 项，\(skippedItems.count) 项按规则跳过")
            }
            if !uninstalledItems.isEmpty {
                return String(localized: "已通过 Homebrew 卸载 \(uninstalledItems.count) 项，\(skippedItems.count) 项按规则跳过")
            }
            if !trashedItems.isEmpty {
                return String(localized: "已移入废纸篓 \(trashedItems.count) 项，\(skippedItems.count) 项按规则跳过")
            }
            return String(localized: "已按规则跳过 \(skippedItems.count) 项")
        }
        if !deletedItems.isEmpty {
            return String(localized: "已永久删除 \(deletedItems.count) 项")
        }
        if !uninstalledItems.isEmpty && !trashedItems.isEmpty {
            return String(localized: "已通过 Homebrew 卸载 \(uninstalledItems.count) 项，移入废纸篓 \(trashedItems.count) 项")
        }
        if !uninstalledItems.isEmpty {
            return String(localized: "已通过 Homebrew 卸载 \(uninstalledItems.count) 项")
        }
        return String(localized: "已移入废纸篓 \(trashedItems.count) 项")
    }

    /// Only suggest permissions when one is actually missing and something hit a TCC-style denial.
    private var needsPermissionHint: Bool {
        guard !fullDiskAccessGranted else { return false }
        let tcc: Set<String> = ["permissiondenied", "permission_denied", "eacces", "eperm", "denied"]
        return results.contains { tcc.contains($0.reason.lowercased()) }
    }

    private var categoryCount: Int {
        [deletedItems, uninstalledItems, trashedItems, skippedItems, failedItems].filter { !$0.isEmpty }.count
    }

    private var headlineSubtitle: String {
        if inFlight {
            return String(localized: "请稍候，完成后会在这里显示结果。")
        }
        let hasDeleted = !deletedItems.isEmpty
        let hasUninstalled = !uninstalledItems.isEmpty
        let hasTrashed = !trashedItems.isEmpty
        if allSucceeded {
            if hasDeleted {
                return appliedBytes > 0
                    ? String(localized: "已释放 \(JingFormat.bytes(appliedBytes))，所选项目已永久移除。")
                    : String(localized: "所选项目已永久移除。")
            }
            if hasUninstalled && hasTrashed {
                return appliedBytes > 0
                    ? String(localized: "共处理 \(JingFormat.bytes(appliedBytes))：应用已由 Homebrew 直接卸载，未进入废纸篓；关联残留已移入废纸篓，清空废纸篓前可取回。")
                    : String(localized: "应用已由 Homebrew 直接卸载，未进入废纸篓；关联残留已移入废纸篓，清空废纸篓前可取回。")
            }
            if hasUninstalled {
                return appliedBytes > 0
                    ? String(localized: "已释放约 \(JingFormat.bytes(appliedBytes))，应用已由 Homebrew 直接卸载，未进入废纸篓。")
                    : String(localized: "应用已由 Homebrew 直接卸载，未进入废纸篓。")
            }
            if appliedBytes > 0 {
                return String(localized: "已将 \(JingFormat.bytes(appliedBytes)) 移入废纸篓，清空废纸篓后释放空间，清空前可取回。")
            }
            return String(localized: "所选项目已移入废纸篓，清空废纸篓前可取回。")
        }
        if hasDeleted {
            return String(localized: "部分项目已永久移除，其余原因见下方。")
        }
        if hasUninstalled && hasTrashed {
            return String(localized: "应用已由 Homebrew 卸载，其余原因见下方。")
        }
        if hasTrashed {
            return String(localized: "部分项目已移入废纸篓，其余原因见下方。")
        }
        if hasUninstalled {
            return String(localized: "应用已由 Homebrew 卸载，其余原因见下方。")
        }
        return String(localized: "未移除任何项目，原因见下方。")
    }

    private func markCopied(_ key: String) {
        copiedToken = key
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            if copiedToken == key {
                copiedToken = nil
            }
        }
    }

    private var reasonGroupList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(reasonGroups) { group in
                reasonGroupTray(group)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(headlineTitle)
                        .font(JingType.sheetTitle)
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)

                    Text(headlineSubtitle)
                        .font(JingType.rowTitle)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                if !busy {
                    JingCircleIconButton(systemImage: "xmark", label: String(localized: "关闭回执"), size: 24) {
                        onDismiss()
                    }
                }
            }

            // Filter pills: only useful when outcomes are mixed
            if !allSucceeded && categoryCount > 1 {
            HStack(spacing: 6) {
                receiptFilterButton(String(localized: "全部 \(results.count)"), tab: .all)
                if !failedItems.isEmpty {
                    receiptFilterButton(String(localized: "失败 \(failedItems.count)"), tab: .failed)
                }
                if !skippedItems.isEmpty {
                    receiptFilterButton(String(localized: "已跳过 \(skippedItems.count)"), tab: .skipped)
                }
                if !deletedItems.isEmpty {
                    receiptFilterButton(String(localized: "已删除 \(deletedItems.count)"), tab: .deleted)
                }
                if !uninstalledItems.isEmpty {
                    receiptFilterButton(String(localized: "已卸载 \(uninstalledItems.count)"), tab: .uninstalled)
                }
                if !trashedItems.isEmpty {
                    receiptFilterButton(String(localized: "已移入 \(trashedItems.count)"), tab: .trashed)
                }
                Spacer()
            }
            .monospacedDigit()
            }

            if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .font(JingType.rowTitle)
                        .foregroundStyle(JingPalette.amberText(scheme))
                    Text(message)
                        .font(JingType.secondary)
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .lineLimit(2)
                    Spacer()
                    JingCircleIconButton(systemImage: "xmark", label: String(localized: "关闭提示"), size: 20) {
                        onDismissMessage()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(JingPalette.amberFill(scheme))
                )
            }

            if inFlight {
                VStack(spacing: 14) {
                    ZenInkSweepIndicator(width: 220)
                    Text(progress == .idle ? String(localized: "正在逐项处理…") : progress.text)
                        .font(JingType.body)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else if allSucceeded {
                EmptyView()
            } else if reasonGroups.isEmpty {
                Text(String(localized: "当前分类下没有项目"))
                    .font(JingType.rowTitle)
                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else if visibleResults.count <= 12 {
                // Short receipts hug their content and scroll only when the window is too low.
                ViewThatFits(in: .vertical) {
                    reasonGroupList
                    ScrollView { reasonGroupList }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(reasonGroups) { group in
                            reasonGroupTray(group)
                        }
                    }
                }
                .frame(maxHeight: 360)
            }

            HStack(spacing: 10) {
                if inFlight {
                    Spacer()
                } else if busy {
                    ZenInkRippleSpinner(size: 14)
                    Text(progress == .idle ? String(localized: "正在处理…") : progress.text)
                        .font(JingType.rowTitle)
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)
                    Spacer()
                    if !writing {
                        JingCapsuleButton(String(localized: "取消"), scale: .small) {
                            onCancelBusy()
                        }
                    }
                } else {
                    if needsPermissionHint {
                        JingCapsuleButton(String(localized: "开启完全磁盘访问")) {
                            onOpenPermissions()
                        }
                    }

                    if allSucceeded && !trashedItems.isEmpty {
                        JingCapsuleButton(String(localized: "打开废纸篓")) {
                            NSWorkspace.shared.open(
                                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
                            )
                        }
                    }

                    Spacer()

                    if !retryableItems.isEmpty {
                        JingCapsuleButton(String(localized: "重试（\(retryableItems.count)）")) {
                            onRequestRetry()
                        }
                    } else if !allSucceeded {
                        JingCapsuleButton(String(localized: "重新扫描")) {
                            onRescan()
                        }
                    }

                    JingCapsuleButton(String(localized: "完成"), prominent: true) {
                        onDismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 2)
        }
        .padding(24)
        .frame(width: 560)
        .background {
            ZStack {
                if reduceTransparency {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(JingTheme.solidCanvasFallback(scheme))
                } else {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(.regularMaterial)
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(JingTheme.modalCardTint(scheme))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(JingTheme.modalCardBorder(scheme), lineWidth: 1)
            )
        }
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.36 : 0.11), radius: 28, y: 10)
        .task(id: results) {
            survivingPaths = await existingPaths(among: results.map(\.path))
        }
        .onAppear {
            guard !inFlight else { return }
            announceForAccessibility(String(localized: "\(headlineTitle)。\(headlineSubtitle)"))
        }
        .onChange(of: failedItems.count) { _, count in
            if activeTab == .failed && count == 0 { activeTab = .all }
        }
        .onChange(of: skippedItems.count) { _, count in
            if activeTab == .skipped && count == 0 { activeTab = .all }
        }
        .onChange(of: deletedItems.count) { _, count in
            if activeTab == .deleted && count == 0 { activeTab = .all }
        }
        .onChange(of: uninstalledItems.count) { _, count in
            if activeTab == .uninstalled && count == 0 { activeTab = .all }
        }
        .onChange(of: trashedItems.count) { _, count in
            if activeTab == .trashed && count == 0 { activeTab = .all }
        }
    }

    private func receiptFilterButton(_ title: String, tab: ReceiptFilterTab) -> some View {
        let isActive = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            Text(title)
                .font(JingType.caption.weight(isActive ? .medium : .regular))
                .foregroundStyle(isActive ? JingPalette.inkPrimary(scheme) : JingPalette.inkSecondary(scheme))
                .padding(.horizontal, 10)
                .minimumScaleFactor(0.88)
                .frame(minHeight: 24)
                .background(
                    Capsule()
                        .fill(isActive ? JingPalette.rowSelected(scheme) : JingPalette.pillFill(scheme))
                        .overlay(
                            Capsule()
                                .strokeBorder(isActive ? JingPalette.inkFocusBorder(scheme) : JingPalette.pillBorder(scheme), lineWidth: isActive ? 0.75 : 1)
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func reasonGroupTray(_ group: ReceiptReasonGroup) -> some View {
        let groupCopyKey = "group::\(group.id)"
        return ZenTray {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    switch group.category {
                    case .failed:
                        JingTag(String(localized: "失败"), style: .amber)
                    case .skipped:
                        JingTag(String(localized: "已跳过"), style: .amber)
                    case .deleted:
                        JingTag(String(localized: "已删除"), style: .neutral)
                    case .uninstalled:
                        JingTag(String(localized: "已卸载"), style: .neutral)
                    case .trashed:
                        JingTag(String(localized: "已移入"), style: .neutral)
                    }

                    Text(group.reasonTitle)
                        .font(JingType.rowTitle.weight(.medium))
                        .help(group.reasonTitle)
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(String(localized: "\(group.items.count) 项"))
                        .font(JingType.caption)
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .monospacedDigit()
                        .fixedSize()

                    Spacer()

                    if group.items.count > 1 {
                        JingQuietTextButton(copiedToken == groupCopyKey ? String(localized: "已复制") : String(localized: "复制本组路径"), subdued: true) {
                            copyTextToPasteboard(group.items.map(\.path).joined(separator: "\n"))
                            markCopied(groupCopyKey)
                        }
                    }
                }

                VStack(spacing: 4) {
                    ForEach(group.items) { item in
                        receiptItemRow(item)
                    }
                }
            }
            .padding(12)
        }
    }

    private func receiptItemRow(_ item: JingResult) -> some View {
        let surviving = survivingPaths.contains(item.path)
        let rowCopyKey = "item::\(item.path)"

        return HStack(spacing: 8) {
            Text(JingFormat.prettyPath(item.path))
                .font(JingType.monoPath)
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.path)
                .textSelection(.enabled)

            if item.retryable {
                JingTag(String(localized: "可重试"), style: .amber)
            }

            Spacer(minLength: 6)

            HStack(spacing: 2) {
                let copied = copiedToken == rowCopyKey
                JingRowIconButton(
                    systemImage: copied ? "checkmark" : "doc.on.doc",
                    label: copied ? String(localized: "已复制") : String(localized: "复制路径"),
                    activeTint: copied ? JingPalette.inkPrimary(scheme) : nil
                ) {
                    copyTextToPasteboard(item.path)
                    markCopied(rowCopyKey)
                }

                if surviving {
                    JingRowIconButton(systemImage: "folder", label: String(localized: "在访达中定位文件")) {
                        locateSurvivingFile(item.path)
                    }
                } else {
                    Color.clear.frame(width: 24, height: 24)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
