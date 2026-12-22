import Darwin
import Foundation
import CoreFoundation
import os

public struct CleanDeveloperScanner: Sendable {
    private let projectTimeout: TimeInterval?

    public init() { projectTimeout = nil }
    init(projectTimeout: TimeInterval) { self.projectTimeout = projectTimeout }

    public func scanDeveloperTools(context: CleanScanContext) async -> [RawCleanRecord] {
        let roots = FastDiskKit.withNoDatalessMaterialization { DeveloperPlan(context).projectRoots() }
        let targets = await withTaskGroup(of: (Int, [String]).self) { group in
            var results = Array(repeating: [String](), count: roots.count)
            func enqueue(_ index: Int) {
                guard roots.indices.contains(index) else { return }
                group.addTask {
                    FastDiskKit.withNoDatalessMaterialization {
                        (index, DeveloperPlan(context).projectTargets(roots[index], timeout: self.projectTimeout))
                    }
                }
            }
            for i in 0..<4 { enqueue(i) }
            var next = 4
            for await (index, paths) in group {
                results[index] = paths
                if !Task.isCancelled { enqueue(next) }
                next += 1
            }
            return results.flatMap { $0 }
        }
        return FastDiskKit.withNoDatalessMaterialization {
            DeveloperPlan(context).scan(projects: targets)
        }
    }
}

// Mutable state is confined to one synchronous traversal. No sizes are measured here.
private final class DeveloperPlan {
    let context: CleanScanContext
    let home: String
    let env = ProcessInfo.processInfo.environment
    let now = Int64(Date().timeIntervalSince1970)
    let section = "Developer tools"
    var rows = [RawCleanRecord]()
    var seen = Set<String>()
    var live = [String: Bool]()
    let support = "Library/Application Support/"
    let worker = "Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker"
    let chromium = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"]

    init(_ context: CleanScanContext) {
        self.context = context
        home = context.home
    }

    func scan(projects: [String]) -> [RawCleanRecord] {
        packages()
        for path in projects { emit(path) }
        mobile()
        agents()
        editors()
        temporaryFiles()
        serviceLogs()
        return rows
    }

    func absolute(_ path: String) -> String {
        path.hasPrefix("/") ? path : home + "/" + path
    }

    func physical(_ path: String) -> String? {
        guard let p = realpath(absolute(path), nil) else { return nil }
        defer { free(p) }
        return String(validatingCString: p)
    }

    func directory(_ path: String) -> Bool {
        CleanDisk.local(absolute(path), S_IFDIR) != nil
    }

    func children(_ path: String, hidden: Bool = false) -> [DarwinDirEntry] {
        let root = absolute(path)
        guard !Task.isCancelled, directory(root), let real = physical(root) else { return [] }
        let normalizedReal = real.hasPrefix("/private/var/") && root.hasPrefix("/var/")
            ? String(real.dropFirst(8))
            : real
        guard normalizedReal == root else { return [] }
        return context.entries(root).filter {
            !$0.isSymlink && (hidden || !$0.name.hasPrefix("."))
        }
    }

    func active(_ name: String) -> Bool {
        if let value = live[name] { return value }
        let value = context.isProcessRunning(exactCommand: name)
            || context.isProcessRunning(substring: "/\(name).app/")
        live[name] = value
        return value
    }

    func lock(_ app: String, _ commands: [String] = [], arguments: [String] = []) -> String? {
        if active(app) || commands.contains(where: active)
            || arguments.contains(where: { context.isProcessRunning(substring: $0) }) { return app }
        return nil
    }

    func emit(_ path: String, _ blocker: String? = nil) {
        let p = absolute(path)
        guard !Task.isCancelled, !seen.contains(p) else { return }
        let row: RawCleanRecord?
        if let blocker {
            row = context.makeRunningRecord(path: p, section: section, appName: blocker)
        } else {
            row = context.makeCandidateRecord(path: p, section: section)
        }
        guard let row else { return }
        seen.insert(p)
        rows.append(row.needsSizing ? row : RawCleanRecord(identity: row.identity, sizeKB: row.sizeKB,
            count: row.count, sizeKnown: row.sizeKnown, section: row.section, path: row.path,
            blockingApp: row.blockingApp, needsSizing: true))
    }

    // safe_clean root/* expands only visible children. Expand intermediate
    // wildcards one component at a time, never interpreting a discovered name.
    func contents(_ roots: [String], _ blocker: String? = nil, hidden: Bool = false) {
        for root in roots {
            for entry in children(root, hidden: hidden) { emit(entry.path, blocker) }
        }
    }

    func installed(_ executable: String) -> Bool {
        (env["PATH"] ?? "").split(separator: ":").contains {
            $0.hasPrefix("/") && access(String($0) + "/" + executable, X_OK) == 0
        }
    }

    func toolRoot(_ key: String, _ fallback: String) -> String? {
        guard let raw = env[key], !raw.isEmpty else { return absolute(fallback) }
        guard CleanDisk.valid(raw), !raw.split(separator: "/").contains("..") else { return nil }
        let p = (raw as NSString).standardizingPath
        guard p.hasPrefix(home + "/"), physical(p) == p, directory(p) else { return nil }
        let relative = String(p.dropFirst(home.count + 1)).lowercased()
        let parts = relative.split(separator: "/")
        guard !["library", ".cache", ".local", "documents", "desktop", "downloads", "applications",
                "pictures", "movies", "music", "public", ".config", ".local/share", ".local/state",
                ".local/bin", ".claude", ".codex"].contains(relative),
              !(parts.first == "library" && parts.count == 2),
              ![".ssh", ".gnupg", ".aws"].contains(String(parts.first ?? "")) else { return nil }
        return p
    }

    func packages() {
        // Owner CLI "would clean" messages (including Go, conda, pip, pnpm
        // store prune and Nix GC) do not create path records.
        var npm = [home + "/.npm"]
        if let custom = toolRoot("npm_config_cache", ".npm"), custom != npm[0] { npm.append(custom) }
        for root in npm { contents(["_cacache", "_logs", "_prebuilds"].map { root + "/" + $0 }) }
        for e in children("Library/Caches/pnpm") where e.name.hasPrefix("metadata") { contents([e.path]) }
        if !installed("corepack"), let root = toolRoot("COREPACK_HOME", ".cache/node/corepack"),
           root == home + "/.cache/node/corepack" || directory(root + "/v1")
            || CleanDisk.local(root + "/lastKnownGood.json", S_IFREG) != nil { contents([root]) }
        if !installed("bun") { contents([".bun/install/cache"], lock("bun", ["bunx"])) }
        if !installed("uv") { contents([".cache/uv"], lock("uv", ["uvx"])) }
        if !installed("mise"), let root = toolRoot("MISE_CACHE_DIR", "Library/Caches/mise"),
           root == home + "/Library/Caches/mise" || root.hasSuffix("/mise") { contents([root]) }

        contents([
            ".tnpm/_cacache", ".tnpm/_logs", "Library/Caches/Yarn", ".pyenv/cache", ".cache/poetry",
            "Library/Caches/pypoetry/artifacts", "Library/Caches/pypoetry/cache", "Library/Caches/pdm/hashes",
            "Library/Caches/pdm/http", "Library/Caches/pdm/wheels", "Library/Caches/pdm/metadata",
            ".cache/ruff", ".cache/mypy", ".pytest_cache", ".rbenv/cache", ".gem/specs", ".bundle/cache",
            ".cpan/build", ".docker/buildx/cache", ".local/share/containers/storage/tmp", ".config/gcloud/logs",
            ".azure/logs", ".cache/pre-commit", ".cache/electron", ".cache/node-gyp", ".node-gyp",
            ".turbo/cache", ".vite/cache", ".cache/vite", ".cache/webpack", ".parcel-cache", ".cache/eslint",
            ".cache/prettier", ".composer/cache", "Library/Caches/composer", ".cache/bazel", ".cache/zig",
            ".cache/terraform", ".grafana/cache", ".cache/gitlab-runner", ".github/cache", ".circleci/cache",
            ".sonar/cache", ".cache/prisma", ".cache/curl", ".cache/wget", ".hex/cache", ".opam/download-cache",
            "Library/Logs/JetBrains", support + "com.wondershare.Installer", "Library/Caches/Homebrew/downloads"
        ])
        contents(["com.sequel-ace.sequel-ace", "com.eggerapps.Sequel-Pro", "redis-desktop-manager",
                  "com.postmanlabs.mac", "com.konghq.insomnia", "com.tinyapp.TablePlus", "com.getpaw.Paw",
                  "com.charlesproxy.charles", "com.proxyman.NSProxy", "com.mongodb.compass", "com.github.GitHubDesktop",
                  "SentryCrash", "KSCrash", "com.crashlytics.data", "curl", "wget"].map { "Library/Caches/" + $0 })
        for e in children("Library/Caches") {
            if e.name.hasPrefix("com.navicat.") || e.name.hasPrefix("com.dbeaver.") || e.name == "com.redis.RedisInsight" {
                emit(e.path)
            } else if e.name.hasPrefix("com.unity3d.") || e.name.hasPrefix("com.sublimetext.") {
                contents([e.path])
            }
        }
        for path in [".kube/cache/discovery", ".kube/cache/http"] where directory(path) { emit(path) }
        for e in children(".oh-my-zsh/cache") where e.name != "completions" { emit(e.path) }
        for e in children(".gem/ruby") {
            for gem in children(e.path + "/cache") where gem.name.hasSuffix(".gem") { emit(gem.path) }
        }
        for e in children(".jenkins/workspace") { contents([e.path + "/target"]) }
        for e in children(support + "pyinstaller") where e.name.hasPrefix("bincache") {
            emit(e.path, lock("PyInstaller", arguments: ["pyinstaller", "PyInstaller"]))
        }
        if let root = toolRoot("CARGO_HOME", ".cargo"),
           root == home + "/.cargo" || directory(root + "/registry/index") {
            contents([root + "/registry/cache"], lock("Rust", ["cargo", "rustc", "rustdoc", "clippy-driver", "cargo-nextest"]))
        }
        if let root = toolRoot("RUSTUP_HOME", ".rustup"),
           root == home + "/.rustup" || directory(root + "/toolchains") || CleanDisk.local(root + "/settings.toml", S_IFREG) != nil {
            contents([root + "/downloads"], lock("Rustup", ["rustup-init", "cargo", "rustc", "rustdoc",
                                                             "rustfmt", "cargo-clippy", "clippy-driver"]))
        }
        let ts = lock("TypeScript", ["Code", "Visual Studio Code", "Code - Insiders", "Visual Studio Code - Insiders",
            "Cursor", "Windsurf", "VSCodium", "Zed", "Zed Preview", "Trae", "tsserver", "typescript-language-server", "vtsls"],
            arguments: ["tsserver.js", "typescript-language-server"])
        contents(["Library/Caches/typescript", ".cache/typescript"], ts)
        let gradle = lock("Gradle", arguments: ["GradleDaemon", "org.gradle.launcher.daemon"])
        contents([".gradle/notifications", ".gradle/daemon", ".gradle/workers"], gradle)
        for e in children(".gradle/caches") where e.name.hasPrefix("build-cache-") { contents([e.path], gradle) }
        for product in children(support + "JetBrains/Toolbox/apps") {
            for channel in children(product.path) where channel.name.hasPrefix("ch-") {
                versions(channel.path, link: channel.path + "/current", keep: retention("MOLE_JETBRAINS_TOOLBOX_KEEP", 1),
                         directoriesOnly: true)
            }
        }
        let dotnet = lock("dotnet", ["nuget", "msbuild", "mono"])
        let nuget = ".local/share/NuGet/"
        contents([nuget + "http-cache", nuget + "plugin-cache"], dotnet)
        for p in [nuget + "v3-cache", nuget + "plugins-cache"] where directory(p) { emit(p, dotnet) }
        contents([".dartServer/.analysis-driver"], lock("Dart", ["flutter", "dartaotruntime"]), hidden: true)
        contents(["Library/Arduino15/staging/packages", "Library/Arduino15/staging/libraries"],
                 lock("Arduino", ["Arduino IDE", "arduino-cli"]))
        for e in children(support + "Postman/Partitions", hidden: true) {
            contents([e.path + "/Cache", e.path + "/Code Cache"], lock("Postman"), hidden: true)
        }
    }

    func retention(_ key: String, _ fallback: Int) -> Int {
        guard let raw = env[key], let n = Int(raw), n >= 0 else { return fallback }
        return n
    }

    func versions(_ path: String, link: String? = nil, keep: Int, directoriesOnly: Bool = false,
                  current: String? = nil, blocker: String? = nil) {
        let root = absolute(path)
        let list = children(root).filter {
            ($0.isDirectory || (!directoriesOnly && $0.isRegularFile)) && $0.name.first?.isNumber == true
        }
        guard list.count > keep else { return }
        var activePath = current.map { root + "/" + $0 }
        if let link {
            var s = stat()
            if lstat(absolute(link), &s) == 0 {
                if s.st_mode & S_IFMT == S_IFLNK {
                    guard let target = physical(link),
                          let entry = list.first(where: { target == $0.path || target.hasPrefix($0.path + "/") })
                    else { return }
                    activePath = entry.path
                }
            } else if errno != ENOENT { return }
        }
        let previous = list.filter { $0.path != activePath }.sorted { $0.mtimeSec > $1.mtimeSec }
        for e in previous.dropFirst(keep) { emit(e.path, blocker) }
    }

    func data(_ path: String) -> Data? {
        let p = absolute(path)
        guard CleanDisk.local(p, S_IFREG) != nil, physical(p) == p else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: p))
    }

    func plist(_ path: String) -> [String: Any]? {
        guard let bytes = data(path) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any]
    }

    func mobile() {
        let xcode = lock("Xcode", ["xcodebuild", "XCBBuildService", "swift-frontend", "xctest", "XCTRunner"])
        let sim = xcode ?? lock("Simulator", ["simctl", "XCTRunner"])
        let dev = "Library/Developer/"
        let xc = dev + "Xcode/"
        let core = dev + "CoreSimulator/"
        if let root = context.darwinUserCacheDir {
            let clang = (root as NSString).appendingPathComponent("clang")
            contents([clang], xcode ?? lock("Xcode", ["clang", "clangd", "swiftc", "sourcekit-lsp", "SourceKitService"]),
                     hidden: true)
        }
        contents(["Library/Caches/com.apple.dt.Xcode", xc + "Products", xc + "UserData/IB Support"], xcode)
        contents([dev + "XCTestDevices"], sim, hidden: true)
        for e in children(xc + "DerivedData") where e.isDirectory { emit(e.path, xcode) }
        let keep = retention("MOLE_XCODE_DEVICE_SUPPORT_KEEP", 2)
        for os in ["iOS", "macOS", "watchOS", "tvOS", "visionOS", "xrOS"] {
            let list = children(xc + os + " DeviceSupport", hidden: true)
            let dirs = list.filter(\.isDirectory).sorted { $0.mtimeSec > $1.mtimeSec }
            for e in dirs.dropFirst(keep) { emit(e.path, xcode) }
            for e in dirs where !seen.contains(e.path) && !e.name.hasPrefix(".") {
                contents([e.path + "/Symbols/System/Library/Caches"], xcode)
            }
            for e in list where e.name.hasSuffix(".log") && !e.name.hasPrefix(".") { emit(e.path, xcode) }
        }
        if home == NSHomeDirectory(), env["SYSTEM_CLEAN"] != "false" {
            let docs = children("/Library/Developer/Xcode/DocumentationCache").filter {
                $0.name.hasPrefix("DeveloperDocumentation") && $0.name.hasSuffix(".index")
            }.sorted { $0.mtimeSec > $1.mtimeSec }
            for e in docs.dropFirst() { emit(e.path, xcode) }
            contents(["/Library/Developer/CoreSimulator/Caches"], sim, hidden: true)
        }
        contents([core + "Caches", "Library/Logs/CoreSimulator"], sim)
        for runtime in children(core + "Profiles/Runtimes") {
            contents([runtime.path + "/Contents/Resources/RuntimeRoot/System/Library/Caches"], sim)
        }
        let devices = core + "Devices"
        if CleanDisk.hasDeveloperTools, sim == nil, directory(devices), physical(devices) == absolute(devices),
           let output = CleanDisk.run("/usr/bin/xcrun", ["simctl", "list", "devices", "unavailable"],
                                      until: CleanDisk.now + 2, home: home) {
            for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
                for part in line.split(separator: "(") {
                    guard let token = part.split(separator: ")").first, token.count == 36,
                          let id = UUID(uuidString: String(token)) else { continue }
                    let p = devices + "/" + id.uuidString
                    if directory(p) { emit(p) }
                }
            }
        }
        for device in children(devices) where device.isDirectory {
            contents([device.path + "/data/tmp"], sim)
            guard let info = plist(device.path + "/device.plist"), info["state"] as? Int == 1,
                  info["isDeleted"] == nil || info["isDeleted"] as? Bool == false else { continue }
            for leaf in ["private/var/MobileAsset/AssetsV2", "var/db/diagnostics", "var/db/uuidtext",
                         "Library/Caches", "Library/Application Support/PRBPosterExtensionDataStore"] {
                let p = device.path + "/data/" + leaf
                if !children(p, hidden: true).isEmpty { emit(p, sim) }
            }
        }
        for e in children("Library/Caches/Google") where e.name.hasPrefix("AndroidStudio") { contents([e.path]) }
        contents([".android/build-cache", ".android/cache", ".cache/swift-package-manager", "Library/Caches/org.swift.swiftpm"])
        contents(["expo-go", "android-apk-cache", "ios-simulator-app-cache", "native-modules-cache",
                  "schema-cache", "template-cache", "versions-cache"].map { ".expo/" + $0 })
    }

    func editors() {
        let base = ["logs", "Cache", "CachedExtensionVSIXs", "CachedData"]
        let electron = chromium + ["logs", "CachedData", "CachedExtensionVSIXs"]
        for (name, app, leaves) in [
            ("Code", "VS Code", base), ("Cursor", "Cursor", electron), ("CodeBuddy CN", "CodeBuddy CN", electron),
            ("Qoder", "Qoder", electron), ("Filo/production", "Filo", chromium),
            ("Claude", "Claude", chromium + ["sentry"]), ("Antigravity", "Antigravity", chromium)
        ] {
            let root = support + name
            guard directory(root) else { continue }
            let blocker = lock(app, name == "Code" ? ["Visual Studio Code", "Code"] : [])
            contents(leaves.map { root + "/" + $0 }, blocker)
            if name == "Code" || name == "Cursor" {
                for e in children(root + "/WebStorage") { contents([e.path + "/CacheStorage"], blocker) }
            }
        }
        contents([support + "CodeBuddyExtension/Cache", support + "CodeBuddyExtension/logs"],
                 lock("CodeBuddy", ["CodeBuddy CN", "WorkBuddy"]))
        let zed = lock("Zed", ["Zed Preview"])
        contents(["Library/Caches/Zed", "Library/Logs/Zed", support + "Zed/node/cache"], zed)
        for e in children(support + "Zed/node") where e.name.hasPrefix("node-v") { contents([e.path + "/cache"], zed) }
        for (dir, app) in [(".vscode", "VS Code"), (".vscode-insiders", "VS Code Insiders"), (".cursor", "Cursor")] {
            let root = dir + "/extensions/"
            guard let bytes = data(root + ".obsolete"),
                  let flags = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { continue }
            for (key, value) in flags where !key.isEmpty && key != "." && key != ".." && !key.contains("/") {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                      flag.boolValue, directory(root + key) else { continue }
                emit(root + key, lock(app, ["Visual Studio Code", "Visual Studio Code - Insiders", "Code"]))
            }
        }
    }

    func agents() {
        let keep = retention("MOLE_AI_AGENTS_KEEP", 1)
        let cursor = lock("Cursor", ["cursor-agent"])
        let claude = lock("Claude")
        versions(".local/share/claude/versions", link: ".local/bin/claude", keep: keep, blocker: claude)
        for prefix in ["", worker + "/agent-cli/"] {
            versions(prefix + ".local/share/cursor-agent/versions", link: prefix + ".local/bin/cursor-agent",
                     keep: keep, blocker: cursor)
        }
        versions(".copilot/pkg/universal", link: ".local/bin/copilot", keep: keep, blocker: lock("Copilot"))
        let desktop = support + "Claude/claude-code"
        if let bytes = data(desktop + "-vm/.sdk-version"),
           let first = String(decoding: bytes, as: UTF8.self).split(separator: "\n").first {
            let sdk = String(first.filter { !$0.isWhitespace })
            let roots = [desktop, desktop + "-vm"].filter(directory)
            if sdk.first?.isNumber == true, !sdk.contains("/"),
               roots.allSatisfy({ root in children(root).contains { $0.name == sdk && ($0.isDirectory || $0.isRegularFile) } }) {
                for root in roots { versions(root, keep: keep, current: sdk, blocker: claude) }
            }
        }
        contents([".cache/opencode"], lock("OpenCode"))
        let deadline = CleanDisk.now + 0.1
        func logs(_ root: String, prefix: String) {
            guard CleanDisk.now < deadline else { return }
            for e in children(root, hidden: true) {
                if e.isDirectory { logs(e.path, prefix: prefix) }
                if e.isRegularFile && e.name.hasPrefix(prefix) && e.name.hasSuffix(".log") && e.mtimeSec < now - 604800 {
                    emit(e.path, cursor)
                }
            }
        }
        logs(worker, prefix: "cursor-agent-worker-")
        logs(".local/share/cursor-agent", prefix: "")
        let codex = lock("Codex", ["ChatGPT"])
        codexStaging(codex)
        daemonReleases()
        agentBrowser()
        let cache = "Library/Caches/Codex/"
        let partitions = children(cache + "Default/Partitions").map(\.path)
        for root in [cache + "Default", cache + "codex-browser-app"] + partitions {
            contents([root + "/Cache", root + "/Code Cache"], codex)
        }
        for runtime in children(".cache/codex-runtimes", hidden: true) where runtime.isDirectory {
            let metadata = runtime.path + "/runtime.json"
            let deps = runtime.path + "/dependencies"
            if CleanDisk.local(metadata, S_IFREG) != nil && (directory(deps + "/node") || directory(deps + "/python")) { continue }
            if ["tmp", "temp", "incomplete", "partial"].contains(where: { runtime.name.hasPrefix($0) })
                || [".tmp", ".incomplete", "-incomplete", ".partial"].contains(where: { runtime.name.hasSuffix($0) })
                || (access(metadata, F_OK) != 0 && access(deps, F_OK) != 0) {
                emit(runtime.path, codex)
            }
        }
        for app in ["t3code-v2", "T3 Code (Alpha)"] {
            for p in children(support + app + "/Partitions") where p.name.hasPrefix("t3code-preview-") {
                contents([p.path + "/Cache", p.path + "/Code Cache"], lock("T3 Code", [app]))
            }
        }
        for (root, blocker) in [
            (".gemini/antigravity-browser-profile", lock("Antigravity", ["Gemini"], arguments: ["antigravity-browser-profile"])),
            (".cache/chrome-devtools-mcp/chrome-profile", lock("Chrome", arguments: ["chrome-devtools-mcp"]))
        ] {
            let extra = root.hasPrefix(".cache") ? ["DawnCache", "GrShaderCache", "GraphiteDawnCache"] : []
            contents((chromium + extra).map { root + "/Default/" + $0 }, blocker)
            serviceWorkers(root, blocker)
            contents(["GraphiteDawnCache", "component_crx_cache", "extensions_crx_cache"].map { root + "/" + $0 }, blocker)
        }
        for e in children("Library/Caches/ms-playwright-mcp") where e.name.hasPrefix("mcp-") {
            contents(chromium.map { e.path + "/Default/" + $0 }, lock("Playwright MCP", arguments: [e.path]))
        }
    }

    func serviceWorkers(_ root: String, _ blocker: String?) {
        let protected = ["capcut.com", "photopea.com", "pixlr.com", "docs.google.com", "sheets.google.com",
            "slides.google.com", "drive.google.com", "mail.google.com", "github.com", "gitlab.com",
            "codepen.io", "codesandbox.io", "replit.com", "stackblitz.com", "notion.so", "figma.com",
            "linear.app", "excalidraw.com"]
        let storage = root + "/Default/Service Worker/CacheStorage"
        var s = stat()
        for parent in [root, root + "/Default", root + "/Default/Service Worker", storage] {
            if lstat(absolute(parent) + "/SingletonLock", &s) == 0 || errno != ENOENT { return }
        }
        for origin in children(storage, hidden: true) where origin.isDirectory {
            let index = origin.path + "/index.txt"
            if CleanDisk.local(index, S_IFREG) != nil {
                guard let bytes = data(index) else { continue }
                let text = String(decoding: bytes, as: UTF8.self)
                if protected.contains(where: { text.contains($0) }) { continue }
            }
            for e in children(origin.path, hidden: true) where e.isDirectory {
                if !protected.contains(where: { e.name.contains($0) }) { emit(e.path, blocker) }
            }
        }
    }

    typealias ProjectRoot = (path: String, probe: Bool)

    private static let prune: Set<String> = ["Library", ".Trash", "node_modules", ".tmp", ".git", ".svn", ".hg", ".venv",
            "venv", ".pnpm-store", ".fvm", "DerivedData", "Pods", "miniconda3", "anaconda3", "miniforge3",
            "mambaforge", "site-packages", "target", "dist", ".build", ".gradle", "Index.noindex", "_cacache",
            "CloudStorage", "Mobile Documents", "Box", "Box Sync", "MEGA", "Nutstore", "坚果云"]
    func skip(_ name: String) -> Bool {
        Self.prune.contains(name) || name.hasPrefix(".build-")
            || ["dropbox", "onedrive", "google drive", "icloud drive"].contains { name.lowercased().hasPrefix($0) }
    }

    func projectRoots() -> [ProjectRoot] {
        let config = home + "/.config/mole/purge_paths"
        var roots = [String]()
        var s = stat()
        if lstat(config, &s) == 0 {
            guard let bytes = data(config), let text = String(data: bytes, encoding: .utf8) else { context.issues.insert(.unreadable); return [] }
            for raw in text.components(separatedBy: .newlines) {
                let path = raw.trimmingCharacters(in: .whitespaces)
                if path.isEmpty || path.hasPrefix("#") { continue }
                roots.append(path.hasPrefix("~/") ? home + String(path.dropFirst()) : path)
            }
        } else if errno != ENOENT { context.issues.insert(.unreadable); return [] }

        var probes = [String]()
        if roots.isEmpty {
            roots = ["www", "dev", "Projects", "GitHub", "Code", "Workspace", "Repos", "Development",
                     "Developer", ".codex/worktrees", ".claude/worktrees", ".t3/worktrees"].map(absolute)
            probes = children(home).filter {
                $0.isDirectory && !roots.contains($0.path) && !skip($0.name)
                    && !["Applications", "Movies", "Music", "Pictures", "Public"].contains($0.name)
            }.map(\.path)
        }
        return roots.map { ($0, false) } + probes.map { ($0, true) }
    }

    func projectTargets(_ source: ProjectRoot, timeout: TimeInterval?) -> [String] {
        let root = source.path
        guard root.hasPrefix("/"), !root.split(separator: "/").contains(where: { skip(String($0)) }),
              let info = CleanDisk.local(root, S_IFDIR), physical(root) == root else { return [] }
        let raw = env["MOLE_PROJECT_CACHE_SCAN_TIMEOUT"] ?? ""
        let seconds = raw.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil ? Double(raw) : nil
        let configured = seconds.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        let deadline = CleanDisk.now + (timeout ?? configured ?? 15)
        let markers: Set<String> = ["package.json", "Cargo.toml", "go.mod", "pyproject.toml", "requirements.txt",
            "pom.xml", "build.gradle", "terragrunt.hcl", "Gemfile", "composer.json", "pubspec.yaml", "Package.swift",
            "Makefile", "build.zig", "build.zig.zon", ".git"]
        let found = Found(indicated: !source.probe)
        // Returns the folders to visit next, or nil when this one could not be read in full.
        func visit(_ dir: String) -> [String]? {
            guard let entries = CleanDisk.entries(dir, until: deadline) else {
                context.unreadable(dir, error: errno)
                return nil
            }
            var folders = [String]()
            for entry in entries {
                guard CleanDisk.now < deadline, !Task.isCancelled else { return nil }
                let name = entry.name
                if markers.contains(name) { found.indicate() }
                if !entry.mayBeDirectory || skip(name) { continue }
                let path = dir + "/" + name
                guard let child = CleanDisk.local(path, S_IFDIR), child.st_dev == info.st_dev else { continue }
                switch name {
                case "__pycache__", ".next", ".dart_tool": found.add(path)
                default: folders.append(path)
                }
            }
            return folders
        }
        // List the top levels first, then share the subtrees among a few threads.
        let maximum = 8, split = 3
        var level = [root], depth = 0
        while depth < split, !level.isEmpty, !found.failed {
            var next = [String]()
            for dir in level {
                guard let folders = visit(dir) else { found.fail(); break }
                next += folders
            }
            level = next
            depth += 1
        }
        if !found.failed {
            Self.concurrently(level.count) { index in
                var pending = [(level[index], split)]
                while let (dir, depth) = pending.popLast(), !found.failed {
                    guard let folders = visit(dir) else { found.fail(); return }
                    if depth < maximum { pending += folders.map { ($0, depth + 1) } }
                }
            }
        }
        guard !found.failed, CleanDisk.now < deadline else {
            if CleanDisk.now >= deadline { context.issues.insert(.unreadable) }
            return []
        }
        let matches = found.matches.sorted(), indicated = found.indicated
        guard indicated else { return [] }
        // Many projects or a slow Git must not hold up the whole scan. Unchecked targets are left out.
        let limit = CleanDisk.now + 15
        func next() -> TimeInterval { min(limit, CleanDisk.now + 5) }
        var targets = [String]()
        for path in matches {
            guard !Task.isCancelled else { break }
            switch (path as NSString).lastPathComponent {
            case "__pycache__":
                if children(path, hidden: true).contains(where: {
                    $0.isRegularFile && ($0.name.hasSuffix(".pyc") || $0.name.hasSuffix(".pyo"))
                }) { targets.append(path) }
            case ".next":
                targets += children(path + "/cache").map(\.path)
            case ".dart_tool":
                // Only the Git answer for .dart_tool gates both siblings.
                guard gitUntracked(path, deadline: next()) else { continue }
                targets.append(path)
                let build = (path as NSString).deletingLastPathComponent + "/build"
                if directory(build) { targets.append(build) }
            default: break
            }
        }
        let untracked = Found(indicated: true)
        Self.concurrently(targets.count) { index in
            if projectTargetIsUntracked(targets[index], deadline: next()) { untracked.add(targets[index]) }
        }
        let kept = Set(untracked.matches)
        return targets.filter(kept.contains)
    }

    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var paths = [String](), marked: Bool, stopped = false
        init(indicated: Bool) { marked = indicated }
        var matches: [String] { lock.withLock { paths } }
        var indicated: Bool { lock.withLock { marked } }
        var failed: Bool { lock.withLock { stopped } }
        func add(_ path: String) { lock.withLock { paths.append(path) } }
        func indicate() { lock.withLock { marked = true } }
        func fail() { lock.withLock { stopped = true } }
    }

    /// Runs `body` for every index on at most four threads and waits for all of them.
    private static func concurrently(_ count: Int, _ body: (Int) -> Void) {
        let position = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: min(4, count)) { _ in
            FastDiskKit.withNoDatalessMaterialization {
                while let next = position.withLock({ index -> Int? in
                    guard index < count else { return nil }
                    defer { index += 1 }
                    return index
                }) { body(next) }
            }
        }
    }

    func projectTargetIsUntracked(_ path: String, deadline: TimeInterval) -> Bool {
        guard physical(path) == path else { return false }
        defer { if CleanDisk.now >= deadline { context.issues.insert(.unreadable) } }
        var pending = directory(path) ? [path] : []
        while let dir = pending.popLast() {
            guard let names = CleanDisk.names(dir, until: deadline) else {
                context.unreadable(dir, error: errno)
                return false
            }
            guard !names.contains(".git") else { return false }
            for name in names {
                let child = dir + "/" + name
                var s = stat()
                guard CleanDisk.now < deadline, lstat(child, &s) == 0, s.st_flags & 0x40000000 == 0 else { return false }
                if s.st_mode & S_IFMT == S_IFDIR { pending.append(child) }
            }
        }
        return gitUntracked(path, deadline: deadline)
    }

    func gitUntracked(_ path: String, deadline: TimeInterval) -> Bool {
        defer { if CleanDisk.now >= deadline { context.issues.insert(.unreadable) } }
        var repo = (path as NSString).deletingLastPathComponent
        while !repo.isEmpty {
            let prefix = repo == "/" ? "/" : repo + "/"
            var s = stat()
            if lstat(prefix + ".git", &s) == 0 {
                guard CleanDisk.hasDeveloperTools else { return false }
                let args = ["-c", "core.fsmonitor=false", "--git-dir=" + prefix + ".git", "--work-tree=" + repo,
                            "-C", repo, "ls-files", "-z", "--", ":(top,literal,icase)" + String(path.dropFirst(prefix.count))]
                return CleanDisk.run("/usr/bin/git", args, until: deadline, home: home)?.isEmpty == true
            }
            guard errno == ENOENT else { return false }
            if repo == "/" { return true }
            repo = (repo as NSString).deletingLastPathComponent
        }
        return false
    }

    func temporaryFiles() {
        let temp = env["TMPDIR"] ?? NSTemporaryDirectory()
        guard let root = physical(temp), home == NSHomeDirectory() || root.hasPrefix(home + "/") else { return }
        for e in children(root) {
            if e.isRegularFile, e.name.range(of: #"^instruments[A-Za-z0-9]{1,64}\.ktrace$"#, options: .regularExpression) != nil,
               e.mtimeSec > 0, e.mtimeSec <= now - 86400, let info = CleanDisk.local(e.path, S_IFREG),
               info.st_uid == getuid(), info.st_nlink == 1 {
                emit(e.path, lock("Instruments", ["xctrace"]))
            }
            if e.isDirectory, e.mtimeSec <= now - 7200,
               e.name.hasPrefix("playwright_chromiumdev_profile-") || e.name.hasPrefix("puppeteer_dev_chrome_profile-")
                || e.name.hasPrefix("puppeteer_dev_firefox_profile-")
                || (e.name.hasPrefix("agent-browser-chrome-") && UUID(uuidString: String(e.name.suffix(36))) != nil),
               !context.isProcessRunning(substring: e.path) { emit(e.path) }
        }
    }

    func serviceLogs() {
        guard home == NSHomeDirectory(), getuid() != 0 else { return }
        for prefix in ["/opt/homebrew", "/usr/local"] where access(prefix + "/bin/brew", X_OK) == 0 {
            let top = children(prefix + "/var/log", hidden: true)
            let files = top + top.filter(\.isDirectory).flatMap { children($0.path, hidden: true) }
            for e in files where e.isRegularFile && e.mtimeSec < now - 604800 {
                guard e.name.range(of: #"\.log(\.[0-9]+)?(\.gz)?$"#, options: .regularExpression) != nil,
                      let s = CleanDisk.local(e.path, S_IFREG), s.st_uid == getuid(), s.st_nlink == 1,
                      idle(e.path) else { continue }
                emit(e.path)
            }
        }
    }

    // One bounded lsof inventory shared by service logs and Codex. An
    // incomplete process view cannot establish that a target is idle.
    lazy var openPaths: [String]? = {
        guard let output = CleanDisk.run("/usr/sbin/lsof", ["-nP", "-Fpun"], until: CleanDisk.now + 0.45,
                                         home: home, strict: true) else { return nil }
        var rootVisible = false, launchd = false
        var paths = [String]()
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("lsof:") { return nil }
            if line.hasPrefix("p") { launchd = line == "p1" }
            if launchd && line == "u0" { rootVisible = true }
            if line.hasPrefix("n/") { paths.append(String(line.dropFirst())) }
        }
        return rootVisible ? paths.sorted() : nil
    }()

    func idle(_ path: String) -> Bool {
        guard let paths = openPaths else { return false }
        let prefix = path + "/"
        func lowerBound(_ key: String) -> Int {
            var low = 0, high = paths.count
            while low < high {
                let mid = (low + high) / 2
                if paths[mid] < key { low = mid + 1 } else { high = mid }
            }
            return low
        }
        let file = lowerBound(path), child = lowerBound(prefix)
        return (file == paths.count || paths[file] != path)
            && (child == paths.count || !paths[child].hasPrefix(prefix))
    }

    func codexStaging(_ blocker: String?) {
        let cutoff = now - 30 * 86400
        let pending = absolute(support + "Codex/Crashpad/pending")
        let reports = children(pending, hidden: true).filter { $0.isRegularFile && $0.mtimeSec < cutoff }
        let handler = blocker ?? lock("Codex", arguments: ["/Codex/Crashpad"])
        if !reports.isEmpty && (handler != nil || idle(pending)) {
            for e in reports { emit(e.path, handler) }
        }
        let prefixes = ["openai-bundled.staging-", "marketplace-upgrade-", "marketplace-add-"]
        for root in [".codex/.tmp/bundled-marketplaces", ".codex/.tmp/marketplaces/.staging"] {
            for e in children(root) where e.isDirectory && e.mtimeSec < cutoff {
                if prefixes.contains(where: { e.name.hasPrefix($0) }), blocker != nil || idle(e.path) {
                    emit(e.path, blocker)
                }
            }
        }
        let staging = "Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
        let entries = children(staging, hidden: true).filter(\.isDirectory)
        guard !entries.isEmpty else { return }
        func build(_ app: String) -> Int? {
            guard let info = plist(app + "/Contents/Info.plist"),
                  info["CFBundleIdentifier"] as? String == "com.openai.codex",
                  let raw = info["CFBundleVersion"] as? String, raw.count <= 10,
                  raw.allSatisfy(\.isNumber) else { return nil }
            return Int(raw)
        }
        var installedBuild: Int?
        if let result = context.spotlight(["kMDItemCFBundleIdentifier == 'com.openai.codex'"], seconds: 0.15) {
            let indexed = String(decoding: result, as: UTF8.self).components(separatedBy: "\n").filter {
                $0.hasSuffix(".app") && !$0.hasPrefix(home + "/Library/Caches/")
            }
            let builds = Set((indexed + ["/Applications/Codex.app", home + "/Applications/Codex.app"]).compactMap(build))
            if builds.count == 1 { installedBuild = builds.first }
        }
        let updater = blocker ?? lock("Codex", arguments: ["com.openai.codex/org.sparkle-project.Sparkle"])
        for e in entries {
            let apps = children(e.path).filter { $0.isDirectory && $0.name.hasSuffix(".app") }
            let builds = apps.compactMap { build($0.path) }
            if let installedBuild, builds.count == apps.count, let staged = builds.first, Set(builds).count == 1 {
                if staged > installedBuild { continue }
            } else if e.mtimeSec >= cutoff { continue }
            if updater != nil || idle(e.path) { emit(e.path, updater) }
        }
    }

    func daemonReleases() {
        let root = home + "/.codex/packages/app-server-daemon"
        let releases = root + "/releases"
        func valid(_ name: String) -> Bool {
            name.range(of: #"^([0-9]+\.[0-9]+\.[0-9]+[-A-Za-z0-9._]*|local-[0-9a-f]{8,}-[A-Za-z0-9._-]+)$"#,
                       options: .regularExpression) != nil
        }
        let versions = children(releases).filter { $0.isDirectory && valid($0.name) }
        var s = stat()
        guard versions.count > 1, lstat(root + "/install.lock.d", &s) != 0, errno == ENOENT,
              CleanDisk.local(root + "/install.lock", S_IFREG) != nil else { return }
        let fd = open(root + "/install.lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0,
              lstat(root + "/current", &s) == 0, s.st_mode & S_IFMT == S_IFLNK,
              let current = physical(root + "/current"), versions.contains(where: { $0.path == current }) else { return }
        var keep = Set([current])
        let marker = root + "/auto-update-version"
        if lstat(marker, &s) == 0 {
            guard let bytes = data(marker), let name = String(decoding: bytes, as: UTF8.self).components(separatedBy: .newlines).first,
                  valid(name) else { return }
            keep.insert(releases + "/" + name)
        } else if errno != ENOENT { return }
        for e in versions where !keep.contains(e.path) && idle(e.path) { emit(e.path) }
    }

    func agentBrowser() {
        let app = "Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
        let builds = children(".agent-browser/browsers").filter { e in
            e.isDirectory && e.name.hasPrefix("chrome-") && ["/", "/chrome-mac-arm64/", "/chrome-mac-x64/"].contains {
                access(e.path + $0 + app, F_OK) == 0
            }
        }.sorted { $0.name > $1.name }
        guard builds.count > 1 else { return }
        let file = home + "/.agent-browser/config.json"
        var config = "", s = stat()
        if lstat(file, &s) == 0 {
            guard let bytes = data(file), let text = String(data: bytes, encoding: .utf8) else { return }
            config = text
        } else if errno != ENOENT { return }
        let pins = config.components(separatedBy: "\"").filter { $0.hasPrefix("/") } + [env["AGENT_BROWSER_EXECUTABLE_PATH"] ?? ""]
        let resolved = pins.filter { $0.hasPrefix("/") }.compactMap(physical)
        let blocker = lock("agent-browser", arguments: ["/.agent-browser/browsers/"])
        for e in builds.dropFirst() where e.mtimeSec <= now - 86400 {
            guard e.name.range(of: #"^chrome-[0-9]+(\.[0-9]+)+$"#, options: .regularExpression) != nil,
                  !config.contains(e.name), !(pins + resolved).contains(where: { ($0 + "/").contains("/" + e.name + "/") })
            else { continue }
            emit(e.path, blocker)
        }
    }
}
