import Darwin
import Foundation

public struct CleanUserCachesScanner: Sendable {
    public init() {}

    public func scanUserEssentials(context: CleanScanContext) -> [RawCleanRecord] {
        FastDiskKit.withNoDatalessMaterialization {
            let scan = UserCachePass(context, "User essentials")
            scan.essentials()
            return scan.records
        }
    }

    public func scanAppCaches(context: CleanScanContext) -> [RawCleanRecord] {
        FastDiskKit.withNoDatalessMaterialization {
            let scan = UserCachePass(context, "App caches")
            scan.appCaches()
            return scan.records
        }
    }

    public func scanBrowsers(context: CleanScanContext) -> [RawCleanRecord] {
        FastDiskKit.withNoDatalessMaterialization {
            let scan = UserCachePass(context, "Browsers")
            scan.browsers()
            return scan.records
        }
    }

    public func scanCloudAndOffice(context: CleanScanContext) -> [RawCleanRecord] {
        FastDiskKit.withNoDatalessMaterialization {
            let scan = UserCachePass(context, "Cloud & Office")
            scan.cloudAndOffice()
            return scan.records
        }
    }
}

// One instance per synchronous scan. Only the immutable context crosses tasks.
private final class UserCachePass {
    let context: CleanScanContext
    let section: String
    let library: String
    let now = Int64(Date().timeIntervalSince1970)
    var records = [RawCleanRecord]()
    private var blockers = [String: String]()
    private var idle = Set<String>()

    init(_ context: CleanScanContext, _ section: String) {
        self.context = context
        self.section = section
        library = context.home + "/Library"
    }

    private func entries(_ path: String, hidden: Bool = false) -> [DarwinDirEntry] {
        let items = context.entries(path)
        return hidden ? items : items.filter { !$0.name.hasPrefix(".") }
    }

    private func directory(_ path: String) -> Bool {
        var s = stat()
        return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR
    }

    private func physical(_ path: String) -> String? {
        guard let ptr = realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    private func blocker(_ path: String) -> String? {
        guard path.hasPrefix(library + "/") else { return nil }
        let parts = path.dropFirst(library.count + 1).split(separator: "/", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let rest = parts.count == 3 ? String(parts[2]) + "/" : ""
        switch parts[0] {
        case "Caches": break
        case "Containers" where rest.hasPrefix("Data/Library/Caches/"): break
        case "Group Containers" where rest.hasPrefix("Library/Caches/") || rest.hasPrefix("Caches/"): break
        default: return nil
        }
        let key = parts.prefix(2).joined(separator: "/")
        if idle.contains(key) { return nil }
        if let app = blockers[key] { return app }
        let result = context.runningBlocker(forUserCachePath: path)
        if let result { blockers[key] = result } else { idle.insert(key) }
        return result
    }

    private func add(_ path: String, busy: String? = nil) {
        if let app = busy ?? blocker(path) {
            let communication = ["飞书", "微信", "企业微信", "Slack", "Discord", "Teams"].contains(app)
            let group = communication ? "Communication" : (app == "Ardia" ? "App caches" : section)
            if let record = context.makeRunningRecord(path: path, section: group, appName: app) {
                records.append(record)
            }
        } else if let record = context.makeCandidateRecord(path: path, section: section) {
            if !hasOpenHandle(path) { records.append(record) }
        }
    }

    private func hasOpenHandle(_ path: String) -> Bool {
        if path.hasPrefix(context.home + "/Downloads/") { return context.cacheHandleInUse(path) }
        if path.hasPrefix(library + "/Caches/"), path.hasSuffix("-updater"), directory(path) {
            for file in entries(path + "/pending") where file.name.firstMatch(of: /^([0-9]+-)?temp-/) != nil {
                if context.cacheHandleInUse(file.path) { return true }
            }
        }
        if path.hasPrefix(library + "/Containers/") || path.hasPrefix(library + "/Group Containers/") {
            if path.contains("/Caches/") { return context.cacheHandleInUse(path) }
        }
        func sqlite(_ name: String) -> Bool {
            var base = name.lowercased()
            for suffix in ["-wal", "-shm", "-journal"] where base.hasSuffix(suffix) { base.removeLast(suffix.count) }
            return base.hasSuffix(".sqlite") || base.hasSuffix(".sqlite3") || base.hasSuffix(".db")
        }
        func live(_ file: String) -> Bool {
            var base = file
            for suffix in ["-wal", "-shm", "-journal"] where base.hasSuffix(suffix) { base.removeLast(suffix.count) }
            return ["", "-wal", "-shm"].contains { context.cacheHandleInUse(base + $0) }
        }
        if sqlite(path) { return live(path) }
        let prefix = library + "/Caches/"
        guard path.hasPrefix(prefix), let owner = path.dropFirst(prefix.count).split(separator: "/").first,
              owner.contains("."), directory(path) else { return false }
        return entries(path, hidden: true).contains { $0.isRegularFile && sqlite($0.name) && live($0.path) }
    }

    // Expand shell globs component by component. Never traverse a symlinked profile.
    private func targets(_ patterns: [String], busy: String? = nil) {
        for pattern in patterns {
            let parts = pattern.split(separator: "/").map(String.init)
            func visit(_ parent: String, _ index: Int) {
                let part = parts[index]
                let last = index == parts.count - 1
                if part.contains("*") {
                    for item in entries(parent) where fnmatch(part, item.name, 0) == 0 {
                        if last { add(item.path, busy: busy) }
                        else if item.isDirectory && !item.isSymlink { visit(item.path, index + 1) }
                    }
                } else {
                    let path = parent + "/" + part
                    if last {
                        if access(path, F_OK) == 0 { add(path, busy: busy) }
                    } else if directory(path) { visit(path, index + 1) }
                }
            }
            if !parts.isEmpty && directory(library) { visit(library, 0) }
        }
    }

    private func toolRoots() -> [String]? {
        let env = ProcessInfo.processInfo.environment
        let deno = env["DENO_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? library + "/Caches/deno"
        let root = context.normalizePath(deno)
        guard deno.hasPrefix("/"), !deno.contains("//"), !deno.split(separator: "/").contains(".."),
              !deno.split(separator: "/").contains("."), deno.rangeOfCharacter(from: .controlCharacters) == nil,
              !["/", context.home, library, library + "/Caches", context.home + "/.cache"].contains(root) else { return nil }
        var roots = [root]
        for key in ["CARGO_HOME", "RUSTUP_HOME"] {
            if let value = env[key], value.hasPrefix("/"), value != "/", !value.split(separator: "/").contains(".."),
               value.rangeOfCharacter(from: .newlines) == nil { roots.append(context.normalizePath(value)) }
        }
        return roots + roots.compactMap { physical($0) }
    }

    // find -maxdepth 2 -type s. d_type avoids a stat for every cached file.
    private func containsSocket(_ path: String, depth: Int = 2) -> Bool {
        guard let dir = opendir(path) else {
            context.unreadable(path, error: errno)
            return true
        }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else { return errno != 0 }
            let type = Int32(entry.pointee.d_type)
            if type == DT_SOCK { return true }
            if type != DT_UNKNOWN && (type != DT_DIR || depth == 1) { continue }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            let child = path + "/" + name
            var s = stat()
            if type == DT_UNKNOWN {
                guard lstat(child, &s) == 0 else { return true }
                if s.st_mode & S_IFMT == S_IFSOCK { return true }
                if s.st_mode & S_IFMT != S_IFDIR { continue }
            }
            if depth > 1 && containsSocket(child, depth: depth - 1) { return true }
        }
    }

    func essentials() {
        if directory(library), let roots = toolRoots() {
            let caches = library + "/Caches"
            let resolved = physical(caches) ?? caches
            for entry in entries(caches) {
                if ["Google", "mbx", "Homebrew", "com.ardia.browser", "typescript", "TypeScript"].contains(entry.name) { continue }
                let real = entry.isSymlink ? physical(entry.path) : resolved + "/" + entry.name
                if [entry.path, real].compactMap({ $0 }).contains(where: { candidate in
                    roots.contains { $0 == candidate || $0.hasPrefix(candidate + "/") || candidate.hasPrefix($0 + "/") }
                }) { continue }
                if blocker(entry.path) == nil {
                    if entry.isDirectory && containsSocket(entry.path) { continue }
                    var info = stat()
                    if lstat(entry.path, &info) != 0 || info.st_mode & S_IFMT == S_IFSOCK { continue }
                }
                add(entry.path)
            }
        }
        if directory(library) {
            for item in entries(library + "/Logs") {
                if item.name == "DiagnosticReports" {
                    for report in entries(item.path) { add(report.path) }
                } else { add(item.path) }
            }
            if directory(library + "/Application Support") {
                walk(library + "/Application Support/CrashReporter", depth: 5) { item in
                    if item.isRegularFile && item.mtimeSec < self.now - 30 * 86400 { self.add(item.path) }
                }
            }
            mailDownloads()
            for kind in ["Applications", "Documents", "Servers", "Hosts"] {
                for ext in ["sfl", "sfl2"] {
                    targets(["Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.Recent\(kind).\(ext)"])
                }
            }
            targets(["Preferences/com.apple.recentitems.plist"])
        }
        let trash = context.home + "/.Trash"
        if !context.whitelist.protects(trash) {
            for item in entries(trash, hidden: true) { add(item.path) }
        }
        finderMetadata()
    }

    private func walk(_ root: String, depth: Int, prune: (String) -> Bool = { _ in false },
                      visit: (DarwinDirEntry) -> Void) {
        for item in entries(root, hidden: true) where !item.isSymlink {
            if item.isDirectory {
                if depth > 1 && !prune(item.path) { walk(item.path, depth: depth - 1, prune: prune, visit: visit) }
            } else { visit(item) }
        }
    }

    private func finderMetadata() {
        // Rules strips sentinel rows. Old files and the default whitelist protect both.
        guard !context.whitelist.protectsEverything,
              let text = try? String(contentsOf: MoleWhitelist.fileURL(home: context.home), encoding: .utf8) else { return }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let prefix = "# mole_whitelist_format="
        guard lines.contains(where: { $0.hasPrefix(prefix) && (Int($0.dropFirst(prefix.count)) ?? 0) >= 2 }),
              !lines.contains("DS_STORE") else { return }
        let excluded = ["/Library/Application Support/MobileSync", "/Library/Developer", "/.Trash",
                        "/node_modules", "/.git", "/Library/Caches"]
        let timeout = Double(ProcessInfo.processInfo.environment["MOLE_TIMEOUT_HINT_SCAN_SEC"] ?? "") ?? 15
        let deadline = CleanDisk.now + timeout
        var found = [DarwinDirEntry]()
        func collect(_ root: String, depth: Int) -> Bool {
            var failed = false
            let items = context.listingCache.entries(in: root) { error in
                failed = true
                context.unreadable(root, error: error)
            }
            guard !failed else { return false }
            for item in items where !item.isSymlink {
                guard !Task.isCancelled, CleanDisk.now < deadline else { return false }
                if item.isDirectory, depth > 1, !excluded.contains(where: { item.path.hasSuffix($0) }) {
                    if !collect(item.path, depth: depth - 1) { return false }
                } else if item.isRegularFile && item.name == ".DS_Store" {
                    found.append(item)
                }
            }
            return true
        }
        // apps.sh consumes the find output only after a successful full walk.
        guard collect(context.home, depth: 5), CleanDisk.now < deadline else {
            if CleanDisk.now >= deadline { context.issues.insert(.unreadable) }
            return
        }
        var count = 0
        for file in found {
            if let row = context.makeCandidateRecord(path: file.path, section: section,
                                                     sizeKB: (file.logicalSize + 1023) / 1024) {
                records.append(row)
                count += 1
                if count == 500 { break }
            }
        }
    }

    private func mailDownloads() {
        guard !context.isProcessRunning(exactCommand: "Mail") else { return }
        let env = ProcessInfo.processInfo.environment
        let days = UInt32(env["MOLE_MAIL_AGE_DAYS"] ?? "") ?? 30
        let minimum = UInt64(env["MOLE_MAIL_DOWNLOADS_MIN_KB"] ?? "") ?? 5120
        for root in [library + "/Mail Downloads", library + "/Containers/com.apple.mail/Data/Library/Mail Downloads"]
            where directory(root) {
            var ancestor = root
            while ancestor != context.home, directory(ancestor) {
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            guard ancestor == context.home else { continue }
            guard let size = FastDiskKit.physicalSizeKB(at: root) else {
                context.unreadable(root, error: errno)
                continue
            }
            if size >= 0, UInt64(size) >= minimum { mailDownloads(in: root, days: days) }
        }
    }

    private func mailDownloads(in root: String, days: UInt32) {
        for folder in entries(root) where folder.isDirectory {
            var d = stat()
            guard lstat(folder.path, &d) == 0, d.st_mode & S_IFMT == S_IFDIR else { continue }
            let birth = d.st_birthtimespec.tv_sec
            guard birth > 0, Int64(birth) < now - Int64(days) * 86400, d.st_mtimespec.tv_sec <= birth + 2 else { continue }
            for file in entries(folder.path) where file.isRegularFile {
                var f = stat()
                guard lstat(file.path, &f) == 0, f.st_mode & S_IFMT == S_IFREG, f.st_nlink == 1,
                      f.st_uid == getuid(), f.st_birthtimespec.tv_sec > 0, f.st_birthtimespec.tv_sec <= birth + 2,
                      f.st_mtimespec.tv_sec <= f.st_birthtimespec.tv_sec + 2 else { continue }
                add(file.path)
            }
        }
    }

    func appCaches() {
        for item in entries(context.home + "/Downloads") where
            item.name.hasSuffix(".download") || item.name.hasSuffix(".crdownload") || item.name.hasSuffix(".part") {
            if !item.isSymlink { add(item.path) }
        }
        targets([
            "DiagnosticReports/*",
            "Application Support/Google/GoogleUpdater/crx_cache/*",
            "Application Support/Google/GoogleUpdater/*.old",
            "Saved Application State/*",
            "Caches/com.apple.photoanalysisd",
            "Caches/com.apple.akd",
            "Caches/com.apple.WebKit.Networking/*",
            "Caches/com.apple.QuickLook.thumbnailcache",
            "Caches/Quick Look/*",
            "Caches/com.apple.iconservices*",
            "IdentityCaches/*",
            "Application Support/AddressBook/Sources/*/Photos.cache",
            "Containers/com.apple.AppStore/Data/Library/Caches/*",
            "Containers/com.apple.configurator.xpc.InternetService/Data/tmp/*",
            "Containers/com.apple.wallpaper.extension.aerials/Data/tmp/*",
            "Containers/com.apple.geod/Data/tmp/*",
            "Containers/com.apple.stocks/Data/Library/Caches/*",
            "Caches/com.apple.helpd/*",
            "Caches/GeoServices/*",
            "Containers/com.apple.AvatarUI.AvatarPickerMemojiPicker/Data/Library/Caches/*",
            "Containers/com.apple.AMPArtworkAgent/Data/Library/Caches/*",
            "Containers/com.apple.CoreDevice.CoreDeviceService/Data/Library/Caches/*",
            "Containers/com.apple.NeptuneOneExtension/Data/Library/Caches/*",
            "Containers/com.apple.AppleMediaServicesUI.UtilityExtension/Data/tmp/*",
            "Caches/com.apple.AppleMediaServices/*",
            "Caches/com.apple.duetexpertd/*",
            "Caches/com.apple.parsecd/*",
            "Caches/com.apple.python/*",
        ])
        targets([
            "Messages/StickerCache/*",
            "Messages/Caches/Previews/Attachments/*",
            "Messages/Caches/Previews/StickerCache/*",
        ])
        guard directory(library) else { return }
        wallpaper()
        let containers = library + "/Containers"
        for item in entries(containers) where item.isDirectory && !item.isSymlink {
            guard !context.isCriticalSystemComponent(item.name), !context.shouldProtectData(item.name),
                  directory(item.path + "/Data"), directory(item.path + "/Data/Library") else { continue }
            let caches = item.path + "/Data/Library/Caches"
            guard access(caches, R_OK) == 0 else { continue }
            for child in entries(caches, hidden: true) where !child.isSymlink { add(child.path) }
        }
        for item in entries(library + "/Group Containers") where item.isDirectory && !item.isSymlink {
            let id = item.name
            guard !["com.apple.", "group.com.apple.", "systemgroup.com.apple."].contains(where: { id.hasPrefix($0) }),
                  access(item.path, R_OK) == 0 else { continue }
            let normalized = id.hasPrefix("group.") ? String(id.dropFirst(6)) : id
            var roots = ["Logs", "Library/Logs"]
            if !context.shouldProtectData(id) && !context.shouldProtectData(normalized) {
                roots += ["tmp", "Library/tmp", "Caches", "Library/Caches"]
            }
            let sibling = containers + "/" + id
            if directory(sibling) && (access(sibling, R_OK) != 0 || entries(sibling).contains(where: {
                $0.name.contains("Safari") || $0.name.contains("safari")
            })) { continue }
            for root in roots {
                let path = item.path + "/" + root
                if root.contains("/") && !directory(item.path + "/Library") { continue }
                guard directory(path), !context.whitelist.protects(path) else { continue }
                for child in entries(path, hidden: true) where !child.isSymlink { add(child.path) }
            }
        }
        let pasteboard = library + "/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard"
        if !context.whitelist.protects(pasteboard) {
            for item in entries(pasteboard, hidden: true) where !item.isSymlink && item.mtimeSec < now - 3600 {
                add(item.path)
            }
        }
    }

    func cloudAndOffice() {
        targets([
            "Caches/com.dropbox.*",
            "Caches/com.getdropbox.dropbox",
        ], busy: busy("Dropbox"))
        targets(["Caches/com.google.GoogleDrive"], busy: busy("Google Drive"))
        targets(["Caches/com.microsoft.OneDrive"], busy: busy("OneDrive"))
        targets(["Caches/com.baidu.netdisk", "Caches/com.alibaba.teambitiondisk", "Caches/com.box.desktop"])
        if context.hasFullDiskAccess {
            let base = "Containers/com.baidu.netdisk/Data/Library/Application Support/baidunetdisk/Code Cache/"
            for leaf in ["js", "wasm"] where directory(library + "/" + base + leaf) {
                targets([base + leaf], busy: busy("BaiduNetdisk", "Baidu Netdisk", marker: "/BaiduNetdisk.app/Contents/"))
            }
        }
        targets([
            "Caches/com.microsoft.Word",
            "Containers/com.microsoft.Word/Data/Library/Caches/*",
            "Containers/com.microsoft.Word/Data/tmp/*",
            "Containers/com.microsoft.Word/Data/Library/Logs/*",
            "Caches/com.microsoft.Excel",
            "Containers/com.microsoft.Excel/Data/Library/Caches/*",
            "Containers/com.microsoft.Excel/Data/tmp/*",
            "Containers/com.microsoft.Excel/Data/Library/Logs/*",
            "Caches/com.microsoft.Powerpoint",
            "Caches/com.microsoft.Outlook/*",
            "Caches/com.apple.iWork.*",
            "Caches/com.kingsoft.wpsoffice.mac",
            "Caches/org.mozilla.thunderbird/*",
            "Caches/com.apple.mail/*",
        ])
    }

    private func busy(_ command: String, _ label: String? = nil, marker: String = "") -> String? {
        if context.isProcessRunning(exactCommand: command) || (!marker.isEmpty && context.isProcessRunning(substring: marker)) {
            return label ?? command
        }
        return nil
    }

    func browsers() {
        guard directory(library) else { return }
        let support = library + "/Application Support/"
        let chrome = busy("Google Chrome", "Chrome", marker: "/Google Chrome.app/") ?? busy("Google Chrome Helper", "Chrome")
        let brave = busy("Brave Browser", "Brave")
        let edge = busy("Microsoft Edge", "Edge")
        targets(["Caches/com.apple.Safari/*"])
        targets(["Caches/Google/Chrome/*"], busy: chrome)
        targets([
            "Application Support/Google/Chrome/*/Application Cache/*",
            "Application Support/Google/Chrome/*/Code Cache/*",
            "Application Support/Google/Chrome/*/GPUCache/*",
            "Application Support/Google/Chrome/*/DawnCache/*",
            "Application Support/Google/Chrome/*/GrShaderCache/*",
            "Application Support/Google/Chrome/*/GraphiteDawnCache/*",
            "Application Support/Google/Chrome/component_crx_cache/*",
            "Application Support/Google/Chrome/ShaderCache/*",
            "Application Support/Google/Chrome/GrShaderCache/*",
            "Application Support/Google/Chrome/GraphiteDawnCache/*",
            "Application Support/Google/Chrome/Crashpad/completed/*",
            "Application Support/Google/Chrome/OptGuideOnDeviceModel/*",
            "Application Support/Google/Chrome/OptGuideOnDeviceClassifierModel/*",
            "Application Support/Google/Chrome/optimization_guide_model_store/*",
        ], busy: chrome)
        targets(["Application Support/Google/GoogleUpdater/crx_cache/*", "Application Support/Google/GoogleUpdater/*.old"])
        targets(["Caches/Chromium/*"], busy: busy("Chromium"))
        targets(["Caches/com.microsoft.edgemac/*"], busy: edge)
        let ardia = busy("Ardia", marker: "/Ardia.app/")
        for profile in ["Default", "Profile *"] {
            targets(["Cache", "Code Cache"].map { "Caches/com.ardia.browser/Chromium/" + profile + "/" + $0 + "/*" }, busy: ardia)
            targets(["GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"].map {
                "Application Support/com.ardia.browser/Chromium/" + profile + "/" + $0 + "/*"
            }, busy: ardia)
        }
        targets(["GraphiteDawnCache", "component_crx_cache", "extensions_crx_cache"].map {
            "Application Support/com.ardia.browser/Chromium/" + $0 + "/*"
        }, busy: ardia)
        if directory(support + "Arc") {
            targets([
                "Application Support/Arc/User Data/Crashpad/completed/*",
                "Caches/company.thebrowser.Browser/*",
                "Application Support/Arc/*/Code Cache/*",
                "Application Support/Arc/*/GPUCache/*",
                "Application Support/Arc/*/DawnCache/*",
                "Application Support/Arc/*/GrShaderCache/*",
                "Application Support/Arc/*/GraphiteDawnCache/*",
                "Application Support/Arc/ShaderCache/*",
                "Application Support/Arc/GrShaderCache/*",
                "Application Support/Arc/GraphiteDawnCache/*",
                "Application Support/Arc/Crashpad/completed/*",
                "Application Support/Arc/User Data/*/Code Cache/*",
                "Application Support/Arc/User Data/*/GPUCache/*",
                "Application Support/Arc/User Data/*/DawnCache/*",
                "Application Support/Arc/User Data/*/GrShaderCache/*",
                "Application Support/Arc/User Data/*/GraphiteDawnCache/*",
                "Application Support/Arc/User Data/ShaderCache/*",
                "Application Support/Arc/User Data/GrShaderCache/*",
                "Application Support/Arc/User Data/GraphiteDawnCache/*",
                "Application Support/Arc/User Data/component_crx_cache/*",
                "Application Support/Arc/User Data/extensions_crx_cache/*",
            ], busy: busy("Arc"))
        }
        targets(["Caches/company.thebrowser.dia/*"], busy: busy("Dia"))
        if directory(support + "Dia") {
            targets([
                "Caches/Dia/User Data/*/Cache/*",
                "Caches/Dia/User Data/*/Code Cache/*",
                "Application Support/Dia/User Data/GraphiteDawnCache/*",
                "Application Support/Dia/User Data/GPUPersistentCache/*",
            ], busy: busy("Dia"))
        }
        if directory(support + "BraveSoftware") {
            targets([
                "Caches/BraveSoftware/Brave-Browser/*",
                "Application Support/BraveSoftware/Brave-Browser/*/Application Cache/*",
                "Application Support/BraveSoftware/Brave-Browser/*/Code Cache/*",
                "Application Support/BraveSoftware/Brave-Browser/*/GPUCache/*",
                "Application Support/BraveSoftware/Brave-Browser/*/DawnCache/*",
                "Application Support/BraveSoftware/Brave-Browser/*/GrShaderCache/*",
                "Application Support/BraveSoftware/Brave-Browser/*/GraphiteDawnCache/*",
                "Application Support/BraveSoftware/Brave-Browser/component_crx_cache/*",
                "Application Support/BraveSoftware/Brave-Browser/ShaderCache/*",
                "Application Support/BraveSoftware/Brave-Browser/GrShaderCache/*",
                "Application Support/BraveSoftware/Brave-Browser/GraphiteDawnCache/*",
                "Application Support/BraveSoftware/Brave-Browser/Crashpad/completed/*",
            ], busy: brave)
        }
        if directory(support + "net.imput.helium") {
            targets([
                "Caches/net.imput.helium/*",
                "Application Support/net.imput.helium/*/GPUCache/*",
                "Application Support/net.imput.helium/component_crx_cache/*",
                "Application Support/net.imput.helium/extensions_crx_cache/*",
                "Application Support/net.imput.helium/GrShaderCache/*",
                "Application Support/net.imput.helium/GraphiteDawnCache/*",
                "Application Support/net.imput.helium/ShaderCache/*",
                "Application Support/net.imput.helium/*/Application Cache/*",
            ])
        }
        if directory(support + "Yandex") {
            targets([
                "Caches/Yandex/YandexBrowser/*",
                "Application Support/Yandex/YandexBrowser/ShaderCache/*",
                "Application Support/Yandex/YandexBrowser/GrShaderCache/*",
                "Application Support/Yandex/YandexBrowser/GraphiteDawnCache/*",
                "Application Support/Yandex/YandexBrowser/*/GPUCache/*",
            ])
        }
        targets([
            "Caches/Firefox/*",
            "Application Support/Firefox/Profiles/*/cache2/*",
        ], busy: busy("Firefox"))
        targets(["Caches/com.operasoftware.Opera/*"])
        if directory(support + "Vivaldi") {
            targets([
                "Caches/com.vivaldi.Vivaldi/*",
                "Application Support/Vivaldi/*/Code Cache/*",
                "Application Support/Vivaldi/*/GPUCache/*",
                "Application Support/Vivaldi/*/DawnCache/*",
                "Application Support/Vivaldi/*/GrShaderCache/*",
                "Application Support/Vivaldi/*/GraphiteDawnCache/*",
                "Application Support/Vivaldi/ShaderCache/*",
                "Application Support/Vivaldi/GrShaderCache/*",
                "Application Support/Vivaldi/GraphiteDawnCache/*",
                "Application Support/Vivaldi/Crashpad/completed/*",
            ], busy: busy("Vivaldi"))
        }
        targets([
            "Caches/Comet/*",
            "Caches/com.kagi.kagimacOS/*",
            "Caches/zen/*",
        ])
        if directory(support + "QQBrowser3") {
            targets([
                "Caches/com.tencent.QQBrowser3/*",
                "Application Support/QQBrowser3/*/Code Cache/*",
                "Application Support/QQBrowser3/*/GPUCache/*",
                "Application Support/QQBrowser3/ShaderCache/*",
                "Application Support/QQBrowser3/GrShaderCache/*",
                "Application Support/QQBrowser3/GraphiteDawnCache/*",
                "Application Support/QQBrowser3/component_crx_cache/*",
                "Application Support/QQBrowser3/Crashpad/completed/*",
            ], busy: busy("QQBrowser3", "QQ Browser"))
        }
        targets([
            "Caches/BrowserOS/*/Cache/*",
            "Caches/BrowserOS/*/Code Cache/*",
            "Application Support/BrowserOS/*/GPUCache/*",
            "Application Support/BrowserOS/*/DawnGraphiteCache/*",
            "Application Support/BrowserOS/*/DawnWebGPUCache/*",
            "Application Support/BrowserOS/ShaderCache/*",
            "Application Support/BrowserOS/GrShaderCache/*",
            "Application Support/BrowserOS/GraphiteDawnCache/*",
            "Application Support/BrowserOS/GPUPersistentCache/*",
            "Application Support/BrowserOS/component_crx_cache/*",
            "Application Support/BrowserOS/Crashpad/completed/*",
        ], busy: busy("BrowserOS", marker: "/BrowserOS.app/") ?? busy("BrowserOS Helper", "BrowserOS"))
        for root in ["Google/Chrome", "Arc", "Arc/User Data", "Dia/User Data", "BraveSoftware/Brave-Browser", "Vivaldi"] {
            serviceWorkers(root)
        }
        if chrome == nil { versions("Google Chrome") }
        if brave == nil { versions("Brave Browser") }
        if edge == nil {
            versions("Microsoft Edge")
            edgeUpdater()
        }
    }

    private func versions(_ name: String) {
        for base in ["/Applications", context.home + "/Applications"] {
            let path = base + "/" + name + ".app/Contents/Frameworks/" + name + " Framework.framework/Versions"
            guard access(path, W_OK) == 0,
                  let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path + "/Current") else { continue }
            let versions = entries(path).filter { $0.isDirectory && !$0.isSymlink && $0.name != "Current" }
            guard let current = versions.first(where: { $0.name == (link as NSString).lastPathComponent }),
                  let latest = versions.max(by: { $0.mtimeSec < $1.mtimeSec }) else { continue }
            for item in versions where item.name != current.name {
                if latest.mtimeSec > current.mtimeSec && item.name == latest.name { continue }
                add(item.path)
            }
        }
    }

    private func edgeUpdater() {
        let root = library + "/Application Support/Microsoft/EdgeUpdater/apps/msedge-stable"
        let payloads = entries(root).filter { $0.isDirectory && !$0.isSymlink }
        guard !payloads.isEmpty, access(root, W_OK) == 0 else { return }
        var installed: String?
        for base in ["/Applications", context.home + "/Applications"] {
            let url = URL(fileURLWithPath: base + "/Microsoft Edge.app/Contents/Info.plist")
            if let data = try? Data(contentsOf: url),
               let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty {
                installed = version
                break
            }
        }
        func older(_ a: String, _ b: String) -> Bool { a.compare(b, options: .numeric) == .orderedAscending }
        guard let threshold = installed ?? payloads.map(\.name).max(by: older) else { return }
        for item in payloads where older(item.name, threshold) { add(item.path) }
    }

    private func serviceWorkers(_ relative: String) {
        let support = library + "/Application Support"
        let root = support + "/" + relative
        guard directory(root) else { return }
        for profile in entries(root) where profile.isDirectory {
            let storage = profile.path + "/Service Worker/CacheStorage"
            guard directory(storage), physical(storage) == storage else { continue }
            var path = support
            var held = false
            for component in storage.dropFirst(support.count).split(separator: "/").prefix(3) {
                path += "/" + component
                if context.isSingletonRootInUse(path) { held = true; break }
            }
            if held { continue }
            for origin in entries(storage, hidden: true) where origin.isDirectory {
                let index = origin.path + "/index.txt"
                var s = stat()
                if lstat(index, &s) == 0 && s.st_mode & S_IFMT == S_IFREG {
                    guard let data = try? Data(contentsOf: URL(fileURLWithPath: index)) else { continue }
                    let text = String(decoding: data, as: UTF8.self)
                    let urls = text.matches(of: /https?:\/\/[A-Za-z0-9.-]+/)
                    if urls.contains(where: { match in
                        CleanScanContext.protectedWorkerDomains.contains { match.output.contains($0) }
                    }) { continue }
                }
                for cache in entries(origin.path, hidden: true) where cache.isDirectory {
                    if let domain = cache.name.firstMatch(of: /[a-zA-Z0-9][-a-zA-Z0-9]*\.[a-zA-Z]{2,}/),
                       CleanScanContext.protectedWorkerDomains.contains(where: { domain.output.contains($0) }) { continue }
                    add(cache.path)
                }
            }
        }
    }

    private func wallpaper() {
        let root = library + "/Containers/com.apple.wallpaper.agent/Data/Library/Caches/com.apple.wallpaper.caches"
        guard let home = physical(context.home), physical(root) == home + root.dropFirst(context.home.count) else { return }
        let prefix = "extension-com.apple.wallpaper.extension."
        var remaining = 50
        for folder in entries(root) where folder.isDirectory && folder.name.hasPrefix(prefix) {
            let suffix = folder.name.dropFirst(prefix.count)
            guard !suffix.contains(".."), suffix.wholeMatch(of: /[a-z0-9.]{1,64}/) != nil else { continue }
            let images = entries(folder.path, hidden: true).filter { file in
                var s = stat()
                return file.isRegularFile && file.name.hasSuffix(".bmp") && lstat(file.path, &s) == 0 &&
                    s.st_uid == getuid() && s.st_nlink == 1
            }
            guard images.count <= 20_000 else { continue }
            var newest = [String: (time: Int64, digest: String)]()
            var candidates = [(file: DarwinDirEntry, digest: String)]()
            for file in images {
                guard let m = file.name.wholeMatch(of: /([0-9a-f]{64})-([0-9]{1,6})-([0-9]{1,6})-[0-9]{1,6}-[0-9a-f]{1,32}\.bmp/) else { continue }
                let size = String(m.2) + "x" + String(m.3)
                let digest = String(m.1)
                if file.mtimeSec > (newest[size]?.time ?? Int64.min) { newest[size] = (file.mtimeSec, digest) }
                if file.mtimeSec < now - 7 * 86400 { candidates.append((file, digest)) }
            }
            let current = Set(newest.values.map { $0.digest })
            for item in candidates.sorted(by: { $0.file.mtimeSec < $1.file.mtimeSec }) where !current.contains(item.digest) {
                add(item.file.path)
                remaining -= 1
                if remaining == 0 { return }
            }
        }
    }
}
