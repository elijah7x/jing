import AppKit
import JingCore
import Observation

typealias JingAppInfo = JingCore.JingAppInfo
enum JingPage: Hashable { case clean, uninstall }

struct JingRow: Identifiable, Hashable {
    let path, title, group: String
    let bytes: Int64?
    let blocked: Bool
    let reason: String
    let recommended: Bool
    var id: String { path }
}

struct JingResult: Identifiable, Hashable {
    let path: String
    let status, reason: String
    var retryable = false
    var success: Bool { status == "trashed" }
    var id: String { path }
}

// Explicit exclusions follow a path. Kept uninstall data follows the original
// filesystem object only, so a later reinstall cannot inherit an old decision.
private struct KeptData: Codable {
    let owner: String
    let inode: String
    let recordedAt: Date
}

private struct Snapshot: Sendable {
    let owner: AppStamp?
    let items: [MoleItem]
    let stamps: [String: FileStamp]
    let trash: Bool

    init(_ plan: MolePlan, owner: AppStamp? = nil, trash: Bool = false) throws {
        if let owner {
            guard plan.items.first?.path == owner.app.path,
                  plan.items.first?.bundleID == owner.bundleID else { throw PlanError.unsafeSelection }
        }
        self.owner = owner
        self.trash = trash
        items = plan.items
        var files = [String: FileStamp]()
        for item in items where item.policy != .blocked {
            try Task.checkCancellation()
            if let stamp = FileStamp(item.path), stamp.matches(item) { files[item.path] = stamp }
        }
        stamps = files
    }

    private static let labels = [
        "User essentials": "用户文件", "App caches": "应用缓存", "Cloud & Office": "云盘与办公",
        "Developer tools": "开发工具", "Apps & utilities": "应用与工具", "Virtualization": "虚拟化",
        "App leftovers": "应用残留", "Device backups & firmware": "设备备份与固件",
        "Apple Silicon updates": "系统更新缓存", "System": "系统", "helper": "辅助程序", "other": "其他"
    ]

    func rows(protected: Set<String>, shared: Set<String>) -> [JingRow] {
        let brew = items.first?.reason == "homebrew"
        let outside = owner.map { !$0.app.path.hasPrefix("/Applications/") &&
            !$0.app.path.hasPrefix(NSHomeDirectory() + "/Applications/") } ?? false
        return items.map { item in
            let p = item.path
            let reason: String
            let locked: Bool
            if protected.contains(p) {
                locked = true
                reason = "已加入保护清单"
            } else if protected.contains(where: { overlaps(p, $0) }) {
                locked = true
                reason = "关联路径已保护"
            } else if shared.contains(p) || item.reason == "shared" {
                locked = true
                reason = "共享数据"
            } else if trash && item.section == "app" {
                locked = true
                reason = "已在废纸篓，保留本体"
            } else if brew || item.reason == "manualRemoval" {
                locked = true
                reason = brew ? "请通过 Homebrew 卸载" : "需要专用卸载器"
            } else if outside && !trash {
                locked = true
                reason = "此安装位置仅供预览"
            } else if item.availability != .immediate || item.policy == .blocked {
                locked = true
                reason = item.availability.rawValue
            } else if stamps[p] == nil {
                locked = true
                reason = "身份已变化，请重扫"
            } else {
                locked = false
                switch item.reason {
                case "personalData": reason = "个人数据"
                case "sharedDataKept": reason = "保留共享数据"
                case "disposable": reason = "recommended"
                default: reason = item.reason
                }
            }
            let group = owner == nil && ["log","cache"].contains(item.reason) ? item.reason :
                Self.labels[item.section] ?? item.section
            return JingRow(path: p, title: (p as NSString).lastPathComponent, group: group,
                           bytes: item.bytes, blocked: locked, reason: reason,
                           recommended: !locked && item.policy == .recommended)
        }
    }
}

private func overlaps(_ a: String, _ b: String) -> Bool {
    a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
}

private struct Batch: Sendable {
    let snapshot: Snapshot
    let targets: [FileStamp]

    func run(engine: MoleEngine) -> [JingResult] {
        let operation: MoleEngine.Operation = snapshot.owner.map {
            snapshot.trash ? .trashRemnants($0) : .uninstall($0)
        } ?? .clean(full: true)
        do {
            let receipts = try engine.apply(operation, selection: targets)
            let moved = receipts.filter { $0.status == .trashed }.map(\.path)
            let removedApp = snapshot.owner.map { moved.contains($0.app.path) } ?? false
            return receipts.map { row in
                let covered = row.reason == "covered" && moved.contains { row.path.hasPrefix($0 + "/") }
                let transient = ["permission", "permissionDenied", "running", "trashUnavailable"].contains(row.reason)
                return JingResult(path: row.path, status: covered ? "trashed" : row.status.rawValue,
                                  reason: covered ? "已随上级目录移入废纸篓" : row.reason,
                                  retryable: !removedApp && row.status != .trashed && transient)
            }
        } catch {
            // No valid receipt means the outcome is unknown, never replay automatically.
            return targets.map { JingResult(path: $0.path, status: "failed", reason: "结果未确认，请重新扫描") }
        }
    }
}

@MainActor @Observable final class JingModel {
    var page = JingPage.clean
    private(set) var busy = false
    private(set) var progress = ""
    var message: String?
    private(set) var cleanScanned = false
    private(set) var cleanRows = [JingRow]()
    private(set) var apps = [JingAppInfo]()
    private(set) var details = [String: [JingRow]]()
    private(set) var trashApps = [JingAppInfo]()
    var results = [JingResult]()
    private var choices = [JingPage: Set<String>]()
    var selected: Set<String> { choices[page, default: []] }
    private var protectedPaths = Set(UserDefaults.standard.stringArray(forKey: "protectedPaths") ?? [])
    private var keptData: [String: KeptData] = {
        guard let data = UserDefaults.standard.data(forKey: "keptData"),
              let records = try? JSONDecoder().decode([String: KeptData].self, from: data) else { return [:] }
        return records
    }()

    private func saveKeptData() {
        if let data = try? JSONEncoder().encode(keptData) {
            UserDefaults.standard.set(data, forKey: "keptData")
        }
    }

    @ObservationIgnored private var cleanPlan: Snapshot?
    @ObservationIgnored private var reviews = [String: Snapshot]()
    @ObservationIgnored private var retries = [Batch]()
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var scanProcess: Process?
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

    private func scan<T: Sendable>(_ label: String, work: @escaping @Sendable (MoleEngine) throws -> T,
                                   accept: @escaping @MainActor (T) -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        progress = label
        let process = Process()
        scanProcess = process
        let engine = MoleEngine(directory: directory, scanProcess: process)
        let task = Task.detached(priority: .userInitiated) { try work(engine) }
        pending = Task {
            let result = await withTaskCancellationHandler(operation: { await task.result }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            scanProcess = nil
            busy = false
            progress = ""
            pending = nil
            switch result {
            case .success(let value): accept(value)
            case .failure(PlanError.failed(77)): message = "此应用受保护或没有访问权限。"
            case .failure(PlanError.unsafeSelection): message = "文件身份有变化，请刷新列表后再试。"
            case .failure(let error): message = "扫描未完成，未应用任何更改。\(error)"
            }
        }
    }

    func cancel() {
        guard !writing else {
            message = "正在核对逐项结果，请等本次操作结束。"
            return
        }
        pending?.cancel()
        if let process = scanProcess, process.isRunning { process.terminate() }
        pending = nil
        scanProcess = nil
        progress = ""
        busy = false
    }

    func scanClean() {
        scan("正在扫描缓存、日志和应用残留…", work: { try Snapshot($0.clean(full: true)) }) { [self] plan in
            cleanPlan = plan
            cleanScanned = true
            rebuild()
            selectOnlyRecommendedClean()
        }
    }

    func loadApps() {
        scan("正在读取已安装应用…", work: { try $0.applications() }) { [self] list in
            apps = list.filter { $0.bundleID != Bundle.main.bundleIdentifier && $0.path != Bundle.main.bundlePath }
            choices[.uninstall] = []
            reviews = [:]
            details = [:]
            observeTrash()
        }
    }

    func inspect(_ app: JingAppInfo) { inspect(app, inTrash: false) }
    func inspectTrash(_ app: JingAppInfo) { inspect(app, inTrash: true) }

    func selectUninstallApp(_ app: JingAppInfo, inTrash: Bool, keepAppBundle: Bool) {
        let shouldKeepBundle = keepAppBundle || inTrash
        if details[app.path] != nil {
            applyDefaultSelection(for: app, keepAppBundle: shouldKeepBundle)
            return
        }
        inspect(app, inTrash: inTrash, autoSelectKeepBundle: shouldKeepBundle)
    }

    func reinspectUninstallApp(_ app: JingAppInfo, inTrash: Bool, keepAppBundle: Bool) {
        inspect(app, inTrash: inTrash, autoSelectKeepBundle: keepAppBundle || inTrash)
    }

    func applyDefaultSelection(for app: JingAppInfo, keepAppBundle: Bool) {
        guard let rows = details[app.path] else { return }
        let isTrashed = trashApps.contains(app) || reviews[app.path]?.trash == true
        let excludeBundle = keepAppBundle || isTrashed
        let safePaths = safeRecommendedPaths(in: rows, excludingPath: excludeBundle ? app.path : nil)
        choices[.uninstall] = safePaths
    }

    func selectOnlyRecommendedClean() {
        choices[.clean] = safeRecommendedPaths(in: cleanRows, excludingPath: nil)
    }

    func setChoicesForPage(_ page: JingPage, _ paths: Set<String>) {
        guard !busy else { return }
        let validPaths: Set<String>
        switch page {
        case .clean:
            validPaths = Set(cleanRows.filter { !$0.blocked }.map(\.path))
        case .uninstall:
            validPaths = Set(details.values.joined().filter { !$0.blocked }.map(\.path))
        }
        choices[page] = paths.intersection(validPaths)
    }

    func isProtectedByUser(_ row: JingRow) -> Bool {
        protectedPaths.contains(row.path)
    }

    func isKeptPersonalData(_ row: JingRow) -> Bool {
        keptData[row.path] != nil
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

    private func isManualReviewOrPersonal(_ row: JingRow) -> Bool {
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

    private func safeRecommendedPaths(in rows: [JingRow], excludingPath: String?) -> Set<String> {
        let safe = rows.filter { row in
            if let excludingPath, row.path == excludingPath { return false }
            guard !row.blocked, row.recommended, !isManualReviewOrPersonal(row) else { return false }
            let prefix = row.path == "/" ? "/" : row.path + "/"
            return !rows.contains { child in
                guard child.path != row.path, child.path.hasPrefix(prefix) else { return false }
                if let excludingPath, child.path == excludingPath { return true }
                return child.blocked || !child.recommended || isManualReviewOrPersonal(child)
            }
        }
        return Set(safe.map(\.path))
    }

    private func inspect(_ app: JingAppInfo, inTrash: Bool, autoSelectKeepBundle: Bool? = nil) {
        guard !busy, (inTrash ? trashApps : apps).contains(app) else { return }
        choices[.uninstall]?.subtract(details[app.path, default: []].map(\.path))
        reviews[app.path] = nil
        details[app.path] = nil
        scan("正在核对 \(app.name) 的关联文件…", work: { engine in
            guard let stamp = AppStamp(app) else { throw PlanError.unsafeSelection }
            let plan = try engine.uninstall(app: URL(filePath: app.path))
            guard stamp == AppStamp(app) else { throw PlanError.unsafeSelection }
            return try Snapshot(plan, owner: stamp, trash: inTrash)
        }) { [self] snapshot in
            guard !inTrash || (trashApps.contains(app) && snapshot.owner == AppStamp(app)) else {
                message = "应用已恢复或发生变化，请重新检查。"
                return
            }
            reviews[app.path] = snapshot
            rebuild()
            if let keepBundle = autoSelectKeepBundle {
                applyDefaultSelection(for: app, keepAppBundle: keepBundle || inTrash)
            }
        }
    }

    private func rebuild() {
        var exclusions = protectedPaths
        for (path, record) in keptData {
            // Inaccessible paths remain protected until we can establish replacement.
            if let stamp = FileStamp(path), stamp.inode != record.inode { continue }
            exclusions.insert(path)
        }
        cleanRows = cleanPlan?.rows(protected: exclusions, shared: []) ?? []
        var seen = Set<String>(), shared = Set<String>()
        for review in reviews.values {
            for item in review.items where !seen.insert(item.path).inserted { shared.insert(item.path) }
        }
        details = reviews.mapValues { $0.rows(protected: exclusions, shared: shared) }
        choices[.clean]?.formIntersection(cleanRows.filter { !$0.blocked }.map(\.path))
        choices[.uninstall]?.formIntersection(details.values.joined().filter { !$0.blocked }.map(\.path))
    }

    func toggle(_ row: JingRow) {
        guard !busy, !row.blocked else { return }
        if choices[page, default: []].remove(row.path) == nil {
            choices[page, default: []].insert(row.path)
        }
    }

    func protect(_ row: JingRow) {
        guard !busy else { return }
        if row.reason == "已加入保护清单" {
            protectedPaths.remove(row.path)
            keptData[row.path] = nil
            saveKeptData()
        } else {
            protectedPaths.insert(row.path)
        }
        UserDefaults.standard.set(protectedPaths.sorted(), forKey: "protectedPaths")
        rebuild()
    }

    func apply() {
        guard !busy, !selected.isEmpty else { return }
        let plans = page == .clean ? [cleanPlan].compactMap { $0 } : Array(reviews.values)
        let rows = page == .clean ? cleanRows : details.values.flatMap { $0 }
        let chosen = selected
        let eligible = rows.filter { !$0.blocked && chosen.contains($0.path) }
        guard Set(eligible.map(\.path)) == chosen, eligible.count == chosen.count,
              !rows.contains(where: { row in !chosen.contains(row.path) &&
                  chosen.contains(where: { row.path.hasPrefix($0 + "/") }) }) else {
            message = "选择包含未勾选或受保护的子项，请逐项复核。"
            return
        }
        // Pass every member. Both workers check nested identities before moving a parent.
        var batches = [Batch]()
        for plan in plans {
            let targets = plan.items.compactMap { chosen.contains($0.path) ? plan.stamps[$0.path] : nil }
            if !targets.isEmpty { batches.append(Batch(snapshot: plan, targets: targets)) }
        }
        guard batches.flatMap(\.targets).count == chosen.count else {
            message = "选择已过期，请重新扫描。"
            return
        }
        results = []
        execute(batches)
    }

    func retry() {
        guard !busy, !results.isEmpty else { return }
        guard !retries.isEmpty else { message = "没有可安全重试的项目，请重新扫描。"; return }
        execute(retries)
    }

    private func execute(_ batches: [Batch]) {
        writing = true
        busy = true
        message = nil
        retries = []
        let engine = MoleEngine(directory: directory)
        Task {
            var receipt = results
            for (index, batch) in batches.enumerated() {
                progress = "正在复核并移至废纸篓（\(index + 1)/\(batches.count)）"
                let owner = batch.snapshot.owner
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
                    for item in batch.snapshot.items where item.policy == .review &&
                        !touched.contains(where: { overlaps($0, item.path) }) {
                        if let stamp = batch.snapshot.stamps[item.path] {
                            keptData[item.path] = KeptData(owner: owner.bundleID, inode: stamp.inode, recordedAt: Date())
                        }
                    }
                    saveKeptData()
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
            cleanScanned = false
            choices = [:]
            reviews = [:]
            rebuild()
            progress = ""
            busy = false
            writing = false
            results = receipt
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
        for entry in trashApps { reviews[entry.path] = nil }
        trashApps = []
        trashMonitoringMessage = note
        rebuild()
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
        for url in files where url.pathExtension == "app" {
            guard let stamp = FileStamp(url.path) else { continue }
            next[url.path] = stamp.inode
        }
        let removed = trashApps.filter { next[$0.path] != knownTrash[$0.path] }
        for app in removed { reviews[app.path] = nil }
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
        rebuild()
    }
}
