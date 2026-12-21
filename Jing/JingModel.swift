import AppKit
import Darwin
import JingCore
import Observation

typealias JingAppInfo = JingCore.JingAppInfo
enum JingPage: Hashable { case clean, uninstall }

enum JingMessageRecovery: Equatable, Sendable {
    case none, permissions, rescan
}

struct JingBannerMessage: Equatable, Sendable {
    let text: String
    let recovery: JingMessageRecovery
    let isGentle: Bool

    init(_ text: String, recovery: JingMessageRecovery = .none, isGentle: Bool = false) {
        self.text = text
        self.recovery = recovery
        self.isGentle = isGentle
    }
}

struct JingProtectedEntry: Identifiable, Hashable, Sendable {
    let pattern: String
    let isGlob: Bool

    var id: String { "\(isGlob ? "glob" : "exact"):\(pattern)" }
}

struct JingRow: Identifiable, Hashable {
    let path, title, group: String
    let bytes: Int64?
    let blocked: Bool
    let reason: String
    let recommended: Bool
    let blockingAppName: String?
    var id: String { path }
    var isRunningLocked: Bool { blocked && reason.lowercased() == "running" }

    init(path: String, title: String, group: String, bytes: Int64?, blocked: Bool,
         reason: String, recommended: Bool, blockingAppName: String? = nil) {
        self.path = path
        self.title = title
        self.group = group
        self.bytes = bytes
        self.blocked = blocked
        self.reason = reason
        self.recommended = recommended
        self.blockingAppName = blockingAppName
    }
}

struct JingResult: Identifiable, Hashable {
    let path: String
    let status, reason: String
    var retryable = false
    var success: Bool { status == "trashed" || status == "deleted" || status == "uninstalled" }
    var id: String { path }
}

private struct Snapshot: Sendable {
    let plan: MolePlan
    let owner: AppStamp?
    let items: [MoleItem]
    let stamps: [String: FileStamp]
    let trash: Bool
    /// Paths the current user cannot remove or move to Trash without admin rights.
    let adminOnly: Set<String>

    init(_ plan: MolePlan, owner: AppStamp? = nil, trash: Bool = false) throws {
        if let owner {
            guard plan.items.first?.path == owner.app.path,
                  plan.items.first?.bundleID == owner.bundleID else { throw PlanError.unsafeSelection }
        }
        self.plan = plan
        self.owner = owner
        self.trash = trash
        items = plan.items
        var files = [String: FileStamp]()
        var admin = Set<String>()
        let uid = getuid()
        for item in items where item.policy != .blocked {
            try Task.checkCancellation()
            if let stamp = FileStamp(item.path), stamp.matches(item) { files[item.path] = stamp }
            if item.section == "app" && item.reason == "homebrew" { continue }
            var info = stat()
            let parent = (item.path as NSString).deletingLastPathComponent
            if lstat(item.path, &info) == 0 {
                var parentInfo = stat()
                let parentSticky = lstat(parent, &parentInfo) == 0
                    && (parentInfo.st_mode & mode_t(S_ISVTX)) != 0
                if owner != nil {
                    let stickyForeign = parentSticky && info.st_uid != uid
                    if access(parent, W_OK) != 0 || stickyForeign {
                        admin.insert(item.path)
                    }
                } else {
                    let isDir = (info.st_mode & S_IFMT) == S_IFDIR
                    if access(parent, W_OK) != 0
                        || (uid != 0 && (info.st_mode & S_IFMT) != S_IFLNK && info.st_uid != uid && (parentSticky || (isDir && access(item.path, W_OK) != 0))) {
                        admin.insert(item.path)
                    }
                }
            }
        }
        stamps = files
        adminOnly = admin
    }

    private static let labels = [
        "helper": "辅助程序", "other": "其他"
    ]

    private static func cleanDisplayGroup(for item: MoleItem, home: String) -> String {
        if item.section == "Installers" {
            return "安装包"
        }
        if item.section == "System" || item.section == "Time Machine" {
            return "系统数据"
        }
        if item.availability == .previewOnly {
            return "大文件与项目产物"
        }
        if item.reason == "trash" || item.section.lowercased() == "trash"
            || item.path == home + "/.Trash" || item.path.hasPrefix(home + "/.Trash/") {
            return "废纸篓"
        }
        if item.section == "App leftovers" || item.reason == "leftover" {
            return "孤立应用残留"
        }
        switch item.section {
        case "Project purge": return "开发工具"
        case "Communication": return "通讯工具"
        case "AI tools": return "AI 工具"
        default: break
        }
        if MolePlan.isAIToolCleanPath(item.path, section: item.section, home: home) {
            return "AI 工具"
        }
        if MolePlan.isCommunicationCleanPath(item.path, section: item.section, home: home) {
            return "通讯工具"
        }
        let homePrefix = home + "/"
        let matchPath = (item.path.hasPrefix(homePrefix)
            ? String(item.path.dropFirst(homePrefix.count))
            : item.path).lowercased()
        if ["App caches", "Browser caches", "User essentials"].contains(item.section) {
            return "App 缓存与日志"
        }
        if item.section == "Developer tools" || item.section == "Virtualization"
            || matchPath.contains("clang") || matchPath.contains("modulecache") {
            return "开发工具"
        }
        return "App 缓存与日志"
    }

    func merging(_ other: MolePlan) throws -> Snapshot {
        try Snapshot(plan.merging(other), owner: owner, trash: trash)
    }

    func requiresPrivilege(_ item: MoleItem) -> Bool {
        guard owner != nil else { return item.section == "System" }
        if adminOnly.contains(item.path) || item.reason == "adminRequired" { return true }
        // parseUninstall copies the bundle's availability onto its writable remnants.
        return item.availability == .adminRequired
            && (item.section == "app" || items.first?.reason != "adminRequired")
    }

    func rows(protected: Set<String>, whitelist: MoleWhitelist.Rules = .empty) -> [JingRow] {
        let home = NSHomeDirectory()
        return items.map { item in
            let p = item.path
            let reason: String
            let locked: Bool
            if protected.contains(p) {
                locked = true
                reason = "已加入保护清单"
            } else if protected.contains(where: { overlaps(p, $0) }) || whitelist.protects(p) {
                locked = true
                reason = "关联路径已保护"
            } else if item.reason == "shared" {
                locked = true
                reason = "共享数据"
            } else if trash && item.section == "app" {
                locked = true
                reason = "已在废纸篓，保留本体"
            } else if item.reason == "officialUninstaller" {
                locked = true
                reason = "officialUninstaller"
            } else if item.reason == "manualRemoval" {
                locked = true
                reason = "manualRemoval"
            } else if (item.availability != .immediate && item.availability != .adminRequired) || item.policy == .blocked {
                locked = true
                reason = item.availability.rawValue
            } else if owner == nil && item.section != "System" && adminOnly.contains(p) {
                locked = true
                reason = "当前用户无权清理"
            } else if stamps[p] == nil {
                locked = true
                reason = "身份已变化，请重扫"
            } else {
                locked = false
                if item.reason == "installer" {
                    reason = "installer"
                } else if item.section == "System" || item.reason == "system" {
                    reason = "system"
                } else if requiresPrivilege(item) {
                    reason = "adminRequired"
                } else if item.reason == "personalData" {
                    reason = "个人数据"
                } else if item.reason == "sharedDataKept" {
                    reason = "保留共享数据"
                } else if item.reason == "disposable" {
                    reason = "recommended"
                } else {
                    reason = item.reason
                }
            }
            let group = owner == nil
                ? Self.cleanDisplayGroup(for: item, home: home)
                : (Self.labels[item.section] ?? item.section)
            return JingRow(path: p, title: (p as NSString).lastPathComponent, group: group,
                           bytes: item.bytes, blocked: locked, reason: reason,
                           recommended: !locked && item.reason != "installer" && item.policy == .recommended,
                           blockingAppName: item.blockingAppName)
        }
    }
}

private struct SystemCleanScan: Sendable {
    let snapshot: Snapshot
    let systemPaths: Set<String>
}

private func overlaps(_ a: String, _ b: String) -> Bool {
    a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
}

private struct Batch: Sendable {
    let snapshot: Snapshot
    let targets: [FileStamp]

    var requiresPrivilege: Bool {
        let paths = Set(targets.map(\.path))
        return snapshot.items.contains { paths.contains($0.path) && snapshot.requiresPrivilege($0) }
    }

    func run(engine: MoleEngine) -> [JingResult] {
        let itemsByPath = Dictionary(snapshot.items.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        if let owner = snapshot.owner {
            let isHomebrew = snapshot.items.first?.reason == "homebrew"
            let privileged = requiresPrivilege
            let operation: MoleEngine.Operation = snapshot.trash
                ? .trashRemnants(owner, privileged: privileged)
                : .uninstall(owner, homebrew: isHomebrew && targets.contains(owner.app), privileged: privileged)
            return runSlice(operation: operation, selection: targets, engine: engine)
        }

        let userTargets = targets.filter { itemsByPath[$0.path]?.section != "System" }
        let systemTargets = targets.filter { itemsByPath[$0.path]?.section == "System" }
        var combined: [JingResult] = []
        if !userTargets.isEmpty {
            combined += runSlice(operation: .clean(full: true), selection: userTargets, engine: engine)
        }
        if !systemTargets.isEmpty {
            combined += runSlice(operation: .cleanSystem, selection: systemTargets, engine: engine)
        }
        return combined
    }

    private func runSlice(
        operation: MoleEngine.Operation,
        selection: [FileStamp],
        engine: MoleEngine
    ) -> [JingResult] {
        do {
            let receipts = try engine.apply(operation, selection: selection)
            let deletedParents = receipts.filter { $0.status == .deleted }.map(\.path)
            let trashedParents = receipts.filter { $0.status == .trashed }.map(\.path)
            let removed = receipts.filter { $0.status == .trashed || $0.status == .deleted || $0.status == .uninstalled }.map(\.path)
            let removedApp = snapshot.owner.map { removed.contains($0.app.path) } ?? false
            return receipts.map { row in
                let coveredByDeleted = row.reason == "covered" && deletedParents.contains { row.path.hasPrefix($0 + "/") }
                let coveredByTrashed = !coveredByDeleted && row.reason == "covered" && trashedParents.contains { row.path.hasPrefix($0 + "/") }
                // "adminRequired" / "permission" mean wrong owner or read-only parent: retrying cannot help.
                let transient = ["permissionDenied", "running", "trashUnavailable"].contains(row.reason)
                let succeeded = row.status == .trashed || row.status == .deleted || row.status == .uninstalled || coveredByDeleted || coveredByTrashed
                let status: String
                let reason: String
                if coveredByDeleted {
                    status = "deleted"
                    reason = "已随上级目录永久删除"
                } else if coveredByTrashed {
                    status = "trashed"
                    reason = "已随上级目录移入废纸篓"
                } else {
                    status = row.status.rawValue
                    reason = row.reason
                }
                return JingResult(path: row.path, status: status, reason: reason,
                                  retryable: !removedApp && !succeeded && transient)
            }
        } catch PlanError.authCancelled {
            return selection.map {
                JingResult(path: $0.path, status: "skipped", reason: "authCancelled", retryable: false)
            }
        } catch {
            // No valid receipt means the outcome is unknown, never replay automatically.
            return selection.map { JingResult(path: $0.path, status: "failed", reason: "结果未确认，请重新扫描") }
        }
    }
}

@MainActor @Observable final class JingModel {
    var page = JingPage.clean
    private(set) var busy = false
    private(set) var progress = ""
    var message: JingBannerMessage?
    private(set) var cleanScanned = false
    private(set) var systemCleanScanned = false
    private(set) var runningAppPaths: Set<String> = []
    @ObservationIgnored private var runningRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var runningAppsInitialized = false
    @ObservationIgnored private var nonWorkspaceRunningPaths: Set<String> = []
    private(set) var quittingAppID: String?
    private(set) var quitFailedNames = [String: [String]]()
    private(set) var manualStorageItems: [ManualStorageItem] = []
    @ObservationIgnored private var manualStorageTask: Task<Void, Never>?

    private(set) var cleanRows = [JingRow]() {
        didSet { cleanIndex = CleanScanIndex(rows: cleanRows) }
    }
    var runningBlockingApps: [String] {
        var totals: [String: Int64] = [:]
        for row in cleanRows where row.isRunningLocked {
            guard let name = row.blockingAppName, !name.isEmpty else { continue }
            let total = totals[name, default: 0]
            let bytes = row.bytes ?? 0
            totals[name] = Int64.max - total >= bytes ? total + bytes : Int64.max
        }
        return totals.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.map(\.key)
    }
    /// Scan-derived overview and grouping, cached so UI interactions never recompute it.
    private(set) var cleanIndex = CleanScanIndex.empty
    private(set) var appListLoading = false
    private(set) var appListRefreshing = false
    private(set) var appListLoaded = false
    private(set) var appListGeneration: UInt64 = 0
    private(set) var inspectingAppPaths: Set<String> = []
    private(set) var inspectionErrors: [String: JingBannerMessage] = [:]
    private(set) var activeUninstallAppPath: String?
    @ObservationIgnored private var appListCache: AppListCache?
    @ObservationIgnored private var appStampsByPath: [String: AppListStamp] = [:]
    @ObservationIgnored private var appListTask: Task<Void, Never>?
    @ObservationIgnored private var inspectionTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var inspectionQueue: [String] = []
    @ObservationIgnored private var workerCount = 0
    @ObservationIgnored private var retriedRunningPaths: Set<String> = []
    @ObservationIgnored private var perAppChoices: [String: Set<String>] = [:]
    @ObservationIgnored private var keepBundlePaths: Set<String> = []
    @ObservationIgnored private let inventory: AppInventoryScanner
    private(set) var apps = [JingAppInfo]()
    private(set) var details = [String: [JingRow]]()
    private(set) var trashApps = [JingAppInfo]()
    var results = [JingResult]()
    /// Size of the batch currently being / last cleaned or moved to Trash (uncovered selection, known sizes only).
    private(set) var appliedBytes: Int64 = 0
    var availableDiskBytes: Int64? = nil
    private var choices = [JingPage: Set<String>]()
    var selected: Set<String> { choices[page, default: []] }
    private var protectedPaths: Set<String> = []
    private var legacyProtectedPaths: Set<String> = []
    private var whitelistRules: MoleWhitelist.Rules = .empty

    init() {
        let revisionURL = Bundle.main.bundleURL.appending(path: "Contents/Resources/Vendor/Mole/REVISION")
        let revision = (try? String(contentsOf: revisionURL, encoding: .utf8)) ?? ""
        inventory = AppInventoryScanner(home: NSHomeDirectory(),
                                        vendorRevision: revision.trimmingCharacters(in: .whitespacesAndNewlines),
                                        cacheStore: .shared)
        if let legacy = UserDefaults.standard.stringArray(forKey: "protectedPaths") {
            if legacy.isEmpty {
                UserDefaults.standard.removeObject(forKey: "protectedPaths")
            } else {
                do {
                    try MoleWhitelist.migrateLegacy(legacy)
                    UserDefaults.standard.removeObject(forKey: "protectedPaths")
                } catch {
                    legacyProtectedPaths = Set(legacy)
                    message = JingBannerMessage("旧保护清单迁移失败，已继续保留本地保护。", recovery: .none)
                }
            }
        }
        reloadWhitelist()
        refreshAvailableDiskBytes()
        loadApps()
    }

    private func refreshAvailableDiskBytes() {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        if let important = try? homeURL
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
           important > 0 {
            availableDiskBytes = important
        } else if let standard = try? homeURL
            .resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity {
            availableDiskBytes = Int64(standard)
        }
    }

    private func reloadWhitelist() {
        if !legacyProtectedPaths.isEmpty {
            do {
                try MoleWhitelist.migrateLegacy(Array(legacyProtectedPaths).sorted())
                legacyProtectedPaths.removeAll()
                UserDefaults.standard.removeObject(forKey: "protectedPaths")
            } catch {
                // Keep legacyProtectedPaths active until migration succeeds.
            }
        }
        whitelistRules = MoleWhitelist.loadRules()
        protectedPaths = whitelistRules.userExactPaths.union(legacyProtectedPaths)
    }

    private enum RecoveryTarget {
        case cleanUser
        case cleanSystem
    }

    @ObservationIgnored private var cleanPlan: Snapshot?
    @ObservationIgnored private var reviews = [String: Snapshot]()
    @ObservationIgnored private var retries = [Batch]()
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var scanProcess: Process?
    @ObservationIgnored private var lastRecoveryTarget: RecoveryTarget?
    private(set) var writing = false
    private(set) var trashMonitoringMessage: String?
    var trashMonitoringEnabled = UserDefaults.standard.bool(forKey: "trashMonitoringEnabled") {
        didSet {
            UserDefaults.standard.set(trashMonitoringEnabled, forKey: "trashMonitoringEnabled")
            if trashMonitoringEnabled { observeTrash() } else { stopMonitoring(nil) }
        }
    }
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var knownTrash = [String: String]()
    @ObservationIgnored private var ownMoves = Set<String>()
    @ObservationIgnored private var hasTrashBaseline = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var reattachTask: Task<Void, Never>?
    @ObservationIgnored private let directory = Bundle.main.bundleURL.appending(path: "Contents/Resources/Engine")

    private func scan<T: Sendable>(
        _ label: String,
        recoveryTarget: RecoveryTarget,
        work: @escaping @Sendable (MoleEngine) async throws -> T,
        accept: @escaping @MainActor (T) -> Void
    ) {
        guard !busy else { return }
        reloadWhitelist()
        busy = true
        message = nil
        lastRecoveryTarget = nil
        progress = label
        let process = Process()
        scanProcess = process
        let engine = MoleEngine(directory: directory, scanProcess: process)
        let task = Task.detached(priority: .userInitiated) { try await work(engine) }
        pending = Task {
            let result = await withTaskCancellationHandler(operation: { await task.result }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            scanProcess = nil
            busy = false
            progress = ""
            pending = nil
            switch result {
            case .success(let value):
                accept(value)
            case .failure(PlanError.authCancelled):
                message = JingBannerMessage("已取消管理员授权", recovery: .none, isGentle: true)
            case .failure(PlanError.failed(77)):
                message = JingBannerMessage("此应用受保护或没有访问权限。", recovery: .permissions)
            case .failure(PlanError.unsafeSelection):
                lastRecoveryTarget = recoveryTarget
                message = JingBannerMessage("文件状态已变化，请重新扫描后再试。", recovery: .rescan)
            case .failure:
                lastRecoveryTarget = recoveryTarget
                message = JingBannerMessage("扫描未完成，未应用任何更改。", recovery: .rescan)
            }
        }
    }

    func retryFailedScan() {
        guard !busy else { return }
        let target = lastRecoveryTarget
        lastRecoveryTarget = nil
        message = nil
        switch target {
        case .cleanUser:
            scanClean()
        case .cleanSystem:
            scanCleanSystem()
        case nil:
            if page == .clean {
                scanClean()
            } else {
                loadApps(force: true)
            }
        }
    }

    func cancel() {
        guard !writing else {
            message = JingBannerMessage("正在核对逐项结果，请等本次操作结束。", recovery: .none, isGentle: true)
            return
        }
        cancelUninstallWork()
        if manualStorageTask != nil { resetManualStorage() }
        pending?.cancel()
        if let process = scanProcess, process.isRunning { process.terminate() }
        pending = nil
        scanProcess = nil
        quittingAppID = nil
        progress = ""
        busy = false
    }

    func scanClean() {
        guard !busy else { return }
        resetManualStorage()
        let installedBundleIDs = Set(apps.map(\.bundleID))
        scan("正在扫描缓存、日志和应用残留…", recoveryTarget: .cleanUser, work: {
            try await Snapshot($0.cleanFast(full: true, installedBundleIDs: installedBundleIDs))
        }) { [self] plan in
            cleanPlan = plan
            cleanScanned = true
            systemCleanScanned = false
            rebuild()
            selectOnlyRecommendedClean()
            refreshAvailableDiskBytes()
            manualStorageTask = Task.detached(priority: .utility) { [weak self] in
                guard !Task.isCancelled else { return }
                let items = ManualStorageScanner.scan()
                await self?.acceptManualStorage(items)
            }
        }
    }

    private func resetManualStorage() {
        manualStorageTask?.cancel()
        manualStorageTask = nil
        manualStorageItems = []
    }

    private func acceptManualStorage(_ items: [ManualStorageItem]) {
        guard !Task.isCancelled else { return }
        manualStorageItems = items
        manualStorageTask = nil
    }

    func revealManualStorageInFinder(_ item: ManualStorageItem) {
        revealPathInFinder(item.path)
    }

    func performManualStorageAction(_ item: ManualStorageItem) {
        func openSettings(_ pane: String) -> Bool {
            guard let url = URL(string: "x-apple.systempreferences:\(pane)") else { return false }
            return NSWorkspace.shared.open(url)
        }

        let storage = "com.apple.settings.Storage"
        switch item.action {
        case .revealInFinder:
            revealManualStorageInFinder(item)
        case .openICloudSettings:
            if !openSettings("com.apple.preferences.AppleIDPrefPane") {
                _ = openSettings(storage)
            }
        case .openUsersSettings:
            _ = openSettings("com.apple.Users-Groups-Settings.extension")
        case .openStorageSettings:
            _ = openSettings(storage)
        }
    }

    func scanCleanSystem() {
        let existingSnapshot = cleanPlan
        scan("正在扫描系统缓存与日志…", recoveryTarget: .cleanSystem, work: { engine in
            let systemPlan = try engine.cleanSystem()
            let mergedSnapshot = try existingSnapshot?.merging(systemPlan) ?? Snapshot(systemPlan)
            let systemPaths = Set(systemPlan.items.filter { $0.section == "System" }.map(\.path))
            return SystemCleanScan(snapshot: mergedSnapshot, systemPaths: systemPaths)
        }) { [self] scanResult in
            let previousPaths = Set(cleanRows.map(\.path))
            cleanPlan = scanResult.snapshot
            cleanScanned = true
            systemCleanScanned = true
            rebuild()
            let newlyAddedSystem = scanResult.systemPaths.subtracting(previousPaths)
            let targetSystemPaths = newlyAddedSystem.isEmpty ? scanResult.systemPaths : newlyAddedSystem
            var current = choices[.clean, default: []]
            let candidateSystem = cleanRows.filter {
                targetSystemPaths.contains($0.path) && !$0.blocked && $0.recommended
            }.map(\.path)
            let potentialSelected = current.union(candidateSystem)
            let unselectedOrBlocked = cleanRows.filter {
                $0.blocked || !potentialSelected.contains($0.path)
            }.map(\.path)
            for path in candidateSystem {
                let prefix = path == "/" ? "/" : path + "/"
                if !unselectedOrBlocked.contains(where: { $0.hasPrefix(prefix) }) {
                    current.insert(path)
                }
            }
            choices[.clean] = current
            refreshAvailableDiskBytes()
        }
    }

    func loadApps(force: Bool = false) {
        guard !writing, appListTask == nil, force || !appListLoaded || apps.isEmpty else { return }
        appListLoading = apps.isEmpty
        appListRefreshing = !apps.isEmpty
        appListTask = Task(priority: .utility) {
            if !appListLoaded, let cached = await inventory.loadCached() {
                guard !Task.isCancelled else { return }
                reconcile(cached)
                appListLoading = apps.isEmpty
                appListRefreshing = !apps.isEmpty
            }
            guard !Task.isCancelled else { return }
            let fresh = await inventory.scan(existingCache: appListCache, resolveMissingSizes: true)
            guard !Task.isCancelled else { return }
            reconcile(fresh)
            appListTask = nil
            appListLoading = false
            appListRefreshing = false
        }
    }

    private func reconcile(_ result: AppInventoryScanResult) {
        let next = result.apps.filter { $0.bundleID != Bundle.main.bundleIdentifier && $0.path != Bundle.main.bundlePath }
        var reinspect: JingAppInfo?
        for app in apps where appStampsByPath[app.path] != result.stampsByPath[app.path] {
            let removed = result.stampsByPath[app.path] == nil
            if !removed && activeUninstallAppPath == app.path {
                reinspect = next.first { $0.path == app.path }
            }
            invalidate(app.path, removed: removed)
        }
        apps = next
        appListCache = result.cache
        appStampsByPath = result.stampsByPath
        appListLoaded = true
        appListGeneration &+= 1
        refreshRunningApps()
        observeTrash()
        if let app = reinspect {
            inspect(app, inTrash: false, autoSelectKeepBundle: keepBundlePaths.contains(app.path))
        }
    }

    func cancelAppList() {
        appListTask?.cancel()
        appListTask = nil
        appListLoading = false
        appListRefreshing = false
    }

    func cancelInspection(_ path: String) {
        inspectionQueue.removeAll { $0 == path }
        inspectionTasks.removeValue(forKey: path)?.cancel()
        inspectingAppPaths.remove(path)
        retriedRunningPaths.remove(path)
    }

    private func cancelUninstallWork() {
        cancelAppList()
        for path in inspectingAppPaths { cancelInspection(path) }
    }

    private func invalidate(_ path: String, removed: Bool) {
        cancelInspection(path)
        reviews[path] = nil
        details[path] = nil
        inspectionErrors[path] = nil
        perAppChoices[path] = nil
        quitFailedNames[path] = nil
        nonWorkspaceRunningPaths.remove(path)
        if removed { keepBundlePaths.remove(path) }
        if activeUninstallAppPath == path {
            choices[.uninstall] = []
            if removed { activeUninstallAppPath = nil }
        }
    }

    func isAppLiveRunning(_ app: JingAppInfo) -> Bool {
        runningAppPaths.contains(app.path)
    }

    func refreshRunningApps() {
        runningRefreshTask?.cancel()
        let raw = AppTerminator.snapshotRawRunningProcesses()
        let allApps = apps + trashApps
        let allPaths = allApps.map(\.path)
        let trackedNonWorkspace = allApps
            .filter { nonWorkspaceRunningPaths.contains($0.path) }
            .map { (path: $0.path, bundleID: $0.bundleID) }
        runningRefreshTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .utility) { () -> (Set<String>, Set<String>) in
                let index = AppTerminator.RunningAppIndex.build(from: raw)
                guard !Task.isCancelled else { return ([], []) }
                let paths = index.runningAppPaths(among: allPaths)
                guard !trackedNonWorkspace.isEmpty else { return (paths, []) }
                let processSnapshot = ProcessSnapshot.capture()
                guard !Task.isCancelled else { return (paths, []) }
                var stopped = Set<String>()
                for entry in trackedNonWorkspace where !paths.contains(entry.path) {
                    let info = NSDictionary(contentsOfFile: entry.path + "/Contents/Info.plist")
                        ?? NSDictionary(contentsOfFile: entry.path + "/Info.plist")
                    let executableName = info?["CFBundleExecutable"] as? String
                    if !processSnapshot.isAppRunning(appPath: entry.path,
                                                     executableName: executableName,
                                                     bundleID: entry.bundleID) {
                        stopped.insert(entry.path)
                    }
                }
                return (paths, stopped)
            }
            let (paths, stoppedNonWorkspace) = await withTaskCancellationHandler(operation: { await worker.value },
                                                                                 onCancel: { worker.cancel() })
            guard let self, !Task.isCancelled else { return }
            self.runningRefreshTask = nil
            let previous = self.runningAppPaths
            let wasInitialized = self.runningAppsInitialized
            self.runningAppsInitialized = true
            if self.runningAppPaths != paths { self.runningAppPaths = paths }
            self.nonWorkspaceRunningPaths.subtract(paths)
            self.nonWorkspaceRunningPaths.subtract(stoppedNonWorkspace)
            var dropped = wasInitialized ? previous.subtracting(paths) : Set<String>()
            dropped.formUnion(stoppedNonWorkspace)
            self.reconcileRunningState(dropped: dropped, isInitialSnapshot: !wasInitialized)
        }
    }

    func refreshRunningState() {
        refreshRunningApps()
    }

    private func reconcileRunningState(dropped: Set<String>, isInitialSnapshot: Bool) {
        guard !writing else { return }
        for app in apps + trashApps where quittingAppID != app.path {
            guard !isAppLiveRunning(app) else { continue }
            let runningPlan = reviews[app.path]?.items.contains { $0.availability == .running } == true
            let initialMismatch = isInitialSnapshot && runningPlan && !nonWorkspaceRunningPaths.contains(app.path)
            let quitFailedRecovered = quitFailedNames[app.path] != nil && !nonWorkspaceRunningPaths.contains(app.path)
            if dropped.contains(app.path) || quitFailedRecovered || initialMismatch {
                nonWorkspaceRunningPaths.remove(app.path)
                quitFailedNames[app.path] = nil
                if runningPlan, activeUninstallAppPath == app.path, !inspectingAppPaths.contains(app.path) {
                    reinspectUninstallApp(app, keepAppBundle: keepBundlePaths.contains(app.path))
                }
            }
        }
    }

    func inspect(_ app: JingAppInfo) { selectUninstallApp(app, inTrash: false, keepAppBundle: false) }
    func inspectTrash(_ app: JingAppInfo) { selectUninstallApp(app, inTrash: true, keepAppBundle: true) }

    func setKeepBundle(_ keep: Bool, for path: String) {
        if keep { keepBundlePaths.insert(path) } else { keepBundlePaths.remove(path) }
    }

    func selectUninstallApp(_ app: JingAppInfo, inTrash: Bool, keepAppBundle: Bool) {
        guard !writing, (inTrash ? trashApps : apps).contains(where: { $0.path == app.path }) else { return }
        activeUninstallAppPath = app.path
        let keep = keepAppBundle || inTrash
        setKeepBundle(keep, for: app.path)
        choices[.uninstall] = perAppChoices[app.path] ?? []
        if let review = reviews[app.path] {
            let hasRunningRows = review.items.contains(where: { $0.availability == .running })
            if runningAppsInitialized && !isAppLiveRunning(app) {
                if nonWorkspaceRunningPaths.contains(app.path) {
                    if hasRunningRows { refreshRunningApps() }
                } else {
                    quitFailedNames[app.path] = nil
                    if hasRunningRows {
                        reinspectUninstallApp(app, inTrash: inTrash, keepAppBundle: keep)
                    }
                }
            }
            return
        }
        inspect(app, inTrash: inTrash, autoSelectKeepBundle: keep)
    }

    func reinspectUninstallApp(_ app: JingAppInfo, inTrash: Bool? = nil, keepAppBundle: Bool = false) {
        let trashed = inTrash ?? trashApps.contains { $0.path == app.path }
        if activeUninstallAppPath == nil { activeUninstallAppPath = app.path }
        inspect(app, inTrash: trashed, autoSelectKeepBundle: keepAppBundle || trashed)
    }

    func quitAndReinspect(_ app: JingAppInfo, force: Bool = false, keepAppBundle: Bool = false) {
        guard !busy, quittingAppID == nil else { return }
        cancelInspection(app.path)
        quittingAppID = app.path
        busy = true
        message = nil
        progress = force ? "正在强制退出 \(app.name)…" : "正在退出 \(app.name)…"
        let bundleID = app.bundleID
        let appURL = URL(filePath: app.path)
        pending = Task { [weak self] in
            let outcome = force
                ? await AppTerminator.forceQuit(bundleID: bundleID, appURL: appURL)
                : await AppTerminator.requestQuit(bundleID: bundleID, appURL: appURL)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.quittingAppID = nil
            self.refreshRunningApps()
            self.progress = ""
            self.busy = false
            switch outcome {
            case .alreadyStopped, .terminated:
                self.quitFailedNames[app.path] = nil
                self.reinspectUninstallApp(app, keepAppBundle: keepAppBundle)
            case .stillRunning(let names):
                self.quitFailedNames[app.path] = names.isEmpty ? [app.name] : names
            }
        }
    }

    func applyDefaultSelection(for app: JingAppInfo, keepAppBundle: Bool) {
        guard let rows = details[app.path] else { return }
        let isTrashed = trashApps.contains(where: { $0.path == app.path }) || reviews[app.path]?.trash == true
        let excludeBundle = keepAppBundle || isTrashed
        let safePaths = safeRecommendedPaths(in: rows, excludingPath: excludeBundle ? app.path : nil)
        perAppChoices[app.path] = safePaths
        if activeUninstallAppPath == app.path { choices[.uninstall] = safePaths }
    }

    func selectAllClean() {
        guard !busy else { return }
        let selectable = Set(cleanRows.filter { !$0.blocked }.map(\.path))
        let blocked = cleanRows.filter(\.blocked).map(\.path)
        choices[.clean] = selectable.filter { path in
            let prefix = path == "/" ? "/" : path + "/"
            return !blocked.contains { $0.hasPrefix(prefix) }
        }
    }

    func deselectAllClean() {
        guard !busy else { return }
        choices[.clean] = []
    }

    func selectOnlyRecommendedClean() {
        guard !busy else { return }
        let recommended = Set(cleanRows.filter { !$0.blocked && $0.recommended }.map(\.path))
        let excluded = cleanRows.filter { $0.blocked || !$0.recommended }.map(\.path)
        choices[.clean] = recommended.filter { path in
            let prefix = path == "/" ? "/" : path + "/"
            return !excluded.contains { $0.hasPrefix(prefix) }
        }
    }

    func setChoicesForPage(_ page: JingPage, _ paths: Set<String>) {
        guard !(page == .clean ? busy : writing) else { return }
        let validPaths: Set<String>
        switch page {
        case .clean:
            validPaths = Set(cleanRows.filter { !$0.blocked }.map(\.path))
        case .uninstall:
            guard let path = activeUninstallAppPath else { return }
            validPaths = Set((details[path] ?? []).filter { !$0.blocked }.map(\.path))
        }
        choices[page] = paths.intersection(validPaths)
        if page == .uninstall, let path = activeUninstallAppPath { perAppChoices[path] = choices[page] }
    }

    func isProtectedByUser(_ row: JingRow) -> Bool {
        protectedPaths.contains(row.path)
    }

    func startTrashMonitoringIfEnabled() {
        if trashMonitoringEnabled {
            observeTrash()
        }
    }

    func syncAutomaticTrashMonitoring(fullDiskAccessGranted: Bool) {
        trashMonitoringMessage = nil
        if fullDiskAccessGranted {
            if !trashMonitoringEnabled {
                trashMonitoringEnabled = true
            } else {
                observeTrash()
            }
        } else {
            if trashMonitoringEnabled {
                trashMonitoringEnabled = false
            } else {
                stopMonitoring(nil)
            }
        }
    }

    var selectionRequiresPrivilege: Bool {
        let chosen = selected
        guard !chosen.isEmpty else { return false }
        switch page {
        case .clean:
            guard let plan = cleanPlan else { return false }
            return plan.items.contains { $0.section == "System" && chosen.contains($0.path) }
        case .uninstall:
            guard let path = activeUninstallAppPath, let plan = reviews[path] else { return false }
            return plan.items.contains { chosen.contains($0.path) && plan.requiresPrivilege($0) }
        }
    }

    var retryRequiresPrivilege: Bool {
        retries.contains(where: \.requiresPrivilege)
    }

    private func safeRecommendedPaths(in rows: [JingRow], excludingPath: String?) -> Set<String> {
        let safe = rows.filter { row in
            if let excludingPath, row.path == excludingPath { return false }
            guard !row.blocked, row.recommended else { return false }
            let prefix = row.path == "/" ? "/" : row.path + "/"
            return !rows.contains { child in
                guard child.path != row.path, child.path.hasPrefix(prefix) else { return false }
                if let excludingPath, child.path == excludingPath { return true }
                return child.blocked || !child.recommended
            }
        }
        return Set(safe.map(\.path))
    }

    private func inspect(_ app: JingAppInfo, inTrash: Bool, autoSelectKeepBundle: Bool) {
        let path = app.path
        guard !writing, (inTrash ? trashApps : apps).contains(where: { $0.path == path }) else { return }
        setKeepBundle(autoSelectKeepBundle, for: path)
        guard inspectingAppPaths.insert(path).inserted else { return }
        reviews[path] = nil
        details[path] = nil
        inspectionErrors[path] = nil
        perAppChoices[path] = nil
        if activeUninstallAppPath == path { choices[.uninstall] = [] }
        inspectionQueue.append(path)
        drainInspections()
    }

    private func drainInspections() {
        while !writing, workerCount < 2, !inspectionQueue.isEmpty {
            let index = activeUninstallAppPath.flatMap { inspectionQueue.firstIndex(of: $0) } ?? 0
            let path = inspectionQueue.remove(at: index)
            let trashed = trashApps.contains { $0.path == path }
            guard let app = (trashed ? trashApps : apps).first(where: { $0.path == path }) else {
                inspectingAppPaths.remove(path)
                continue
            }
            workerCount += 1
            let installed = apps
            let engineDirectory = directory
            inspectionTasks[path] = Task {
                // Cancelled workers retain their slot until their scanner actually exits.
                defer {
                    workerCount -= 1
                    if !Task.isCancelled {
                        inspectionTasks[path] = nil
                        if !inspectionQueue.contains(path) {
                            inspectingAppPaths.remove(path)
                            retriedRunningPaths.remove(path)
                        }
                    }
                    drainInspections()
                }
                guard !Task.isCancelled else { return }
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    guard let stamp = AppStamp(app) else { throw PlanError.unsafeSelection }
                    let scanner = UninstallRemnantScanner(home: NSHomeDirectory(), engineDirectory: engineDirectory)
                    let plan = try await scanner.scan(app: app, installedApps: installed, inTrash: trashed)
                    try Task.checkCancellation()
                    guard stamp == AppStamp(app) else { throw PlanError.unsafeSelection }
                    return try Snapshot(plan, owner: stamp, trash: trashed)
                }
                let result = await withTaskCancellationHandler(operation: { await worker.result },
                                                               onCancel: { worker.cancel() })
                guard !Task.isCancelled, !writing,
                      (trashed ? trashApps : apps).contains(where: { $0.path == path }) else { return }
                do {
                    let snapshot = try result.get()
                    guard snapshot.owner == AppStamp(app) else { throw PlanError.unsafeSelection }
                    // A termination notification can arrive while the scanner still holds
                    // its earlier process snapshot. Retry once without looping on helpers.
                    let running = isAppLiveRunning(app)
                    let planRunning = snapshot.items.contains(where: { $0.availability == .running })
                    if runningAppsInitialized && !running && planRunning {
                        if retriedRunningPaths.insert(path).inserted {
                            inspectionQueue.append(path)
                            return
                        }
                        nonWorkspaceRunningPaths.insert(path)
                    } else {
                        nonWorkspaceRunningPaths.remove(path)
                    }
                    reviews[path] = snapshot
                    details[path] = snapshot.rows(protected: protectedPaths, whitelist: whitelistRules)
                    if !running && !planRunning { quitFailedNames[path] = nil }
                    applyDefaultSelection(for: app, keepAppBundle: keepBundlePaths.contains(path))
                } catch PlanError.failed(77) {
                    inspectionErrors[path] = JingBannerMessage("此应用受保护或没有访问权限。", recovery: .permissions)
                } catch PlanError.unsafeSelection {
                    inspectionErrors[path] = JingBannerMessage("应用已变化，请刷新应用列表后重新核对。", recovery: .rescan)
                } catch {
                    inspectionErrors[path] = JingBannerMessage("核对未完成，未应用任何更改。", recovery: .rescan)
                }
            }
        }
    }

    private func rebuild() {
        reloadWhitelist()
        rebuildRows()
    }

    private func rebuildRows() {
        cleanRows = cleanPlan?.rows(protected: protectedPaths, whitelist: whitelistRules) ?? []
        details = reviews.mapValues { $0.rows(protected: protectedPaths, whitelist: whitelistRules) }
        choices[.clean]?.formIntersection(cleanRows.filter { !$0.blocked }.map(\.path))
        for (path, rows) in details {
            perAppChoices[path]?.formIntersection(rows.filter { !$0.blocked }.map(\.path))
        }
        choices[.uninstall] = activeUninstallAppPath.flatMap { perAppChoices[$0] } ?? []
    }

    func toggle(_ row: JingRow) {
        guard !(page == .clean ? busy : writing), !row.blocked else { return }
        if choices[page, default: []].remove(row.path) == nil {
            choices[page, default: []].insert(row.path)
        }
        if page == .uninstall, let path = activeUninstallAppPath { perAppChoices[path] = choices[page] }
    }

    var userProtectedEntries: [JingProtectedEntry] {
        let exact = protectedPaths.sorted().map { JingProtectedEntry(pattern: $0, isGlob: false) }
        let globs = whitelistRules.userGlobPatterns.sorted().map { JingProtectedEntry(pattern: $0, isGlob: true) }
        return exact + globs
    }

    func refreshProtectedEntries() {
        let previous = whitelistRules
        let priorPaths = protectedPaths
        reloadWhitelist()
        if previous != whitelistRules || priorPaths != protectedPaths { rebuild() }
    }

    func removeUserProtectedEntry(_ entry: JingProtectedEntry) {
        if entry.isGlob {
            guard !busy else { return }
            do {
                try MoleWhitelist.removeGlob(entry.pattern)
                message = nil
            } catch {
                message = JingBannerMessage("保护清单未能保存，请检查磁盘权限后重试。", recovery: .permissions)
            }
            rebuild()
        } else {
            guard protectedPaths.contains(entry.pattern) else { return }
            updateProtection(entry.pattern, removing: true)
        }
    }

    func protect(_ row: JingRow) {
        updateProtection(row.path, removing: row.reason == "已加入保护清单")
    }

    private func updateProtection(_ path: String, removing: Bool) {
        guard !busy else { return }
        do {
            if removing {
                try MoleWhitelist.remove(path)
                if legacyProtectedPaths.remove(path) != nil {
                    if legacyProtectedPaths.isEmpty {
                        UserDefaults.standard.removeObject(forKey: "protectedPaths")
                    } else {
                        UserDefaults.standard.set(legacyProtectedPaths.sorted(), forKey: "protectedPaths")
                    }
                }
            } else {
                try MoleWhitelist.add(path)
            }
            message = nil
        } catch {
            message = JingBannerMessage("保护清单未能保存，请检查磁盘权限后重试。", recovery: .permissions)
        }
        rebuild()
    }

    private func beginValidation() {
        writing = true
        busy = true
        results = []
        message = nil
        progress = "正在核验已选项目…"
        lastRecoveryTarget = nil
    }

    private func failValidation(_ text: String, restoring receipt: [JingResult] = []) {
        writing = false
        busy = false
        progress = ""
        results = receipt
        message = JingBannerMessage(text, recovery: .rescan)
        drainInspections()
    }

    private func loadValidationRules() async {
        let legacy = legacyProtectedPaths
        let (rules, migrated) = await Task.detached(priority: .userInitiated) {
            var migrated = false
            if !legacy.isEmpty {
                do {
                    try MoleWhitelist.migrateLegacy(Array(legacy).sorted())
                    migrated = true
                } catch {
                    // Continue protecting legacy entries until migration succeeds.
                }
            }
            return (MoleWhitelist.loadRules(), migrated)
        }.value
        if migrated {
            legacyProtectedPaths.subtract(legacy)
            UserDefaults.standard.removeObject(forKey: "protectedPaths")
        }
        let paths = rules.userExactPaths.union(legacyProtectedPaths)
        if rules != whitelistRules || paths != protectedPaths {
            whitelistRules = rules
            protectedPaths = paths
            rebuildRows()
        }
    }

    func apply() {
        guard !busy, !selected.isEmpty else { return }
        beginValidation()
        let chosen = selected
        let active = activeUninstallAppPath
        let targetPage = page
        Task {
            await loadValidationRules()
            guard selected == chosen else {
                failValidation("保护清单已更新，部分已选项目现已受保护，请复核后再执行。")
                return
            }
            let plans = [page == .clean ? cleanPlan : active.flatMap { reviews[$0] }].compactMap { $0 }
            let rows = page == .clean ? cleanRows : (active.flatMap { details[$0] } ?? [])
            let (batches, bytes, failure) = await Task.detached(priority: .userInitiated) {
                Self.validateSelection(chosen, rows: rows, plans: plans)
            }.value
            if let failure {
                failValidation(failure)
                return
            }
            guard page == targetPage, selected == chosen,
                  page == .clean || activeUninstallAppPath == active else {
                failValidation("选择已过期，请重新扫描。")
                return
            }
            appliedBytes = bytes
            execute(batches)
        }
    }

    nonisolated private static func validateSelection(
        _ chosen: Set<String>, rows: [JingRow], plans: [Snapshot]
    ) -> ([Batch], Int64, String?) {
        let eligible = rows.filter { !$0.blocked && chosen.contains($0.path) }
        guard Set(eligible.map(\.path)) == chosen, eligible.count == chosen.count,
              !rows.contains(where: { row in !chosen.contains(row.path) &&
                  chosen.contains(where: { row.path.hasPrefix($0 + "/") }) }) else {
            return ([], 0, "选择包含未勾选或受保护的子项，请逐项复核。")
        }
        // Pass every member. Both workers check nested identities before moving a parent.
        var batches = [Batch]()
        for plan in plans {
            if plan.owner == nil {
                let userTargets = plan.items.compactMap {
                    $0.section != "System" && chosen.contains($0.path) ? plan.stamps[$0.path] : nil
                }
                if !userTargets.isEmpty {
                    batches.append(Batch(snapshot: plan, targets: userTargets))
                }
                let systemTargets = plan.items.compactMap {
                    $0.section == "System" && chosen.contains($0.path) ? plan.stamps[$0.path] : nil
                }
                if !systemTargets.isEmpty {
                    batches.append(Batch(snapshot: plan, targets: systemTargets))
                }
            } else {
                let targets = plan.items.compactMap { chosen.contains($0.path) ? plan.stamps[$0.path] : nil }
                if !targets.isEmpty {
                    batches.append(Batch(snapshot: plan, targets: targets))
                }
            }
        }
        guard batches.flatMap(\.targets).count == chosen.count else {
            return ([], 0, "选择已过期，请重新扫描。")
        }
        let uncovered = JingFormat.filterUncoveredPaths(chosen)
        let bytes = eligible
            .filter { uncovered.contains($0.path) }
            .compactMap(\.bytes)
            .reduce(Int64(0)) { total, bytes in
                let (next, overflow) = total.addingReportingOverflow(bytes)
                return overflow ? Int64.max : next
            }
        return (batches, bytes, nil)
    }

    func retry() {
        guard !busy, !results.isEmpty else { return }
        let receipt = results
        beginValidation()
        guard !retries.isEmpty else {
            failValidation("没有可安全重试的项目，请重新扫描。", restoring: receipt)
            return
        }
        Task {
            await loadValidationRules()
            let exclusions = protectedPaths
            let rules = whitelistRules
            let pendingRetries = retries
            let (filteredRetries, droppedProtected) = await Task.detached(priority: .userInitiated) {
                var droppedProtected = false
                var filteredRetries: [Batch] = []
                for batch in pendingRetries {
                    let allowedTargets = batch.targets.filter { target in
                        let p = target.path
                        let isProtected = exclusions.contains(p)
                            || exclusions.contains(where: { overlaps(p, $0) })
                            || rules.protects(p)
                        if isProtected { droppedProtected = true }
                        return !isProtected
                    }
                    if !allowedTargets.isEmpty {
                        filteredRetries.append(Batch(snapshot: batch.snapshot, targets: allowedTargets))
                    }
                }
                return (filteredRetries, droppedProtected)
            }.value
            retries = filteredRetries
            if droppedProtected {
                let text = filteredRetries.isEmpty
                    ? "保护清单已更新，原可重试项目现已受保护。"
                    : "保护清单已更新，部分项目现已受保护，请复核后再重试。"
                failValidation(text, restoring: receipt)
                return
            }
            appliedBytes = 0
            execute(retries, priorReceipt: receipt)
        }
    }

    private func execute(_ batches: [Batch], priorReceipt: [JingResult] = []) {
        cancelUninstallWork()
        writing = true
        busy = true
        message = nil
        retries = []
        let engine = MoleEngine(directory: directory)
        Task {
            var receipt = priorReceipt
            for (index, batch) in batches.enumerated() {
                let owner = batch.snapshot.owner
                let isHomebrewApp = owner.map { owner in
                    batch.targets.contains(owner.app)
                        && batch.snapshot.items.first?.reason == "homebrew"
                } ?? false
                let verb: String
                if owner == nil {
                    verb = "正在核验并永久清理"
                } else if isHomebrewApp {
                    verb = "正在复核并执行卸载"
                } else {
                    verb = "正在复核并移至废纸篓"
                }
                progress = "\(verb)（\(index + 1)/\(batches.count)）"
                if let owner, watcher != nil, batch.targets.contains(owner.app) {
                    ownMoves.insert(owner.app.inode)
                }
                let updated = await Task.detached(priority: .userInitiated) { batch.run(engine: engine) }.value
                let finished = Set(updated.filter(\.success).map(\.path))
                let touched = Set(updated.map(\.path))
                receipt.removeAll { touched.contains($0.path) }
                receipt += updated
                let removedApp = owner.map { finished.contains($0.app.path) } ?? false
                if let owner, !removedApp { ownMoves.remove(owner.app.inode) }
                if removedApp, let owner {
                    apps.removeAll { $0.path == owner.app.path }
                }
                let transient = Set(updated.filter(\.retryable).map(\.path))
                let retryable = batch.targets.filter { transient.contains($0.path) }
                if !removedApp && !retryable.isEmpty {
                    retries.append(Batch(snapshot: batch.snapshot, targets: retryable))
                }
                if let owner { reviews[owner.app.path] = nil }
            }
            // Both pages can reference the same paths. Never leave a stale selection active.
            cleanPlan = nil
            resetManualStorage()
            cleanScanned = false
            systemCleanScanned = false
            choices = [:]
            perAppChoices = [:]
            inspectionErrors = [:]
            activeUninstallAppPath = nil
            reviews = [:]
            quitFailedNames = [:]
            rebuild()
            progress = ""
            busy = false
            writing = false
            results = receipt
            loadApps(force: true)
            refreshAvailableDiskBytes()
            if receipt.isEmpty {
                message = JingBannerMessage("没有项目被处理，请重新扫描后再试。", recovery: .rescan)
            }
        }
    }

    func openPermissions(_ kind: JingPermissionKind? = nil) {
        if let kind {
            PermissionCompanionController.shared.openCompanion(for: kind)
        } else {
            PermissionCompanionController.shared.presentModal()
        }
    }

    private func stopMonitoring(_ note: String? = nil) {
        refreshTask?.cancel()
        refreshTask = nil
        reattachTask?.cancel()
        reattachTask = nil
        watcher?.cancel()
        watcher = nil
        knownTrash = [:]
        ownMoves = []
        hasTrashBaseline = false
        for entry in trashApps { invalidate(entry.path, removed: true) }
        trashApps = []
        refreshRunningApps()
        trashMonitoringMessage = note
    }

    private func observeTrash(reconcilingExistingBaseline: Bool = false) {
        guard trashMonitoringEnabled, watcher == nil else { return }
        reattachTask?.cancel()
        reattachTask = nil
        let trash = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash")
        let fd = open(trash.path, O_EVTONLY | O_NOFOLLOW | O_DIRECTORY)
        guard fd >= 0 else {
            if !reconcilingExistingBaseline {
                stopMonitoring(nil)
            }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRefresh(trash) }
        }
        source.setCancelHandler { close(fd) }
        watcher = source
        source.resume()
        trashMonitoringMessage = nil
        let isInitial = !(reconcilingExistingBaseline && hasTrashBaseline)
        hasTrashBaseline = true
        updateTrash(trash, initial: isInitial)
    }

    private func scheduleRefresh(_ trash: URL) {
        guard let watcher else { return }
        if !watcher.data.intersection([.delete, .rename, .revoke]).isEmpty {
            guard trashMonitoringEnabled else {
                stopMonitoring(nil)
                return
            }
            // Detach only the invalidated file descriptor while preserving knownTrash, ownMoves, and trashApps
            refreshTask?.cancel()
            refreshTask = nil
            reattachTask?.cancel()
            watcher.cancel()
            self.watcher = nil
            reattachTask = Task { [weak self] in
                for _ in 0..<8 {
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    guard let self, !Task.isCancelled, self.trashMonitoringEnabled else { return }
                    if self.watcher != nil { return }
                    if FileManager.default.fileExists(atPath: trash.path) {
                        self.observeTrash(reconcilingExistingBaseline: true)
                        if self.watcher != nil { return }
                    }
                }
                guard let self, !Task.isCancelled else { return }
                if self.watcher == nil {
                    self.stopMonitoring(nil)
                }
            }
            return
        }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.updateTrash(trash, initial: false)
        }
    }

    private func updateTrash(_ trash: URL, initial: Bool) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil,
                                                                      options: .skipsHiddenFiles) else {
            stopMonitoring(nil)
            return
        }
        // Identify our own moves by filesystem object, never suppress a whole bundle ID.
        var next = [String: String]()
        for url in files where url.pathExtension.lowercased() == "app" {
            guard let stamp = FileStamp(url.path) else { continue }
            next[url.path] = stamp.inode
        }
        let removed = trashApps.filter { next[$0.path] != knownTrash[$0.path] }
        for app in removed { invalidate(app.path, removed: true) }
        trashApps.removeAll { next[$0.path] != knownTrash[$0.path] }
        if !initial {
            for (path, inode) in next where knownTrash[path] != inode {
                guard ownMoves.remove(inode) == nil else { continue }
                let url = URL(filePath: path)
                guard let id = Bundle(url: url)?.bundleIdentifier, id != Bundle.main.bundleIdentifier else { continue }
                trashApps.append(JingAppInfo(path: path, name: url.deletingPathExtension().lastPathComponent,
                                             bundleID: id, size: ""))
            }
        }
        knownTrash = next
        refreshRunningApps()
    }
}
