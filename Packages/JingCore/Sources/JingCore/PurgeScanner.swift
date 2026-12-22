import Darwin
import Foundation

public struct RawCleanRecord: Sendable, Hashable {
    public let identity: String
    public let sizeKB: Int64
    public let count: Int
    public let sizeKnown: Bool
    public let section: String
    public let path: String
    public let blockingApp: String?
    public let needsSizing: Bool

    public init(identity: String, sizeKB: Int64, count: Int = 1, sizeKnown: Bool,
                section: String, path: String, blockingApp: String? = nil, needsSizing: Bool = false) {
        self.identity = identity
        self.sizeKB = sizeKB
        self.count = count
        self.sizeKnown = sizeKnown
        self.section = section
        self.path = path
        self.blockingApp = blockingApp
        self.needsSizing = needsSizing
    }
}

/// Snapshot the shared rules once per scan, including edits made by the CLI.
public struct MoleWhitelistStore: Sendable {
    public static let shared = Self()
    private let fixed: MoleWhitelist.Rules?

    public init(rules: MoleWhitelist.Rules? = nil) { fixed = rules }

    func snapshot(home: String) -> MoleWhitelist.Rules {
        fixed ?? MoleWhitelist.loadRules(home: home)
    }
}

enum CleanDisk {
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func valid(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains { $0 < 32 || $0 == 127 }
    }

    static func local(_ path: String, _ type: mode_t) -> stat? {
        var s = stat()
        guard lstat(path, &s) == 0, s.st_flags & 0x40000000 == 0,
              s.st_mode & S_IFMT == type else { return nil }
        return s
    }

    static func identity(_ s: stat) -> String { "inode:\(s.st_dev):\(s.st_ino)" }

    struct Entry {
        let name: String
        /// False only when the directory itself says so. Spares an lstat per file on large trees.
        let mayBeDirectory: Bool
    }

    static func names(_ path: String, until deadline: TimeInterval) -> [String]? {
        entries(path, until: deadline)?.map(\.name)
    }

    static func entries(_ path: String, until deadline: TimeInterval) -> [Entry]? {
        guard now < deadline, !Task.isCancelled, local(path, S_IFDIR) != nil,
              let dir = opendir(path) else { return nil }
        defer { closedir(dir) }
        var names = [Entry]()
        while true {
            errno = 0
            guard let entry = readdir(dir) else { return errno == 0 ? names : nil }
            if names.count % 256 == 0 && (now >= deadline || Task.isCancelled) { return nil }
            let length = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &entry.pointee.d_name, {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }) else { return nil }
            if name != ".", name != ".." {
                let type = Int32(entry.pointee.d_type)
                names.append(Entry(name: name, mayBeDirectory: type == DT_DIR || type == DT_UNKNOWN))
            }
        }
    }

    static let hasDeveloperTools: Bool = {
        guard let output = run("/usr/bin/xcode-select", ["-p"], until: now + 3),
              let path = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .newlines),
              valid(path) else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }()

    // Vendor/Mole/lib/core/base.sh: _mole_lsof_stderr_has_error
    static func acceptsLsofErrors(_ data: Data) -> Bool {
        var skipping = false
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("lsof: WARNING: can't stat() "), line.contains(" file system ") {
                skipping = true
                continue
            }
            if skipping && (line.first == " " || line.first == "\t") { continue }
            skipping = false
            if !line.isEmpty { return false }
        }
        return true
    }

    // Drain even after the ZIP prefix is full. Info-ZIP may report corruption at EOF.
    static func run(_ executable: String, _ arguments: [String], until deadline: TimeInterval,
                    cwd: String = "/", home: String = NSHomeDirectory(),
                    lines: Int? = nil, strict: Bool = false) -> Data? {
        guard now < deadline, !Task.isCancelled else { return nil }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home,
                               "LC_ALL": "C", "GIT_OPTIONAL_LOCKS": "0"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        let errors = strict ? Pipe() : nil
        process.standardError = errors?.fileHandleForWriting ?? FileHandle.nullDevice
        defer { withExtendedLifetime((pipe, errors)) {} }
        let stdoutFD = pipe.fileHandleForReading.fileDescriptor
        var descriptors = [pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0)]
        if let errors {
            descriptors.append(pollfd(fd: errors.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0))
        }
        for entry in descriptors {
            guard fcntl(entry.fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        try? pipe.fileHandleForWriting.close()
        try? errors?.fileHandleForWriting.close()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        var output = Data(), diagnostics = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        var remaining = lines ?? Int.max
        while now < deadline && !Task.isCancelled {
            // Bound cancellation latency even if the child produces no output.
            let wait = max(0, min(0.1, deadline - now))
            if descriptors.isEmpty {
                if exited.wait(timeout: .now() + wait) == .timedOut { continue }
                guard process.terminationStatus == 0,
                      diagnostics.isEmpty || (executable == "/usr/sbin/lsof" && acceptsLsofErrors(diagnostics))
                else { return nil }
                return output
            }
            let count = nfds_t(descriptors.count)
            if poll(&descriptors, count, Int32(ceil(wait * 1000))) < 0 {
                if errno == EINTR { continue }
                return nil
            }
            for index in descriptors.indices.reversed() where descriptors[index].revents != 0 {
                let fd = descriptors[index].fd
                let n = read(fd, &buffer, buffer.count)
                if n < 0 {
                    if errno == EAGAIN || errno == EINTR { continue }
                    return nil
                }
                if n == 0 {
                    descriptors.remove(at: index)
                } else if fd != stdoutFD {
                    diagnostics.append(contentsOf: buffer.prefix(n))
                } else if lines == nil {
                    if executable == "/usr/bin/git", arguments.contains("ls-files") {
                        // Only emptiness matters for tracked paths. Drain without retaining the listing.
                        if output.isEmpty { output.append(buffer[0]) }
                    } else {
                        output.append(contentsOf: buffer.prefix(n))
                    }
                } else if remaining > 0 {
                    for byte in buffer.prefix(n) {
                        output.append(byte)
                        if byte == 10 { remaining -= 1 }
                        if remaining == 0 { break }
                    }
                }
            }
        }
        return nil
    }
}

private extension String {
    var parent: String { (self as NSString).deletingLastPathComponent }
    var leaf: String { (self as NSString).lastPathComponent }
    var physical: String? {
        guard let pointer = realpath(self, nil) else { return nil }
        defer { free(pointer) }
        return String(validatingCString: pointer)
    }
    var directory: Bool { CleanDisk.local(self, S_IFDIR) != nil }
    var file: Bool { CleanDisk.local(self, S_IFREG) != nil }
    func inside(_ root: String) -> Bool { self == root || hasPrefix(root + "/") }
}

public struct PurgeScanner: Sendable {
    private let home: String
    private let whitelist: MoleWhitelistStore
    private let timeout: TimeInterval
    typealias Snapshot = @Sendable (TimeInterval) -> (listing: Data, table: Data)?
    private let snapshot: Snapshot

    private final class Status: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false
        private let hasFullDiskAccess: Bool
        init(hasFullDiskAccess: Bool) { self.hasFullDiskAccess = hasFullDiskAccess }
        var complete: Bool { lock.withLock { !failed } }
        func fail() { lock.withLock { failed = true } }

        func directory(_ path: String) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno != ENOENT && errno != ENOTDIR { fail() }
                return false
            }
            return info.st_flags & 0x40000000 == 0 && info.st_mode & S_IFMT == S_IFDIR
        }

        func names(_ path: String, until deadline: TimeInterval) -> [String]? {
            entries(path, until: deadline)?.map(\.name)
        }

        func entries(_ path: String, until deadline: TimeInterval) -> [CleanDisk.Entry]? {
            errno = 0
            let result = CleanDisk.entries(path, until: deadline)
            // Desktop, Documents and Downloads refuse access without Full Disk Access.
            // The app already reports that permission on its own.
            if result == nil, hasFullDiskAccess || errno != EPERM { fail() }
            return result
        }
    }

    public init(home: String = NSHomeDirectory(), whitelist: MoleWhitelistStore = .shared,
                timeoutSeconds: TimeInterval = 15.0) {
        self.home = home
        self.whitelist = whitelist
        self.timeout = timeoutSeconds
        self.snapshot = Self.capture
    }

    init(home: String, snapshot: @escaping Snapshot) {
        self.home = home
        self.whitelist = .shared
        self.timeout = 15
        self.snapshot = snapshot
    }

    private static let defaults = ["www", "dev", "Projects", "GitHub", "Code", "Workspace",
        "Repos", "Development", "Developer", ".codex/worktrees", ".claude/worktrees", ".t3/worktrees"]
    private static let targets: Set<String> = [
        "node_modules", "target", "build", "dist", "venv", ".venv", ".pytest_cache", ".mypy_cache",
        ".tox", ".nox", ".ruff_cache", ".gradle", ".terragrunt-cache", "__pycache__", ".next", ".nuxt",
        ".output", "vendor", "bin", "obj", ".turbo", ".parcel-cache", ".dart_tool", ".zig-cache",
        "zig-out", ".angular", ".svelte-kit", ".astro", "coverage", "DerivedData", "Pods", ".cxx", ".expo", ".build"
    ]
    private static let pruned: Set<String> = [".git", "Library", ".Trash", "Applications"]
    private static let retry: Set<String> = ["build", "bin", "vendor"]
    private static let indicators: Set<String> = [
        "package.json", "Cargo.toml", "go.mod", "pyproject.toml", "requirements.txt", "pom.xml",
        "build.gradle", "terragrunt.hcl", "Gemfile", "composer.json", "pubspec.yaml", "Package.swift",
        "Makefile", "build.zig", "build.zig.zon", ".git", "lerna.json", "pnpm-workspace.yaml", "nx.json", "rush.json"
    ]
    private static let markers = indicators.union(["Podfile", "Pipfile", "setup.py", "setup.cfg", "tox.ini",
        "noxfile.py", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", "lakefile.lean", "lakefile.toml"])
    private static let xcode: Set<String> = ["Build", "Index.noindex", "Index", "Logs", "ModuleCache.noindex",
        "CompilationCache.noindex", "SDKStatCaches.noindex", "SymbolCache.noindex",
        "SDKExplicitPrecompiledModules", "SourcePackages", "info.plist"]
    private static let outputs = ["out", "index-build", "arm64-apple-macosx", "x86_64-apple-macosx",
                                  "aarch64-unknown-linux-gnu", "x86_64-unknown-linux-gnu"]

    private struct Branch: Hashable, Sendable {
        let path: String
        let depth: Int
        var probe = false
    }

    private func excluded(_ path: String) -> Bool {
        let p = path + "/"
        return p.contains("/Library/Developer/Xcode/DerivedData/") ||
            p.contains("/Library/CloudStorage/") || p.contains("/Library/Mobile Documents/")
    }

    private func roots(_ custom: [String]?, _ rules: MoleWhitelist.Rules,
                       _ context: CleanScanContext, _ deadline: TimeInterval, status: Status) -> [Branch] {
        var roots = custom ?? Self.defaults.map { home + "/" + $0 }
        var probes = Set<String>()
        if custom == nil {
            let config = home + "/.config/mole/purge_paths"
            var s = stat()
            if lstat(config, &s) == 0 {
                guard let file = config.physical, file.file,
                      let text = try? String(contentsOfFile: file, encoding: .utf8) else { status.fail(); return [] }
                for line in text.components(separatedBy: "\n") {
                    let p = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !p.isEmpty && !p.hasPrefix("#") {
                        roots.append(p.hasPrefix("~") ? home + p.dropFirst() : p)
                    }
                }
            } else if errno != ENOENT { status.fail(); return [] }
            for name in status.names(home, until: deadline) ?? [] {
                let lower = name.lowercased()
                guard !name.hasPrefix("."), !Self.targets.contains(name), !Self.pruned.contains(name),
                      !["Movies", "Music", "Pictures", "Public"].contains(name),
                      !["dropbox", "onedrive", "google drive"].contains(where: { lower.hasPrefix($0) }),
                      !["my drive", "box", "box sync", "mega", "megasync", "nutstore", "nutstore files",
                        "坚果云", "我的坚果云"].contains(lower) else { continue }
                probes.insert(home + "/" + name)
            }
        }
        var candidates = [String: String]()
        for raw in Set(roots).union(probes) {
            var p = raw
            while p.hasSuffix("/") { p.removeLast() }
            guard CleanDisk.valid(p), !excluded(p), status.directory(p), !rules.protects(p) else { continue }
            guard let real = p.physical else { status.fail(); continue }
            guard CleanDisk.valid(real), !excluded(real), !rules.protects(real) else { continue }
            candidates[p] = real
        }
        var result = [String: Branch]()
        let explicit = Set(roots)
        for (p, real) in candidates {
            guard CleanDisk.now < deadline, !Task.isCancelled else { break }
            guard !context.shouldProtectPath(p), p == real || !context.shouldProtectPath(real) else { continue }
            let probe = probes.contains(p) && !explicit.contains(p)
            if result[real] == nil || !probe { result[real] = Branch(path: real, depth: 0, probe: probe) }
        }
        return Array(result.values)
    }

    private func relocated(_ p: String, _ names: [String]) -> Bool {
        guard names.contains("Build"), names.contains("info.plist"), Self.xcode.isSuperset(of: names),
              (p + "/Build").directory, let s = CleanDisk.local(p + "/info.plist", S_IFREG), s.st_size <= 65535,
              let data = try? Data(contentsOf: URL(fileURLWithPath: p + "/info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let workspace = plist["WorkspacePath"] as? String, workspace.hasPrefix("/") else { return false }
        return workspace.hasSuffix(".xcodeproj") || workspace.hasSuffix(".xcworkspace")
    }

    private func walk(_ branch: Branch, until deadline: TimeInterval, status: Status) -> [Branch] {
        var found = [Branch]()
        func visit(_ dir: String, _ depth: Int, probe: Bool) -> Bool {
            guard !excluded(dir), let entries = status.entries(dir, until: deadline) else { return false }
            let names = entries.map(\.name)
            let project = names.contains { name in
                Self.markers.contains(name) || [".csproj", ".fsproj", ".vbproj", ".sln"].contains {
                    name.lowercased().hasSuffix($0)
                }
            }
            if probe && project { return true }
            if !probe && depth > 0 && dir != branch.path && relocated(dir, names) {
                found.append(Branch(path: dir, depth: depth))
                return false
            }
            guard depth < (probe ? 2 : 6) else { return false }
            for entry in entries {
                if CleanDisk.now >= deadline || Task.isCancelled { break }
                guard entry.mayBeDirectory else { continue }
                let name = entry.name
                let target = Self.targets.contains(name)
                let p = dir + "/" + name
                guard !Self.pruned.contains(name), target || !name.hasPrefix(".") || name == ".lake",
                      CleanDisk.valid(p), status.directory(p) else { continue }
                if target {
                    if probe { return true }
                    let venv = ["venv", ".venv"].contains(name) && (p + "/pyvenv.cfg").file
                    if project || name == "node_modules" || venv || (name == "build" && dir.leaf == ".lake")
                        || (name == "DerivedData" && relocated(p, status.names(p, until: deadline) ?? [])) {
                        found.append(Branch(path: p, depth: depth + 1))
                        continue
                    }
                    if !Self.retry.contains(name) { continue }
                }
                if visit(p, depth + 1, probe: probe) { return true }
            }
            return false
        }
        if !branch.probe || visit(branch.path, 0, probe: true) {
            _ = visit(branch.path, branch.depth, probe: false)
        }
        return found
    }

    private func expand(_ path: String, until deadline: TimeInterval, status: Status) -> [String] {
        if path.leaf == ".build" || path.hasSuffix("/.build/index-build") {
            let packaged = ["checkouts", "repositories"].contains { child in
                let p = path + "/" + child
                var s = stat()
                if lstat(p, &s) != 0 {
                    if errno == ENOENT { return false }
                    status.fail()
                    return true
                }
                return status.names(p, until: deadline)?.isEmpty != true
            }
            if packaged {
                return Self.outputs.map { path + "/" + $0 }.filter(\.directory)
                    .flatMap { expand($0, until: deadline, status: status) }
            }
        }
        var result = [path]
        guard path.hasSuffix("/.lake/build") else { return result }
        let project = path.parent.parent, packages = path.parent + "/packages"
        let manifest = project + "/lake-manifest.json"
        guard packages.directory, manifest.file,
              (project + "/lakefile.lean").file || (project + "/lakefile.toml").file,
              let data = try? Data(contentsOf: URL(fileURLWithPath: manifest)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["packagesDir"] as? String == ".lake/packages",
              let entries = json["packages"] as? [Any] else { return result }
        for entry in entries.prefix(256) {
            guard let name = (entry as? [String: Any])?["name"] as? String,
                  !["", ".", ".."].contains(name), !name.contains("/") else { continue }
            let p = packages + "/" + name
            if CleanDisk.valid(p), p.directory, (p + "/.lake").directory, (p + "/.lake/build").directory {
                result.append(p + "/.lake/build")
            }
        }
        return result
    }

    private func nodeMarker(_ p: String) -> timespec? {
        let pairs = [("package-lock.json", ".package-lock.json"), ("npm-shrinkwrap.json", ".package-lock.json"),
                     ("pnpm-lock.yaml", ".modules.yaml"), ("yarn.lock", ".yarn-integrity"), ("yarn.lock", ".yarn-state.yml")]
        func readable(_ path: String) -> Bool { path.file && access(path, R_OK) == 0 }
        guard readable(p.parent + "/package.json") else { return nil }
        let cutoff = time(nil) - 7_776_000
        var marker: timespec?
        for (lock, name) in pairs {
            let record = p + "/" + name
            var s = stat()
            if lstat(record, &s) != 0 {
                if errno == ENOENT { continue }
                return nil
            }
            guard s.st_mode & S_IFMT == S_IFREG else { continue }
            guard s.st_mtimespec.tv_sec < cutoff else { return nil }
            if marker == nil, readable(p.parent + "/" + lock), readable(record) { marker = s.st_mtimespec }
        }
        for name in ["index", "HEAD", "logs/HEAD"] {
            var s = stat()
            if stat(p.parent + "/.git/" + name, &s) != 0 {
                if errno == ENOENT || errno == ENOTDIR { continue }
                return nil
            }
            if s.st_mtimespec.tv_sec >= cutoff { return nil }
        }
        return marker
    }

    private struct Candidate: Sendable {
        let path: String
        let identity: String
        let marker: timespec?
        let swiftProject: String?
    }

    private func candidate(_ p: String, rules: MoleWhitelist.Rules, until deadline: TimeInterval, status: Status) -> Candidate? {
        guard CleanDisk.valid(p), !excluded(p), !rules.protects(p),
              let info = CleanDisk.local(p, S_IFDIR), p.physical == p else { return nil }
        var marker: timespec?, swiftProject: String?
        switch p.leaf {
        case "node_modules":
            marker = nodeMarker(p)
            if marker == nil { return nil }
        case "vendor":
            guard (p.parent + "/composer.json").file else { return nil }
        case "bin":
            guard (p + "/Debug").directory || (p + "/Release").directory,
                  let names = status.names(p.parent, until: deadline),
                  names.contains(where: { $0.hasSuffix(".csproj") || $0.hasSuffix(".fsproj") || $0.hasSuffix(".vbproj") })
            else { return nil }
        default:
            if Self.outputs.contains(p.leaf) {
                let scratch = p.parent.leaf == "index-build" ? p.parent.parent : p.parent
                guard !rules.protects(p.parent), !rules.protects(scratch) else { return nil }
                swiftProject = scratch.parent
            }
        }
        return Candidate(path: p, identity: CleanDisk.identity(info), marker: marker, swiftProject: swiftProject)
    }

    private func safe(_ item: Candidate, until deadline: TimeInterval, status: Status) -> Bool {
        defer { if CleanDisk.now >= deadline || Task.isCancelled { status.fail() } }
        let p = item.path
        for name in ["Cargo.toml", "go.mod", "pom.xml", "build.gradle", "build.gradle.kts", "Package.swift", "pyproject.toml"] {
            var s = stat()
            if lstat(p + "/" + name, &s) == 0 {
                if [S_IFREG, S_IFLNK].contains(s.st_mode & S_IFMT) { return false }
            } else if errno != ENOENT { status.fail(); return false }
        }
        var stack = [(p, false)]
        while let (dir, cache) = stack.popLast() {
            guard let names = status.names(dir, until: deadline) else { return false }
            for name in names {
                let path = dir + "/" + name
                var s = stat()
                guard CleanDisk.now < deadline, !Task.isCancelled, !name.hasSuffix("-keypair.json") else { return false }
                guard lstat(path, &s) == 0 else { status.fail(); return false }
                guard s.st_flags & 0x40000000 == 0 else { return false }
                let kind = s.st_mode & S_IFMT
                if name == ".git" && (kind != S_IFREG || s.st_size != 0) { return false }
                if kind == S_IFDIR {
                    let ignored = dir == p && [".cache", ".vite", ".vite-temp", ".vitest-cache"].contains(name)
                    stack.append((path, cache || ignored))
                } else if let t = item.marker, kind == S_IFREG, !cache, name != ".DS_Store" {
                    let m = s.st_mtimespec
                    if (m.tv_sec, m.tv_nsec) > (t.tv_sec, t.tv_nsec) { return false }
                }
            }
        }
        var repo = p.parent
        for _ in 0..<128 {
            var s = stat()
            let prefix = repo == "/" ? "/" : repo + "/"
            if lstat(prefix + ".git", &s) == 0 {
                let args = ["-c", "core.fsmonitor=false", "--git-dir=" + prefix + ".git", "--work-tree=" + repo,
                            "-C", repo, "ls-files", "-z", "--", ":(top,literal,icase)" + String(p.dropFirst(prefix.count))]
                guard CleanDisk.hasDeveloperTools,
                      let tracked = CleanDisk.run("/usr/bin/git", args, until: deadline, home: home)
                else { status.fail(); return false }
                guard tracked.isEmpty else { return false }
                break
            }
            guard errno == ENOENT else { status.fail(); return false }
            if repo == "/" { break }
            repo = repo.parent
        }
        guard CleanDisk.now < deadline, let s = CleanDisk.local(p, S_IFDIR) else { return false }
        return CleanDisk.identity(s) == item.identity && p.physical == p
    }

    private struct Activity: Sendable {
        var open = Set<String>()
        var cwd = Set<String>()
        var commands = ""
        var direct = Set<String>()
        var projects = Set<String>()

        func running(_ path: String, project: Bool) -> Bool {
            var forms = [path]
            if ["/private/tmp/", "/private/var/", "/private/etc/"].contains(where: { path.hasPrefix($0) }) {
                forms.append(String(path.dropFirst(8)))
            }
            return forms.contains { form in
                let listing = project ? cwd : open
                if listing.contains(form) { return true }
                // _purge_lsof_path_form: LC_ALL=C escapes backslashes and non-ASCII bytes.
                if form.utf8.contains(where: { $0 == 92 || $0 > 126 }) {
                    var escaped = ""
                    for byte in form.utf8 {
                        if byte == 92 { escaped += "\\\\" }
                        else if byte > 126 { escaped += String(format: "\\x%02x", byte) }
                        else { escaped.unicodeScalars.append(UnicodeScalar(byte)) }
                    }
                    if listing.contains(escaped) { return true }
                }
                let pattern = NSRegularExpression.escapedPattern(for: form) + "([^a-zA-Z0-9._-]|$)"
                return commands.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
            }
        }

        func protects(_ item: Candidate, home: String) -> Bool {
            let p = item.path, base = p.leaf, project = item.swiftProject ?? p.parent
            if direct.contains(where: { $0.inside(p) }) || running(p, project: false) { return true }
            let runtime = ["node_modules", "venv", ".venv", "dist", "build", "target", ".next", ".nuxt",
                           ".output", "bin", ".build", "Pods", "vendor"]
            if (item.swiftProject != nil || runtime.contains(base)), project != "/", project != home,
               projects.contains(where: { $0.inside(project) }),
               PurgeScanner.indicators.contains(where: { FileManager.default.fileExists(atPath: project + "/" + $0) }) {
                return true
            }
            let check: Bool
            switch base {
            case "node_modules": check = true
            case "DerivedData": check = (p + "/info.plist").file || (p + "/Build").directory
            case "target": check = (project + "/Cargo.toml").file || (project + "/pom.xml").file || (p + "/.rustc_info.json").file
            case ".build": check = (project + "/Package.swift").file || (p + "/workspace-state.json").file || (p + "/build.db").file
            case "venv", ".venv": check = (p + "/pyvenv.cfg").file
            default: check = item.swiftProject != nil
            }
            return check && running(project, project: true)
        }
    }

    // Snapshot once as in _purge_open_listing. A recursive +D per target
    // would re-walk every dependency tree and miss project working directories.
    private static func capture(_ deadline: TimeInterval) -> (listing: Data, table: Data)? {
        guard let listing = CleanDisk.run("/usr/sbin/lsof", ["-nP", "-a", "-u", String(getuid()), "-Ffn"],
                                          until: min(deadline, CleanDisk.now + 15), strict: true),
              let table = CleanDisk.run("/bin/ps", ["-axww", "-o", "pid=,ppid=,args="], until: deadline),
              !table.isEmpty else { return nil }
        return (listing, table)
    }

    private func activity(until deadline: TimeInterval) -> Activity? {
        guard let (listing, table) = snapshot(deadline) else { return nil }
        var result = Activity()
        var parents = [Int32: Int32](), commands = [Int32: String]()
        for line in String(decoding: table, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { continue }
            parents[pid] = parent
            commands[pid] = String(fields[2])
        }
        guard parents[getpid()] != nil else { return nil }
        var own: Set<Int32> = [getpid()]
        var ancestor = getppid()
        while let cmd = commands[ancestor]?.split(separator: " ").first,
              ["bash", "zsh", "sh", "dash", "ksh", "fish", "tcsh", "csh"].contains(String(cmd).leaf.trimmingCharacters(in: CharacterSet(charactersIn: "-"))),
              own.insert(ancestor).inserted, let parent = parents[ancestor] { ancestor = parent }
        var descendants: Set<Int32> = [getpid()]
        while true {
            let previous = descendants.count
            for (pid, parent) in parents where descendants.contains(parent) { descendants.insert(pid) }
            if descendants.count == previous { break }
        }
        own.formUnion(descendants)
        result.commands = commands.filter { !own.contains($0.key) }.values.joined(separator: "\n")
        var cwd = false, outside = false, sawCWD = false, sawPID = false, sawFile = false
        for line in String(decoding: listing, as: UTF8.self).split(separator: "\n") {
            guard CleanDisk.now < deadline, !Task.isCancelled else { return nil }
            switch line.first {
            case "p":
                guard let pid = Int32(line.dropFirst()) else { return nil }
                sawPID = true
                sawFile = false
                outside = !own.contains(pid) && parents[pid] != nil
                cwd = false
            case "f":
                guard sawPID, line.count > 1 else { return nil }
                sawFile = true
                cwd = line == "fcwd"
            case "n":
                guard sawFile else { return nil }
                guard line.hasPrefix("n/") else { if cwd { return nil }; continue }
                if cwd { sawCWD = true }
                guard outside else { continue }
                var path = String(line.dropFirst())
                // lsof can spell Darwin's physical /private roots via their public aliases.
                if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path.hasPrefix("/etc/") {
                    path = "/private" + path
                }
                while path.count > 1 {
                    if cwd { result.cwd.insert(path) }
                    if !result.open.insert(path).inserted && !cwd { break }
                    path = path.parent
                }
            default: return nil
            }
        }
        guard sawCWD else { return nil }
        let dir = home + "/Library/LaunchAgents"
        var s = stat()
        if lstat(dir, &s) != 0 { return errno == ENOENT ? result : nil }
        guard let real = dir.physical, let names = CleanDisk.names(real, until: deadline) else { return nil }
        for name in names where name.hasSuffix(".plist") && !name.hasPrefix(".") {
            let file = real + "/" + name
            guard stat(file, &s) == 0 else {
                if [ENOENT, ENOTDIR, ELOOP].contains(errno) { continue }
                return nil
            }
            if s.st_mode & S_IFMT != S_IFREG { continue }
            guard s.st_flags & 0x40000000 == 0, CleanDisk.now < deadline,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return nil }
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            var refs = ["Program", "WorkingDirectory"].compactMap { plist[$0] as? String }
            refs += plist["ProgramArguments"] as? [String] ?? []
            let projectCount = refs.count
            if let env = plist["EnvironmentVariables"] as? [String: Any] {
                for key in ["PATH", "PYTHONPATH", "VIRTUAL_ENV", "NODE_PATH"] {
                    if let value = env[key] as? String { refs += value.components(separatedBy: ":") }
                }
            }
            for (index, raw) in refs.enumerated() {
                let path = raw.hasPrefix("~/") ? home + String(raw.dropFirst()) : raw
                guard path.hasPrefix("/") else { continue }
                var existing = path, suffix = ""
                while existing != "/" && lstat(existing, &s) != 0 {
                    suffix = "/" + existing.leaf + suffix
                    existing = existing.parent
                }
                let ref = (existing.physical ?? existing) + suffix
                result.direct.insert(ref)
                if index < projectCount { result.projects.insert(ref) }
            }
        }
        return result
    }

    public func scan(customRoots: [String]? = nil) async -> [RawCleanRecord] {
        let deadline = CleanDisk.now + timeout
        let rules = FastDiskKit.withNoDatalessMaterialization { whitelist.snapshot(home: home) }
        guard !rules.protectsEverything else { return [] }
        return await scan(customRoots: customRoots, context: CleanScanContext(home: home, whitelist: rules),
                          rules: rules, deadline: deadline)
    }

    func scan(customRoots: [String]? = nil, context: CleanScanContext, rules: MoleWhitelist.Rules,
              deadline: TimeInterval? = nil) async -> [RawCleanRecord] {
        await report(customRoots: customRoots, context: context, rules: rules,
                     deadline: deadline ?? (CleanDisk.now + timeout)).records
    }

    func scanReport(context: CleanScanContext, rules: MoleWhitelist.Rules) async -> (records: [RawCleanRecord], complete: Bool) {
        await report(customRoots: nil, context: context, rules: rules, deadline: CleanDisk.now + timeout)
    }

    private func report(customRoots: [String]?, context: CleanScanContext, rules: MoleWhitelist.Rules,
                        deadline: TimeInterval) async -> (records: [RawCleanRecord], complete: Bool) {
        let status = Status(hasFullDiskAccess: context.hasFullDiskAccess)
        let physicalHome = home.physical ?? home
        var branches = FastDiskKit.withNoDatalessMaterialization {
            roots(customRoots, rules, context, deadline, status: status)
        }
        guard !branches.isEmpty else {
            return ([], status.complete && CleanDisk.now < deadline && !Task.isCancelled)
        }
        // Preview filter only. Engine/purge-bridge.sh checks activity again before deletion.
        async let captured = FastDiskKit.withNoDatalessMaterialization { activity(until: deadline) }
        var records = [String: RawCleanRecord]()
        var visited = Set<Branch>()
        while !branches.isEmpty && CleanDisk.now < deadline && !Task.isCancelled {
            let hits = await withTaskGroup(of: [Branch].self) { group in
                for branch in branches where visited.insert(branch).inserted {
                    group.addTask {
                        FastDiskKit.withNoDatalessMaterialization { walk(branch, until: deadline, status: status) }
                    }
                }
                var hits = Set<Branch>()
                for await batch in group { hits.formUnion(batch) }
                return hits
            }
            let candidates = FastDiskKit.withNoDatalessMaterialization {
                let paths = Set(hits.flatMap { expand($0.path, until: deadline, status: status) })
                return paths.compactMap { path -> Candidate? in
                    guard CleanDisk.now < deadline, !Task.isCancelled, !context.shouldProtectPath(path) else { return nil }
                    if physicalHome != home, path.inside(physicalHome) {
                        let logical = home + path.dropFirst(physicalHome.count)
                        guard !rules.protects(logical), !context.shouldProtectPath(logical) else { return nil }
                    }
                    return candidate(path, rules: rules, until: deadline, status: status)
                }
            }
            var measured = [String: Int64]()
            // Recompute the remaining budget before scheduling each batch.
            for start in stride(from: 0, to: candidates.count, by: 8) {
                guard CleanDisk.now < deadline, !Task.isCancelled else { break }
                let paths = candidates[start...].prefix(8).map(\.path)
                let batch = await FastDiskKit.batchPhysicalSizeKB(paths: paths,
                    perPathTimeoutSeconds: min(5, deadline - CleanDisk.now))
                measured.merge(batch) { _, new in new }
            }
            let sizes = measured
            if sizes.count != candidates.count { status.fail() }
            // The bridge applies its 1 MiB minimum only to known sizes.
            let large = candidates.filter { (sizes[$0.path] ?? 1024) >= 1024 }
            guard let snapshot = await captured else { return ([], false) }
            await withTaskGroup(of: RawCleanRecord?.self) { group in
                var active = 0
                for item in large {
                    if active == 8 {
                        if let next = await group.next(), let row = next { records[row.path] = row }
                        active -= 1
                    }
                    if CleanDisk.now >= deadline || Task.isCancelled { break }
                    active += 1
                    group.addTask {
                        FastDiskKit.withNoDatalessMaterialization {
                            let end = min(deadline, CleanDisk.now + 3)
                            guard !snapshot.protects(item, home: physicalHome), safe(item, until: end, status: status)
                            else { return nil }
                            let kb = sizes[item.path]
                            return RawCleanRecord(identity: item.identity, sizeKB: kb ?? 0, sizeKnown: kb != nil,
                                                  section: "Project purge", path: item.path)
                        }
                    }
                }
                for await row in group {
                    if let row { records[row.path] = row }
                }
            }
            branches = hits.filter { hit in
                Self.retry.contains(hit.path.leaf) && hit.depth < 6 && records[hit.path] == nil
                    && (sizes[hit.path] ?? 1024) >= 1024
            }.map { $0 }
        }
        let rows = records.values.filter { row in
            var parent = row.path.parent
            while parent.count > 1 {
                if records[parent] != nil { return false }
                parent = parent.parent
            }
            return true
        }.sorted { $0.path < $1.path }
        return (rows, status.complete && CleanDisk.now < deadline && !Task.isCancelled)
    }
}
