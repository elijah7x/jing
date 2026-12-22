import Darwin
import Foundation

public struct NativeCleanScanner: Sendable {
    private let home: String
    private let whitelist: MoleWhitelistStore
    private let installerRoots: [String]?

    public init(home: String = NSHomeDirectory(), whitelist: MoleWhitelistStore = .shared) {
        self.home = home
        self.whitelist = whitelist
        self.installerRoots = nil
    }

    // Keep fixture scans out of the installer's shared /Users/Shared roots.
    init(home: String, installerRoots: [String]) {
        self.home = home
        self.whitelist = .shared
        self.installerRoots = installerRoots
    }

    public func scan(full: Bool = true, installedBundleIDs: Set<String>? = nil) async throws -> MolePlan {
        try Task.checkCancellation()
        let rules = FastDiskKit.withNoDatalessMaterialization { whitelist.snapshot(home: home) }
        guard !rules.protectsEverything else {
            var result = try MolePlan.parseClean(Data(), home: home)
            result.issues.insert(.whitelist)
            return result
        }
        let context = CleanScanContext(home: home, whitelist: rules, processes: ProcessSnapshot.capture(),
                                       installedBundleIDs: installedBundleIDs,
                                       listingCache: DarwinRootListingCache(cacheMutableMetadata: true),
                                       hasFullDiskAccess: nil)
        let batches: [[RawCleanRecord]]
        if full {
            batches = await collect(context, rules: rules)
        } else {
            batches = [FastDiskKit.withNoDatalessMaterialization {
                CleanUserCachesScanner().scanUserEssentials(context: context)
            }]
        }
        var result = try await plan(batches, rules: rules, hasFullDiskAccess: context.hasFullDiskAccess)
        result.issues = context.issues.values
        return result
    }

    private func collect(_ context: CleanScanContext, rules: MoleWhitelist.Rules) async -> [[RawCleanRecord]] {
        // Array position is ledger priority, independent of task completion order.
        let jobs: [@Sendable () async -> [RawCleanRecord]] = [
            { await InstallerScanner(home: self.home, whitelist: .init(rules: rules)).scan(scanRoots: self.installerRoots) },
            {
                let report = await PurgeScanner(home: self.home).scanReport(context: context, rules: rules)
                if !report.complete { context.issues.insert(.projectScan) }
                return report.records
            },
            { FastDiskKit.withNoDatalessMaterialization { CleanUserCachesScanner().scanUserEssentials(context: context) } },
            { FastDiskKit.withNoDatalessMaterialization { CleanUserCachesScanner().scanAppCaches(context: context) } },
            { FastDiskKit.withNoDatalessMaterialization { CleanUserCachesScanner().scanBrowsers(context: context) } },
            { FastDiskKit.withNoDatalessMaterialization { CleanUserCachesScanner().scanCloudAndOffice(context: context) } },
            { await CleanDeveloperScanner().scanDeveloperTools(context: context) },
            { FastDiskKit.withNoDatalessMaterialization { CleanAppsAndLeftoversScanner().scanAppsAndUtilities(context: context) } },
            { FastDiskKit.withNoDatalessMaterialization { CleanAppsAndLeftoversScanner().scanVirtualization(context: context) } },
            { FastDiskKit.withNoDatalessMaterialization { CleanAppsAndLeftoversScanner().scanApplicationSupport(context: context) } },
            { FastDiskKit.withNoDatalessMaterialization { CleanAppsAndLeftoversScanner().scanAppLeftovers(context: context) } },
            { FastDiskKit.withNoDatalessMaterialization { CleanAppsAndLeftoversScanner().scanHardwareAndSystemHints(context: context) } }
        ]
        return await withTaskGroup(of: (Int, [RawCleanRecord]).self) { group in
            for (index, job) in jobs.enumerated() {
                _ = group.addTaskUnlessCancelled { (index, await job()) }
            }
            var batches = Array(repeating: [RawCleanRecord](), count: jobs.count)
            for await (index, rows) in group { batches[index] = rows }
            return batches
        }
    }

    private struct Entry {
        let row: RawCleanRecord
        let path: String
        let depth: Int

        init(_ row: RawCleanRecord) {
            self.row = row
            let components = row.path.split(separator: "/")
            depth = components.count
            path = row.path.hasPrefix("/") ? "/" + components.joined(separator: "/") : row.path
        }

        func ancestor(in paths: Set<String>, outermost: Bool) -> String {
            var prefix = path[...]
            var found = ""
            while let slash = prefix.lastIndex(of: "/"), slash != prefix.startIndex {
                prefix = prefix[..<slash]
                if paths.contains(String(prefix)) {
                    found = String(prefix)
                    if !outermost { break }
                }
            }
            return found
        }
    }

    func plan(_ batches: [[RawCleanRecord]], rules: MoleWhitelist.Rules,
              hasFullDiskAccess: Bool) async throws -> MolePlan {
        try Task.checkCancellation()
        var normal = [Entry](), locked = [Entry]()
        var paths = Set<String>(), identities = Set<String>()
        for row in batches.joined() {
            let entry = Entry(row)
            if row.identity.hasPrefix("running:") {
                locked.append(entry)
            } else if !paths.contains(entry.path), !identities.contains(row.identity) {
                paths.insert(entry.path)
                identities.insert(row.identity)
                normal.append(entry)
            }
        }

        // A running identity names the blocking app. Recover the inode from disk
        // before comparing it with normal rows and other locked paths.
        locked.sort { ($0.depth, $0.path) < ($1.depth, $1.path) }
        let running = FastDiskKit.withNoDatalessMaterialization {
            locked.filter { entry in
                let path = entry.path
                guard !Task.isCancelled, !paths.contains(path), !rules.protects(path) else { return false }
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK,
                      identities.insert(CleanDisk.identity(info)).inserted else { return false }
                paths.insert(path)
                return true
            }
        }
        try Task.checkCancellation()
        let protectedRoots = [home + "/Library/Containers", home + "/Library/Group Containers"]
        let targets = (normal + running).compactMap { entry -> String? in
            guard entry.row.needsSizing else { return nil }
            if !hasFullDiskAccess, protectedRoots.contains(where: {
                entry.path == $0 || entry.path.hasPrefix($0 + "/")
            }) { return nil }
            return entry.path
        }
        let sizes = await FastDiskKit.batchPhysicalSizeKB(paths: targets, maxConcurrency: 8,
                                                         perPathTimeoutSeconds: 2.0)
        try Task.checkCancellation()
        func size(_ entry: Entry) -> Int64? {
            if entry.row.needsSizing { return sizes[entry.path] }
            return entry.row.sizeKnown ? entry.row.sizeKB : nil
        }

        // Mole only counts children under a measured normal ancestor. The
        // running bridge tracks the outermost emitted locked ancestor separately.
        let measured = Set(normal.compactMap { size($0) == nil ? nil : $0.path })
        let runningPaths = Set(running.map(\.path))
        var data = Data()
        for (entries, ancestors, isRunning) in [(normal, measured, false), (running, runningPaths, true)] {
            for entry in entries {
                try Task.checkCancellation()
                let row = entry.row
                let kb = size(entry)
                let covered = entry.ancestor(in: ancestors, outermost: isRunning)
                for field in [row.identity, String(kb ?? 0), String(row.count), String(kb != nil),
                              row.section, entry.path, covered] {
                    guard !field.utf8.contains(0) else { throw PlanError.malformed }
                    data.append(contentsOf: field.utf8)
                    data.append(0)
                }
            }
        }
        return try MolePlan.parseClean(data, home: home)
    }
}
