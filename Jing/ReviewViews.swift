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
    case all = "全部"
    case recommended = "推荐"
    case selected = "已选"
    case blocked = "只读保护"
    var id: String { rawValue }
}

enum UninstallSortField: String, CaseIterable, Identifiable, Hashable {
    case size = "按体积"
    case name = "按名称"
    var id: String { rawValue }
}

enum UninstallMode: String, CaseIterable, Identifiable, Hashable {
    case full = "完整卸载"
    case dataOnly = "仅清资料（保留应用）"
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
    case trashed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .failed: "失败"
        case .skipped: "已跳过"
        case .trashed: "已移入"
        }
    }

    var iconName: String {
        switch self {
        case .failed: "exclamationmark.triangle.fill"
        case .skipped: "arrow.uturn.right.circle.fill"
        case .trashed: "checkmark.circle.fill"
        }
    }

    static func from(_ item: JingResult) -> ReceiptCategory {
        switch item.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "trashed":
            return .trashed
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
    let id: String
    let title: String
    let subtitle: String
    let policy: CleanGroupPolicy
    let rows: [JingRow]
    let totalBytes: Int64
    let unknownCount: Int
    let selectableCount: Int
    let recommendedCount: Int
    let selectedCount: Int
    let selectedBytes: Int64
}

struct JingSelectionSummary {
    let count: Int
    let knownBytes: Int64
    let unknownCount: Int
    let samplePaths: [String]
    let affectedApps: [JingAppInfo]
    let appBundleCount: Int
    let dataRowCount: Int

    var isEmpty: Bool { count == 0 }

    var formattedBytes: String {
        if knownBytes == 0 && unknownCount > 0 {
            return "大小待定"
        }
        let base = JingFormat.bytes(knownBytes)
        if unknownCount > 0 {
            return "\(base)（另 \(unknownCount) 项大小未知）"
        }
        return base
    }
}

struct CleanScanOverview {
    let reclaimableCount: Int
    let reclaimableBytes: Int64
    let recommendedBytes: Int64
    let reviewBytes: Int64
    let protectedBytes: Int64
    let unknownCount: Int
    let blockedCount: Int
    let groupCount: Int
}

// MARK: - Palette Tokens (Delegated to JingTheme Clear-Glass & Oort Clear-Sky Azure)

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

    static func accent(_ scheme: ColorScheme) -> Color {
        JingTheme.accent(scheme)
    }

    static func accentStrong(_ scheme: ColorScheme) -> Color {
        JingTheme.accentStrong(scheme)
    }

    static func accentSoft(_ scheme: ColorScheme) -> Color {
        JingTheme.accentSoft(scheme)
    }

    static func accentBorder(_ scheme: ColorScheme) -> Color {
        JingTheme.accentBorder(scheme)
    }

    static func reviewBar(_ scheme: ColorScheme) -> Color {
        JingTheme.accent(scheme).opacity(scheme == .dark ? 0.56 : 0.48)
    }

    static func protectedBar(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(.sRGB, red: 158 / 255.0, green: 172 / 255.0, blue: 188 / 255.0, opacity: 0.45)
            : Color(.sRGB, red: 152 / 255.0, green: 164 / 255.0, blue: 178 / 255.0, opacity: 0.45)
    }

    static func celadonText(_ scheme: ColorScheme) -> Color {
        JingTheme.jadeText(scheme)
    }

    static func celadonFill(_ scheme: ColorScheme) -> Color {
        JingTheme.jadeBg(scheme)
    }

    static func celadonBorder(_ scheme: ColorScheme) -> Color {
        JingTheme.jadeBorder(scheme)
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

    static func hairlineStrong(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.14)
            : Color(.sRGB, red: 112 / 255.0, green: 126 / 255.0, blue: 142 / 255.0, opacity: 0.18)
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
    static func bytes(_ value: Int64?) -> String {
        guard let value else { return "大小未知" }
        if value <= 0 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func parseSize(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower == "0" || lower == "0 b" || lower == "zero kb" || lower == "empty" || lower == "空" {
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
        case "", "b", "byte", "bytes", "字节":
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

    static func groupTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "其他项目" }
        switch trimmed.lowercased() {
        case "app", "application", "bundle":
            return "应用本体"
        case "log", "logs", "diagnostics", "diagnostic_reports", "crash":
            return "日志与诊断"
        case "cache", "caches", "user_caches", "temp", "temporary", "temporary cache":
            return "应用缓存"
        case "preferences", "preference", "settings", "plist":
            return "偏好设置"
        case "support", "application_support", "application support", "data":
            return "应用支持"
        case "containers", "container", "sandbox":
            return "沙盒容器"
        case "group_containers", "group containers":
            return "共享容器"
        case "saved_state", "saved state", "saved application state":
            return "窗口状态"
        case "http", "http_storage", "httpstorages", "cookies", "webkit":
            return "网络与网页存储"
        case "launch", "launch_agents", "launch_daemons", "login_items", "daemons":
            return "启动项与服务"
        case "browser", "browsers":
            return "浏览器缓存"
        case "dev", "developer", "xcode", "toolchains", "开发工具":
            return "开发工具产物"
        case "user_essentials", "essentials", "用户文件":
            return "用户常规缓存"
        case "orphans", "leftovers", "remnants", "应用残留":
            return "应用残留"
        case "system", "系统":
            return "系统与核心资料"
        case "trash":
            return "废纸篓"
        default:
            return trimmed
        }
    }

    static func groupSubtitle(for title: String, policy: CleanGroupPolicy) -> String {
        switch policy {
        case .recommended:
            return "崩溃回执与滚动运行日志，仅此分类默认勾选"
        case .blocked:
            return "涉及正式归档、保护路径或系统受限目录，仅只读展示"
        case .review:
            switch title {
            case "应用缓存":
                return "可由应用自动重建，建议按需复核"
            case "开发工具产物":
                return "本地构建中间缓存，清理后首次编译会重新生成"
            case "浏览器缓存":
                return "着色器与离线静态资源缓存，不含书签与密码"
            default:
                return "按需逐项复核后再决定是否移入废纸篓"
            }
        }
    }

    static func cleanRowReasonText(for row: JingRow) -> String {
        let trimmed = row.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "log", "logs":
            return "滚动运行日志 · 可安全重建"
        case "cache", "caches":
            return "可重建缓存 · 建议按需复核"
        case "protected", "whitelist", "whitelisted":
            return "硬保护路径 · 仅只读展示"
        case "previewonly", "preview_only":
            return "仅只读预览 · 不在直接清理范围内"
        case "adminrequired", "admin_required", "admin", "root":
            return "需管理员权限 · 图形端不主动提权"
        case "running", "in_use", "inuse", "active":
            return "正在运行 · 退出后可移入废纸篓"
        case "manualreview", "manual_review", "review":
            return "按需复核 · 默认不勾选"
        case "personaldata", "personal_data", "个人数据":
            return "个人资料 · 需手动复核"
        case "shareddatakept", "shared_data_kept", "保留共享数据":
            return "多副本或共享资料 · 默认保留"
        case "recommended", "disposable", "immediate":
            return row.recommended ? "安全可重建残留 · 默认勾选" : "按需复核"
        case "":
            return row.blocked ? "受保护项 · 仅只读展示" : (row.recommended ? "低风险可重建项" : "建议按需复核")
        default:
            return trimmed
        }
    }

    static func resultReason(_ raw: String, category: ReceiptCategory) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            switch category {
            case .trashed: return "已移入废纸篓"
            case .skipped: return "已按安全规则跳过"
            case .failed: return "未能完成移入操作"
            }
        }
        switch trimmed.lowercased() {
        case "ok", "done", "success", "trashed", "removed", "deleted":
            return "已移入废纸篓"
        case "covered":
            return "已随上级目录一并移入废纸篓"
        case "duplicate", "duplicates":
            return "重复目标路径，已合并跳过"
        case "permission", "permission_denied", "permissiondenied", "eacces", "eperm", "denied", "adminrequired", "admin_required":
            return category == .skipped
                ? "缺少访问或管理权限，已安全跳过"
                : "权限不足，请检查完全磁盘访问或应用管理权限"
        case "trashunavailable", "trash_unavailable":
            return "无法访问废纸篓，请检查磁盘与废纸篓权限"
        case "running", "busy", "in_use", "live-cache":
            return category == .skipped
                ? "应用或缓存正在使用中，已跳过"
                : "项目正在使用中，请退出相关应用后重试"
        case "protected", "blocked", "whitelisted":
            return "命中安全保护或白名单规则，已保留"
        case "shared", "shared-owner", "owner-unknown":
            return "多应用或多副本共享数据，已保留"
        case "changed", "identity_changed", "mismatch":
            return "文件身份在扫描后已变化，需重新扫描"
        case "not_found", "missing", "enoent":
            return "原路径已不存在"
        case "unsupported", "manualremoval", "homebrew":
            return "需专用卸载器或包管理器处理，不支持直接移入废纸篓"
        case "unselected_child", "partial":
            return "包含未勾选或受保护子项，已跳过父目录"
        case "error", "failed", "timeout":
            return "移入废纸篓失败"
        default:
            return trimmed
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

    static func filterUncoveredPaths(_ paths: Set<String>) -> Set<String> {
        guard paths.count > 1 else { return paths }
        let sorted = paths.sorted { $0.count < $1.count }
        var kept: [String] = []
        kept.reserveCapacity(sorted.count)
        for candidate in sorted {
            let covered = kept.contains { parent in
                candidate.hasPrefix(parent == "/" ? "/" : parent + "/")
            }
            if !covered {
                kept.append(candidate)
            }
        }
        return Set(kept)
    }

    static func isManualReviewPersonalData(_ row: JingRow) -> Bool {
        if !row.recommended { return true }
        let lowered = row.reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "个人数据", "personaldata", "personal_data",
             "保留共享数据", "shareddatakept", "shared_data_kept",
             "manualreview", "manual_review", "review", "建议复核", "需手动复核":
            return true
        default:
            return false
        }
    }

    static func safeRecommendedBatch(_ rows: [JingRow]) -> [JingRow] {
        let candidates = rows.filter { row in
            guard !row.blocked, !isManualReviewPersonalData(row) else { return false }
            let prefix = row.path == "/" ? "/" : row.path + "/"
            return !rows.contains { child in
                guard child.path != row.path, child.path.hasPrefix(prefix) else { return false }
                return child.blocked || isManualReviewPersonalData(child)
            }
        }
        return candidates.sorted { $0.path.count < $1.path.count }
    }

    static func safeSelectableBatch(_ rows: [JingRow]) -> [JingRow] {
        let candidates = rows.filter { row in
            guard !row.blocked else { return false }
            let prefix = row.path == "/" ? "/" : row.path + "/"
            return !rows.contains { child in
                guard child.path != row.path, child.path.hasPrefix(prefix) else { return false }
                return child.blocked
            }
        }
        return candidates.sorted { $0.path.count < $1.path.count }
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
                if row.recommended && !isManualReviewPersonalData(row) {
                    recBytes = Int64.max - recBytes >= b ? recBytes + b : Int64.max
                } else {
                    revBytes = Int64.max - revBytes >= b ? revBytes + b : Int64.max
                }
            } else {
                unknown += 1
            }
        }

        var protBytes: Int64 = 0
        for row in blocked where uncoveredBlocked.contains(row.path) {
            if let b = row.bytes {
                protBytes = Int64.max - protBytes >= b ? protBytes + b : Int64.max
            }
        }

        let groups = Set(unique.map { groupTitle($0.group) })
        return CleanScanOverview(
            reclaimableCount: uncoveredReclaimable.count,
            reclaimableBytes: totalBytes,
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
        var dataCount = 0

        for path in uncovered {
            if appPathsSet.contains(path) {
                bundleCount += 1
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
            dataRowCount: dataCount
        )
    }

    static func groupResultsByReason(_ results: [JingResult]) -> [ReceiptReasonGroup] {
        var groups: [ReceiptReasonGroup] = []
        for category in [ReceiptCategory.failed, .skipped, .trashed] {
            let matching = results.filter { ReceiptCategory.from($0) == category }
            guard !matching.isEmpty else { continue }

            var order: [String] = []
            var buckets: [String: [JingResult]] = [:]
            for item in matching {
                let label = resultReason(item.reason, category: category)
                if buckets[label] == nil {
                    order.append(label)
                }
                buckets[label, default: []].append(item)
            }

            let categoryGroups = order.compactMap { label -> ReceiptReasonGroup? in
                guard let items = buckets[label], !items.isEmpty else { return nil }
                let retryCount = items.filter(\.retryable).count
                return ReceiptReasonGroup(
                    id: "\(category.rawValue)::\(label)",
                    category: category,
                    reasonTitle: label,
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

    static func icon(for path: String) -> NSImage {
        let key = path as NSString
        if let existing = cache.object(forKey: key) {
            return existing
        }
        let icon: NSImage
        if pathStillExists(path) {
            icon = NSWorkspace.shared.icon(forFile: path)
        } else {
            icon = NSWorkspace.shared.icon(for: .applicationBundle)
        }
        icon.size = NSSize(width: 64, height: 64)
        cache.setObject(icon, forKey: key)
        return icon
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
                .font(.system(size: size <= 24 ? 11 : 12, weight: .regular))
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
}

struct JingCheckButton: View {
    let state: CheckVisualState
    let accessibilityTitle: String
    var action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    private var accessibilityStateText: String {
        switch state {
        case .checked: "已勾选"
        case .mixed: "部分勾选"
        case .unchecked: "未勾选"
        case .locked: "受保护不可勾选"
        }
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                switch state {
                case .locked:
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .frame(width: 16, height: 16)
                case .unchecked:
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(JingPalette.hairlineStrong(scheme), lineWidth: 1.25)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.55))
                        )
                        .frame(width: 16, height: 16)
                case .checked, .mixed:
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(JingPalette.accent(scheme))
                        .frame(width: 16, height: 16)
                    Image(systemName: state == .checked ? "checkmark" : "minus")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state == .locked || !isEnabled)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(accessibilityStateText)
    }
}

private struct ZenIndeterminateProgressBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var travel: CGFloat = -0.35

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(JingPalette.pillFill(scheme))

                Capsule()
                    .fill(JingPalette.accent(scheme))
                    .frame(width: geo.size.width * (reduceMotion ? 0.42 : 0.36))
                    .offset(x: reduceMotion ? geo.size.width * 0.29 : geo.size.width * travel)
            }
        }
        .frame(width: 260, height: 5)
        .clipShape(Capsule())
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: true)) {
                travel = 0.64
            }
        }
    }
}

private struct CapsuleSearchField: View {
    let placeholder: String
    @Binding var text: String
    var focusBinding: FocusState<Bool>.Binding
    var minWidth: CGFloat? = nil

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(JingPalette.inkTertiary(scheme))

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .focused(focusBinding)
                .frame(minWidth: minWidth)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            Capsule()
                .fill(focusBinding.wrappedValue
                    ? (scheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.86))
                    : JingPalette.pillFill(scheme))
                .overlay(
                    Capsule()
                        .strokeBorder(
                            focusBinding.wrappedValue
                                ? JingPalette.accentBorder(scheme)
                                : JingPalette.pillBorder(scheme),
                            lineWidth: 1
                        )
                )
        )
        .background {
            Button("") { focusBinding.wrappedValue = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
    }
}

// MARK: - Clean Workspace View

struct CleanWorkspaceView: View {
    let model: JingModel
    let permissions: PermissionCompanionController
    @Binding var searchText: String
    @Binding var filter: CleanRowFilter
    @Binding var expandedGroups: Set<String>
    let onRequestApply: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool

    private var uniqueCleanRows: [JingRow] {
        JingFormat.uniqueRows(model.cleanRows)
    }

    private var overview: CleanScanOverview {
        JingFormat.cleanOverview(rows: uniqueCleanRows)
    }

    private var selectionSummary: JingSelectionSummary {
        JingFormat.cleanSelectionSummary(rows: uniqueCleanRows, selected: model.selected)
    }

    var body: some View {
        if !model.cleanScanned && model.busy {
            scanningStage
        } else if !model.cleanScanned {
            idleStage
        } else if overview.reclaimableCount == 0 {
            spotlessStage
        } else {
            detailWorkspace
        }
    }

    // MARK: Idle Stage

    private var idleStage: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 20)

            KaresansuiCleanHeroView(phase: .idle)
                .frame(width: 280, height: 168)

            HStack(spacing: 6) {
                Text("拂去缓存与陈旧日志，留白磁盘空间")
                    .font(.system(size: 14.5, weight: .regular))
                    .tracking(0.3)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.86))
                    .lineLimit(1)

                ZenBrushCitationButton(
                    permissions.fullDiskAccessGranted
                        ? "只读扫描缓存、日志与应用残留，默认仅勾选低风险日志；确认后统一移入废纸篓，随时可原路放回。"
                        : "只读扫描缓存、日志与应用残留，默认仅勾选低风险日志；当前尚未开启完全磁盘访问，部分受保护沙盒容器缓存将跳过。"
                )
            }
            .zIndex(30)

            JingCapsuleButton("开始扫描", scale: .large, prominent: true) {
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
        VStack(spacing: 14) {
            Spacer(minLength: 20)

            KaresansuiCleanHeroView(phase: .scanning)
                .frame(width: 280, height: 168)

            Text("正在审视缓存与陈旧日志…")
                .font(.system(size: 14, weight: .regular))
                .tracking(0.2)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .lineLimit(1)

            ZenIndeterminateProgressBar()
                .padding(.vertical, 2)

            if !model.writing {
                JingCapsuleButton("取消扫描") {
                    model.cancel()
                }
                .keyboardShortcut(.cancelAction)
                .padding(.top, 2)
            }

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Spotless Stage

    private var spotlessStage: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 20)

            KaresansuiCleanHeroView(phase: .spotless)
                .frame(width: 280, height: 168)

            HStack(spacing: 6) {
                Text(
                    permissions.fullDiskAccessGranted
                        ? "当前洁净无尘，无需清理"
                        : "未检出常规残留，受保护容器需开启完全磁盘访问后审视"
                )
                    .font(.system(size: 14.5, weight: .regular))
                    .tracking(0.3)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.86))
                    .lineLimit(1)

                ZenBrushCitationButton(
                    {
                        let base = overview.blockedCount > 0
                            ? "未发现可清理的缓存与日志残留，另有 \(overview.blockedCount) 项核心资料处于只读保护。"
                            : "未发现可清理的缓存与日志残留。"
                        if permissions.fullDiskAccessGranted {
                            return base
                        }
                        return base + "因尚未授权完全磁盘访问，沙盒容器与系统受保护缓存暂未纳入本次扫描。"
                    }()
                )
            }
            .zIndex(30)

            HStack(spacing: 10) {
                JingCapsuleButton("重新扫描", disabled: model.busy) {
                    model.scanClean()
                }

                if !permissions.fullDiskAccessGranted {
                    JingCapsuleButton("开启权限", prominent: true) {
                        model.openPermissions(.fullDiskAccess)
                    }
                }
            }
            .padding(.top, 4)

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Clean Detail Workspace (Direct Entry)

    private var filteredSections: [CleanGroupSection] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = uniqueCleanRows.filter { row in
            switch filter {
            case .all: break
            case .recommended:
                if row.blocked || JingFormat.isManualReviewPersonalData(row) { return false }
            case .selected:
                if row.blocked || !model.selected.contains(row.path) { return false }
            case .blocked:
                if !row.blocked { return false }
            }
            guard !query.isEmpty else { return true }
            let groupName = JingFormat.groupTitle(row.group)
            return row.title.localizedCaseInsensitiveContains(query)
                || row.path.localizedCaseInsensitiveContains(query)
                || groupName.localizedCaseInsensitiveContains(query)
                || row.reason.localizedCaseInsensitiveContains(query)
        }

        var bucketOrder: [String] = []
        var buckets: [String: [JingRow]] = [:]
        for row in matching {
            let key = JingFormat.groupTitle(row.group)
            if buckets[key] == nil {
                bucketOrder.append(key)
            }
            buckets[key, default: []].append(row)
        }

        let sections: [CleanGroupSection] = bucketOrder.compactMap { key in
            guard let rawRows = buckets[key], !rawRows.isEmpty else { return nil }
            let sortedRows = rawRows.sorted { lhs, rhs in
                if lhs.blocked != rhs.blocked { return !lhs.blocked }
                let lb = lhs.bytes ?? -1
                let rb = rhs.bytes ?? -1
                if lb != rb { return lb > rb }
                return lhs.path < rhs.path
            }
            let uncoveredAll = JingFormat.filterUncoveredPaths(Set(sortedRows.map(\.path)))
            var totalBytes: Int64 = 0
            var unknown = 0
            for row in sortedRows where uncoveredAll.contains(row.path) {
                if let b = row.bytes {
                    totalBytes = Int64.max - totalBytes >= b ? totalBytes + b : Int64.max
                } else {
                    unknown += 1
                }
            }
            let selectable = sortedRows.filter { !$0.blocked }
            let safeRecommended = JingFormat.safeRecommendedBatch(sortedRows)
            let selectedRows = selectable.filter { model.selected.contains($0.path) }
            let uncoveredSelected = JingFormat.filterUncoveredPaths(Set(selectedRows.map(\.path)))
            var selBytes: Int64 = 0
            for row in selectedRows where uncoveredSelected.contains(row.path) {
                if let b = row.bytes {
                    selBytes = Int64.max - selBytes >= b ? selBytes + b : Int64.max
                }
            }

            let policy: CleanGroupPolicy
            if selectable.isEmpty {
                policy = .blocked
            } else if !safeRecommended.isEmpty && safeRecommended.count == selectable.count {
                policy = .recommended
            } else {
                policy = .review
            }

            return CleanGroupSection(
                id: key,
                title: key,
                subtitle: JingFormat.groupSubtitle(for: key, policy: policy),
                policy: policy,
                rows: sortedRows,
                totalBytes: totalBytes,
                unknownCount: unknown,
                selectableCount: selectable.count,
                recommendedCount: safeRecommended.count,
                selectedCount: selectedRows.count,
                selectedBytes: selBytes
            )
        }

        return sections.sorted { lhs, rhs in
            func rank(_ policy: CleanGroupPolicy) -> Int {
                switch policy {
                case .recommended: 0
                case .review: 1
                case .blocked: 2
                }
            }
            if rank(lhs.policy) != rank(rhs.policy) {
                return rank(lhs.policy) < rank(rhs.policy)
            }
            if lhs.totalBytes != rhs.totalBytes {
                return lhs.totalBytes > rhs.totalBytes
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    private var detailWorkspace: some View {
        let sections = filteredSections
        let autoExpandAll = filter != .all || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    cleanDetailHeader

                    if sections.isEmpty {
                        ZenTray {
                            VStack(spacing: 10) {
                                Text("当前筛选条件下暂无匹配条目。")
                                    .font(.system(size: 13))
                                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                                JingCapsuleButton("重置筛选") {
                                    filter = .all
                                    searchText = ""
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .padding(.horizontal, 20)
                        }
                    } else {
                        LazyVStack(spacing: 14) {
                            ForEach(sections) { section in
                                let isExpanded = autoExpandAll || expandedGroups.contains(section.id)
                                CleanGroupTray(
                                    section: section,
                                    expanded: isExpanded,
                                    selectedPaths: model.selected,
                                    busy: model.busy,
                                    fullDiskAccessGranted: permissions.fullDiskAccessGranted,
                                    isUserProtected: { model.isProtectedByUser($0) },
                                    isKeptPersonalData: { model.isKeptPersonalData($0) },
                                    onToggleExpand: {
                                        runAnimated(.easeInOut(duration: 0.18), reduceMotion: reduceMotion) {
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
                        }
                    }
                }
                .padding(.horizontal, 26)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }

            cleanStickyFooter
        }
        .padding(.top, 16)
    }

    private var cleanDetailHeader: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("可拂去 \(JingFormat.bytes(overview.reclaimableBytes))")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .monospacedDigit()

            Text(cleanSublineText)
                .font(.system(size: 13))
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .monospacedDigit()

            proportionBar
            proportionLegend

            HStack(spacing: 10) {
                JingSegmentedPicker(
                    selection: $filter,
                    options: CleanRowFilter.allCases.map { ($0, $0.rawValue) }
                )

                Spacer(minLength: 8)

                CapsuleSearchField(
                    placeholder: "筛选名称或路径...",
                    text: $searchText,
                    focusBinding: $searchFocused,
                    minWidth: 140
                )
                .frame(maxWidth: 190)

                JingCapsuleButton("仅选推荐", disabled: model.busy) {
                    model.selectOnlyRecommendedClean()
                }

                JingCapsuleButton("重新扫描", disabled: model.busy) {
                    model.scanClean()
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            .padding(.top, 2)
        }
    }

    private var cleanSublineText: String {
        var base = "默认仅勾选低风险日志 · 已选 \(JingFormat.bytes(selectionSummary.knownBytes))（\(selectionSummary.count) 项）"
        if overview.blockedCount > 0 {
            base += " · 只读保护 \(overview.blockedCount) 项"
        }
        return base
    }

    private var proportionBar: some View {
        let total = max(1, overview.recommendedBytes + overview.reviewBytes + overview.protectedBytes)
        let recFrac = overview.recommendedBytes > 0 ? max(0.02, Double(overview.recommendedBytes) / Double(total)) : 0
        let revFrac = overview.reviewBytes > 0 ? max(0.02, Double(overview.reviewBytes) / Double(total)) : 0
        let protFrac = overview.protectedBytes > 0 ? max(0.02, Double(overview.protectedBytes) / Double(total)) : 0
        let norm = max(1.0, recFrac + revFrac + protFrac)

        return GeometryReader { geo in
            let w = geo.size.width
            HStack(spacing: 2) {
                if recFrac > 0 {
                    Capsule()
                        .fill(JingPalette.accent(scheme))
                        .frame(width: max(4, w * (recFrac / norm)))
                }
                if revFrac > 0 {
                    Capsule()
                        .fill(JingPalette.reviewBar(scheme))
                        .frame(width: max(4, w * (revFrac / norm)))
                }
                if protFrac > 0 {
                    Capsule()
                        .fill(JingPalette.protectedBar(scheme))
                        .frame(width: max(4, w * (protFrac / norm)))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 5)
        .background(Capsule().fill(JingPalette.pillFill(scheme)))
        .clipShape(Capsule())
    }

    private var proportionLegend: some View {
        HStack(spacing: 16) {
            legendItem(color: JingPalette.accent(scheme), title: "推荐日志", bytes: overview.recommendedBytes)
            legendItem(color: JingPalette.reviewBar(scheme), title: "按需复核", bytes: overview.reviewBytes)
            legendItem(color: JingPalette.protectedBar(scheme), title: "只读保护", bytes: overview.protectedBytes)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(JingPalette.inkTertiary(scheme))
        .monospacedDigit()
    }

    private func legendItem(color: Color, title: String, bytes: Int64) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text("\(title) \(JingFormat.bytes(bytes))")
        }
    }

    private var cleanStickyFooter: some View {
        HStack(spacing: 14) {
            if selectionSummary.isEmpty {
                Text("未选择清理条目")
                    .font(.system(size: 12))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .lineLimit(1)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(JingFormat.bytes(selectionSummary.knownBytes))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .monospacedDigit()

                    Text("已选 \(selectionSummary.count) 项")
                        .font(.system(size: 12))
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            JingDestructiveHoverButton("移入废纸篓", disabled: selectionSummary.isEmpty || model.busy) {
                onRequestApply()
            }
        }
        .padding(.leading, 236)
        .padding(.trailing, 24)
        .frame(height: 58)
        .background(JingPalette.actionBarFill(scheme))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(JingPalette.hairline(scheme))
                .frame(height: 1)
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

private struct CleanGroupTray: View {
    let section: CleanGroupSection
    let expanded: Bool
    let selectedPaths: Set<String>
    let busy: Bool
    let fullDiskAccessGranted: Bool
    let isUserProtected: (JingRow) -> Bool
    let isKeptPersonalData: (JingRow) -> Bool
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

    var body: some View {
        ZenTray {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    JingCheckButton(
                        state: groupCheckState,
                        accessibilityTitle: "选择分组 \(section.title)"
                    ) {
                        onToggleGroupSelect()
                    }
                    .disabled(busy || section.selectableCount == 0)

                    Button(action: onToggleExpand) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 7) {
                                    Text(section.title)
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundStyle(JingPalette.inkPrimary(scheme))

                                    groupPolicyTag
                                }

                                Text(section.subtitle)
                                    .font(.system(size: 12))
                                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            if section.policy == .blocked {
                                Text("仅只读展示")
                                    .font(.system(size: 12.5, weight: .regular))
                                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                            } else {
                                Text("\(JingFormat.bytes(section.selectedBytes)) / \(JingFormat.bytes(section.totalBytes))")
                                    .font(.system(size: 12.5, weight: .regular))
                                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                                    .monospacedDigit()
                            }

                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(JingPalette.inkTertiary(scheme))
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                                .frame(width: 14)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 56)
                .background(headerHover ? JingPalette.rowHover(scheme) : Color.clear)
                .onHover { headerHover = $0 }

                if expanded {
                    Rectangle()
                        .fill(JingPalette.hairline(scheme))
                        .frame(height: 1)

                    VStack(spacing: 0) {
                        ForEach(Array(section.rows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 {
                                Rectangle()
                                    .fill(JingPalette.hairline(scheme))
                                    .frame(height: 1)
                                    .padding(.horizontal, 16)
                            }

                            CleanItemRowView(
                                row: row,
                                isSelected: selectedPaths.contains(row.path),
                                busy: busy,
                                requiresFdaNotice: !fullDiskAccessGranted && row.path.contains("/Library/Containers/"),
                                isUserProtected: isUserProtected(row),
                                isKeptPersonalData: isKeptPersonalData(row),
                                onToggle: { onToggleRow(row) },
                                onProtect: { onProtectRow(row) }
                            )
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var groupPolicyTag: some View {
        switch section.policy {
        case .recommended:
            JingTag("默认推荐", style: .recommended)
        case .review:
            JingTag("按需复核", style: .neutral)
        case .blocked:
            JingTag("硬保护 · 只读", style: .neutral)
        }
    }
}

private struct CleanItemRowView: View {
    let row: JingRow
    let isSelected: Bool
    let busy: Bool
    let requiresFdaNotice: Bool
    let isUserProtected: Bool
    let isKeptPersonalData: Bool
    let onToggle: () -> Void
    let onProtect: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var canToggleProtect: Bool {
        !row.blocked || isUserProtected || row.reason == "已加入保护清单"
    }

    var body: some View {
        HStack(spacing: 12) {
            JingCheckButton(
                state: row.blocked ? .locked : (isSelected ? .checked : .unchecked),
                accessibilityTitle: JingFormat.displayTitle(for: row)
            ) {
                onToggle()
            }
            .disabled(busy || row.blocked)

            Button {
                if !row.blocked && !busy {
                    onToggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(JingFormat.displayTitle(for: row))
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(row.blocked ? JingPalette.inkSecondary(scheme) : JingPalette.inkPrimary(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if requiresFdaNotice {
                            JingTag("需完全磁盘访问权限", style: .amber)
                        }
                        if isUserProtected {
                            JingTag("已设为保留", style: .jade)
                        } else if isKeptPersonalData {
                            JingTag("上次已保留", style: .jade)
                        }
                    }

                    Text(JingFormat.prettyPath(row.path))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.path)

                    Text(JingFormat.cleanRowReasonText(for: row))
                        .font(.system(size: 12))
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy || row.blocked)

            HStack(spacing: 8) {
                if canToggleProtect {
                    JingKeepButton(isKept: isUserProtected, busy: busy, visible: hovering) {
                        onProtect()
                    }
                }

                JingRevealButton(path: row.path, visible: hovering)

                Text(JingFormat.bytes(row.bytes))
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .frame(minWidth: 68, alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .background(hovering && !row.blocked ? JingPalette.rowHover(scheme) : Color.clear)
        .onHover { hovering = $0 }
    }
}

// MARK: - Quiet Row Actions (revealed on hover)

/// "保留": keep this path permanently — future scans never pre-select or clean it.
struct JingKeepButton: View {
    let isKept: Bool
    let busy: Bool
    let visible: Bool
    let action: () -> Void

    var body: some View {
        let shown = visible || isKept
        JingCapsuleButton(
            isKept ? "已保留" : "保留",
            scale: .small,
            isProtected: isKept,
            disabled: busy
        ) {
            action()
        }
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
        .help(isKept ? "取消保留，恢复正常扫描" : "始终保留此项：以后扫描不再勾选或清理")
        .accessibilityHidden(!shown)
    }
}

/// Borderless text action for section headers (e.g. 全选), ink-toned with a soft hover wash.
struct JingQuietTextButton: View {
    private let title: String
    private let disabled: Bool
    private let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    init(_ title: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(hovered ? JingPalette.inkPrimary(scheme) : JingPalette.inkSecondary(scheme))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(Capsule().fill(hovered ? JingPalette.rowHover(scheme) : Color.clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
    }
}

/// Low-frequency "show in Finder" affordance; stays invisible until its row is hovered.
struct JingRevealButton: View {
    let path: String
    let visible: Bool
    var label: String = "在访达中显示"
    var size: CGFloat = 24

    var body: some View {
        JingCircleIconButton(
            systemImage: "arrow.up.forward.square",
            label: label,
            size: size
        ) {
            revealPathInFinder(path)
        }
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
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
    @Binding var savedChoicesByApp: [String: Set<String>]
    let onRequestApply: () -> Void

    private struct PendingAppDrop: Equatable {
        let path: String
        let resolvedPath: String
        let bundleID: String?
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var bowlTapped = false
    @State private var isDropTargeted = false
    @State private var anatomyHeaderHovered = false
    @State private var pendingAppDrop: PendingAppDrop?

    private var filteredInstalledApps: [JingAppInfo] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = model.apps.filter { app in
            guard !q.isEmpty else { return true }
            return app.name.localizedCaseInsensitiveContains(q)
                || app.bundleID.localizedCaseInsensitiveContains(q)
                || app.path.localizedCaseInsensitiveContains(q)
        }
        return list.sorted { lhs, rhs in
            switch sortField {
            case .name:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .size:
                let lb = totalBytes(for: lhs)
                let rb = totalBytes(for: rhs)
                if lb != rb { return lb > rb }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }

    private var filteredTrashApps: [JingAppInfo] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return model.trashApps }
        return model.trashApps.filter { app in
            app.name.localizedCaseInsensitiveContains(q)
                || app.bundleID.localizedCaseInsensitiveContains(q)
                || app.path.localizedCaseInsensitiveContains(q)
        }
    }

    private var activeApp: JingAppInfo? {
        if let path = selectedAppPath {
            if let trashed = model.trashApps.first(where: { $0.path == path }) { return trashed }
            if let installed = model.apps.first(where: { $0.path == path }) { return installed }
        }
        return filteredTrashApps.first ?? filteredInstalledApps.first ?? model.trashApps.first ?? model.apps.first
    }

    private var activeAppIsTrashed: Bool {
        guard let app = activeApp else { return false }
        return model.trashApps.contains(app)
    }

    var body: some View {
        Group {
            if !showingDetail || (model.apps.isEmpty && model.trashApps.isEmpty) {
                sanctuaryView
            } else {
                splitMasterDetailView
            }
        }
        .onChange(of: model.apps) { _, _ in
            if showingDetail && pendingAppDrop == nil {
                ensureActiveAppInspectedIfNeeded()
            }
        }
        .onChange(of: model.busy) { _, isBusy in
            guard !isBusy, let drop = pendingAppDrop else { return }
            pendingAppDrop = nil
            if let match = resolveDroppedApp(path: drop.path, resolvedPath: drop.resolvedPath, bundleID: drop.bundleID) {
                showingDetail = true
                selectApp(match.app, inTrash: match.inTrash)
            } else {
                model.message = "未能匹配拖入的应用（仅支持已安装应用目录或废纸篓中的唯一应用）。"
            }
        }
        .onChange(of: showingDetail) { _, isShowing in
            if isShowing && pendingAppDrop == nil {
                ensureActiveAppInspectedIfNeeded()
            }
        }
    }

    // MARK: Empty / Sanctuary Stage

    private var sanctuaryView: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 20)

            SingingBowlUninstallHeroView(hasTrashedAlert: !model.trashApps.isEmpty) {
                bowlTapped = true
            }
            .frame(width: 280, height: 168)

            HStack(spacing: 6) {
                Text("连同散落缓存与容器残留，将应用归入废纸篓")
                    .font(.system(size: 14.5, weight: .regular))
                    .tracking(0.3)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.86))
                    .lineLimit(1)

                ZenBrushCitationButton("按应用本体、缓存容器与个人数据分层核验（个人数据默认保留）；后台自动感知新移入废纸篓的应用残留。")
            }
            .zIndex(30)

            if model.busy {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(model.progress.isEmpty ? "正在读取已安装应用…" : model.progress)
                        .font(.system(size: 12.5))
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .lineLimit(1)
                    if !model.writing {
                        JingCapsuleButton("取消", scale: .small) {
                            model.cancel()
                        }
                    }
                }
                .padding(.top, 4)
            } else {
                JingCapsuleButton("选择应用", scale: .large, prominent: true) {
                    showingDetail = true
                    if model.apps.isEmpty {
                        model.loadApps()
                    } else {
                        ensureActiveAppInspectedIfNeeded()
                    }
                }
                .padding(.top, 4)
            }

            if let firstTrash = model.trashApps.first {
                Button {
                    showingDetail = true
                    selectApp(firstTrash, inTrash: true)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(JingPalette.amberAccent(scheme))
                            .frame(width: 6, height: 6)
                        Text("刚移入废纸篓：\(firstTrash.name) · 清理残留")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(JingPalette.amberText(scheme))
                            .lineLimit(1)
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
                .disabled(model.busy)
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
                    .strokeBorder(JingPalette.accent(scheme).opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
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
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                leftAppListPane
                    .frame(width: 262)

                Rectangle()
                    .fill(JingPalette.hairline(scheme))
                    .frame(width: 1)

                rightAnatomyPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            uninstallStickyFooter
        }
        .padding(.top, 14)
    }

    private var leftAppListPane: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                CapsuleSearchField(
                    placeholder: "搜索应用或 Bundle ID...",
                    text: $searchText,
                    focusBinding: $searchFocused
                )

                JingCircleIconButton(
                    systemImage: "arrow.uturn.backward",
                    label: "返回静水页",
                    size: 26
                ) {
                    runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                        showingDetail = false
                    }
                }
            }

            JingSegmentedPicker(
                selection: $sortField,
                options: UninstallSortField.allCases.map { ($0, $0.rawValue) }
            )
            .frame(maxWidth: .infinity)

            ScrollView {
                LazyVStack(spacing: 10) {
                    if !filteredTrashApps.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("废纸篓新移入 · 待清余痕")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(JingPalette.amberText(scheme))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)

                            ForEach(filteredTrashApps) { app in
                                UninstallAppListRow(
                                    app: app,
                                    inTrash: true,
                                    isSelected: activeApp?.path == app.path,
                                    isRunning: isAppRunning(app),
                                    isHomebrew: isAppHomebrew(app),
                                    displaySize: formattedSize(for: app)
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

                    VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("已安装应用")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                                Spacer()
                                JingCircleIconButton(
                                    systemImage: "arrow.clockwise",
                                    label: "刷新应用列表",
                                    size: 22
                                ) {
                                    model.loadApps()
                                }
                                .disabled(model.busy)
                            }
                            .padding(.horizontal, 8)
                            .padding(.top, 4)
                            .padding(.bottom, 2)

                            if filteredInstalledApps.isEmpty {
                                Text("无匹配应用")
                                    .font(.system(size: 12))
                                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 18)
                            } else {
                                ForEach(filteredInstalledApps) { app in
                                    UninstallAppListRow(
                                        app: app,
                                        inTrash: false,
                                        isSelected: activeApp?.path == app.path,
                                        isRunning: isAppRunning(app),
                                        isHomebrew: isAppHomebrew(app),
                                        displaySize: formattedSize(for: app)
                                    ) {
                                        selectApp(app, inTrash: false)
                                    }
                                }
                            }
                        }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    // MARK: Right '器与痕' Anatomy Pane

    @ViewBuilder
    private var rightAnatomyPane: some View {
        if let app = activeApp {
            let isTrashed = activeAppIsTrashed
            let rows = model.details[app.path] ?? []
            let appRows = rows.filter { $0.path == app.path || $0.group == "app" }
            let safeRemnantRows = rows.filter { row in
                row.path != app.path && row.group != "app" && !row.blocked && row.recommended
            }
            let personalDataRows = rows.filter { row in
                row.path != app.path
                    && row.group != "app"
                    && ((!row.blocked && !row.recommended) || model.isKeptPersonalData(row) || model.isProtectedByUser(row))
            }
            let personalPaths = Set(personalDataRows.map(\.path))
            let restrictedRows = rows.filter { row in
                row.path != app.path && row.group != "app" && row.blocked && !personalPaths.contains(row.path)
            }

            let isHomebrew = isAppHomebrew(app)
            let isRunning = isAppRunning(app)
            let isOutsidePreviewOnly = rows.contains { $0.reason == "此安装位置仅供预览" }
            let currentMode = resolvedMode(for: app, inTrash: isTrashed, isHomebrew: isHomebrew)

            let selectedForApp = rows.filter { !$0.blocked && model.selected.contains($0.path) }
            let uncoveredSelected = JingFormat.filterUncoveredPaths(Set(selectedForApp.map(\.path)))
            let selectedBytes = selectedForApp
                .filter { uncoveredSelected.contains($0.path) }
                .compactMap(\.bytes)
                .reduce(0, +)
            let totalAppBytes = totalBytes(for: app)

            let hasAppSelected = appRows.contains { !$0.blocked && model.selected.contains($0.path) }
            let hasCacheSelected = safeRemnantRows.contains { !$0.blocked && model.selected.contains($0.path) }
            let hasPersonalSelected = personalDataRows.contains { !$0.blocked && model.selected.contains($0.path) }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Anatomy Header
                    JingFlatSettingsTray {
                        HStack(spacing: 16) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(app.name)
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(JingPalette.inkPrimary(scheme))
                                    .lineLimit(1)

                                HStack(spacing: 8) {
                                    Text("已选 \(JingFormat.bytes(selectedBytes)) / 总占 \(JingFormat.bytes(totalAppBytes > 0 ? totalAppBytes : JingFormat.parseSize(app.size)))")
                                        .font(.system(size: 12.5, weight: .regular))
                                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                                        .monospacedDigit()
                                }

                                HStack(spacing: 6) {
                                    Text("\(JingFormat.prettyPath(app.path)) · \(app.bundleID)")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(app.path)

                                    JingRevealButton(
                                        path: app.path,
                                        visible: anatomyHeaderHovered,
                                        label: "在访达中显示应用",
                                        size: 22
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            AppRippleAnatomyDiagram(
                                appIcon: AppIconCache.icon(for: app.path),
                                fallbackTitle: app.name,
                                hasApp: hasAppSelected,
                                hasCache: hasCacheSelected,
                                hasPersonal: hasPersonalSelected,
                                isTrashed: isTrashed
                            )
                            .frame(width: 156, height: 104)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                    }
                    .onHover { anatomyHeaderHovered = $0 }

                    // Mode bar
                    HStack(spacing: 10) {
                        if isTrashed {
                            JingTag("原应用已在废纸篓 · 仅清关联余痕", style: .amber)
                        } else {
                            let modeBinding = Binding<UninstallMode>(
                                get: { currentMode },
                                set: { newMode in
                                    applyModeChange(newMode, for: app, inTrash: isTrashed, isHomebrew: isHomebrew)
                                }
                            )
                            JingSegmentedPicker(
                                selection: modeBinding,
                                options: UninstallMode.allCases.map { ($0, $0.rawValue) },
                                disabledOptions: isHomebrew ? [.full] : []
                            )
                            .disabled(model.busy)
                        }
                        Spacer()
                    }

                    // Inline safety notices
                    if isRunning {
                        anatomyInlineBanner(
                            text: "\(app.name) 正在运行，图形端不会强制终止活跃进程",
                            isAmber: true,
                            actionTitle: "重新核对"
                        ) {
                            reInspectApp(app, inTrash: isTrashed)
                        }
                    }

                    if isHomebrew {
                        anatomyInlineBanner(
                            text: "由 Homebrew 管理，本体请用 brew uninstall，此处可清理缓存与资料",
                            isAmber: false,
                            actionTitle: nil,
                            action: nil
                        )
                    }

                    if isOutsidePreviewOnly {
                        anatomyInlineBanner(
                            text: "此安装位置位于 /Applications 之外，当前仅供只读预览",
                            isAmber: false,
                            actionTitle: nil,
                            action: nil
                        )
                    }

                    // Anatomy sections or loading tray
                    if model.details[app.path] == nil {
                        JingFlatSettingsTray {
                            HStack(spacing: 10) {
                                if model.busy {
                                    ProgressView().controlSize(.small)
                                    Text(model.progress.isEmpty ? "正在核对 \(app.name) 的关联文件…" : model.progress)
                                        .font(.system(size: 13))
                                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                                } else {
                                    Text("尚未核对 \(app.name) 的关联文件")
                                        .font(.system(size: 13))
                                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                                    Spacer()
                                    JingCapsuleButton("立即核对", scale: .small) {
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
                                title: "应用本体",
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
                            anatomySection(
                                title: "关联残留",
                                note: "可安全重建 · 默认勾选",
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
                                title: "个人资料",
                                note: "默认不勾选 · 未勾选的下次仍保留",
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
                                title: "系统与受限项",
                                note: "仅只读展示",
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
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
        } else {
            VStack(spacing: 10) {
                Text("请从左侧选择应用以审视关联文件")
                    .font(.system(size: 13.5))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var uninstallStickyFooter: some View {
        let footerInfo: (count: Int, bytes: Int64, selectedPersonal: Int, unselectedPersonal: Int, ctaLabel: String) = {
            guard let app = activeApp else {
                return (0, 0, 0, 0, "移入废纸篓")
            }
            let isTrashed = activeAppIsTrashed
            let rows = model.details[app.path] ?? []
            let appRows = rows.filter { $0.path == app.path || $0.group == "app" }
            let personalDataRows = rows.filter { row in
                row.path != app.path
                    && row.group != "app"
                    && ((!row.blocked && !row.recommended) || model.isKeptPersonalData(row) || model.isProtectedByUser(row))
            }
            let isHomebrew = isAppHomebrew(app)
            let currentMode = resolvedMode(for: app, inTrash: isTrashed, isHomebrew: isHomebrew)
            let selectedForApp = rows.filter { !$0.blocked && model.selected.contains($0.path) }
            let uncoveredSelected = JingFormat.filterUncoveredPaths(Set(selectedForApp.map(\.path)))
            let selectedBytes = selectedForApp
                .filter { uncoveredSelected.contains($0.path) }
                .compactMap(\.bytes)
                .reduce(0, +)
            let hasAppSelected = appRows.contains { !$0.blocked && model.selected.contains($0.path) }
            let selectedPersonalCount = personalDataRows.filter { !$0.blocked && model.selected.contains($0.path) }.count
            let unselectedPersonalCount = personalDataRows.filter { !$0.blocked && !model.selected.contains($0.path) }.count
            let label = (currentMode == .full && hasAppSelected) ? "移入废纸篓" : "清理所选资料"
            return (uncoveredSelected.count, selectedBytes, selectedPersonalCount, unselectedPersonalCount, label)
        }()

        let personalSummarySuffix: String = {
            if footerInfo.selectedPersonal > 0 && footerInfo.unselectedPersonal > 0 {
                return " · 含 \(footerInfo.selectedPersonal) 项个人资料，其余未选保留"
            } else if footerInfo.selectedPersonal > 0 {
                return " · 含 \(footerInfo.selectedPersonal) 项个人资料"
            } else if footerInfo.unselectedPersonal > 0 {
                return " · 未选个人资料均保留"
            }
            return ""
        }()

        return HStack(spacing: 14) {
            if footerInfo.count == 0 {
                Text("未选择清理条目")
                    .font(.system(size: 12))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .lineLimit(1)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(JingFormat.bytes(footerInfo.bytes))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .monospacedDigit()

                    Text("已选 \(footerInfo.count) 项\(personalSummarySuffix)")
                        .font(.system(size: 12))
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            JingDestructiveHoverButton(footerInfo.ctaLabel, disabled: footerInfo.count == 0 || model.busy) {
                onRequestApply()
            }
        }
        .padding(.leading, 236)
        .padding(.trailing, 24)
        .frame(height: 58)
        .background(JingPalette.actionBarFill(scheme))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(JingPalette.hairline(scheme))
                .frame(height: 1)
        }
    }

    private func anatomyInlineBanner(
        text: String,
        isAmber: Bool,
        actionTitle: String?,
        action: (() -> Void)?
    ) -> some View {
        HStack(spacing: 12) {
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if let actionTitle, let action {
                JingCapsuleButton(actionTitle, scale: .small, disabled: model.busy) {
                    action()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(isAmber ? JingPalette.amberFill(scheme) : JingPalette.accentSoft(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(
                            isAmber ? JingPalette.amberBorder(scheme) : JingPalette.accentBorder(scheme),
                            lineWidth: 1
                        )
                )
        )
    }

    /// Generic per-row reasons that only repeat what the section header already says.
    private static let sectionRedundantReasons: Set<String> = [
        "安全可重建残留 · 默认勾选", "低风险可重建项",
        "个人资料 · 需手动复核", "按需复核 · 默认不勾选", "建议按需复核", "按需复核",
        "可重建缓存 · 建议按需复核",
        "受保护项 · 仅只读展示", "硬保护路径 · 仅只读展示",
    ]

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

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))

                if let note {
                    Text(note)
                        .font(.system(size: 11.5))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if selectablePaths.count >= 2 {
                    JingQuietTextButton(allSelected ? "取消全选" : "全选", disabled: model.busy) {
                        var next = model.selected
                        if allSelected {
                            next.subtract(selectablePaths)
                        } else {
                            next.formUnion(selectablePaths)
                        }
                        model.setChoicesForPage(.uninstall, next)
                        savedChoicesByApp[app.path] = model.selected
                    }
                }
            }
            .padding(.horizontal, 4)

            JingFlatSettingsTray {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Rectangle()
                                .fill(JingTheme.settingsHairline(scheme))
                                .frame(height: 0.5)
                                .padding(.leading, 48)
                        }

                        let effectiveLocked = row.blocked || modeLocksAppBundle
                        let reasonText: String? = {
                            if isAppBundleSection && isRunning {
                                return "应用正在运行 · 退出后可移入废纸篓"
                            }
                            if isAppBundleSection && mode == .dataOnly && !isTrashed && !row.blocked {
                                return "当前为仅清资料模式 · 保留应用本体"
                            }
                            if isAppBundleSection {
                                return nil
                            }
                            let text = JingFormat.cleanRowReasonText(for: row)
                            return Self.sectionRedundantReasons.contains(text) ? nil : text
                        }()

                        UninstallAnatomyRowView(
                            row: row,
                            title: isAppBundleSection ? "\(app.name) 应用本体" : JingFormat.displayTitle(for: row),
                            reasonText: reasonText,
                            isLocked: effectiveLocked,
                            isSelected: !effectiveLocked && model.selected.contains(row.path),
                            isAppBundle: isAppBundleSection,
                            isRunningTag: isAppBundleSection && isRunning,
                            isUserProtected: model.isProtectedByUser(row),
                            isKeptPersonalData: model.isKeptPersonalData(row),
                            busy: model.busy,
                            onToggle: {
                                guard !effectiveLocked else { return }
                                model.toggle(row)
                                savedChoicesByApp[app.path] = model.selected
                            },
                            onProtect: {
                                model.protect(row)
                                savedChoicesByApp[app.path] = model.selected
                            }
                        )
                    }
                }
            }
        }
    }

    // MARK: Uninstall Selection & State Helpers

    private func isAppRunning(_ app: JingAppInfo) -> Bool {
        if let rows = model.details[app.path],
           rows.contains(where: { $0.reason == "running" }) {
            return true
        }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty
    }

    private func isAppHomebrew(_ app: JingAppInfo) -> Bool {
        if let rows = model.details[app.path],
           rows.contains(where: { $0.reason == "请通过 Homebrew 卸载" || $0.reason == "homebrew" }) {
            return true
        }
        return false
    }

    private func totalBytes(for app: JingAppInfo) -> Int64 {
        if let rows = model.details[app.path], !rows.isEmpty {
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

    private func formattedSize(for app: JingAppInfo) -> String {
        let total = totalBytes(for: app)
        if total > 0 {
            return JingFormat.bytes(total)
        }
        let raw = app.size.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "待核对" : raw
    }

    private func resolvedMode(for app: JingAppInfo, inTrash: Bool, isHomebrew: Bool) -> UninstallMode {
        if inTrash || isHomebrew { return .dataOnly }
        return modeByApp[app.path] ?? .full
    }

    private func ensureActiveAppInspectedIfNeeded() {
        guard !model.busy, let app = activeApp else { return }
        let inTrash = model.trashApps.contains(app)
        if selectedAppPath != app.path {
            selectedAppPath = app.path
        }
        if model.details[app.path] == nil {
            let keepBundle = inTrash || (modeByApp[app.path] == .dataOnly)
            model.selectUninstallApp(app, inTrash: inTrash, keepAppBundle: keepBundle)
        }
    }

    private func selectApp(_ app: JingAppInfo, inTrash: Bool) {
        guard !model.busy else { return }
        if let previousPath = selectedAppPath, previousPath != app.path, model.details[previousPath] != nil {
            savedChoicesByApp[previousPath] = model.selected
        }
        selectedAppPath = app.path
        let keepBundle = inTrash || (modeByApp[app.path] == .dataOnly)
        if model.details[app.path] != nil {
            if let saved = savedChoicesByApp[app.path] {
                model.setChoicesForPage(.uninstall, saved)
            } else {
                model.applyDefaultSelection(for: app, keepAppBundle: keepBundle)
            }
        } else {
            model.selectUninstallApp(app, inTrash: inTrash, keepAppBundle: keepBundle)
        }
    }

    private func reInspectApp(_ app: JingAppInfo, inTrash: Bool) {
        guard !model.busy else { return }
        savedChoicesByApp[app.path] = nil
        let keepBundle = inTrash || (modeByApp[app.path] == .dataOnly)
        model.reinspectUninstallApp(app, inTrash: inTrash, keepAppBundle: keepBundle)
    }

    private func handleAppDrop(providers: [NSItemProvider]) -> Bool {
        guard !model.busy else { return false }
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
        guard !model.busy else { return }

        if let match = resolveDroppedApp(path: path, resolvedPath: resolvedPath, bundleID: bundleID) {
            pendingAppDrop = nil
            showingDetail = true
            selectApp(match.app, inTrash: match.inTrash)
            return
        }

        pendingAppDrop = PendingAppDrop(path: path, resolvedPath: resolvedPath, bundleID: bundleID)
        model.loadApps()
    }

    private func applyModeChange(_ newMode: UninstallMode, for app: JingAppInfo, inTrash: Bool, isHomebrew: Bool) {
        guard !inTrash, !model.busy else { return }
        let resolved: UninstallMode = (newMode == .full && isHomebrew) ? .dataOnly : newMode
        modeByApp[app.path] = resolved
        guard let rows = model.details[app.path] else { return }
        var next = model.selected
        if resolved == .dataOnly {
            next.remove(app.path)
        } else if let appRow = rows.first(where: { $0.path == app.path }), !appRow.blocked {
            next.insert(app.path)
        }
        model.setChoicesForPage(.uninstall, next)
        savedChoicesByApp[app.path] = model.selected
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
                Image(nsImage: AppIconCache.icon(for: app.path))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .opacity(inTrash ? 0.72 : 1.0)

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if inTrash {
                            JingTag("废纸篓", style: .amber)
                        } else if isRunning {
                            JingTag("运行中", style: .amber)
                        } else if isHomebrew {
                            JingTag("Homebrew", style: .neutral)
                        }

                        Spacer(minLength: 4)

                        Text(displaySize)
                            .font(.system(size: 11.5))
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
    let isKeptPersonalData: Bool
    let busy: Bool
    let onToggle: () -> Void
    let onProtect: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var canToggleProtect: Bool {
        !isAppBundle && (!row.blocked || isUserProtected || row.reason == "已加入保护清单")
    }

    var body: some View {
        HStack(spacing: 12) {
            JingCheckButton(
                state: isLocked ? .locked : (isSelected ? .checked : .unchecked),
                accessibilityTitle: title
            ) {
                onToggle()
            }
            .disabled(busy || isLocked)

            Button {
                if !isLocked && !busy {
                    onToggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(isLocked ? JingPalette.inkSecondary(scheme) : JingPalette.inkPrimary(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if isRunningTag {
                            JingTag("应用正在运行", style: .amber)
                        }
                        if isUserProtected {
                            JingTag("已设为保留", style: .jade)
                        } else if isKeptPersonalData {
                            JingTag("上次已保留", style: .jade)
                        }
                    }

                    Text(JingFormat.prettyPath(row.path))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.path)

                    if let reasonText {
                        Text(reasonText)
                            .font(.system(size: 12))
                            .foregroundStyle(JingPalette.inkSecondary(scheme))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy || isLocked)

            HStack(spacing: 8) {
                if canToggleProtect {
                    JingKeepButton(isKept: isUserProtected, busy: busy, visible: hovering) {
                        onProtect()
                    }
                }

                JingRevealButton(path: row.path, visible: hovering)

                Text(JingFormat.bytes(row.bytes))
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .frame(minWidth: 68, alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .background(hovering && !isLocked ? JingPalette.rowHover(scheme) : Color.clear)
        .onHover { hovering = $0 }
    }
}

// MARK: - In-Window Frosted Confirm Sheet & Results Receipt Overlay

struct ConfirmActionSheet: View {
    let intent: JingConfirmIntent
    let page: JingPage
    let summary: JingSelectionSummary
    let keptPersonalCount: Int
    let retryableResults: [JingResult]
    let busy: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @Environment(\.colorScheme) private var scheme

    private var titleText: String {
        switch intent {
        case .retry:
            return "确认重试 \(retryableResults.count) 个可恢复项目"
        case .apply:
            switch page {
            case .clean:
                return "确认移入废纸篓"
            case .uninstall:
                if let single = summary.affectedApps.first, summary.affectedApps.count == 1 {
                    return summary.appBundleCount > 0 ? "确认卸载 \(single.name)" : "确认清理 \(single.name) 所选资料"
                }
                return summary.appBundleCount > 0 ? "确认移除 \(summary.appBundleCount) 个应用" : "确认清理所选应用资料"
            }
        }
    }

    private var previewPaths: [String] {
        intent == .retry ? Array(retryableResults.prefix(5).map(\.path)) : Array(summary.samplePaths.prefix(5))
    }

    private var totalCount: Int {
        intent == .retry ? retryableResults.count : summary.count
    }

    private var confirmButtonTitle: String {
        switch intent {
        case .retry:
            return "确认重试（\(retryableResults.count)）"
        case .apply:
            return "确认移入废纸篓"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(titleText)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .monospacedDigit()

            if intent == .retry {
                Text("将仅对标记为可重试的 \(retryableResults.count) 项再次执行移入废纸篓。请先确认占用应用已退出且权限已就绪。")
                    .font(.system(size: 13))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("即将移入废纸篓 \(summary.count) 项，预计释放 \(summary.formattedBytes)。")
                    .font(.system(size: 13))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
            }

            if !previewPaths.isEmpty {
                ZenTray {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(previewPaths, id: \.self) { path in
                            Text(JingFormat.prettyPath(path))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(JingPalette.inkSecondary(scheme))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if totalCount > previewPaths.count {
                            Text("以及其他 \(totalCount - previewPaths.count) 项路径")
                                .font(.system(size: 11))
                                .foregroundStyle(JingPalette.inkTertiary(scheme))
                                .monospacedDigit()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }

            Text("执行前复核文件身份（dev:ino），仅移入废纸篓，不会清空废纸篓。")
                .font(.system(size: 12))
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(JingPalette.accentSoft(scheme))
                )

            if keptPersonalCount > 0 {
                Text("未勾选的 \(keptPersonalCount) 项个人资料将保持原位，下次默认保留。")
                    .font(.system(size: 12))
                    .foregroundStyle(JingPalette.inkSecondary(scheme))
                    .monospacedDigit()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(JingPalette.accentSoft(scheme))
                    )
            }

            HStack(spacing: 10) {
                Spacer()
                JingCapsuleButton("取消") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                JingDestructiveHoverButton(confirmButtonTitle, scale: .regular, disabled: busy || totalCount == 0) {
                    onConfirm()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(width: 424)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white.opacity(scheme == .dark ? 0.02 : 0.22))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(JingTheme.windowRim(scheme), lineWidth: 1)
            )
        }
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.30 : 0.09), radius: 24, y: 8)
    }
}

struct ResultsReceiptOverlay: View {
    let results: [JingResult]
    let message: String?
    let busy: Bool
    let writing: Bool
    let progress: String
    let onRequestRetry: () -> Void
    let onRescan: () -> Void
    let onOpenPermissions: () -> Void
    let onCancelBusy: () -> Void
    let onDismissMessage: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var activeTab: ReceiptFilterTab = .all
    @State private var copiedToken: String?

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
        case .trashed: return trashedItems
        }
    }

    private var reasonGroups: [ReceiptReasonGroup] {
        JingFormat.groupResultsByReason(visibleResults)
    }

    private var headlineTitle: String {
        if !failedItems.isEmpty {
            return "处理结束，\(failedItems.count) 项未成功"
        }
        if !skippedItems.isEmpty {
            return "已移入废纸篓 \(trashedItems.count) 项，\(skippedItems.count) 项按规则跳过"
        }
        return "已移入废纸篓 \(trashedItems.count) 项"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(headlineTitle)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .monospacedDigit()

                    Text("已完成文件身份复核并通过访达移入废纸篓，随时可在废纸篓中「放回原处」。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                }

                Spacer(minLength: 8)

                if !busy {
                    JingCircleIconButton(systemImage: "xmark", label: "关闭回执", size: 24) {
                        onDismiss()
                    }
                }
            }

            // Filter pills
            HStack(spacing: 6) {
                receiptFilterButton("全部 \(results.count)", tab: .all)
                if !failedItems.isEmpty {
                    receiptFilterButton("失败 \(failedItems.count)", tab: .failed)
                }
                if !skippedItems.isEmpty {
                    receiptFilterButton("已跳过 \(skippedItems.count)", tab: .skipped)
                }
                if !trashedItems.isEmpty {
                    receiptFilterButton("已移入 \(trashedItems.count)", tab: .trashed)
                }
                Spacer()
            }
            .monospacedDigit()

            if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 12.5))
                        .foregroundStyle(JingPalette.amberText(scheme))
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .lineLimit(2)
                    Spacer()
                    JingCircleIconButton(systemImage: "xmark", label: "关闭提示", size: 20) {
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

            if reasonGroups.isEmpty {
                Text("当前分类下没有项目")
                    .font(.system(size: 12.5))
                    .foregroundStyle(JingPalette.inkTertiary(scheme))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else if visibleResults.count <= 4 {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(reasonGroups) { group in
                        reasonGroupTray(group)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(reasonGroups) { group in
                            reasonGroupTray(group)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(progress.isEmpty ? "正在处理并核对结果…" : progress)
                        .font(.system(size: 12.5))
                        .foregroundStyle(JingPalette.inkSecondary(scheme))
                        .lineLimit(1)
                    Spacer()
                    if !writing {
                        JingCapsuleButton("取消", scale: .small) {
                            onCancelBusy()
                        }
                    }
                } else {
                    if !failedItems.isEmpty || !skippedItems.isEmpty {
                        JingCapsuleButton("开启权限") {
                            onOpenPermissions()
                        }
                    }

                    Spacer()

                    if !retryableItems.isEmpty {
                        JingCapsuleButton("重试可恢复项（\(retryableItems.count)）") {
                            onRequestRetry()
                        }
                    } else {
                        JingCapsuleButton("重新扫描") {
                            onRescan()
                        }
                    }

                    JingCapsuleButton("完成", prominent: true) {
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
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white.opacity(scheme == .dark ? 0.02 : 0.22))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(JingTheme.windowRim(scheme), lineWidth: 1)
            )
        }
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.30 : 0.09), radius: 24, y: 8)
        .onChange(of: failedItems.count) { _, count in
            if activeTab == .failed && count == 0 { activeTab = .all }
        }
        .onChange(of: skippedItems.count) { _, count in
            if activeTab == .skipped && count == 0 { activeTab = .all }
        }
    }

    private func receiptFilterButton(_ title: String, tab: ReceiptFilterTab) -> some View {
        let isActive = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isActive ? .medium : .regular))
                .foregroundStyle(isActive ? JingPalette.inkPrimary(scheme) : JingPalette.inkSecondary(scheme))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(
                    Capsule()
                        .fill(isActive ? JingPalette.rowSelected(scheme) : JingPalette.pillFill(scheme))
                        .overlay(
                            Capsule()
                                .strokeBorder(isActive ? JingPalette.accentBorder(scheme) : JingPalette.pillBorder(scheme), lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func reasonGroupTray(_ group: ReceiptReasonGroup) -> some View {
        let groupCopyKey = "group::\(group.id)"
        return ZenTray {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    switch group.category {
                    case .failed:
                        JingTag("失败", style: .amber)
                    case .skipped:
                        JingTag("已跳过", style: .amber)
                    case .trashed:
                        JingTag("已移入", style: .jade)
                    }

                    Text(group.reasonTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(JingPalette.inkPrimary(scheme))
                        .lineLimit(1)

                    Text("\(group.items.count) 项")
                        .font(.system(size: 11.5))
                        .foregroundStyle(JingPalette.inkTertiary(scheme))
                        .monospacedDigit()

                    Spacer()

                    if group.items.count > 1 {
                        JingCapsuleButton(copiedToken == groupCopyKey ? "已复制" : "复制本组路径", scale: .small) {
                            copyTextToPasteboard(group.items.map(\.path).joined(separator: "\n"))
                            copiedToken = groupCopyKey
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
        let surviving = pathStillExists(item.path)
        let rowCopyKey = "item::\(item.path)"

        return HStack(spacing: 8) {
            Text(JingFormat.prettyPath(item.path))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(JingPalette.inkSecondary(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.path)
                .textSelection(.enabled)

            if item.retryable {
                JingTag("可重试", style: .amber)
            }

            Spacer(minLength: 6)

            JingCapsuleButton(copiedToken == rowCopyKey ? "已复制" : "复制路径", scale: .small) {
                copyTextToPasteboard(item.path)
                copiedToken = rowCopyKey
            }

            if surviving {
                JingCircleIconButton(
                    systemImage: "arrow.up.forward.square",
                    label: "在访达中定位文件",
                    size: 22
                ) {
                    locateSurvivingFile(item.path)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
