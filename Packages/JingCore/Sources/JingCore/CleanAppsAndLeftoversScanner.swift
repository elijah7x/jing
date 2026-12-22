import Darwin
import Foundation

public struct CleanAppsAndLeftoversScanner: Sendable {
    public init() {}

    private func scan(_ context: CleanScanContext, _ section: String,
                      _ collect: (AppScan) -> Void) -> [RawCleanRecord] {
        FastDiskKit.withNoDatalessMaterialization {
            let scan = AppScan(context, section)
            collect(scan)
            return scan.records
        }
    }

    public func scanAppsAndUtilities(context: CleanScanContext) -> [RawCleanRecord] {
        scan(context, "Apps & utilities") { $0.apps() }
    }

    public func scanVirtualization(context: CleanScanContext) -> [RawCleanRecord] {
        scan(context, "Virtualization") { s in
            s.add(["Library/Caches/com.vmware.fusion", "Library/Caches/com.parallels.*",
                   "VirtualBox VMs/.cache", "Library/Caches/lima/download/by-url-sha256/*", ".vagrant.d/tmp/*"])
            if !context.isProcessRunning(exactCommand: "UTM") {
                s.add(["Library/Caches/com.utmapp.UTM/*", "Library/Containers/com.utmapp.UTM/Data/Library/Caches/*",
                       "Library/Containers/com.utmapp.UTM/Data/tmp/*"])
            }
            // Tart reports an external prune command, never a deletable cache root.
        }
    }

    public func scanApplicationSupport(context: CleanScanContext) -> [RawCleanRecord] {
        scan(context, "Application Support") { $0.applicationSupport() }
    }

    public func scanAppLeftovers(context: CleanScanContext) -> [RawCleanRecord] {
        scanAppLeftovers(context: context, environment: ProcessInfo.processInfo.environment) { id in
            context.spotlight(["kMDItemCFBundleIdentifier == '\(id)'"], seconds: 5)
        }
    }

    func scanAppLeftovers(context: CleanScanContext, environment: [String: String],
                          lookup: @Sendable (String) -> Data?) -> [RawCleanRecord] {
        guard context.inventoryComplete else {
            context.issues.insert(.appInventory)
            return []
        }
        let raw = environment["MOLE_ORPHAN_AGE_DAYS"] ?? ""
        let days = raw.isEmpty ? 30 : Int64(raw)
        return scan(context, "App leftovers") { $0.leftovers(days: days, lookup: lookup) }
    }

    public func scanHardwareAndSystemHints(context: CleanScanContext) -> [RawCleanRecord] {
        scan(context, "Apple Silicon") { $0.hardware() }
    }
}

// One synchronous invocation owns all mutable state. Only disk listings are shared.
private final class AppScan {
    let c: CleanScanContext
    let section: String
    let now = Int64(Date().timeIntervalSince1970)
    var records = [RawCleanRecord]()
    var seen = Set<String>()
    let support = "Library/Application Support/"
    let worker = "Service Worker/CacheStorage"

    init(_ context: CleanScanContext, _ section: String) {
        c = context
        self.section = section
    }

    func directory(_ path: String) -> Bool { CleanDisk.local(path, S_IFDIR) != nil }

    func entries(_ path: String) -> [DarwinDirEntry] {
        guard !Task.isCancelled, directory(path) else { return [] }
        return c.entries(path)
    }

    func emit(_ path: String, _ owner: String? = nil, in group: String? = nil) {
        guard !Task.isCancelled, !seen.contains(path) else { return }
        let label = group ?? section
        let record: RawCleanRecord?
        if let owner {
            record = c.makeRunningRecord(path: path, section: label, appName: owner)
        } else {
            record = c.makeCandidateRecord(path: path, section: label)
        }
        guard let record else { return }
        seen.insert(path)
        records.append(RawCleanRecord(identity: record.identity, sizeKB: record.sizeKB, count: record.count,
                                      sizeKnown: record.sizeKnown, section: record.section, path: record.path,
                                      blockingApp: record.blockingApp, needsSizing: true))
    }

    // Expand one component at a time. Never reinterpret matched names as patterns.
    func paths(_ pattern: String) -> [String] {
        var roots = [c.home]
        let parts = pattern.split(separator: "/").map(String.init)
        for (i, part) in parts.enumerated() {
            let last = i == parts.count - 1
            roots = roots.flatMap { root -> [String] in
                if part.contains("*") {
                    return entries(root).filter {
                        !$0.isSymlink && (last || $0.isDirectory) && fnmatch(part, $0.name, FNM_PERIOD) == 0
                    }.map(\.path)
                }
                let path = root + "/" + part
                return directory(path) || (last && CleanDisk.local(path, S_IFREG) != nil) ? [path] : []
            }
            if roots.isEmpty { break }
        }
        return roots
    }

    func add(_ patterns: [String], _ owner: String? = nil, in group: String? = nil) {
        for pattern in patterns {
            for path in paths(pattern) { emit(path, owner, in: group) }
        }
    }

    func running(_ names: [String]) -> Bool {
        names.contains { c.isProcessRunning(exactCommand: $0) || c.isProcessRunning(substring: "/\($0).app/") }
    }

    func communication(_ app: String, _ names: [String], _ patterns: [String]) {
        let busy = running(names)
        add(patterns, busy ? app : nil, in: busy ? "Communication" : section)
    }

    func messaging(_ app: String, _ busy: Bool, _ roots: [String]) {
        let children = roots.map { entries($0).filter { !$0.name.hasPrefix(".") && !$0.isSymlink } }
        guard children.contains(where: { !$0.isEmpty }) else { return }
        if busy {
            for root in roots { emit(root, app, in: "Communication") }
        } else {
            for child in children.joined() { emit(child.path) }
        }
    }

    func apps() {
        communication("Discord", ["Discord", "discord"], [support + "discord/Cache/*"])
        communication("Legcord", ["Legcord", "legcord"], [support + "legcord/Cache/*"])
        communication("Vesktop", ["Vesktop", "vesktop"], [support + "vesktop/sessionData/Cache/*",
                                                          support + "vesktop/sessionData/Code Cache/*"])
        communication("Slack", ["Slack"], [support + "Slack/Cache/*"])
        communication("Zoom", ["zoom.us", "Zoom"], ["Library/Caches/us.zoom.xos/*"])
        communication("Telegram", ["Telegram"], ["Library/Caches/ru.keepcoder.Telegram/*"])
        communication("WhatsApp", ["WhatsApp"], ["Library/Caches/net.whatsapp.WhatsApp/*"])
        communication("Skype", ["Skype"], ["Library/Caches/com.skype.skype/*"])
        communication("WeMeet", ["WeMeet", "Tencent Meeting", "腾讯会议"], ["Library/Caches/com.tencent.meeting/*"])
        communication("QQ", ["QQ"], ["Library/Caches/com.tencent.qq/*"])
        communication("Teams", ["Microsoft Teams", "Teams", "MSTeams"],
                      ["Library/Caches/com.microsoft.teams2/*"] + ["Cache", "Application Cache", "Code Cache",
                       "GPUCache", "logs", "tmp"].map { support + "Microsoft/Teams/" + $0 + "/*" })
        communication("DingTalk", ["DingTalk", "iDingTalk", "钉钉"],
                      ["Library/Caches/dd.work.exclusive4aliding/*", "Library/Caches/com.alibaba.AliLang.osx/*",
                       support + "iDingTalk/log/*", support + "iDingTalk/holmeslogs/*"])
        let wechat = running(["WeChat", "WeChatAppEx"])
        let wecom = running(["企业微信", "WeCom", "WXWork", "WeComAgent", "WeWorkMac"])
            || c.isProcessRunning(substring: "/Contents/MacOS/wecom-agent")
        let feishu = running(["Feishu", "Lark"])
        for (name, busy, key) in [("微信", wechat, "com.tencent.xinWeChat"), ("企业微信", wecom, "com.tencent.WeWorkMac"),
                                   ("飞书", feishu, "com.feishu.*")] {
            add(["Library/Caches/" + key + "/*"], busy ? name : nil, in: busy ? "Communication" : section)
        }
        let wx = "Library/Containers/com.tencent.xinWeChat/Data/"
        let web = wx + "Documents/app_data/radium/web/profiles/*/"
        messaging("微信", wechat, [wx + "Documents/app_data/log", wx + ".wxapplet/WMPF",
                                  web + "Cache", web + worker].flatMap(paths).filter(directory))
        let work = "Library/Containers/com.tencent.WeWorkMac/Data/"
        var roots = paths(work + "Library/Application Support/WXWork/Log").filter(directory)
        for profile in paths(work + "Documents/cefcache/*") {
            guard profile.range(of: #"/(Default|wew_[0-9]+)$"#, options: .regularExpression) != nil,
                  directory(profile + "/Cache") || directory(profile + "/" + worker) else { continue }
            roots += [worker, "Cache", "Code Cache", "GPUCache"].map { profile + "/" + $0 }.filter(directory)
        }
        messaging("企业微信", wecom, roots)
        let sandbox = "Library/Containers/com.bytedance.macos.feishu/Data/Library/"
        messaging("飞书", feishu, ["Library/Caches/LarkShell", sandbox + "Caches"].flatMap(paths).filter(directory))
        for root in [support + "LarkShell", support + "LarkInternational", sandbox + "Application Support/LarkShell"] {
            for profile in ["/aha/users/*/profile_explorer/", "/iron/users/*/profile_main/"] {
                for path in paths(root + profile + worker) where directory(path) {
                    if feishu { emit(path, "飞书", in: "Communication") } else { serviceWorker(path) }
                }
            }
        }
        for (name, profile) in [("Notion", "Notion/Partitions/*"), ("Obsidian", "obsidian")] {
            let busy = running([name])
            let base = support + profile + "/"
            add([base + "Cache/*", base + "Code Cache/*"], busy ? name : nil)
            if !busy { for path in paths(base + worker) { serviceWorker(path) } }
        }
        let figma = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"]
        add(["Library/Caches/com.figma.Desktop/*", "Library/Caches/com.figma.agent/*"] +
            figma.map { support + "Figma/DesktopProfile/*/" + $0 + "/*" }, running(["Figma"]) ? "Figma" : nil)
        add((figma + ["logs"]).map { support + "mihomo-party/" + $0 + "/*" },
            running(["mihomo-party"]) ? "mihomo-party" : nil)
        func matches(_ pattern: String) -> Bool {
            !c.processes.complete || c.processes.entries.contains { $0.arguments.range(of: pattern, options: .regularExpression) != nil ||
                $0.executablePath.range(of: pattern, options: .regularExpression) != nil }
        }
        let adobe = matches(#"^/Applications/Adobe [^/]+(/Adobe [^/]+)?[.]app/Contents/MacOS/"#)
        add(["Library/Caches/Adobe/*", "Library/Caches/com.adobe.*/*"], adobe ? "Adobe" : nil)
        let media = matches(#"/Adobe (Premiere Pro|After Effects|Media Encoder|Audition|Prelude|Character Animator|Premiere Elements|Premiere Rush)[^/]*[.]app/"#)
        add([support + "Adobe/Common/Media Cache Files/*"], media ? "Adobe" : nil)
        if !running(["VideoFusion-macOS"]) {
            for leaf in ["recognize", "frameThumbnail", "audioWave", "AlgorithmCache", "ILASDKDB", "ttsTemp", "tmp"] {
                for path in paths("Movies/JianyingPro/User Data/Cache/" + leaf) where directory(path) { emit(path) }
            }
        }
        if !running(["FTNN"]) && !matches(#"/Contents/MacOS/FTNN( |$)"#) {
            add(["Library/Containers/cn.futu.niuniu.nx/Data/Library/Application Support/LiveUpdate/mac_qtnn/*"])
        }
        if !running(["AcCoreConsole", "ADPClientService", "streamer", "Fusion Client Downloader", "Fusion 360 Client Downloader"])
            && !matches(#"com.autodesk.|/AcCoreConsole|/ADPClientService|/streamer|Autodesk Fusion|Fusion 360|Fusion360"#) {
            for path in paths("Library/Caches/com.autodesk.*") {
                let items = entries(path).filter { !$0.name.hasPrefix(".") }
                if items.isEmpty { emit(path) } else { for item in items { emit(item.path) } }
            }
            fusion()
        }
        if directory(c.home + "/" + support + "PCSX2") { add(["Library/Logs/PCSX2/*"]) }
        if directory(c.home + "/" + support + "rpcs3") { add(["Library/Caches/net.rpcs3.rpcs3/*"]) }
        for dir in ["LarkShell/update/update_downloading", "LarkInternational/update/update_downloading",
                    "Citro Labs/EgoUpdater/crx_cache", "Tabbit/TabbitUpdater/crx_cache"] {
            for path in paths(support + dir + "/*") {
                guard let info = CleanDisk.local(path, S_IFREG), info.st_mtimespec.tv_sec > 0,
                      now - Int64(info.st_mtimespec.tv_sec) >= 259200 else { continue }
                if dir.hasPrefix("Lark") && !["zip", "dmg", "pkg"].contains((path as NSString).pathExtension.lowercased()) { continue }
                emit(path)
            }
        }
        // Literal safe_clean arguments from app_caches.sh, in upstream group order.
        add([
            "Library/Caches/com.openai.chat/*",
            "Library/Caches/com.anthropic.claudefordesktop/*",
            "Library/Logs/Claude/*",
            "Library/Caches/com.lmstudio.lmstudio/*",
            "Library/Caches/com.bohemiancoding.sketch3/*",
            "Library/Application Support/com.bohemiancoding.sketch3/cache/*",
            "Library/Caches/net.telestream.screenflow10/*",
            "Library/Caches/com.apple.FinalCut/*",
            "Library/Caches/com.blackmagic-design.DaVinciResolve/*",
            "Movies/CacheClip/*",
            "Library/Caches/com.adobe.PremierePro.*/*",
            "Library/Caches/org.blenderfoundation.blender/*",
            "Library/Caches/com.maxon.cinema4d/*",
            "Library/Caches/com.sketchup.*/*",
            "Library/Caches/com.tw93.MiaoYan/*",
            "Library/Caches/com.klee.desktop/*",
            "Library/Caches/klee_desktop/*",
            "Library/Caches/com.orabrowser.app/*",
            "Library/Caches/com.filo.client/*",
            "Library/Caches/com.flomoapp.mac/*",
            "Library/Application Support/Quark/Cache/videoCache/*",
            "Library/Containers/com.ranchero.NetNewsWire-Evergreen/Data/Library/Caches/*",
            "Library/Containers/com.ideasoncanvas.mindnode/Data/Library/Caches/*",
            ".cache/kaku/*",
            "Library/Application Support/spacedrive/thumbnails/*",
            "Library/Containers/is.follow/Data/Library/Application Support/Folo/Cache/Cache_Data/*",
            "Library/Caches/com.apple.Music",
            "Library/Caches/com.apple.podcasts",
            "Library/Containers/com.apple.podcasts/Data/tmp/StreamedMedia",
            "Library/Containers/com.apple.podcasts/Data/tmp/*.heic",
            "Library/Containers/com.apple.podcasts/Data/tmp/*.img",
            "Library/Containers/com.apple.podcasts/Data/tmp/*CFNetworkDownload*.tmp",
            "Library/Caches/com.apple.TV/*",
            "Library/Caches/tv.plex.player.desktop",
            "Library/Caches/com.netease.163music",
            "Library/Caches/com.tencent.QQMusic/*",
            "Library/Caches/com.tencent.QQMusicMac/*",
            "Library/Containers/com.tencent.QQMusicMac/Data/Library/Application Support/QQMusicMac/iRRCache/*",
            "Library/Containers/com.tencent.QQMusicMac/Data/Library/Application Support/QQMusicMac/iLog/*",
            "Library/Containers/com.tencent.QQMusicMac/Data/Library/Application Support/QQMusicMac/iCache/*",
            "Library/Containers/com.tencent.QQMusicMac/Data/Library/Application Support/QQMusicMac/iTemp/*",
            "Library/Containers/com.tencent.QQMusicMac/Data/Library/Caches/*",
            "Library/Caches/com.kugou.mac/*",
            "Library/Caches/com.kuwo.mac/*",
            "Library/Caches/com.colliderli.iina",
            "Library/Caches/org.videolan.vlc",
            "Library/Caches/io.mpv",
            "Library/Caches/com.iqiyi.player",
            "Library/Caches/com.tencent.tenvideo",
            "Library/Containers/com.tencent.tenvideo/Data/Library/Application Support/Upgrade/*",
            "Library/Containers/com.tencent.tenvideo/Data/Library/Application Support/VideoNative/*",
            "Library/Containers/com.tencent.tenvideo/Data/Library/Application Support/documentCache/*",
            "Library/Caches/tv.danmaku.bili/*",
            "Library/Caches/com.douyu.*/*",
            "Library/Caches/com.huya.*/*",
            "Library/Containers/com.wuziqi.SenPlayer/Data/tmp/videoCache/*",
            "Library/Caches/smart.stremio*/*",
            "Library/Application Support/stremio/stremio-server/stremio-cache/*",
            "Library/Caches/net.xmac.aria2gui",
            "Library/Caches/org.m0k.transmission",
            "Library/Caches/com.qbittorrent.qBittorrent",
            "Library/Caches/com.downie.Downie-*",
            "Library/Caches/com.folx.*/*",
            "Library/Caches/com.charlessoft.pacifist/*",
            "Library/Caches/com.valvesoftware.steam/*",
            "Library/Application Support/Steam/htmlcache/*",
            "Library/Application Support/Steam/appcache/*",
            "Library/Application Support/Steam/depotcache/*",
            "Library/Application Support/Steam/steamapps/shadercache/*",
            "Library/Application Support/Steam/logs/*",
            "Library/Caches/com.epicgames.EpicGamesLauncher/*",
            "Library/Caches/com.blizzard.Battle.net/*",
            "Library/Application Support/Battle.net/Cache/*",
            "Library/Caches/com.ea.*/*",
            "Library/Caches/com.gog.galaxy/*",
            "Library/Caches/com.riotgames.*/*",
            "Library/Application Support/minecraft/logs/*",
            "Library/Application Support/minecraft/crash-reports/*",
            "Library/Application Support/minecraft/webcache/*",
            "Library/Application Support/minecraft/webcache2/*",
            ".lunarclient/game-cache/*",
            ".lunarclient/launcher-cache/*",
            ".lunarclient/logs/*",
            ".lunarclient/offline/*/logs/*",
            ".lunarclient/offline/files/*/logs/*",
            "Library/Caches/net.pcsx2.PCSX2/*",
            "Library/Application Support/PCSX2/cache/*",
            "Library/Application Support/rpcs3/logs/*",
            "Library/Caches/com.youdao.YoudaoDict",
            "Library/Caches/com.eudic.*",
            "Library/Caches/com.bob-build.Bob",
            "Library/Caches/com.cleanshot.*",
            "Library/Caches/com.reincubate.camo",
            "Library/Caches/com.xnipapp.xnip",
            "Library/Caches/com.readdle.smartemail-Mac",
            "Library/Caches/com.airmail.*",
            "Library/Caches/com.todoist.mac.Todoist",
            "Library/Caches/com.any.do.*",
            ".zcompdump*",
            ".lesshst",
            ".viminfo.tmp",
            ".cacher/logs/*",
            ".kite/logs/*",
            "Library/Caches/dev.warp.Warp-Stable/*",
            "Library/Logs/warp.log",
            "Library/Caches/SentryCrash/Warp/*",
            "Library/Caches/com.mitchellh.ghostty/*",
            "Library/Caches/com.runjuu.Input-Source-Pro/*",
            "Library/Caches/macos-wakatime.WakaTime/*",
            "Library/Application Support/WeType/com.onevcat.Kingfisher.ImageCache.WeType/*",
            "Library/Application Support/WeType/DictUpdate/*",
            "Library/Caches/ws.stash.app.mac/*",
            "Library/Caches/notion.id/*",
            "Library/Caches/md.obsidian/*",
            "Library/Caches/com.logseq.*/*",
            "Library/Caches/com.bear-writer.*/*",
            "Library/Caches/com.evernote.*/*",
            "Library/Caches/com.yinxiang.*/*",
            "Library/Caches/com.runningwithcrayons.Alfred/*",
            "Library/Caches/cx.c3.theunarchiver/*",
            "Library/Caches/com.teamviewer.*/*",
            "Library/Caches/com.anydesk.*/*",
            "Library/Caches/com.todesk.*/*",
            "Library/Caches/com.sunlogin.*/*",
        ])
    }

    func plist(_ path: String) -> [String: Any]? {
        guard CleanDisk.local(path, S_IFREG) != nil, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    func fusion() {
        guard let root = paths(support + "Autodesk/webdeploy/production").first else { return }
        func version(_ path: String) -> [Int]? {
            let apps = ["Autodesk Fusion.app", "Autodesk Fusion 360.app"].map { path + "/" + $0 }.filter(directory)
            guard apps.count == 1 else { return nil }
            let contents = apps[0] + "/Contents"
            guard directory(contents), directory(contents + "/MacOS"), let info = plist(contents + "/Info.plist"),
                  info["CFBundleIdentifier"] as? String == "com.autodesk.fusion360",
                  let binary = info["CFBundleExecutable"] as? String,
                  ["Autodesk Fusion", "Autodesk Fusion 360"].contains(binary),
                  CleanDisk.local(contents + "/MacOS/" + binary, S_IFREG) != nil,
                  access(contents + "/MacOS/" + binary, X_OK) == 0,
                  let v = info["CFBundleVersion"] as? String,
                  v.range(of: #"^[0-9]{1,9}(\.[0-9]{1,9})*$"#, options: .regularExpression) != nil else { return nil }
            var parts = v.split(separator: ".").compactMap { Int($0) }
            while parts.last == 0 { parts.removeLast() }
            return parts
        }
        func current() -> String? {
            let alias = URL(fileURLWithPath: root + "/Autodesk Fusion.app")
            let target = alias.resolvingSymlinksInPath()
            let resolved = target.path == alias.path
                ? (try? URL(resolvingAliasFileAt: alias, options: [.withoutUI, .withoutMounting])) : target
            guard let resolved else { return nil }
            let dir = ["Autodesk Fusion.app", "Autodesk Fusion 360.app"].contains(resolved.lastPathComponent)
                ? resolved.deletingLastPathComponent() : resolved
            guard dir.deletingLastPathComponent().path == root,
                  dir.lastPathComponent.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
                  directory(dir.path) else { return nil }
            return dir.path
        }
        guard let active = current(), let v = version(active), current() == active else { return }
        for item in entries(root) where item.isDirectory && item.path != active {
            guard item.name.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
                  let old = version(item.path), old.lexicographicallyPrecedes(v), current() == active else { continue }
            emit(item.path)
        }
    }

    enum Lock { case idle, busy, unknown }

    func lock(_ path: String) -> Lock {
        guard c.processes.complete else { return .unknown }
        let link = path + "/SingletonLock"
        var st = stat()
        if lstat(link, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK {
            guard let value = try? FileManager.default.destinationOfSymbolicLink(atPath: link),
                  let pid = Int32(value.components(separatedBy: "-").last ?? ""), pid > 0 else { return .unknown }
            return kill(pid, 0) == 0 || errno == EPERM || c.processes.entries.contains { $0.pid == pid } ? .busy : .idle
        }
        guard directory(path + "/Code Cache") || directory(path + "/GPUCache") else { return .idle }
        let flag = "--user-data-dir=" + path
        return c.processes.entries.contains { $0.arguments.hasSuffix(flag) || $0.arguments.contains(flag + " --") } ? .busy : .idle
    }

    func serviceWorker(_ path: String) {
        let prefix = c.home + "/" + support
        if path.hasPrefix(prefix) {
            var parent = String(prefix.dropLast())
            for part in path.dropFirst(prefix.count).split(separator: "/").prefix(3) {
                parent += "/" + part
                guard lock(parent) == .idle else { return }
            }
        }
        let domains = ["capcut.com", "photopea.com", "pixlr.com", "docs.google.com", "sheets.google.com",
                       "slides.google.com", "drive.google.com", "mail.google.com", "github.com", "gitlab.com",
                       "codepen.io", "codesandbox.io", "replit.com", "stackblitz.com", "notion.so", "figma.com",
                       "linear.app", "excalidraw.com"]
        let host = try? NSRegularExpression(pattern: #"https?://[A-Za-z0-9.-]+"#)
        for origin in entries(path) where origin.isDirectory {
            let index = origin.path + "/index.txt"
            if CleanDisk.local(index, S_IFREG) != nil {
                guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: index)), let host else { continue }
                let text = String(decoding: bytes, as: UTF8.self)
                let matches = host.matches(in: text, range: NSRange(text.startIndex..., in: text))
                if matches.contains(where: { match in
                    let url = (text as NSString).substring(with: match.range)
                    return domains.contains { url.contains($0) }
                }) { continue }
            }
            for cache in entries(origin.path) where cache.isDirectory {
                if let r = cache.name.range(of: #"[a-zA-Z0-9][-a-zA-Z0-9]*\.[a-zA-Z]{2,}"#, options: .regularExpression),
                   domains.contains(where: { cache.name[r].contains($0) }) { continue }
                emit(cache.path)
            }
        }
    }

    func applicationSupport() {
        let markers = ["Code Cache", "GPUCache", "DawnCache", "GrShaderCache", "GraphiteDawnCache",
                       "DawnGraphiteCache", "DawnWebGPUCache"]
        func collect(_ path: String, _ owner: String? = nil, _ label: String? = nil) {
            guard !c.whitelist.protects(path), !c.shouldProtectPath(path) else { return }
            let items = entries(path)
            if items.count > 100 { emit(path, owner, in: label) }
            else { for item in items where !item.isSymlink { emit(item.path, owner, in: label) } }
        }
        for path in paths(support + "*") where directory(path) {
            let name = (path as NSString).lastPathComponent
            guard !c.whitelist.protects(path), !c.shouldProtectPath(path), !c.shouldProtectData(name),
                  !c.shouldProtectData(name.lowercased()), !c.isCriticalSystemComponent(name) else { continue }
            let found = Set(entries(path).map(\.name))
            guard !found.isDisjoint(with: markers + ["Crashpad"]) else { continue }
            let state = lock(path)
            guard state != .unknown else { continue }
            let messaging = ["larkshell": "飞书", "larkinternational": "飞书", "feishu": "飞书", "lark": "飞书",
                             "wechat": "微信", "wecom": "企业微信", "slack": "Slack", "discord": "Discord",
                             "teams": "Teams", "microsoft teams": "Teams"]
            let app = messaging[name.lowercased()]
            let busy = state == .busy || running(app == "飞书" ? ["Feishu", "Lark"] : [name, app ?? name])
            let owner = busy ? (app ?? (name == "obsidian" ? "Obsidian" : name)) : nil
            for leaf in markers + ["Cache", "CachedData", "Crashpad/completed"] {
                if leaf.contains("/") && !directory(path + "/Crashpad") { continue }
                collect(path + "/" + leaf, owner, busy && app != nil ? "Communication" : section)
            }
        }
        for path in paths("Library/Group Containers/group.com.apple.contentdelivery/Logs") +
            paths("Library/Group Containers/group.com.apple.contentdelivery/Library/Logs") { collect(path) }
    }

    func probe(_ executable: String, _ args: [String], seconds: Double = 2) -> String? {
        if executable == "/usr/bin/mdfind" {
            return c.spotlight(args, seconds: seconds).map { String(decoding: $0, as: UTF8.self) }
        }
        return CleanDisk.run(executable, args, until: CleanDisk.now + seconds, home: c.home)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private final class LookupResults: @unchecked Sendable {
        private let lock = NSLock()
        private var missing = Set<String>()
        func add(_ id: String) { _ = lock.withLock { missing.insert(id) } }
        func contains(_ id: String) -> Bool { lock.withLock { missing.contains(id) } }
    }

    // A failed lookup proves nothing, so the app counts as installed.
    func absent(_ id: String, lookup: (String) -> Data?) -> Bool {
        guard !c.installedBundleIDs.contains(id), !c.isProcessRunning(substring: id) else { return false }
        guard let output = lookup(id) else {
            c.issues.insert(.appInventory)
            return false
        }
        return output.isEmpty
    }

    func resolve(_ candidates: [(path: String, id: String)], lookup: @Sendable (String) -> Data?) {
        let results = LookupResults()
        var ids = Set<String>()
        for (_, id) in candidates where !c.installedBundleIDs.contains(id) && !c.isProcessRunning(substring: id) {
            if id.range(of: #"^[A-Za-z0-9][-A-Za-z0-9]*(\.[A-Za-z0-9][-A-Za-z0-9]*)+$"#,
                        options: .regularExpression) == nil {
                results.add(id)
            } else {
                ids.insert(id)
            }
        }
        let queries = Array(ids)
        let workers = min(4, queries.count)
        let issues = c.issues
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for i in stride(from: worker, to: queries.count, by: workers) {
                guard !Task.isCancelled else { return }
                guard let output = lookup(queries[i]) else {
                    issues.insert(.appInventory)
                    continue
                }
                if output.isEmpty { results.add(queries[i]) }
            }
        }
        for (path, id) in candidates where results.contains(id) {
            guard let size = FastDiskKit.physicalSizeKB(at: path) else {
                c.unreadable(path, error: errno)
                continue
            }
            if size > 0, let row = c.makeCandidateRecord(path: path, section: section, sizeKB: size),
               seen.insert(path).inserted { records.append(row) }
        }
    }

    // The age proof needs a complete walk, including hidden files and the root.
    var ageBudget: Double = 60
    func stale(_ path: String, days: Int64) -> Bool {
        let start = CleanDisk.now
        defer { ageBudget -= CleanDisk.now - start }
        let deadline = start + min(5, ageBudget)
        var pending = [path]
        while let p = pending.popLast() {
            var st = stat()
            guard !Task.isCancelled else { return false }
            guard CleanDisk.now < deadline else {
                c.issues.insert(.unreadable)
                return false
            }
            guard lstat(p, &st) == 0, now - Int64(st.st_mtimespec.tv_sec) >= days * 86400 else { return false }
            if st.st_mode & S_IFMT == S_IFDIR {
                guard access(p, X_OK) == 0, let names = CleanDisk.names(p, until: deadline) else {
                    c.unreadable(p, error: errno)
                    return false
                }
                pending += names.map { p + "/" + $0 }
            }
        }
        return true
    }

    func leftovers(days: Int64?, lookup: @Sendable (String) -> Data?) {
        var candidates = [(String, String)]()
        let forbidden = ["1password", "keychain", "bitwarden", "lastpass", "keepass", "dashlane", "enpass",
                         "ssh", "gpg", "gnupg"]
        let system = ["loginwindow", "dock", "systempreferences", "systemsettings", "settings",
                      "controlcenter", "finder", "safari"]
        if access(c.home + "/Library/Caches", R_OK | X_OK) == 0 {
            if !running(["Claude"]) {
                for path in paths(support + "Claude/vm_bundles/*.bundle") where directory(path) {
                    if stale(path, days: 7) { candidates.append((path, "com.anthropic.claudefordesktop")) }
                }
            }
            // apps.sh resource_types intentionally excludes web stores and cookies.
            for root in ["Caches", "Logs", "Saved Application State"] {
                let patterns = root == "Saved Application State" ? ["*.savedState"] : ["com.*", "org.*", "net.*", "io.*"]
                for pattern in patterns {
                    for path in paths("Library/" + root + "/" + pattern).prefix(100) {
                        var id = (path as NSString).lastPathComponent
                        for suffix in [".savedState", ".binarycookies", ".plist"] where id.hasSuffix(suffix) {
                            id.removeLast(suffix.count)
                        }
                        let lower = id.lowercased()
                        guard !id.isEmpty, !system.contains(lower), !lower.hasPrefix("com.apple."),
                              !forbidden.contains(where: { lower.contains($0) }), !c.isCriticalSystemComponent(id),
                              !c.shouldProtectData(id), !c.whitelist.protects(path), !c.shouldProtectPath(path),
                              !c.installedBundleIDs.contains(id), !c.isProcessRunning(exactCommand: String(id.split(separator: ".").last ?? "")),
                              let days, days >= 0, days <= Int64.max / 86400, stale(path, days: days) else { continue }
                        candidates.append((path, id))
                    }
                }
            }
        } else {
            c.unreadable(c.home + "/Library/Caches", error: errno)
        }
        resolve(candidates, lookup: lookup)
        services(lookup: lookup)
        let locations = ["/Applications", c.home + "/Applications", "/Applications/Setapp",
                         c.home + "/" + support + "Setapp/Applications"]
        guard !locations.contains(where: { access($0 + "/CleanMyMac X.app", F_OK) == 0 }) else { return }
        let metadata = ".com.apple.containermanagerd.metadata.plist"
        for pattern in ["com.macpaw.CleanMyMac*", "*.com.macpaw.CleanMyMac*"] {
            for path in paths("Library/Containers/" + pattern) where directory(path) {
                guard CleanDisk.local(path + "/" + metadata, S_IFREG) != nil,
                      CleanDisk.names(path, until: CleanDisk.now + 2) == [metadata] else { continue }
                guard absent((path as NSString).lastPathComponent, lookup: lookup) else { continue }
                emit(path)
            }
        }
    }

    func services(lookup: (String) -> Data?) {
        let env = ProcessInfo.processInfo.environment
        guard env["SYSTEM_CLEAN"] != "false", env["MOLE_TEST_MODE"] != "1", env["MOLE_TEST_NO_AUTH"] != "1",
              !c.installedBundleIDs.isEmpty, probe("/usr/bin/sudo", ["-n", "/usr/bin/true"]) != nil else { return }
        let deadline = CleanDisk.now + 60
        let installed = Set(c.installedBundleIDs.map { $0.lowercased() })
        func claimed(_ label: String) -> Bool {
            var parts = label.lowercased().components(separatedBy: ".")
            repeat {
                if installed.contains(parts.joined(separator: ".")) { return true }
                parts.removeLast()
            } while parts.count >= 3
            return false
        }
        let vendors = """
        mdm jamf crowdstrike sentinelone carbonblack defender eset sophos littlesnitch tailscale wireguard
        protonvpn nordvpn mullvad surge clash mihomo puppetlabs puppethelper com.puppet. com.google.santa
        com.northpolesec.santa com.objective-see. kandji mosyle addigy com.microsoft.intune malwarebytes
        com.avast.aafm com.avast.avast com.avast.hub com.avg.hub avgantivirus kaspersky intego
        com.trendmicro.tmsm com.trendmicro.icore com.alibaba.security. teamviewer com.sentinel-labs.
        com.paloaltonetworks. com.cisco.anyconnect com.cisco.secureclient
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let exceptions: [(String, [String])] = [
            ("com.sogou.*", ["/Library/Input Methods/SogouInput.app"]),
            ("com.west2online.ClashX.*", ["/Applications/ClashX.app"]),
            ("com.clashmac.*", ["/Applications/ClashMac.app"]),
            ("com.nektony.AC*", ["/Applications/App Cleaner & Uninstaller.app"]),
            ("cn.i4tools.*", ["/Applications/i4Tools.app"]),
            ("com.macpaw.CleanMyMac*", ["/Applications/CleanMyMac X.app"]),
            ("org.wireshark.ChmodBPF", ["/Applications/Wireshark.app"]),
            ("us.zoom.*", ["/Applications/zoom.us.app"]),
            ("it.remote.cli", ["/Applications/Remote.It.app"]),
            ("com.docker.*", ["/Applications/Docker.app"]),
            ("netbird", ["/usr/local/bin/netbird"]),
            ("com.dortania.opencore-legacy-patcher*", ["/Applications/OpenCore-Patcher.app", "/Library/Application Support/Dortania/OpenCore-Patcher.app"]),
            ("com.intego.*", ["/Library/Intego", "/Applications/Intego", "/Library/Application Support/Intego"]),
            ("com.symantec.*", []),
            ("com.broadcom.*", []),
            ("com.microsoft.autoupdate.helper", []),
            ("homebrew.mxcl.*", []),
            ("sh.brew.*", []),
        ]
        func protected(_ id: String, _ file: String) -> Bool {
            let identity = (id + "\n" + file).lowercased()
            if id.hasPrefix("com.apple.") || vendors.contains(where: { identity.contains($0) }) { return true }
            for (pattern, locations) in exceptions where fnmatch(pattern, id, 0) == 0 {
                if locations.isEmpty || !absent(id, lookup: lookup) { return true }
                for path in locations {
                    if access(path, F_OK) == 0 || directory(c.home + path) { return true }
                    if path.hasPrefix("/Applications/") && directory("/Applications/Setapp/" + (path as NSString).lastPathComponent) { return true }
                }
            }
            return false
        }
        let helperRoot = "/Library/PrivilegedHelperTools"
        let requirement = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        func orphanHelper(_ id: String, _ binary: String) -> Bool {
            guard id.range(of: #"^(com|org|net|io)\.[a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil,
                  !claimed(id), !c.isProcessRunning(substring: id),
                  probe("/usr/bin/mdfind", ["-onlyin", "/System/Library/CoreServices",
                    "kMDItemCFBundleIdentifier == 'com.apple.finder'"])?.contains("/System/Library/CoreServices/Finder.app") == true,
                  probe("/usr/bin/codesign", ["--verify", "-R=" + requirement, binary]) != nil else { return false }
            let lower = id.lowercased()
            var ids = [lower]
            for suffix in [".helper", ".daemon", ".agent", ".xpc", ".service"] where lower.hasSuffix(suffix) {
                ids.append(String(lower.dropLast(suffix.count)))
            }
            let query = ids.map { "kMDItemCFBundleIdentifier == '\($0)'c" }.joined(separator: " || ")
            guard probe("/usr/bin/mdfind", [query]) == "" else { return false }
            if lower.hasPrefix("com.microsoft.office.licensingv") {
                ids += ["word", "excel", "powerpoint", "outlook", "onenote"].map { "com.microsoft." + $0 }
            }
            let roots = ["/Applications", "/Applications/Setapp", "/Applications/Utilities", "/System/Applications",
                         "/System/Applications/Utilities", c.home + "/Applications", c.home + "/" + support + "Setapp/Applications",
                         "/opt/homebrew/Caskroom", "/usr/local/Caskroom", "/Library/Input Methods", c.home + "/Library/Input Methods"]
            for root in roots {
                var st = stat()
                if lstat(root, &st) != 0 {
                    if errno == ENOENT || errno == ENOTDIR { continue }
                    return false
                }
                var pending = [(root, root.hasSuffix("/Caskroom") || root.hasSuffix("/Setapp/Applications") ? 3 : 1)]
                while let (dir, depth) = pending.popLast() {
                    guard let names = CleanDisk.names(dir, until: deadline) else { return false }
                    for name in names {
                        let app = dir + "/" + name
                        if depth > 1 && directory(app) { pending.append((app, depth - 1)) }
                        guard name.lowercased().hasSuffix(".app") else { continue }
                        if access(app + "/Contents/Library/LaunchServices/" + id, F_OK) == 0 { return false }
                        let info = app + (directory(app + "/Contents") ? "/Contents" : "") + "/Info.plist"
                        guard let bundle = plist(info)?["CFBundleIdentifier"] as? String, !bundle.isEmpty,
                              !ids.contains(bundle.lowercased()) else { return false }
                    }
                }
            }
            return true
        }
        for dir in ["/Library/LaunchDaemons", "/Library/LaunchAgents"] {
            for item in entries(dir) where item.isRegularFile && item.name.hasSuffix(".plist") {
                guard CleanDisk.now < deadline else { return }
                let id = String(item.name.dropLast(6))
                guard let info = plist(item.path),
                      let path = (info["Program"] as? String) ?? (info["ProgramArguments"] as? [String])?.first,
                      CleanDisk.valid(path), !protected(id, (path as NSString).lastPathComponent) else { continue }
                if path.hasPrefix(helperRoot + "/") && path.lowercased().contains(".app/contents/macos/") { continue }
                let exists = access(path, F_OK) == 0
                let lookupError = errno
                if exists {
                    guard path.hasPrefix(helperRoot + "/") else { continue }
                    var helper = (path as NSString).lastPathComponent
                    if let r = path.range(of: ".bundle/Contents/MacOS/") {
                        let bundle = String(path[..<r.lowerBound]) + ".bundle"
                        helper = (plist(bundle + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String)
                            ?? String((bundle as NSString).lastPathComponent.dropLast(7))
                    }
                    guard orphanHelper(helper, path) else { continue }
                } else {
                    let folded = path.lowercased()
                    guard lookupError == ENOENT || lookupError == ENOTDIR, !claimed(id), !path.hasPrefix("/."),
                          !path.contains("//"), !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                          folded != "/volumes", !folded.hasPrefix("/volumes/"),
                          path.range(of: #"^/(usr/local/|opt/homebrew/(opt/.+/)?|usr/)?s?bin/|^/usr/libexec/"#,
                                     options: .regularExpression) == nil,
                          probe("/usr/bin/sudo", ["-n", "/bin/test", "!", "-e", path]) != nil else { continue }
                }
                emit(item.path)
            }
        }
        let skip = "json cfg conf me2me_enabled log dat db xml yml yaml ini txt pid sock lock".split(separator: " ").map(String.init)
        for file in entries(helperRoot) where file.isRegularFile {
            guard CleanDisk.now < deadline else { return }
            let id = file.name.hasSuffix(".plist") ? String(file.name.dropLast(6)) : file.name
            if skip.contains((file.name as NSString).pathExtension) || protected(id, file.name) { continue }
            if orphanHelper(id, helperRoot + "/" + id) { emit(file.path) }
        }
    }

    func hardware() {
        #if arch(arm64)
        emit("/Library/Apple/usr/share/rosetta/rosetta_update_bundle")
        add(["Library/Caches/com.apple.rosetta.update", "Library/Caches/com.apple.amp.mediasevicesd"])
        #endif
        var firmware = [String]()
        for device in ["iPhone", "iPad", "iPod", "Apple TV"] {
            for dir in paths("Library/iTunes/" + device + " Software Updates") {
                firmware += entries(dir).filter { $0.isRegularFile && $0.name.hasSuffix(".ipsw") }.map(\.path)
            }
        }
        var pending = paths("Library/Group Containers/*.group.com.apple.configurator")
        while let dir = pending.popLast() {
            for item in entries(dir) {
                if item.isDirectory { pending.append(item.path) }
                if item.isRegularFile && item.name.hasSuffix(".ipsw") { firmware.append(item.path) }
            }
        }
        if !firmware.isEmpty { scanFirmware(firmware) }
        timeMachine()
    }

    func scanFirmware(_ files: [String]) {
        let lsof = "/usr/sbin/lsof"
        var tool = lsof
        var prefix = [String]()
        func visible() -> Bool {
            guard let output = probe(tool, prefix + ["-F", "pu", "-p", "1"]) else { return false }
            let fields = output.split(separator: "\n")
            return fields.contains("p1") && fields.contains("u0")
        }
        if !visible() {
            let env = ProcessInfo.processInfo.environment
            guard env["MOLE_TEST_MODE"] != "1", env["MOLE_TEST_NO_AUTH"] != "1" else { return }
            tool = "/usr/bin/sudo"
            prefix = ["-n", lsof]
            guard visible() else { return }
        }
        // Unlike the other probes, only status 1 with no diagnostics proves idle.
        func idle(_ path: String) -> Bool {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: tool)
            task.arguments = prefix + ["-F", "n", "--", path]
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = pipe
            task.standardError = pipe.fileHandleForWriting
            let done = DispatchSemaphore(value: 0)
            task.terminationHandler = { _ in done.signal() }
            do { try task.run() } catch { return false }
            try? pipe.fileHandleForWriting.close()
            guard done.wait(timeout: .now() + 2) == .success else {
                if task.isRunning { kill(task.processIdentifier, SIGKILL) }
                return false
            }
            return task.terminationStatus == 1 && pipe.fileHandleForReading.availableData.isEmpty
        }
        for file in files {
            let parent = (file as NSString).deletingLastPathComponent
            guard !Task.isCancelled, !c.whitelist.protects(file), !c.shouldProtectPath(file),
                  let before = CleanDisk.local(file, S_IFREG), let dir = CleanDisk.local(parent, S_IFDIR),
                  idle(file), idle(file), let after = CleanDisk.local(file, S_IFREG),
                  let current = CleanDisk.local(parent, S_IFDIR),
                  CleanDisk.identity(before) == CleanDisk.identity(after),
                  CleanDisk.identity(dir) == CleanDisk.identity(current) else { continue }
            emit(file, in: "Device backups & firmware")
        }
    }

    func timeMachine() {
        let tm = "/usr/bin/tmutil"
        guard let enabled = plist("/Library/Preferences/com.apple.TimeMachine.plist")?["AutoBackup"] as? NSNumber,
              ["0", "1"].contains(enabled.stringValue),
              let destinations = probe(tm, ["destinationinfo"]), !destinations.contains("No destinations configured"),
              let status = probe(tm, ["status"]),
              status.range(of: #"(?m)(^|\s)("Running"|Running)\s*=\s*0(\s*;|$)"#, options: .regularExpression) != nil,
              status.range(of: #"(?m)(^|\s)("Running"|Running)\s*=\s*1(\s*;|$)"#, options: .regularExpression) == nil else { return }
        let deadline = CleanDisk.now + 60
        func scanBackup(_ root: String) {
            let limit = min(deadline, CleanDisk.now + 15)
            var pending = [(root, 3)]
            var candidates = [String]()
            while let (dir, depth) = pending.popLast() {
                guard let names = CleanDisk.names(dir, until: limit) else { return }
                for name in names {
                    let path = dir + "/" + name
                    guard let info = CleanDisk.local(path, S_IFDIR) else { continue }
                    if depth > 1 { pending.append((path, depth - 1)) }
                    if (name.hasSuffix(".inProgress") || name.hasSuffix(".inprogress")),
                       info.st_mtimespec.tv_sec > 0, now - Int64(info.st_mtimespec.tv_sec) >= 48 * 3600 {
                        candidates.append(path)
                    }
                }
            }
            for path in candidates { emit(path, in: "Time Machine") }
        }
        guard let mounts = probe("/sbin/mount", []) else { return }
        for volume in entries("/Volumes") where volume.isDirectory && !volume.name.hasPrefix(".") {
            guard CleanDisk.now < deadline else { return }
            let db = volume.path + "/Backups.backupdb"
            guard volume.name != "MacintoshHD", directory(db) || directory(volume.path + "/.MobileBackups"),
                  let line = mounts.split(separator: "\n").last(where: { $0.contains(" on " + volume.path + " (") }),
                  let options = line.split(separator: "(").last,
                  let fs = options.split(whereSeparator: { $0 == "," || $0 == ")" }).first,
                  !["nfs", "smbfs", "afpfs", "cifs", "webdav", "unknown"].contains(String(fs)) else { continue }
            if directory(db) { scanBackup(db) }
            let bundles = entries(volume.path).filter {
                $0.isDirectory && !$0.name.hasPrefix(".") && ($0.name.hasSuffix(".backupbundle") || $0.name.hasSuffix(".sparsebundle"))
            }
            guard !bundles.isEmpty, let data = CleanDisk.run("/usr/bin/hdiutil", ["info", "-plist"], until: min(deadline, CleanDisk.now + 5)),
                  let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let images = info["images"] as? [[String: Any]] else { continue }
            for image in images {
                guard let path = image["image-path"] as? String, bundles.contains(where: { $0.path == path }),
                      let entities = image["system-entities"] as? [[String: Any]],
                      let mount = entities.compactMap({ $0["mount-point"] as? String }).first,
                      mount.hasPrefix("/Volumes/"), directory(mount) else { continue }
                scanBackup(mount)
            }
        }
    }
}
