import Darwin
import Foundation

/// Read-only uninstall preview. Execution still revalidates the live installation.
public struct UninstallRemnantScanner: Sendable {
    private let home: String
    private let system: String

    public init(home: String = NSHomeDirectory(), engineDirectory: URL? = nil) {
        self.home = home
        system = ""
    }

    // Redirect all machine-wide roots for isolated fixtures.
    init(home: String, systemRoot: String) {
        self.home = home
        system = systemRoot
    }

    public func scan(app: JingAppInfo, installedApps: [JingAppInfo], inTrash: Bool = false) async throws -> MolePlan {
        try Task.checkCancellation()
        let target = try Discovery(home: home, system: system, app: app, installed: installedApps)
        let blocked = target.blockReason
        let remnants = blocked == nil ? FastDiskKit.withNoDatalessMaterialization { target.discover() } : []
        let stamps = [target.stamp] + remnants.compactMap { FileStamp($0) }
        var cachedKB: Int64?
        if blocked == nil, !target.steam,
           let stamp = AppListStamp(path: app.path, bundleID: target.id, isPlayCoverRootPlist: target.play) {
            cachedKB = await AppListCacheStore.shared.sizeKB(for: stamp)
        }
        var sizes = blocked == nil ? await FastDiskKit.batchPhysicalSizeKB(
            paths: target.sizingPaths(stamps).filter { cachedKB == nil || $0 != app.path },
            perPathTimeoutSeconds: 2.5
        ) : [:]
        if let cachedKB { sizes[app.path] = cachedKB }
        try Task.checkCancellation()
        guard FileStamp(app.path) == target.stamp, FileStamp(target.infoPath) == target.infoStamp else {
            throw PlanError.failed(65)
        }
        let status = blocked ?? target.status
        var ledger = Data()
        for stamp in stamps {
            let path = stamp.path
            let (section, policy, reason) = path == app.path
                ? ("app", blocked == nil ? "recommended" : "blocked", status)
                : target.classify(path)
            guard FileStamp(path) == stamp else { throw PlanError.failed(65) }
            for field in [section, path, target.id, policy, reason, sizes[path].map { String($0) } ?? "unknown"] {
                ledger.append(contentsOf: field.utf8)
                ledger.append(0)
            }
        }
        return try MolePlan.parseUninstall(ledger)
    }
}

private func parentPath(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
private func basenameOf(_ path: String) -> String { (path as NSString).lastPathComponent }
private func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
private func childrenOf(_ path: String) -> [DarwinDirEntry] { DarwinRootListingCache.shared.structuralEntries(in: path) }
private func attributes(_ path: String) -> stat? {
    var s = stat()
    return lstat(path, &s) == 0 ? s : nil
}
private func hasType(_ path: String, _ type: mode_t) -> Bool {
    guard let s = attributes(path) else { return false }
    return s.st_mode & S_IFMT == type
}
private func dictionary(_ path: String, json: Bool = false) -> [String: Any] {
    guard hasType(path, S_IFREG), let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return [:] }
    let value: Any? = json ? (try? JSONSerialization.jsonObject(with: data))
        : (try? PropertyListSerialization.propertyList(from: data, format: nil))
    return value as? [String: Any] ?? [:]
}
private func matchesPattern(_ string: String, _ pattern: String) -> Bool {
    string.range(of: pattern, options: .regularExpression) != nil
}
private func validPath(_ path: String) -> Bool {
    path.hasPrefix("/") && !path.contains("|") && path.rangeOfCharacter(from: .controlCharacters) == nil &&
        !path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
}
private func underRoot(_ path: String, _ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }
private func variants(_ name: String) -> [String] {
    [" ", "", "-", "_"].map { name.replacingOccurrences(of: " ", with: $0) }
}
private func family(_ name: String, numbers: Bool = true) -> String {
    let channels = "Nightly|Beta|Alpha|Dev|Canary|Preview|Insider|Edge|Stable|Release|RC|LTS|Developer Edition|Technology Preview"
    return name.replacingOccurrences(of: #"\s+(?:"# + channels + (numbers ? "|[0-9]+" : "") + ")$",
                                    with: "", options: .regularExpression)
}
private func ideaSelector(_ info: [String: Any]) -> String? {
    guard let jvm = info["JVMOptions"] as? [String: Any], let props = jvm["Properties"] as? [String: Any],
          let value = props["idea.paths.selector"] as? String,
          matchesPattern(value, #"^[A-Za-z][A-Za-z0-9]*[0-9]{4}\.[0-9]+(\.[0-9]+)?\z"#) else { return nil }
    return value
}

// The UI creates a new scanner per click. Keep one short-lived snapshot per
// index, checking the directories and receipts used to build it before reuse.
private struct IndexInputs {
    struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let seconds, nanos: Int
        init?(_ path: String) {
            guard let info = attributes(path) else { return nil }
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    var stamps = [(String, Stamp?)]()
    mutating func children(_ path: String) -> [DarwinDirEntry] {
        stamps.append((path, Stamp(path)))
        return childrenOf(path)
    }
    var current: Bool { stamps.allSatisfy { Stamp($0.0) == $0.1 } }
}

private final class DetailIndex<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: (key: String, expiry: TimeInterval, inputs: IndexInputs, value: Value)?

    func read(_ key: String, build: (inout IndexInputs) -> Value) -> Value {
        if let cached = lock.withLock({ snapshot }), cached.key == key,
           cached.expiry > ProcessInfo.processInfo.systemUptime, cached.inputs.current {
            return cached.value
        }
        var inputs = IndexInputs()
        let value = build(&inputs)
        if !Task.isCancelled {
            lock.withLock { snapshot = (key, ProcessInfo.processInfo.systemUptime + 15, inputs, value) }
        }
        return value
    }
}

private final class Discovery {
    let home, system, path, name, id, infoPath, executable: String
    let stamp, infoStamp: FileStamp
    let play, sibling, admin, brew, steam: Bool
    let selector, shortName: String?
    let familyLeaves: Set<String>
    let blockReason: String?
    var library: String { home + "/Library" }
    var support: String { library + "/Application Support" }
    var machine: String { system + "/Library" }
    var compact: String { variants(name)[1] }
    var candidates = Set<String>()
    var darwinCache: String?
    lazy var embedded = embeddedIDs()
    static let dns = #"^[A-Za-z0-9][-A-Za-z0-9]*(\.[A-Za-z0-9][-A-Za-z0-9]*)+\z"#
    var dns: Bool { matchesPattern(id, Self.dns) }

    init(home: String, system: String, app: JingAppInfo, installed: [JingAppInfo]) throws {
        let path = app.path, parent = parentPath(path)
        let name = String(basenameOf(path).dropLast(4))
        var directory: ObjCBool = false
        guard validPath(path), path.lowercased().hasSuffix(".app"), !name.isEmpty, name != ".", name != "..",
              FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
              let stamp = FileStamp(path) else { throw PlanError.failed(64) }
        let playRoot = home + "/Library/Containers/io.playcover.PlayCover/Applications"
        let play = parent == playRoot && hasType(path, S_IFDIR) && attributes(path + "/Contents") == nil
        let infoPath = path + (play ? "/Info.plist" : "/Contents/Info.plist")
        guard let infoStamp = FileStamp(infoPath) else { throw PlanError.failed(65) }
        let info = dictionary(infoPath)
        let id = info["CFBundleIdentifier"] as? String ?? ""
        let roots = [system + "/Applications", home + "/Applications", system + "/Library/Input Methods",
                     home + "/Library/Input Methods", playRoot]
        let background = ["1", "YES", "yes", "TRUE", "true"].contains(String(describing: info["LSBackgroundOnly"] ?? ""))
        let volume = matchesPattern(String(parent.dropFirst(system.count)), #"^/Volumes/[^/]+/Applications$"#)
        guard !Self.protectedID(id), !(background && !roots.contains(parent) && !volume) else { throw PlanError.failed(77) }
        guard matchesPattern(id, #"^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+\z"#) else { throw PlanError.failed(65) }
        self.home = home
        self.system = system
        self.path = path
        self.name = name
        self.id = id
        self.play = play
        self.infoPath = infoPath
        self.stamp = stamp
        self.infoStamp = infoStamp
        shortName = info["CFBundleName"] as? String
        let exec = info["CFBundleExecutable"] as? String ?? ""
        executable = exec
        let lower = id.lowercased()
        let selector = lower.hasPrefix("com.jetbrains.") ? ideaSelector(info) : nil
        self.selector = selector
        let base = family(name)
        var shared = false, sameFamily = false
        for other in installed where other.path != path {
            let oid = other.bundleID.lowercased()
            let stem = family(String(basenameOf(other.path).dropLast(4)))
            if stem == base { sameFamily = true }
            if lower == oid || lower.hasPrefix(oid + ".") || oid.hasPrefix(lower + ".") ||
                (base.count >= 2 && base.lowercased() == stem.lowercased()) { shared = true }
            if let selector, oid.hasPrefix("com.jetbrains.") {
                let otherSelector = ideaSelector(dictionary(other.path + "/Contents/Info.plist"))
                if otherSelector == nil || otherSelector == selector { shared = true }
            }
        }
        familyLeaves = sameFamily ? Set(variants(base.lowercased())) : []
        sibling = shared
        let officialNames = [
            name,
            app.name,
            info["CFBundleName"] as? String ?? "",
            info["CFBundleDisplayName"] as? String ?? ""
        ].map { $0.lowercased() }.filter { !$0.isEmpty }
        let official = Self.prefixes.contains { lower.hasPrefix($0) } ||
            Self.fragments.contains { fragment in officialNames.contains { $0.contains(fragment) } }
        let admin = access(parent, W_OK) != 0
        self.admin = admin
        let brew = !official && Self.singleCask(app, system: system)
        self.brew = brew
        steam = app.size == "N/A (Steam-managed)" || Self.steamLauncher(path, executable: exec.isEmpty ? name : exec)
        let manual = path.hasPrefix(system + "/System/") || (admin && !brew && Self.mutableAncestor(parent))
        blockReason = official ? "officialUninstaller" : manual ? "manualRemoval" : nil
    }

    var status: String {
        if system.isEmpty && ProcessSnapshot.capture().isAppRunning(appPath: path, executableName: executable,
                                                                     bundleID: id) { return "running" }
        if brew { return "homebrew" }
        if admin { return "adminRequired" }
        return sibling ? "sharedDataKept" : "immediate"
    }

    static func mutableAncestor(_ parent: String) -> Bool {
        var current = parent
        while true {
            guard let s = attributes(current), s.st_mode & S_IFMT == S_IFDIR, s.st_uid == 0,
                  s.st_mode & 0o022 == 0, getuid() == 0 || access(current, W_OK) != 0 else { return true }
            if current == "/" { return false }
            current = parentPath(current)
        }
    }

    func sizingPaths(_ stamps: [FileStamp]) -> [String] {
        let fda = !system.isEmpty || ["Safari/LocalStorage", "Mail/V10", "Messages/chat.db"].contains { relative in
            let fd = open(library + "/" + relative, O_RDONLY | O_NONBLOCK)
            guard fd >= 0 else { return false }
            close(fd)
            return true
        }
        return stamps.map(\.path).filter { item in
            if item == path && steam { return false }
            return fda || !(item.hasPrefix(library + "/Containers/") || item.hasPrefix(library + "/Group Containers/"))
        }
    }
}


// Snapshot of app_protection_data.sh. Keep in sync with Vendor/Mole/REVISION.
private extension Discovery {
    static let critical = [
        "com.apple.finder", "com.apple.dock", "com.apple.Safari",
        "com.apple.mail", "com.apple.systempreferences", "com.apple.SystemSettings",
        "com.apple.Settings*", "com.apple.controlcenter*", "com.apple.Spotlight",
        "com.apple.notificationcenterui", "com.apple.loginwindow", "com.apple.Preview",
        "com.apple.TextEdit", "com.apple.Notes", "com.apple.reminders",
        "com.apple.iCal", "com.apple.AddressBook", "com.apple.Photos",
        "com.apple.AppStore", "com.apple.calculator", "com.apple.Dictionary",
        "com.apple.ScreenSharing", "com.apple.ActivityMonitor", "com.apple.Console",
        "com.apple.DiskUtility", "com.apple.KeychainAccess", "com.apple.DigitalColorMeter",
        "com.apple.grapher", "com.apple.Terminal", "com.apple.ScriptEditor2",
        "com.apple.VoiceOverUtility", "com.apple.BluetoothFileExchange", "com.apple.print.PrinterProxy",
        "com.apple.systempreferences*", "com.apple.SystemProfiler", "com.apple.FontBook",
        "com.apple.ColorSyncUtility", "com.apple.audio.AudioMIDISetup", "com.apple.DirectoryUtility",
        "com.apple.NetworkUtility", "com.apple.exposelauncher", "com.apple.MigrateAssistant",
        "com.apple.RAIDUtility", "com.apple.BootCampAssistant", "com.apple.apps.launcher",
        "com.apple.backup.launcher", "com.apple.bootcampassistant", "com.apple.Chess",
        "com.apple.clock", "com.apple.FaceTime", "com.apple.findmy",
        "com.apple.freeform", "com.apple.games", "com.apple.GenerativePlaygroundApp",
        "com.apple.helpviewer", "com.apple.Home", "com.apple.Image_Capture",
        "com.apple.journal", "com.apple.Magnifier", "com.apple.Maps",
        "com.apple.mobilephone", "com.apple.MobileSMS", "com.apple.news",
        "com.apple.Passwords", "com.apple.PhotoBooth", "com.apple.printcenter",
        "com.apple.QuickTimePlayerX", "com.apple.ScreenContinuity", "com.apple.screenshot.launcher",
        "com.apple.shortcuts", "com.apple.siri.launcher", "com.apple.Stickies",
        "com.apple.stocks", "com.apple.TV", "com.apple.VoiceMemos",
        "com.apple.weather", "com.apple.SecurityAgent", "com.apple.CoreServices*",
        "com.apple.SystemUIServer", "com.apple.backgroundtaskmanagement*", "com.apple.loginitems*",
        "com.apple.sharedfilelist*", "com.apple.sfl*", "com.apple.coreservices*",
        "com.apple.metadata*", "com.apple.MobileSoftwareUpdate*", "com.apple.SoftwareUpdate*",
        "com.apple.installer*", "com.apple.frameworks*", "com.apple.security*",
        "com.apple.keychain*", "com.apple.trustd*", "com.apple.securityd*",
        "com.apple.cloudd*", "com.apple.iCloud*", "com.apple.WiFi*",
        "com.apple.airport*", "com.apple.Bluetooth*", "com.apple.inputmethod.*",
        "com.apple.inputsource*", "com.apple.TextInput*", "com.apple.CharacterPicker*",
        "com.apple.PressAndHold*", "loginwindow", "dock",
        "systempreferences", "finder", "safari",
        "backgroundtaskmanagementagent", "keychain*", "security*",
        "bluetooth*", "wifi*", "network*",
        "tcc", "notification*", "accessibility*",
        "universalaccess*", "HIToolbox*", "textinput*",
        "TextInput*", "keyboard*", "Keyboard*",
        "inputsource*", "InputSource*", "keylayout*",
        "KeyLayout*", "GlobalPreferences", ".GlobalPreferences",
    ]
    static let allowed = [
        "com.apple.dt.*", "com.apple.FinalCut*", "com.apple.Motion",
        "com.apple.Compressor", "com.apple.logic*", "com.apple.garageband*",
        "com.apple.iMovie", "com.apple.iWork.*", "com.apple.MainStage*",
        "com.apple.server.*", "com.apple.Playgrounds",
    ]
    static let endpoint = [
        "com.crowdstrike.", "com.sentinelone.", "com.sentinel-labs.",
        "com.eset.", "com.jamf.", "com.jamfsoftware.",
        "com.paloaltonetworks.", "com.cisco.anyconnect", "com.cisco.secureclient",
        "com.alibaba.security.",
    ]
    static let prefixes = [
        "com.eset.", "com.jamf.", "com.jamfsoftware.",
        "com.crowdstrike.", "com.sentinelone.", "com.sentinel-labs.",
        "com.paloaltonetworks.", "com.cisco.anyconnect", "com.cisco.secureclient",
        "com.alibaba.security.", "com.adobe.gcclient", "gocart.",
        "com.avast.aafm", "com.avast.avast", "com.avast.hub",
        "com.avg.hub", "com.malwarebytes.mbam", "com.teamviewer.",
        "com.bitdefender.antivirusformac", "com.bitdefender.vpn", "com.intego.virusbarrier.",
        "com.intego.virusbarrier-", "com.intego.app.netbarrier", "com.kaspersky.kav",
        "com.symantec.nfm", "com.trendmicro.tmsm", "com.trendmicro.icore",
    ]
    static let fragments = [
        "eset management agent", "eset remote administrator agent", "eset endpoint security",
        "eset endpoint antivirus", "jamf connect", "jamf protect",
        "jamf self service", "crowdstrike", "falcon",
        "sentinelone", "sentinel agent", "globalprotect",
        "cisco secure client", "cisco anyconnect", "adobe genuine service",
        "avgantivirus", "avg antivirus",
    ]
    static let commonWords = [
        "Music", "Notes", "Photos",
        "Finder", "Safari", "Preview",
        "Calendar", "Contacts", "Messages",
        "Reminders", "Clock", "Weather",
        "Stocks", "Books", "News",
        "Podcasts", "Voice", "Files",
        "Store", "System", "Helper",
        "Agent", "Daemon", "Service",
        "Update", "Sync", "Backup",
        "Cloud", "Manager", "Monitor",
        "Server", "Client", "Worker",
        "Runner", "Launcher", "Driver",
        "Plugin", "Extension", "Widget",
        "Utility",
    ]
    static let common = Set(commonWords.map { $0.lowercased() })
    static let protectedGlobs = [
        "*systemsettings*", "*systempreferences*", "*controlcenter*",
        "*com.apple.settings*", "*com.apple.notes*", "*com.apple.systempreferences.cache*",
        "*com.apple.settings.cache*", "*com.apple.controlcenter.cache*", "*com.apple.finder.cache*",
        "*com.apple.dock.cache*", "*/library/containers/com.apple.settings*", "*/library/containers/com.apple.systemsettings*",
        "*/library/containers/com.apple.controlcenter*", "*/library/group containers/com.apple.systempreferences*", "*/library/group containers/com.apple.settings*",
        "*/library/group containers/*dev.orbstack", "*/library/group containers/*dev.orbstack/*", "*/.orbstack",
        "*/.orbstack/*", "*/com.apple.sharedfilelist/*com.apple.settings*", "*/com.apple.sharedfilelist/*com.apple.systemsettings*",
        "*/com.apple.sharedfilelist/*systempreferences*", "*com.apple.systemsettings*", "*com.apple.controlcenter*",
        "*com.apple.finder*", "*com.apple.dock*", "*/library/containers/com.apple.mediaanalysisd",
        "*/library/containers/com.apple.mediaanalysisd/*", "*com.apple.visualintelligence*", "*/library/caches/sirientitycache",
        "*/library/caches/sirientitycache/*", "*/library/suggestions", "*/library/suggestions/*",
        "*/library/preferences/com.apple.dock.plist", "*/library/preferences/com.apple.finder.plist", "*/library/logs/mole",
        "*/library/logs/mole/*", "*/library/application support/codex/crashpad/pending/*/*", "*/library/application support/codex",
        "*/library/application support/codex/*", "*/library/logs/com.openai.codex", "*/library/logs/com.openai.codex/*",
        "*/.codex/sessions", "*/.codex/sessions/*", "*/.codex/auth.json",
        "*/.codex/history.jsonl", "*/.codex/state_*.sqlite", "*/.codex/logs_*.sqlite",
        "*/.codex/session_index.jsonl", "*/.codex/cache/session_index.jsonl", "*/.codex/cache/codex_app_directory",
        "*/.codex/cache/codex_app_directory/*", "*/.claude/projects", "*/.claude/projects/*",
        "*/.claude/file-history", "*/.claude/file-history/*", "*/.claude/history.jsonl",
        "*/.claude/plans", "*/.claude/plans/*", "*/.claude/tasks",
        "*/.claude/tasks/*", "*/.claude/plugins", "*/.claude/plugins/*",
        "*/.claude/skills", "*/.claude/skills/*", "*/.claude/backups",
        "*/.claude/backups/*", "*/.claude/paste-cache", "*/.claude/paste-cache/*",
        "*/.codex/archived_sessions", "*/.codex/archived_sessions/*", "*/.codex/sqlite",
        "*/.codex/sqlite/*", "*/.codex/memories", "*/.codex/memories/*",
        "*/.codex/attachments", "*/.codex/attachments/*", "*/.codex/generated_images",
        "*/.codex/generated_images/*", "*/.codex/computer-use", "*/.codex/computer-use/*",
        "*/.codex/plugins", "*/.codex/plugins/*", "*/.grok/sessions",
        "*/.grok/sessions/*", "*/.gemini/antigravity", "*/.gemini/antigravity/*",
        "*/.gemini/tmp", "*/.gemini/tmp/*", "*/byhost/com.apple.bluetooth.*",
        "*/byhost/com.apple.wifi.*", "*/library/preferences/com.apple.networkextension*.plist", "*/library/mobile documents*",
        "*/mobile documents*", "*/library/accounts", "*/library/accounts/*",
        "*/library/keychains", "*/library/keychains/*", "*/library/mail",
        "*/library/mail/*", "*/library/calendars", "*/library/calendars/*",
        "*/library/contacts", "*/library/contacts/*", "/library/audio/plug-ins/components",
        "/library/audio/plug-ins/components/*", "/library/audio/plug-ins/vst", "/library/audio/plug-ins/vst/*",
        "/library/audio/plug-ins/vst3", "/library/audio/plug-ins/vst3/*", "/library/application support/izotope",
        "/library/application support/izotope/*", "*/library/application support/izotope", "*/library/application support/izotope/*",
        "/library/application support/lasersoft imaging", "/library/application support/lasersoft imaging/*", "*/library/preferences/com.native-instruments*",
        "*/library/preferences/com.avid.mediacomposer*.plist", "*/library/preferences/com.fabfilter.*.[0-9].plist", "*/library/preferences/com.fabfilter.*.[0-9][0-9].plist",
        "*/library/preferences/com.paceap.*.plist", "*/library/caches/ms-playwright-mcp", "*/library/caches/ms-playwright-mcp/*",
        "*/library/caches/ms-playwright*", "*/library/caches/camoufox", "*/library/caches/camoufox/*",
        "*/library/caches/cypress", "*/library/caches/cypress/*", "*/.cache/puppeteer",
        "*/.cache/puppeteer/*", "*/library/caches/coursier", "*/library/caches/coursier/*",
        "*/library/caches/cua-driver", "*/library/caches/cua-driver/*", "*/library/caches/org.zellij-contributors.zellij",
        "*/library/caches/org.zellij-contributors.zellij/*", "*/library/caches/docker-secrets-engine", "*/library/caches/docker-secrets-engine/*",
        "*/library/caches/app.cotypist.cotypist", "*/library/caches/app.cotypist.cotypist/*", "*/library/caches/com.displaylink.displaylinkuseragent",
        "*/library/caches/com.displaylink.displaylinkuseragent/*", "*/library/caches/com.lasersoft-imaging.silverfast9", "*/library/caches/com.lasersoft-imaging.silverfast9/*",
        "*/library/caches/com.lasersoft-imaging.silverfast-9-installer", "*/library/caches/com.lasersoft-imaging.silverfast-9-installer/*", "*/library/caches/adobe *",
        "*/library/caches/* adobe*", "*/library/caches/com.apple.containermanagerd", "*/library/caches/com.apple.containermanagerd/*",
        "*/library/caches/com.apple.homed", "*/library/caches/com.apple.homed/*", "*/library/caches/com.apple.ap.adprivacyd",
        "*/library/caches/com.apple.ap.adprivacyd/*", "*/library/caches/familycircle", "*/library/caches/familycircle/*",
        "*/library/caches/com.apple.homekit", "*/library/caches/com.apple.homekit/*", "*/library/caches/com.apple.workflowkit.backgroundshortcutrunner.shortcutssandboxcache",
        "*/library/caches/com.apple.workflowkit.backgroundshortcutrunner.shortcutssandboxcache/*", "*/library/caches/com.apple.siriactionsd.shortcutssandboxcache", "*/library/caches/com.apple.siriactionsd.shortcutssandboxcache/*",
        "*/library/caches/gippseudonymousid", "*/library/caches/gippseudonymousid/*", "*/library/caches/cctclearcutlogger",
        "*/library/caches/cctclearcutlogger/*", "*/library/application support/com.apple.idleassetsd", "*/library/application support/com.apple.idleassetsd/*",
        "*/library/application support/com.apple.wallpaper", "*/library/application support/com.apple.wallpaper/*", "*com.apple.coreaudio*",
        "*com.apple.audio.*", "*coreaudiod*",
    ]
}

private extension Discovery {
    static func protectedID(_ id: String) -> Bool {
        func match(_ pattern: String) -> Bool {
            pattern.hasSuffix("*") ? id.hasPrefix(String(pattern.dropLast())) : id == pattern
        }
        return !allowed.contains(where: match) && critical.contains(where: match)
    }

    func protectedPath(_ item: String) -> Bool {
        let lower = item.lowercased()
        if lower.split(separator: "/").contains(where: { [".ssh", ".gnupg", ".aws", ".orbstack"].contains($0) }) { return true }
        if lower.hasPrefix(home.lowercased() + "/") {
            let relative = String(lower.dropFirst(home.count + 1))
            if [".cache", ".config", ".local", ".local/bin", ".local/lib", ".local/share", ".local/state",
                ".claude", "library/unity", "library/application support/epic"].contains(relative) ||
                underRoot(relative, "library/application support/steam") { return true }
            let leaf = basenameOf(relative)
            if ["", ".config", ".local/share", ".cache"].contains(parentPath(relative)),
               ["claude", "opencode", "codex", "gemini", "kiro"].contains(leaf.hasPrefix(".") ? String(leaf.dropFirst()) : leaf) {
                return true
            }
        }
        if let darwinCache, item.hasPrefix(darwinCache + "/"),
           (Self.endpoint.contains { lower.contains($0) } ||
            ["com.native-instruments", "com.avid.mediacomposer", "com.paceap.eden.iloklicensemanager"].contains {
                basenameOf(lower).hasPrefix($0)
            }) { return true }
        return lower.withCString { p in Self.protectedGlobs.contains { fnmatch($0, p, 0) == 0 } }
    }

    func discover() -> [String] {
        standard()
        userFiles()
        productFiles()
        systemFiles()
        aliases()
        if !sibling {
            diagnostics(library)
            diagnostics(machine)
        }
        let rules = MoleWhitelist.loadRules(home: home)
        let roots = [home, machine, system + "/Users/Shared", system + "/private/var/db/receipts",
                     system + "/Applications"] + [darwinCache].compactMap { $0 }
        let physical = roots.map { canonical($0) }
        var kept = Set<String>()
        for item in candidates.sorted() {
            if Task.isCancelled { break }
            guard validPath(item), !underRoot(item, path), !underRoot(path, item),
                  let index = roots.firstIndex(where: { item.hasPrefix($0 + "/") }),
                  underRoot(canonical(parentPath(item)), physical[index]),
                  !protectedPath(item), !rules.protects(item) else { continue }
            let leaf = basenameOf(item).replacingOccurrences(of: #"\.(plist|savedState)$"#, with: "", options: .regularExpression)
            if familyLeaves.contains(leaf.lowercased()) { continue }
            var ancestor = parentPath(item)
            while ancestor != "/" && !kept.contains(ancestor) { ancestor = parentPath(ancestor) }
            if ancestor == "/" { kept.insert(item) }
        }
        return kept.sorted { lhs, rhs in
            let user = lhs.hasPrefix(home + "/")
            return user == rhs.hasPrefix(home + "/") ? lhs < rhs : user
        }
    }

    func add(_ item: String) {
        guard validPath(item), let stamp = FileStamp(item) else { return }
        // On case-insensitive APFS, multiple case variants (e.g. Moon-Light-updater vs
        // moon-light-updater) stat the same entry; resolve actual on-disk leaf name from
        // the cached parent listing so the same inode is never emitted twice.
        let dir = parentPath(item)
        if let entry = childrenOf(dir).first(where: { "\($0.device):\($0.inode)" == stamp.inode }) {
            let exact = dir == "/" ? "/" + entry.name : dir + "/" + entry.name
            candidates.insert(exact)
            return
        }
        candidates.insert(item)
    }

    func standard() {
        let names = variants(name)
        let plugins = ["Frameworks/.framework", "Internet Plug-Ins/.plugin", "Input Methods/.app",
                       "Audio/Plug-Ins/Components/.component", "Audio/Plug-Ins/VST/.vst",
                       "Audio/Plug-Ins/VST3/.vst3", "Audio/Plug-Ins/Digidesign/.dpm",
                       "QuickLook/.qlgenerator", "PreferencePanes/.prefPane", "Screen Savers/.saver"]
        func named(_ root: String, _ value: String, plain: Bool = true, full: Bool = true) {
            add(root + "/Application Support/" + value)
            if plain { add(root + "/Preferences/" + value) }
            add(root + "/Preferences/" + value + ".plist")
            if full {
                add(root + "/Caches/" + value)
                add(root + "/Logs/" + value)
                if root == library { add(root + "/Saved Application State/" + value + ".savedState") }
            }
        }
        func dotDirs(_ value: String) {
            for root in [".config", ".cache", ".local/share"] { add(home + "/" + root + "/" + value) }
        }
        for root in [library, machine] {
            if name.count >= 2 || root == machine {
                named(root, name)
                let extras = root == machine ? ["Extensions/.kext", "StartupItems/"] :
                    ["Services/.workflow", "Contextual Menu Items/.plugin", "Spotlight/.mdimporter",
                     "ColorPickers/.colorPicker", "Workflows/.workflow", "Address Book Plug-Ins/.bundle",
                     "Accessibility/.bundle", "Mail/Bundles/.mailbundle"]
                for pattern in plugins + extras {
                    let split = pattern.lastIndex(of: "/")!
                    add(root + "/" + String(pattern[...split]) + name + String(pattern[pattern.index(after: split)...]))
                }
            }
            if name.count > 3 && name.contains(" ") {
                named(root, names[1])
                for variant in names.suffix(2) { named(root, variant, full: false) }
                if root == machine {
                    add(root + "/Caches/" + names[2])
                    add(root + "/Caches/" + names[2].lowercased())
                } else {
                    for value in names.dropFirst() { dotDirs(value.lowercased()) }
                }
            }
            if dns || root == machine {
                named(root, id, plain: root == library)
                add(root + "/Input Methods/" + id + ".app")
            }
        }
        if name.count >= 2 {
            dotDirs(name)
            add(home + "/.cache/" + name.lowercased())
        }
        var base = family(name, numbers: false)
        if base == name, family(name) == shortName, !Self.common.contains(family(name).lowercased()) { base = family(name) }
        if base != name && base.count > 2 {
            named(library, base)
            dotDirs(base.lowercased())
        }
        if name.count >= 3 && !name.contains("\\") && !Self.common.contains(name.lowercased()) && name.lowercased() != "electron" {
            for root in ["SentryCrash", "KSCrash"] { add(library + "/Caches/" + root + "/" + name) }
            for form in [names[1], names[2], names[1].lowercased(), names[2].lowercased()] {
                for root in [library, support] { add(root + "/Caches/" + form + "-updater") }
            }
        }
        guard dns, let product = id.split(separator: ".").last.map(String.init) else { return }
        let rest = String(product.dropFirst(compact.count))
        if compact.count >= 3 && product.count >= 8 && matchesPattern(product, "[a-z][A-Z]") &&
            product.lowercased().hasPrefix(compact.lowercased()) && matchesPattern(rest, "^[A-Z0-9]") {
            let spaced = rest.replacingOccurrences(of: "([A-Z]+)([A-Z][a-z])", with: "$1 $2", options: .regularExpression)
                .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
            named(library, product, plain: false)
            named(library, name + " " + spaced, plain: false)
        }
        vendorPaths()
    }

    func vendorPaths() {
        guard !Self.common.contains(name.lowercased()) else { return }
        let parts = id.lowercased().components(separatedBy: ".")
        let vendor = parts[parts.count - 2]
        let product = vendor.count >= 3 && parts.last!.count >= 3 ? parts.last! : ""
        let forms = variants(name.lowercased()) + [product]
        if name.count >= 4 && !product.isEmpty {
            for root in [library, machine] {
                for sub in ["Application Support", "Caches", "Logs"] {
                    for folder in childrenOf(root + "/" + sub) where folder.isDirectory && folder.name.lowercased() == vendor {
                        for child in childrenOf(folder.path) where child.isDirectory && variantMatch(child.name, forms) {
                            add(child.path)
                        }
                    }
                }
            }
        }
        if name.count < 5 && (product.count < 5 || Self.common.contains(product) ||
            ["browser", "desktop", "macos", "application", "mac-app", "macapp", "osx-app"].contains(product)) { return }
        for child in childrenOf(system + "/Users/Shared") {
            if name.count >= 5 ? variantMatch(child.name, forms) : child.name.lowercased() == product { add(child.path) }
        }
    }

    func variantMatch(_ candidate: String, _ forms: [String]) -> Bool {
        let lower = candidate.lowercased()
        return forms.contains { form in
            guard !form.isEmpty, lower.hasPrefix(form) else { return false }
            return lower.dropFirst(form.count).first.map { " -_.".contains($0) } ?? true
        }
    }
}

private extension Discovery {
    func userFiles() {
        for file in childrenOf(library + "/LaunchAgents") where file.isRegularFile && file.name.hasSuffix(".plist")
            && !file.name.hasPrefix("com.apple.") {
            if dns && file.name == id + ".plist" { add(file.path); continue }
            let plist = dictionary(file.path)
            // Label and AssociatedBundleIdentifiers alone do not prove ownership.
            let program = plist["Program"] as? String ?? (plist["ProgramArguments"] as? [String])?.first
            if owns(program) { add(file.path) }
        }
        if compact.count >= 3 {
            for file in childrenOf(support + "/CrashReporter") where file.isRegularFile && file.name.hasSuffix(".plist") &&
                (file.name.hasPrefix(name + "_") || file.name.hasPrefix(compact + "_")) { add(file.path) }
        }
        guard dns else { return }
        for prefix in ["WebKit/com.apple.WebKit.WebContent", "Autosave Information", "Caches/com.plausiblelabs.crashreporter.data",
                       "Caches/com.crashlytics.data", "Application Support/com.bugsnag.Bugsnag", "Caches/com.apple.nsurlsessiond/Downloads"] {
            add(library + "/" + prefix + "/" + id)
        }
        add(library + "/Caches/" + id + ".ShipIt")
        add(library + "/SyncedPreferences/" + id + ".plist")
        add(library + "/Cookies/" + id + ".binarycookies")
        if system.isEmpty && home == NSHomeDirectory() {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            let length = confstr(Int32(_CS_DARWIN_USER_CACHE_DIR), &buffer, buffer.count)
            if length > 1 && length <= buffer.count {
                let root = String(decoding: buffer.prefix(Int(length) - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                darwinCache = root.hasSuffix("/") ? String(root.dropLast()) : root
                if let darwinCache { add(darwinCache + "/" + id) }
            }
        }
        if id.hasPrefix("dev.zed.Zed-") {
            for entry in childrenOf(library + "/HTTPStorages") where entry.name.hasPrefix("dev.zed.Zed-") { add(entry.path) }
        }
        for root in ["Group Containers", "Containers", "Application Scripts", "Application Support/FileProvider"] {
            for entry in childrenOf(library + "/" + root) where entry.isDirectory {
                if ("." + entry.name + ".").contains("." + id + ".") { add(entry.path) }
                else if root == "Containers", UUID(uuidString: entry.name) != nil,
                        dictionary(entry.path + "/.com.apple.containermanagerd.metadata.plist")["MCMMetadataIdentifier"] as? String == id {
                    add(entry.path)
                }
            }
        }
        for suffix in [".sfl2", ".sfl3", ".sfl4"] {
            add(support + "/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/" + id + suffix)
        }
        let byHost = childrenOf(library + "/Preferences/ByHost").filter { $0.isRegularFile && $0.name.hasSuffix(".plist") }
        for key in embedded.union([id]) {
            for root in ["Application Scripts", "Application Support/FileProvider", "Caches", "Containers", "HTTPStorages", "WebKit"] {
                add(library + "/" + root + "/" + key)
            }
            add(library + "/HTTPStorages/" + key + ".binarycookies")
            add(library + "/Preferences/" + key + ".plist")
            for file in byHost where file.name.hasPrefix(key + ".") && (key == id || file.name != key + ".plist") {
                add(file.path)
            }
        }
        if path.hasSuffix(".app") {
            let files = Self.manifestIndex.read(support) { inputs in
                var files = [String]()
                func collect(_ parent: String) {
                    let root = parent + "/NativeMessagingHosts"
                    guard hasType(root, S_IFDIR) else { return }
                    for file in inputs.children(root) where file.isRegularFile && file.name.hasSuffix(".json") {
                        files.append(file.path)
                    }
                }
                for first in inputs.children(support) where first.isDirectory && !first.name.hasPrefix(".") {
                    if Task.isCancelled { break }
                    collect(first.path)
                    for second in inputs.children(first.path) where second.isDirectory && !second.name.hasPrefix(".") {
                        inputs.stamps.append((second.path, IndexInputs.Stamp(second.path)))
                        collect(second.path)
                    }
                }
                return files
            }
            for file in files {
                guard let info = attributes(file), info.st_size <= 65536 else { continue }
                if owns(dictionary(file, json: true)["path"] as? String) { add(file) }
            }
        }
    }

    static let manifestIndex = DetailIndex<[String]>()

    func owns(_ file: String?) -> Bool {
        guard let file, validPath(file), file.hasPrefix(path + "/"), hasType(file, S_IFREG) else { return false }
        return canonical(file).hasPrefix(canonical(path) + "/")
    }

    func embeddedIDs() -> Set<String> {
        let root = path + "/Contents"
        var ids = Set<String>(), examined = 0
        guard let iterator = FileManager.default.enumerator(atPath: root) else { return ids }
        while let relative = iterator.nextObject() as? String {
            if iterator.level >= 12 { iterator.skipDescendants() }
            guard relative.hasSuffix("/Contents/Info.plist") || relative == "Info.plist" else { continue }
            examined += 1
            if examined > 128 || Task.isCancelled { break }
            let ext = (parentPath(parentPath(relative)) as NSString).pathExtension.lowercased()
            guard ext == "appex" || ext == "xpc" || (ext == "app" &&
                (relative.hasPrefix("Library/LoginItems/") || relative.hasPrefix("Preferences/"))),
                  let key = dictionary(root + "/" + relative)["CFBundleIdentifier"] as? String,
                  key != id, !key.hasPrefix("org.sparkle-project."), matchesPattern(key, Self.dns) else { continue }
            ids.insert(key)
        }
        return ids
    }

    func diagnostics(_ root: String) {
        let prefix = executable.isEmpty || executable.lowercased() == "electron" ? compact : executable
        guard prefix.count >= 3, prefix.lowercased() != "electron" else { return }
        let forms = prefix.hasSuffix(" Helper") ? [prefix] : [prefix, prefix + " Helper"]
        for file in childrenOf(root + "/Logs/DiagnosticReports") where file.isRegularFile {
            guard ["ips", "crash", "spin", "diag"].contains((file.name as NSString).pathExtension) else { continue }
            if forms.contains(where: { form in
                file.name.hasPrefix(form) && (file.name.dropFirst(form.count).first.map { "._-".contains($0) } ?? false)
            }) { add(file.path) }
        }
    }

    func aliases() {
        if play && dns && basenameOf(path) == id + ".app" {
            let root = parentPath(parentPath(path))
            for sub in ["App Settings", "Keymapping", "Entitlements"] {
                let file = root + "/" + sub + "/" + id + ".plist"
                if hasType(file, S_IFREG) { add(file) }
            }
            let keys = root + "/Keymapping/" + id
            if hasType(keys, S_IFDIR) { add(keys) }
            for alias in childrenOf(home + "/Applications/PlayCover") where alias.isDirectory && alias.name.lowercased().hasSuffix(".app") {
                let entries = childrenOf(alias.path)
                guard entries.contains(where: { $0.isSymlink }), access(alias.path + "/Info.plist", F_OK) == 0 else { continue }
                if entries.allSatisfy({ entry in
                    if entry.isSymlink {
                        return (try? FileManager.default.destinationOfSymbolicLink(atPath: entry.path)) == path + "/" + entry.name
                    }
                    return entry.isRegularFile && (entry.name == ".DS_Store" ||
                        (entry.name == "Info.plist" && dictionary(entry.path)["CFBundleIdentifier"] as? String == id))
                }) { add(alias.path) }
            }
        }
        for root in [system + "/Applications", home + "/Applications"] where access(root, W_OK) == 0 {
            for file in childrenOf(root) where file.isRegularFile && file.name.lowercased().hasSuffix(".app") &&
                (1...65536).contains(file.logicalSize) && attributes(file.path)?.st_uid == geteuid() {
                let url = URL(fileURLWithPath: file.path)
                guard (try? url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true,
                      let target = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]),
                      canonical(target.path).hasPrefix(canonical(path) + "/") else { continue }
                add(file.path)
            }
        }
    }
}

private extension Discovery {
    func productFiles() {
        func directory(_ item: String) {
            if hasType(item, S_IFDIR) { add(item) }
        }
        func versioned(_ root: String, _ product: String) {
            for file in childrenOf(root) where file.name.hasPrefix(product) {
                let suffix = String(file.name.dropFirst(product.count))
                if suffix.isEmpty || matchesPattern(suffix, #"^[0-9]{4}(\.[0-9]+)+$"#) { add(file.path) }
            }
        }
        if matchesPattern(id, "microsoft.*[vV][sS][cC]ode") {
            for key in ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"] { directory(library + "/Caches/" + key + ".ShipIt") }
            let insiders = matchesPattern(id, "[iI]nsiders")
            directory(home + (insiders ? "/.vscode-insiders" : "/.vscode"))
            directory(support + (insiders ? "/Code - Insiders" : "/Code"))
            directory(library + "/Caches/com.microsoft.VSCode" + (insiders ? "Insiders" : ""))
        }
        if id == "com.raycast.macos" {
            let caches = library + "/Caches"
            let roots = [support, library + "/Application Scripts", library + "/Containers", caches,
                         support + "/Code/User/globalStorage", machine + "/Application Support"]
            for root in roots + childrenOf(caches).filter(\.isDirectory).map(\.path) {
                for child in childrenOf(root) where child.isDirectory && child.name.lowercased().contains("raycast")
                    && !child.name.lowercased().contains("raycast-x") { add(child.path) }
            }
        }
        guard !sibling else { return }
        if matchesPattern(name, "DevEco|deveco") || matchesPattern(id, "huawei.*deveco") {
            for root in ["Caches", "Logs"] {
                for folder in childrenOf(library + "/" + root + "/Huawei") where folder.isDirectory && folder.name.hasPrefix("DevEcoStudio") {
                    add(folder.path)
                }
            }
        }
        if matchesPattern(name, "Android.*Studio|android.*studio") || matchesPattern(id, "google.*android.*studio|jetbrains.*android") {
            for sub in ["cache", "build-cache", "breakpad"] { directory(home + "/.android/" + sub) }
            versioned(support + "/Google", "AndroidStudio")
        }
        if matchesPattern(name, "Xcode|xcode") || matchesPattern(id, "apple.*xcode") {
            for os in ["iOS", "macOS", "watchOS", "tvOS", "xrOS", "visionOS"] {
                directory(library + "/Developer/Xcode/" + os + " DeviceSupport")
            }
            directory(library + "/Developer/Xcode/DerivedData")
            directory(library + "/Developer/CoreSimulator/Caches")
            directory(home + "/.Xcode")
        }
        for base in [support, library + "/Caches", library + "/Logs"] {
            if id.contains("jetbrains") || matchesPattern(name, "IntelliJ|PyCharm|WebStorm|GoLand|RubyMine|PhpStorm|CLion|DataGrip|Rider") {
                versioned(base + "/JetBrains", name)
            }
            if let selector { directory(base + "/JetBrains/" + selector) }
        }
        if let selector { directory(library + "/Preferences/" + selector) }
        if matchesPattern(name, "Godot|godot") { directory(support + "/Godot") }
        if name.contains("Docker") {
            directory(home + "/.docker/buildx")
            directory(home + "/.docker/scan")
        }
        if id == "com.maestro.studio" || matchesPattern(name.lowercased(), #"maestro\s*studio"#) { directory(home + "/.mobiledev") }
        if id == "net.ankiweb.anki" || name == "Anki" { directory(support + "/AnkiProgramFiles") }
        if id == "com.anthropic.claudefordesktop" {
            directory(support + "/Claude-3p")
            directory(library + "/Logs/Claude-3p")
        }
        if id == "com.google.antigravity" { directory(home + "/.antigravity") }
    }

    func systemFiles() {
        for suffix in [".bom", ".plist"] { add(machine + "/Receipts/" + id + suffix) }
        let byName = name.count >= 5 && !Self.commonWords.contains(name)
        for root in ["LaunchAgents", "LaunchDaemons"] {
            for file in childrenOf(machine + "/" + root) where file.name.hasSuffix(".plist") && !file.name.hasPrefix("com.apple.") {
                if (dns && file.name.hasPrefix(id + ".")) || (byName && file.name.contains(name)) { add(file.path) }
            }
        }
        let forms = Self.common.contains(name.lowercased()) ? [] : variants(name.lowercased()).filter { $0.count >= 5 }
        for helper in childrenOf(machine + "/PrivilegedHelperTools") where !helper.name.hasPrefix("com.apple.") {
            if (dns && (helper.name == id || helper.name.hasPrefix(id + "."))) || variantMatch(helper.name, forms) {
                add(helper.path)
            }
        }
        guard dns else { return }
        for receipt in childrenOf(system + "/private/var/db/receipts") where receipt.name == id || receipt.name.hasPrefix(id + ".") {
            add(receipt.path)
            if receipt.isRegularFile && receipt.name.hasSuffix(".bom") { readReceipt(receipt.path) }
        }
    }

    func readReceipt(_ bom: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lsbom")
        process.arguments = ["-f", "-s", bom]
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.terminate() }
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return }
        for row in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let raw = row.hasPrefix(".") ? row.dropFirst() : row
            if raw.hasPrefix("/Applications/") { continue }
            guard !raw.contains("..") else { continue }
            let relative = "/" + raw.split(separator: "/").joined(separator: "/")
            let leaf = basenameOf(relative)
            if relative.hasPrefix("/Library/LaunchAgents/") || relative.hasPrefix("/Library/LaunchDaemons/") {
                guard leaf.hasPrefix(id + "."), leaf.hasSuffix(".plist") else { continue }
            } else if relative.hasPrefix("/Library/PrivilegedHelperTools/") {
                guard leaf == id || leaf.hasPrefix(id + ".") else { continue }
            } else if relative.hasPrefix("/private/var/db/receipts/") {
                guard leaf.hasPrefix(id + ".") else { continue }
            } else { continue }
            add(system + relative)
        }
    }

    private struct Cask: Sendable {
        let token: String
        let names, extra: Set<String>
        let staged: [DarwinDirEntry]
    }
    private static let caskIndex = DetailIndex<[Cask]>()

    private static func casks(_ system: String, inputs: inout IndexInputs) -> [Cask] {
        var result = [Cask]()
        for room in ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"] {
            for token in inputs.children(system + room) where token.isDirectory {
                if Task.isCancelled { return result }
                guard matchesPattern(token.name, #"^[a-z0-9][a-z0-9@._+-]*\z"#) else { continue }
                var names = Set<String>()
                func artifacts(_ file: String) {
                    inputs.stamps.append((file, IndexInputs.Stamp(file)))
                    let record = dictionary(file, json: true)
                    for key in ["uninstall_artifacts", "artifacts"] {
                        for row in record[key] as? [[String: Any]] ?? [] {
                            for case let value as String in row["app"] as? [Any] ?? [] where !value.isEmpty {
                                names.insert(basenameOf(value).lowercased())
                            }
                        }
                    }
                }
                let metadata = token.path + "/.metadata"
                artifacts(metadata + "/INSTALL_RECEIPT.json")
                var stagedApps = [DarwinDirEntry]()
                for version in inputs.children(token.path) where !version.name.hasPrefix(".") {
                    let staged = version.name.lowercased().hasSuffix(".app") ? [version] :
                        (version.isDirectory ? inputs.children(version.path) : [])
                    for file in staged where file.name.lowercased().hasSuffix(".app") && (file.isDirectory || file.isSymlink) {
                        names.insert(file.name.lowercased())
                        stagedApps.append(file)
                    }
                }
                let initial = names
                names.removeAll()
                for version in inputs.children(metadata) where version.isDirectory {
                    for date in inputs.children(version.path) where date.isDirectory {
                        artifacts(date.path + "/Casks/" + token.name + ".json")
                        artifacts(date.path + "/" + token.name + ".json")
                    }
                }
                result.append(Cask(token: token.name, names: initial, extra: names, staged: stagedApps))
            }
        }
        return result
    }

    static func singleCask(_ app: JingAppInfo, system: String) -> Bool {
        let target = basenameOf(app.path).lowercased()
        var tokens = Set<String>(), apps = Set<String>()
        let verified = app.source == "Homebrew" && matchesPattern(app.uninstallName, #"^[a-z0-9][a-z0-9@._+-]*\z"#)
        let records = caskIndex.read(system) { casks(system, inputs: &$0) }
        let standard = parentPath(app.path) == system + "/Applications"
        for record in records where !verified || record.token == app.uninstallName {
            let ownsTarget = record.staged.contains { file in
                file.name.lowercased() == target &&
                    (canonical(file.path) == canonical(app.path) || (file.isDirectory && standard))
            }
            var names = record.names
            if names.isEmpty || ownsTarget || verified { names.formUnion(record.extra) }
            if verified || ownsTarget || (names.contains(target) && standard) {
                tokens.insert(record.token)
                apps.formUnion(names)
            }
        }
        return tokens.count == 1 && apps == [target]
    }
}

private extension Discovery {
    static func steamLauncher(_ path: String, executable: String?) -> Bool {
        let name = executable.flatMap { $0.isEmpty ? nil : $0 } ?? String(basenameOf(path).dropLast(4))
        let script = path + "/Contents/MacOS/" + name
        var s = stat()
        guard fstatat(AT_FDCWD, script, &s, 0) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_size <= 4096,
              access(script, R_OK | X_OK) == 0, let file = FileHandle(forReadingAtPath: script) else { return false }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 4097), data.count <= 4096 else { return false }
        let rows = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        let shell = #"^#!\s*(?:/usr/bin/env\s+)?(?:/bin/)?(?:ba|z)?sh(?:\s|$)"#
        guard rows[0].range(of: shell, options: .regularExpression) != nil else { return false }
        let commands = rows.dropFirst().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let open = #"^(?:exec\s+)?(?:/usr/bin/)?open\s+["' ]?steam://(?:run|rungameid|launch)/[0-9]+["' ]?$"#
        return commands.count == 1 && commands[0].range(of: open, options: .regularExpression) != nil
    }

}

private extension Discovery {
    func classify(_ item: String) -> (String, String, String) {
        let relative = String(item.dropFirst(home.count + 1))
        let section: String
        if !item.hasPrefix(home + "/") {
            section = isDarwinDataRoot(parentPath(item)) ? "other" : "helper"
        }
        else if relative.hasPrefix("Library/Caches/") { section = "cache" }
        else if relative.hasPrefix("Library/Logs/") { section = "log" }
        else if relative.hasPrefix("Library/Preferences/") { section = "settings" }
        else if relative.hasPrefix("Library/") && relative.contains("Containers/") { section = "container" }
        else if relative.hasPrefix("Library/Application Support/") { section = "data" }
        else { section = "other" }
        if sibling { return (section, "blocked", "shared") }
        if section == "helper" { return (section, "review", "adminRequired") }
        let durable = ["com.spotify.client", "com.raycast.macos", "MullvadBrowser", "Buzz"].contains {
            underRoot(relative, "Library/Caches/" + $0)
        }
        let alias = parentPath(item) == home + "/Applications" && item.lowercased().hasSuffix(".app") && hasType(item, S_IFREG)
        if alias || section == "log" || (section == "cache" && !durable) { return (section, "recommended", "disposable") }
        let own = ownIdentifierData(item) && !holdback(relative.lowercased())
        return (section, own ? "recommended" : "review", "personalData")
    }

    private func isDarwinDataRoot(_ parent: String) -> Bool {
        matchesPattern(parent, #"^(/private)?/var/folders/[^/]+/[^/]+/[CT]\z"#)
    }

    // Vendor/Mole/lib/uninstall/review.sh:_uninstall_own_identifier_data
    func ownIdentifierData(_ item: String) -> Bool {
        guard matchesPattern(id, #"^[A-Za-z0-9-]+(\.[A-Za-z0-9_-]+)+\z"#) else { return false }
        var key = basenameOf(item)
        switch parentPath(item) {
        case library + "/Preferences":
            guard key.hasSuffix(".plist") else { return false }
            key.removeLast(".plist".count)
        case library + "/Saved Application State":
            guard key.hasSuffix(".savedState") else { return false }
            key.removeLast(".savedState".count)
        case library + "/HTTPStorages", library + "/Cookies":
            if key.hasSuffix(".binarycookies") { key.removeLast(".binarycookies".count) }
        case support, library + "/WebKit", library + "/Containers", library + "/Application Scripts":
            break
        default:
            guard isDarwinDataRoot(parentPath(item)) else { return false }
        }
        guard key.utf8.allSatisfy({ $0 < 128 }) else { return false }
        let lower = key.lowercased(), own = id.lowercased()
        return lower == own || (lower.hasPrefix(own + ".") && embedded.contains { $0.lowercased() == lower })
    }

    // Vendor/Mole/lib/uninstall/review.sh: even --with-data leaves these unchecked.
    func holdback(_ relative: String) -> Bool {
        if relative.hasPrefix("library/group containers/") ||
            ["library/containers/com.isaacmarovitz.whisky", "library/containers/com.utmapp.utm", ".cache/lm-studio"]
            .contains(where: { underRoot(relative, $0) }) { return true }
        for browser in ["net.imput.helium", "company.thebrowser.browser", "com.duckduckgo.macos.browser",
                        "com.ardia.browser", "com.sigmaos.sigmaos.macos", "com.apple.safaritechnologypreview", "com.kagi.kagimacos"] {
            for root in ["application support", "containers", "webkit", "httpstorages", "cookies"] {
                if underRoot(relative, "library/" + root + "/" + browser + (root == "cookies" ? ".binarycookies" : "")) { return true }
            }
        }
        let prefix = "library/application support/"
        guard relative.hasPrefix(prefix) else { return false }
        let value = String(relative.dropFirst(prefix.count))
        if ["google/chrome", "bravesoftware", "microsoft edge", "com.operasoftware.opera"].contains(where: { value.hasPrefix($0) }) {
            return true
        }
        return ["chromium", "vivaldi", "arc", "dia", "firefox", "zen", "orion", "crossover", "virtualbuddy",
                "openemu", "dolphin", "pcsx2", "retroarch", "prismlauncher", "minecraft", "citra", "cemu",
                "ryujinx", "ppsspp", "rpcs3", "multimc", "atlauncher"].contains { underRoot(value, $0) }
    }
}
