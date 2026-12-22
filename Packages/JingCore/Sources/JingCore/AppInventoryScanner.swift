import Darwin
import Foundation

public struct AppInventoryScanResult: Sendable {
    public let apps: [JingAppInfo]
    public let stampsByPath: [String: AppListStamp]
    public let cache: AppListCache
    public let fromCache: Bool
    public let isComplete: Bool

    fileprivate init(_ cache: AppListCache, fromCache: Bool, isComplete: Bool = true) {
        self.isComplete = !fromCache && isComplete && !Task.isCancelled
        self.cache = cache
        self.fromCache = fromCache
        apps = cache.entries.map(\.app)
        stampsByPath = Dictionary(cache.entries.map { ($0.app.path, $0.stamp) }, uniquingKeysWith: { a, _ in a })
    }
}

public struct AppInventoryScanner: Sendable {
    private typealias Entry = AppListCache.Entry
    private let home, vendorRevision: String
    private let systemAppsRoots: [String]?
    private let cacheStore: AppListCacheStore
    private let languages: [String]
    private let caskrooms: [String]
    private static let steamSize = "N/A (Steam-managed)"

    public init(home: String = NSHomeDirectory(), vendorRevision: String = "",
                systemAppsRoots: [String]? = nil, cacheStore: AppListCacheStore = .shared) {
        self.init(home: home, vendorRevision: vendorRevision, systemAppsRoots: systemAppsRoots,
                  cacheStore: cacheStore,
                  languages: UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? Locale.preferredLanguages,
                  caskrooms: systemAppsRoots == nil ? ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"] : [])
    }

    init(home: String, vendorRevision: String, systemAppsRoots: [String]?, cacheStore: AppListCacheStore,
         languages: [String], caskrooms: [String]) {
        self.home = home
        self.vendorRevision = vendorRevision
        self.systemAppsRoots = systemAppsRoots
        self.cacheStore = cacheStore
        self.languages = languages
        self.caskrooms = caskrooms
    }

    private var playRoot: String { home + "/Library/Containers/io.playcover.PlayCover/Applications" }
    private var signature: String { checksum(languages.joined(separator: "\n")) }

    public func loadCached() async -> AppInventoryScanResult? {
        guard var cache = await cacheStore.load(expectedVendorRevision: vendorRevision,
                                               expectedLanguageSignature: signature) else { return nil }
        cache.entries.removeAll { access($0.app.path, F_OK) != 0 }
        return AppInventoryScanResult(cache, fromCache: true)
    }

    public func scan(existingCache: AppListCache? = nil, resolveMissingSizes: Bool = true) async -> AppInventoryScanResult {
        var complete = true
        var cache = FastDiskKit.withNoDatalessMaterialization { inventory(existingCache, complete: &complete) }
        let missing = cache.entries.filter { $0.sizeKB <= 0 && $0.app.size != Self.steamSize }.map(\.app.path)
        if resolveMissingSizes && !missing.isEmpty && !Task.isCancelled {
            let sizes = await FastDiskKit.batchPhysicalSizeKB(paths: missing, maxConcurrency: 8, perPathTimeoutSeconds: 2)
            for i in cache.entries.indices {
                let app = cache.entries[i].app
                guard let kb = sizes[app.path], kb > 0 else { continue }
                cache.entries[i].sizeKB = kb
                cache.entries[i].app = JingAppInfo(path: app.path, name: app.name, bundleID: app.bundleID,
                                                   size: Self.formatDecimalSize(kb: kb), source: app.source,
                                                   uninstallName: app.uninstallName)
            }
        }
        if complete && !Task.isCancelled { await cacheStore.save(cache) }
        return AppInventoryScanResult(cache, fromCache: false, isComplete: complete)
    }

    public static func formatDecimalSize(kb: Int64) -> String {
        guard kb > 0 else { return "--" }
        let bytes = Double(kb) * 1024
        if bytes >= 1_000_000_000 {
            let scaled = Int64((bytes / 10_000_000).rounded())
            return String(format: "%lld.%02lldGB", scaled / 100, scaled % 100)
        }
        if bytes >= 1_000_000 {
            let scaled = Int64((bytes / 100_000).rounded())
            return "\(scaled / 10).\(scaled % 10)MB"
        }
        return "\(Int64((bytes / 1000).rounded()))KB"
    }

    private func inventory(_ previous: AppListCache?, complete: inout Bool) -> AppListCache {
        let roots = searchRoots(complete: &complete)
        let language = signature
        let brew = CaskIndex(rooms: caskrooms)
        let receipts = lines(home + "/.cache/mole/pkg_receipt_apps_v2")
        var old = [String: Entry]()
        if let previous, previous.schema == AppListCache.currentSchema,
           previous.vendorRevision == vendorRevision, previous.languageSignature == language {
            for entry in previous.entries { old[entry.app.path] = entry }
        }
        var metadata = [String: [Substring]]()
        for row in lines(home + "/.cache/mole/uninstall_app_metadata_v6") {
            let fields = row.split(separator: "|", omittingEmptySubsequences: false)
            if fields.count >= 6 { metadata[String(fields[0])] = fields }
        }

        let now = Int64(Date().timeIntervalSince1970)
        let rootIDs = Set(roots.compactMap(identity))
        var seen = Set<String>()
        var entries = [Entry]()
        func collect(_ path: String) {
            guard seen.insert(path).inserted, listable(path, rootIDs: rootIDs) else { return }
            let play = isPlayCover(path)
            let prior = old[path]
            guard var stamp = AppListStamp(path: path, bundleID: prior?.app.bundleID ?? "unknown",
                                           isPlayCoverRootPlist: play) else { complete = false; return }
            let cached = prior?.stamp == stamp && previous?.roots == roots ? prior : nil
            let fields = metadata[path]
            let name: String
            let steam: Bool
            if let cached {
                name = cached.app.name
                steam = cached.app.size == Self.steamSize
            } else {
                let info = plist(path + (play ? "/Info.plist" : "/Contents/Info.plist"))
                let id = cleaned(info["CFBundleIdentifier"] as? String)
                    ?? cleaned(prior?.app.bundleID).flatMap { $0 == "unknown" ? nil : $0 }
                    ?? cleaned(fields.map { String($0[5]) }) ?? "unknown"
                guard !Self.protected(id) else { return }
                if !roots.contains(parent(path)), let flag = info["LSBackgroundOnly"],
                   ["1", "YES", "yes", "TRUE", "true"].contains(String(describing: flag)) { return }
                stamp.recordBundleID(id)
                name = displayName(path, info: info, play: play)
                steam = steamLauncher(path, executable: info["CFBundleExecutable"] as? String)
            }
            // An app that hides its identifier could make its own data look left behind.
            let infoPath = path + (play ? "/Info.plist" : "/Contents/Info.plist")
            if stamp.bundleID == "unknown", access(infoPath, F_OK) == 0, plist(infoPath).isEmpty { complete = false }
            let verified = previous?.brewFingerprint == brew.fingerprint && cached?.sourceVerified == true
                && cached?.app.source == "Homebrew" ? cached?.app.uninstallName : nil
            let token = brew.token(path, verified: verified)
            var kb = cached?.sizeKB ?? 0
            if !steam && kb <= 0 {
                kb = fields.flatMap { Int64($0[2]) } ?? 0
                if kb <= 0 { kb = max(0, FastDiskKit.spotlightPhysicalSizeKB(at: path) ?? 0) }
            }
            let app = JingAppInfo(path: path, name: name, bundleID: stamp.bundleID,
                                  size: steam ? Self.steamSize : Self.formatDecimalSize(kb: kb),
                                  source: token == nil ? "App" : "Homebrew", uninstallName: token ?? name)
            let epoch = fields.flatMap { Int64($0[3]) } ?? 0
            let used = epoch >= 978307200 ? epoch : (stamp.mtimeSec > 978307200 ? stamp.mtimeSec : 0)
            entries.append(Entry(app: app, stamp: stamp, sizeKB: kb, lastUsedEpoch: used,
                                 updatedEpoch: cached?.updatedEpoch ?? now, sourceVerified: token != nil))
        }
        for path in receipts where path.hasPrefix("/") && isApp(path) && directory(path)
            && !roots.contains(where: { path.hasPrefix($0 + "/") }) {
            collect(path)
        }
        for root in roots {
            if !walk(root, depth: 1, collect: collect) { complete = false }
            if Task.isCancelled { break }
        }
        let sorted = dedupe(entries).sorted {
            ($0.lastUsedEpoch, $0.app.path) < ($1.lastUsedEpoch, $1.app.path)
        }
        return AppListCache(vendorRevision: vendorRevision, languageSignature: language, roots: roots,
                            receiptFingerprint: checksum(receipts.joined(separator: "\n")),
                            brewFingerprint: brew.fingerprint, entries: sorted)
    }

    private func dedupe(_ entries: [Entry]) -> [Entry] {
        func rank(_ path: String) -> Int {
            if parent(path) == "/Applications" { return 1 }
            if parent(path) == home + "/Applications" { return 2 }
            return path.hasPrefix("/Volumes/") ? 4 : 3
        }
        let visible = Set(entries.filter { !leaf($0.app.path).hasPrefix(".") }.map(\.app.bundleID))
        var result = [Entry]()
        var slots = [String: Int]()
        for entry in entries {
            let app = entry.app
            if app.bundleID != "unknown" {
                let base = leaf(app.path)
                if base.hasPrefix(".") && visible.contains(app.bundleID) { continue }
                let key = app.bundleID + "|" + base
                if let slot = slots[key] {
                    if rank(app.path) < rank(result[slot].app.path) { result[slot] = entry }
                    continue
                }
                slots[key] = result.count
            }
            result.append(entry)
        }
        return result
    }

    private func searchRoots(complete: inout Bool) -> [String] {
        let user = home + "/Applications"
        var roots = systemAppsRoots ?? ["/Applications", user, "/Library/Input Methods", home + "/Library/Input Methods"]
        for root in [user, home + "/Library/Input Methods", playRoot] where !roots.contains(root) {
            if inventoryDirectory(root, complete: &complete) { roots.append(root) }
        }
        guard systemAppsRoots == nil else { return roots }
        let main = Set(["/Applications", user].compactMap(identity))
        for name in inventoryChildren("/Volumes", complete: &complete) where !name.hasPrefix(".") {
            let volume = "/Volumes/" + name
            let apps = volume + "/Applications"
            if inventoryDirectory(apps, complete: &complete), let id = identity(apps), !main.contains(id),
               access(volume + "/System/Library/CoreServices/SystemVersion.plist", F_OK) != 0,
               !directory(volume + "/private/var/db/dslocal") {
                guard access(apps, R_OK) == 0 else { complete = false; continue }
                roots.append(apps)
            }
        }
        return roots
    }

    private func inventoryDirectory(_ path: String, complete: inout Bool) -> Bool {
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, 0) == 0 else {
            if errno != ENOENT && errno != ENOTDIR { complete = false }
            return false
        }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    private func inventoryChildren(_ path: String, complete: inout Bool) -> [String] {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno != ENOENT && errno != ENOTDIR { complete = false }
            return []
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { return [] }
        if access(path, R_OK | X_OK) != 0 { complete = false }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path).sorted()
        } catch {
            complete = false
            return []
        }
    }

    private func walk(_ root: String, depth: Int, collect: (String) -> Void) -> Bool {
        var complete = true
        for name in inventoryChildren(root, complete: &complete) {
            if Task.isCancelled { return false }
            let path = root + "/" + name
            if isApp(name) {
                collect(path)
            } else if depth < 3 && !name.hasPrefix(".") && !Self.saving(name) {
                if !walk(path, depth: depth + 1, collect: collect) { complete = false }
            }
        }
        return complete
    }

    private static func saving(_ name: String) -> Bool {
        guard name.hasPrefix("(") || name.hasPrefix("（") else { return false }
        let value = name.precomposedStringWithCanonicalMapping
        return savingPatterns.contains { $0.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil }
    }

    private static let savingPatterns: [NSRegularExpression] = {
        let table = plist("/System/Library/Frameworks/Foundation.framework/Resources/Document.loctable")
        let keys = ["(A Document Being Saved)", "(A Document Being Saved By %@)",
                    "(A Document Being Saved %ld)", "(A Document Being Saved By %@ %ld)"]
        var templates = Set<String>()
        for case let translations as [String: Any] in table.values {
            for key in keys {
                if let text = translations[key] as? String { templates.insert(text) }
            }
        }
        let placeholder = try! NSRegularExpression(pattern: #"%(?:[0-9]+\$)?(?:\[tt\]@|@|ld)"#)
        return templates.compactMap { text in
            let source = text as NSString
            var pattern = "^", start = 0
            for match in placeholder.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                let part = source.substring(with: NSRange(location: start, length: match.range.location - start))
                pattern += NSRegularExpression.escapedPattern(for: part)
                pattern += source.substring(with: match.range).hasSuffix("ld") ? "[0-9]+" : ".+"
                start = NSMaxRange(match.range)
            }
            pattern += NSRegularExpression.escapedPattern(for: source.substring(from: start)) + "$"
            return try? NSRegularExpression(pattern: pattern)
        }
    }()

    private func listable(_ path: String, rootIDs: Set<String>) -> Bool {
        guard path.hasPrefix("/"), safeText(path), access(path, F_OK) == 0,
              !parent(path).split(separator: "/").contains(where: { isApp(String($0)) }),
              !isAlias(path) else { return false }
        guard kind(path) == S_IFLNK else { return true }
        guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path), safeText(link) else { return false }
        let raw = link.hasPrefix("/") ? link : parent(path) + "/" + link
        let target = URL(fileURLWithPath: raw).standardizedFileURL.path
        let physical = resolved(path)
        for candidate in [raw, target, physical] {
            if !safeText(candidate) || ["/System/", "/usr/bin/", "/usr/lib/", "/bin/", "/sbin/", "/private/etc/"]
                .contains(where: { candidate.hasPrefix($0) }) { return false }
            if directory(path), let id = identity(parent(candidate)), rootIDs.contains(id) { return false }
        }
        return true
    }

    private func isPlayCover(_ path: String) -> Bool {
        parent(path) == playRoot && kind(path) == S_IFDIR && kind(path + "/Info.plist") == S_IFREG
            && kind(path + "/Contents") == nil
    }

    private func isAlias(_ path: String) -> Bool {
        guard parent(path) == home + "/Applications/PlayCover", kind(path) == S_IFDIR,
              access(path + "/Info.plist", F_OK) == 0 else { return false }
        var target: String?
        var copiedInfo = false
        for name in children(path) {
            let item = path + "/" + name
            switch kind(item) {
            case S_IFLNK:
                guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: item),
                      link.hasPrefix("/"), link.hasSuffix("/" + name),
                      target == nil || target == parent(link) else { return false }
                target = parent(link)
            case S_IFREG:
                if name == "Info.plist" { copiedInfo = true }
                else if name != ".DS_Store" { return false }
            default: return false
            }
        }
        guard let target, isPlayCover(target) else { return false }
        if !copiedInfo { return true }
        guard let id = plist(path + "/Info.plist")["CFBundleIdentifier"] as? String, !id.isEmpty else { return false }
        return id == (plist(target + "/Info.plist")["CFBundleIdentifier"] as? String)
    }

    private func displayName(_ path: String, info: [String: Any], play: Bool) -> String {
        let base = leaf(path)
        let stem = String(base.dropLast(4))
        var selected: String?
        if !play && access(path + "/Contents/Info.plist", F_OK) == 0 {
            selected = localized(path, development: info["CFBundleDevelopmentRegion"] as? String ?? "")
            if selected == nil, let md = cleaned(FastDiskKit.spotlightDisplayName(at: path)),
               !md.hasPrefix("/"), !md.hasPrefix("."), md != stem, md != base { selected = md }
        }
        var name = selected ?? bundleName(info) ?? stem
        if name.hasPrefix("/") || (stem.hasPrefix(name) && stem.dropFirst(name.count).contains(where: { "0123456789".contains($0) })) {
            name = stem
        }
        return isApp(name) ? String(name.dropLast(4)) : name
    }

    private func localized(_ path: String, development: String) -> String? {
        let resources = path + "/Contents/Resources/"
        guard directory(resources) else { return nil }
        let dev = ["English": "en", "Japanese": "ja", "French": "fr", "German": "de"][development] ?? development
        for tag in languages {
            let parts = tag.split(separator: "-").map(String.init)
            guard let base = parts.first else { continue }
            var candidates = [tag, tag.replacingOccurrences(of: "-", with: "_")]
            var rest = parts.dropFirst()
            if let script = rest.first, script.range(of: "^[A-Z][a-z]{3}$", options: .regularExpression) != nil {
                candidates += [base + "-" + script, base + "_" + script]
                rest = rest.dropFirst()
            }
            if let region = rest.first { candidates += [base + "_" + region, base + "-" + region] }
            candidates.append(base)
            if dev.components(separatedBy: "-").first == base { candidates.append("Base") }
            for candidate in candidates {
                let folder = resources + candidate + ".lproj"
                if directory(folder) { return bundleName(plist(folder + "/InfoPlist.strings")) }
            }
        }
        return nil
    }

    private func steamLauncher(_ path: String, executable: String?) -> Bool {
        let name = executable.flatMap { $0.isEmpty ? nil : $0 } ?? String(leaf(path).dropLast(4))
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

    // Vendor/Mole/lib/core/app_protection_data.sh, 63bbec22994c.
    // Both arrays use case-sensitive literals and trailing wildcards only.
    private static func protected(_ id: String) -> Bool {
        func matches(_ pattern: String) -> Bool {
            pattern.hasSuffix("*") ? id.hasPrefix(String(pattern.dropLast())) : id == pattern
        }
        return !allowlist.contains(where: matches) && critical.contains(where: matches)
    }
    private static let allowlist = [
        "com.apple.dt.*",
        "com.apple.FinalCut*",
        "com.apple.Motion",
        "com.apple.Compressor",
        "com.apple.logic*",
        "com.apple.garageband*",
        "com.apple.iMovie",
        "com.apple.iWork.*",
        "com.apple.MainStage*",
        "com.apple.server.*",
        "com.apple.Playgrounds",
    ]
    private static let critical = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.Safari",
        "com.apple.mail",
        "com.apple.systempreferences",
        "com.apple.SystemSettings",
        "com.apple.Settings*",
        "com.apple.controlcenter*",
        "com.apple.Spotlight",
        "com.apple.notificationcenterui",
        "com.apple.loginwindow",
        "com.apple.Preview",
        "com.apple.TextEdit",
        "com.apple.Notes",
        "com.apple.reminders",
        "com.apple.iCal",
        "com.apple.AddressBook",
        "com.apple.Photos",
        "com.apple.AppStore",
        "com.apple.calculator",
        "com.apple.Dictionary",
        "com.apple.ScreenSharing",
        "com.apple.ActivityMonitor",
        "com.apple.Console",
        "com.apple.DiskUtility",
        "com.apple.KeychainAccess",
        "com.apple.DigitalColorMeter",
        "com.apple.grapher",
        "com.apple.Terminal",
        "com.apple.ScriptEditor2",
        "com.apple.VoiceOverUtility",
        "com.apple.BluetoothFileExchange",
        "com.apple.print.PrinterProxy",
        "com.apple.systempreferences*",
        "com.apple.SystemProfiler",
        "com.apple.FontBook",
        "com.apple.ColorSyncUtility",
        "com.apple.audio.AudioMIDISetup",
        "com.apple.DirectoryUtility",
        "com.apple.NetworkUtility",
        "com.apple.exposelauncher",
        "com.apple.MigrateAssistant",
        "com.apple.RAIDUtility",
        "com.apple.BootCampAssistant",
        "com.apple.apps.launcher",
        "com.apple.backup.launcher",
        "com.apple.bootcampassistant",
        "com.apple.Chess",
        "com.apple.clock",
        "com.apple.FaceTime",
        "com.apple.findmy",
        "com.apple.freeform",
        "com.apple.games",
        "com.apple.GenerativePlaygroundApp",
        "com.apple.helpviewer",
        "com.apple.Home",
        "com.apple.Image_Capture",
        "com.apple.journal",
        "com.apple.Magnifier",
        "com.apple.Maps",
        "com.apple.mobilephone",
        "com.apple.MobileSMS",
        "com.apple.news",
        "com.apple.Passwords",
        "com.apple.PhotoBooth",
        "com.apple.printcenter",
        "com.apple.QuickTimePlayerX",
        "com.apple.ScreenContinuity",
        "com.apple.screenshot.launcher",
        "com.apple.shortcuts",
        "com.apple.siri.launcher",
        "com.apple.Stickies",
        "com.apple.stocks",
        "com.apple.TV",
        "com.apple.VoiceMemos",
        "com.apple.weather",
        "com.apple.SecurityAgent",
        "com.apple.CoreServices*",
        "com.apple.SystemUIServer",
        "com.apple.backgroundtaskmanagement*",
        "com.apple.loginitems*",
        "com.apple.sharedfilelist*",
        "com.apple.sfl*",
        "com.apple.coreservices*",
        "com.apple.metadata*",
        "com.apple.MobileSoftwareUpdate*",
        "com.apple.SoftwareUpdate*",
        "com.apple.installer*",
        "com.apple.frameworks*",
        "com.apple.security*",
        "com.apple.keychain*",
        "com.apple.trustd*",
        "com.apple.securityd*",
        "com.apple.cloudd*",
        "com.apple.iCloud*",
        "com.apple.WiFi*",
        "com.apple.airport*",
        "com.apple.Bluetooth*",
        "com.apple.inputmethod.*",
        "com.apple.inputsource*",
        "com.apple.TextInput*",
        "com.apple.CharacterPicker*",
        "com.apple.PressAndHold*",
        "loginwindow",
        "dock",
        "systempreferences",
        "finder",
        "safari",
        "backgroundtaskmanagementagent",
        "keychain*",
        "security*",
        "bluetooth*",
        "wifi*",
        "network*",
        "tcc",
        "notification*",
        "accessibility*",
        "universalaccess*",
        "HIToolbox*",
        "textinput*",
        "TextInput*",
        "keyboard*",
        "Keyboard*",
        "inputsource*",
        "InputSource*",
        "keylayout*",
        "KeyLayout*",
        "GlobalPreferences",
        ".GlobalPreferences",
    ]
}

private struct CaskIndex {
    private struct Artifact {
        let token: String
        let target: String
        let staged: Bool
    }
    private var byName = [String: [Artifact]]()
    let fingerprint: String

    init(rooms: [String]) {
        var rows = [String]()
        for room in rooms {
            for token in children(room) where Self.valid(token) {
                let folder = room + "/" + token
                guard kind(folder) == S_IFDIR else { continue }
                for version in children(folder) {
                    let item = folder + "/" + version
                    let paths = isApp(item) ? [item] : (kind(item) == S_IFDIR
                        ? children(item).filter(isApp).map { item + "/" + $0 } : [])
                    for path in paths {
                        guard directory(path) else { continue }
                        let target = resolved(path)
                        byName[leaf(path), default: []].append(Artifact(token: token, target: target,
                                                                       staged: kind(path) == S_IFDIR))
                        rows.append(path + "|" + target)
                    }
                }
            }
        }
        fingerprint = checksum(rows.joined(separator: "\n"))
    }

    private static func valid(_ token: String) -> Bool {
        token.range(of: #"\A[a-z0-9][a-z0-9@._+-]*\z"#, options: .regularExpression) != nil
    }

    func token(_ path: String, verified: String?) -> String? {
        let artifacts = byName[leaf(path)] ?? []
        let tokens = Set(artifacts.map(\.token))
        guard tokens.count <= 1 else { return nil }
        if !artifacts.isEmpty {
            let target = resolved(path)
            if let match = artifacts.first(where: { $0.target == target || ($0.staged && parent(path) == "/Applications") }) {
                return match.token
            }
        }
        if let verified, Self.valid(verified), tokens.isEmpty || tokens.contains(verified) { return verified }
        return nil
    }
}

private func children(_ path: String) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: path).sorted()) ?? []
}

private func kind(_ path: String) -> mode_t? {
    var s = stat()
    return lstat(path, &s) == 0 ? s.st_mode & S_IFMT : nil
}

private func identity(_ path: String) -> String? {
    var s = stat()
    return fstatat(AT_FDCWD, path, &s, 0) == 0 ? "\(s.st_dev):\(s.st_ino)" : nil
}

private func directory(_ path: String) -> Bool {
    var s = stat()
    return fstatat(AT_FDCWD, path, &s, 0) == 0 && s.st_mode & S_IFMT == S_IFDIR
}

private func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
private func leaf(_ path: String) -> String { (path as NSString).lastPathComponent }
private func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
private func isApp(_ name: String) -> Bool { name.lowercased().hasSuffix(".app") }
private func safeText(_ text: String) -> Bool {
    !text.contains("|") && !text.utf8.contains(where: { $0 < 32 || $0 == 127 })
}

private func lines(_ path: String) -> [String] {
    guard let data = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    return data.split(separator: "\n").map(String.init)
}

private func plist(_ path: String) -> [String: Any] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let object = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return [:] }
    return object as? [String: Any] ?? [:]
}

private func cleaned(_ value: String?) -> String? {
    guard let value else { return nil }
    let text = value.replacingOccurrences(of: "|", with: "-")
        .components(separatedBy: CharacterSet(charactersIn: "\t\r\n")).joined()
    return text.isEmpty || text == "(null)" ? nil : text
}

private func bundleName(_ info: [String: Any]) -> String? {
    cleaned(info["CFBundleDisplayName"] as? String) ?? cleaned(info["CFBundleName"] as? String)
}

// POSIX cksum, including the trailing little-endian count used by uninstall.sh.
private func checksum(_ value: String) -> String {
    var crc: UInt32 = 0
    func feed(_ byte: UInt8) {
        crc ^= UInt32(byte) << 24
        for _ in 0..<8 {
            crc = (crc << 1) ^ (crc & 0x80000000 == 0 ? 0 : 0x04c11db7)
        }
    }
    for byte in value.utf8 { feed(byte) }
    var count = value.utf8.count
    while count > 0 {
        feed(UInt8(truncatingIfNeeded: count))
        count >>= 8
    }
    return "\(~crc):\(value.utf8.count)"
}
