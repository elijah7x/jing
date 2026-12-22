import Foundation

public enum MolePolicy: String, Codable, Sendable { case recommended, review, blocked }

public enum Availability: String, Encodable, Sendable {
    case immediate, running, adminRequired, protected, previewOnly
}

public struct MoleItem: Encodable, Sendable, Equatable {
    public let path: String
    public let section: String
    public let bytes: Int64?
    public let policy: MolePolicy
    public let availability: Availability
    public let reason: String
    public let coveredBy: String?
    public let bundleID: String?
    public let identity: String?
    public let count: Int
    public let blockingAppName: String?

    public init(path: String, section: String, bytes: Int64?, policy: MolePolicy,
                availability: Availability, reason: String, coveredBy: String?,
                bundleID: String?, identity: String?, count: Int, blockingAppName: String? = nil) {
        self.path = path
        self.section = section
        self.bytes = bytes
        self.policy = policy
        self.availability = availability
        self.reason = reason
        self.coveredBy = coveredBy
        self.bundleID = bundleID
        self.identity = identity
        self.count = count
        self.blockingAppName = blockingAppName
    }
}

public enum PlanError: Error, Equatable {
    case malformed, overflow, unsafeSelection, failed(Int32), authCancelled
}

/// Decode the binary preview ledger, never Mole's localized terminal output.
/// A plan describes a single scan. It is not an authorization token.
public enum CleanScanIssue: String, Sendable, Hashable, CaseIterable, Encodable {
    case projectScan, appInventory, processState, unreadable, whitelist
}

public struct MolePlan: Encodable, Sendable {
    public var issues: Set<CleanScanIssue> = []
    public let items: [MoleItem]
    public let knownBytes: Int64
    public let unknownSizes: Int

    static func rows(_ data: Data, width: Int) throws -> [[String]] {
        if data.isEmpty { return [] }
        guard data.last == 0 else { throw PlanError.malformed }
        let fields = try data.dropLast().split(separator: 0, omittingEmptySubsequences: false).map {
            guard let text = String(data: $0, encoding: .utf8) else { throw PlanError.malformed }
            return text
        }
        guard fields.count.isMultiple(of: width) else { throw PlanError.malformed }
        return stride(from: 0, to: fields.count, by: width).map { Array(fields[$0..<($0 + width)]) }
    }

    static func bytes(_ value: String) throws -> Int64 {
        guard let kb = Int64(value), kb >= 0 else { throw PlanError.malformed }
        guard kb <= Int64.max / 1024 else { throw PlanError.overflow }
        return kb * 1024
    }

    private static let reviewRoots = [
        "Library/Caches/CloudKit/com.apple.bird", ".m2/repository", ".gradle", ".gradle/caches",
        ".gradle/daemon", ".gradle/notifications", ".gradle/workers", ".conda/pkgs", ".pub-cache",
        ".flutter", ".cache/nix", "Library/Application Support/com.raycast.macos/NodeJS",
        ".espressif/dist", "Library/Arduino15/staging", ".cache/github-copilot/project-context",
        ".cache/github-copilot/project-index", ".aws/cli/cache", "go/pkg/mod", ".cargo/registry",
        ".cargo/git", ".cache/deno", "Library/Caches/deno", ".npm/_cacache", ".npm/_npx",
        ".cache/yarn", ".cache/pnpm", "Library/Caches/pnpm", "Library/pnpm/store", ".pnpm-store",
        "Library/Application Support/adspower_global/cwd_global", ".yarn/cache", ".yarn/berry/cache",
        "Library/Caches/Yarn", ".bun/install/cache", "Library/Caches/CocoaPods",
        "Library/Caches/JetBrains", "Library/Application Support/JetBrains",
        "Library/Application Support/Code/User/workspaceStorage",
        "Library/Application Support/Cursor/User/workspaceStorage",
        "Library/Developer/Xcode/iOS DeviceSupport", "Library/Developer/Xcode/watchOS DeviceSupport",
        "Library/Developer/Xcode/tvOS DeviceSupport", "Library/Developer/Xcode/visionOS DeviceSupport",
        "Library/Developer/Xcode/xrOS DeviceSupport", "Library/iTunes/iPhone Software Updates",
        "Library/iTunes/iPad Software Updates", "Library/iTunes/iPod Software Updates",
        ".nuget/packages", ".tart/cache", "Library/Caches/tlrc", "Library/Caches/tealdeer",
        "Library/Mail Downloads", "Library/Containers/com.apple.mail/Data/Library/Mail Downloads"
    ]

    private static func isReviewOnlyPath(_ path: String, home: String) -> Bool {
        func under(_ path: Substring, _ root: String) -> Bool {
            path == root || path.hasPrefix(root + "/")
        }
        if path.hasPrefix(home + "/") {
            let relative = path.dropFirst(home.count + 1)
            if reviewRoots.contains(where: { under(relative, $0) }) { return true }
        }
        return under(path[...], "/macOS Install Data")
            || under(path[...], "/private/var/db/diagnostics/Persist")
            || under(path[...], "/System/Volumes/Data/.adobeTemp")
            || path.prefixMatch(of: #/^\/Applications\/Install macOS[^\/]*\.app(?:\/|$)/#) != nil
    }

    // Single source of truth shared with cleanDisplayGroup in JingModel.
    private static let aiToolKeywords = [
        "claude", "codex", "cursor", "windsurf", "antigravity", "opencode",
        "chatgpt", "lm-studio", "ollama", "copilot", "qoder", "t3code", "mcp"
    ]

    private static let messagingKeywords = [
        "wechat", "xinwechat", "com.tencent.xin", "wxwork", "wecom", "weworkmac",
        "feishu", "lark", "dingtalk", "dd.work.exclusive4aliding",
        "discord", "legcord", "vesktop", "slack", "telegram", "whatsapp",
        "skype", "com.tencent.meeting", "wemeet", "teams", "zoom"
    ]

    private static func relativeLowercasedPath(_ path: String, home: String) -> String {
        let homePrefix = home + "/"
        return (path.hasPrefix(homePrefix)
            ? String(path.dropFirst(homePrefix.count))
            : path).lowercased()
    }

    public static func isAIToolCleanPath(_ path: String, section: String, home: String) -> Bool {
        if section == "AI tools" { return true }
        let matchPath = relativeLowercasedPath(path, home: home)
        return aiToolKeywords.contains(where: { matchPath.contains($0) })
    }

    public static func isCommunicationCleanPath(_ path: String, section: String, home: String) -> Bool {
        switch section {
        case "Communication": return true
        case "Installers", "System", "Time Machine", "App leftovers", "Project purge", "AI tools": return false
        default: break
        }
        if section.lowercased() == "trash" { return false }
        let matchPath = relativeLowercasedPath(path, home: home)
        if aiToolKeywords.contains(where: { matchPath.contains($0) }) { return false }
        if messagingKeywords.contains(where: { matchPath.contains($0) }) { return true }
        return matchPath.split(separator: "/").contains { $0 == "com.tencent.qq" || $0 == "com.tencent.mqq" }
    }

    public static func parseClean(_ data: Data, home: String) throws -> Self {
        let previewOnlySections: Set<String> = ["Time Machine", "Large files", "Project artifacts"]
        return try Self(rows(data, width: 7).map { row in
            let path = row[5]
            let section = row[4]
            let bytes = try bytes(row[1])
            guard let count = Int(row[2]), count > 0, !row[0].isEmpty,
                  ["true", "false"].contains(row[3]) else { throw PlanError.malformed }
            let hasControls = path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            let knownBytes = row[3] == "true" ? bytes : nil
            let coveredBy = row[6].isEmpty ? nil : row[6]
            let runningPrefix = "running:"
            if row[0].hasPrefix(runningPrefix) {
                guard !hasControls else { throw PlanError.malformed }
                let blockingApp = row[0].dropFirst(runningPrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                return MoleItem(path: path, section: section, bytes: knownBytes,
                                policy: .blocked, availability: .running, reason: "running",
                                coveredBy: coveredBy, bundleID: nil, identity: nil, count: count,
                                blockingAppName: blockingApp.isEmpty ? nil : blockingApp)
            }
            let isInstaller = section == "Installers"
            if section == "Project purge" || isInstaller {
                let supported = !hasControls && row[0].wholeMatch(of: /inode:[0-9]+:[0-9]+/) != nil
                let reason = isInstaller ? "installer" : "purge"
                return MoleItem(path: path, section: section, bytes: knownBytes,
                                policy: .review, availability: supported ? .immediate : .previewOnly,
                                reason: supported ? reason : "previewOnly", coveredBy: coveredBy,
                                bundleID: nil, identity: row[0], count: count)
            }
            let isTrash = path == home + "/.Trash" || path.hasPrefix(home + "/.Trash/")
            let isLeftover = section == "App leftovers"
            let isSystem = section == "System"
            let isPreviewOnlySection = previewOnlySections.contains(section)
            let supported = row[0].hasPrefix("inode:") && !isPreviewOnlySection && !hasControls
            let availability: Availability = !supported ? .previewOnly
                : isSystem ? .adminRequired
                : .immediate
            let policy: MolePolicy = (isTrash || isLeftover || !supported || isReviewOnlyPath(path, home: home)
                || isCommunicationCleanPath(path, section: section, home: home)) ? .review : .recommended
            let reason = isTrash ? "trash"
                : isLeftover ? "leftover"
                : !supported ? "previewOnly"
                : isSystem ? "system"
                : path.hasPrefix(home + "/Library/Logs/") ? "log"
                : "cache"
            return MoleItem(path: path, section: section, bytes: knownBytes,
                            policy: policy, availability: availability, reason: reason,
                            coveredBy: coveredBy, bundleID: nil, identity: row[0], count: count)
        })
    }

    public static func parseUninstall(_ data: Data) throws -> Self {
        let records = try rows(data, width: 6)
        guard let app = records.first, app[0] == "app", !app[2].isEmpty else { throw PlanError.malformed }
        return try Self(records.map { row in
            guard let policy = MolePolicy(rawValue: row[3]), row[2] == app[2] else { throw PlanError.malformed }
            let availability: Availability = policy == .blocked ? .protected :
                (app[4] == "running" ? .running :
                    (row[4] == "adminRequired" || app[4] == "adminRequired") ? .adminRequired : .immediate)
            return MoleItem(path: row[1], section: row[0], bytes: row[5] == "unknown" ? nil : try bytes(row[5]),
                            policy: policy, availability: availability, reason: row[4], coveredBy: nil, bundleID: row[2], identity: nil, count: 1)
        })
    }

    public func merging(_ other: MolePlan) -> MolePlan {
        var indices: [String: Int] = [:]
        var combined: [MoleItem] = []
        combined.reserveCapacity(items.count + other.items.count)
        for item in items + other.items {
            if let index = indices[item.path] {
                if combined[index].policy != .blocked && item.policy == .blocked {
                    combined[index] = item
                }
                continue
            }
            indices[item.path] = combined.count
            combined.append(item)
        }
        var total: Int64 = 0
        var missing = 0
        for item in combined {
            if let parent = item.coveredBy, indices[parent] != nil, item.path.hasPrefix(parent + "/") {
                continue
            }
            guard let bytes = item.bytes else { missing += 1; continue }
            let (next, overflow) = total.addingReportingOverflow(bytes)
            total = overflow ? Int64.max : next
        }
        var result = MolePlan(validatedItems: combined, knownBytes: total, unknownSizes: missing)
        result.issues = issues.union(other.issues)
        return result
    }

    private init(validatedItems: [MoleItem], knownBytes: Int64, unknownSizes: Int) {
        self.items = validatedItems
        self.knownBytes = knownBytes
        self.unknownSizes = unknownSizes
    }

    private init(_ raw: [MoleItem]) throws {
        var paths = Set<String>()
        var total: Int64 = 0
        var missing = 0
        for item in raw {
            let parts = item.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            guard item.path.hasPrefix("/"), !parts.isEmpty, !parts.contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }),
                  paths.insert(item.path).inserted else { throw PlanError.malformed }
        }
        for item in raw {
            if let parent = item.coveredBy {
                guard paths.contains(parent), item.path.hasPrefix(parent + "/") else { throw PlanError.malformed }
                continue
            }
            guard let bytes = item.bytes else { missing += 1; continue }
            guard Int64.max - total >= bytes else { throw PlanError.overflow }
            total += bytes
        }
        items = raw
        knownBytes = total
        unknownSizes = missing
    }

    public func selected(paths: Set<String>) throws -> [MoleItem] {
        let requested = items.filter { paths.contains($0.path) }
        guard requested.count == paths.count, !requested.contains(where: { $0.policy == .blocked }) else {
            throw PlanError.unsafeSelection
        }
        for item in items where !paths.contains(item.path) {
            if requested.contains(where: { item.path.hasPrefix($0.path + "/") }) { throw PlanError.unsafeSelection }
        }
        return requested.filter { child in !requested.contains { child.path.hasPrefix($0.path + "/") } }
    }
}
