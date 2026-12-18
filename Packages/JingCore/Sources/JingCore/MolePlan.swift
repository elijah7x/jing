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
}

public enum PlanError: Error, Equatable {
    case malformed, overflow, unsafeSelection, failed(Int32)
}

/// Decode the binary preview ledger, never Mole's localized terminal output.
/// A plan describes a single scan. It is not an authorization token.
public struct MolePlan: Encodable, Sendable {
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

    public static func parseClean(_ data: Data, home: String) throws -> Self {
        try Self(rows(data, width: 7).map { row in
            let path = row[5]
            let bytes = try bytes(row[1])
            guard let count = Int(row[2]), count > 0, !row[0].isEmpty,
                  ["true", "false"].contains(row[3]) else { throw PlanError.malformed }
            let log = path.hasPrefix(home + "/Library/Logs/")
            let cache = path.hasPrefix(home + "/Library/Caches/")
            let protectedRoots = ["/.Trash", "/Library/Group Containers", "/Library/Logs/mole",
                                  "/Library/Mail", "/Library/Application Support/MobileSync/Backup",
                                  "/Library/Developer/Xcode/Archives", "/Library/Caches/mbx",
                                  "/Library/Caches/Homebrew/api", "/Library/Preferences",
                                  "/Library/Application Support/com.apple.sharedfilelist", "/Library/Mail Downloads"]
            let protected = protectedRoots.contains { path == home + $0 || path.hasPrefix(home + $0 + "/") }
                || path == home + "/Library/Logs/DiagnosticReports"
                || path.split(separator: "/").contains { $0.hasSuffix(".app") }
            let policy: MolePolicy = protected ? .blocked : (log ? .recommended : .review)
            // Only sections for which the GUI worker implements a fresh guard.
            // A matching section never overrides its per-path revalidation.
            let sections = ["User essentials", "App caches", "Browsers", "Cloud & Office",
                            "Developer tools", "Apps & utilities", "Virtualization", "Application Support",
                            "Apple Silicon updates", "Device backups & firmware"]
            let supported = row[0].hasPrefix("inode:") && path.hasPrefix(home + "/")
                && sections.contains(row[4]) && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            let availability: Availability = protected ? .protected : (supported ? .immediate : .previewOnly)
            return MoleItem(path: path, section: row[4], bytes: row[3] == "true" ? bytes : nil,
                            policy: policy, availability: availability, reason: protected ? "protected" : log ? "log" : cache ? "cache" : "manualReview",
                            coveredBy: row[6].isEmpty ? nil : row[6], bundleID: nil, identity: row[0], count: count)
        })
    }

    public static func parseUninstall(_ data: Data) throws -> Self {
        let records = try rows(data, width: 6)
        guard let app = records.first, app[0] == "app", !app[2].isEmpty else { throw PlanError.malformed }
        return try Self(records.map { row in
            guard let policy = MolePolicy(rawValue: row[3]), row[2] == app[2] else { throw PlanError.malformed }
            let availability: Availability = policy == .blocked ? .protected :
                (app[4] == "running" ? .running : app[4] == "adminRequired" ? .adminRequired : .immediate)
            return MoleItem(path: row[1], section: row[0], bytes: row[5] == "unknown" ? nil : try bytes(row[5]),
                            policy: policy, availability: availability, reason: row[4], coveredBy: nil, bundleID: row[2], identity: nil, count: 1)
        })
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
