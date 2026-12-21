import AppKit
import Darwin
import Foundation

public enum QuitOutcome: Equatable, Sendable {
    case alreadyStopped
    case terminated
    case stillRunning(processNames: [String])
}

public enum AppTerminator: Sendable {
    private static let pollIntervalNanoseconds: UInt64 = 100_000_000
    private static let sigkillFallbackDelay: TimeInterval = 1.5

    public struct RawRunningProcess: Sendable {
        public let pid: pid_t
        public let isTerminated: Bool
        public let bundlePath: String?
        public let executablePath: String?

        public init(pid: pid_t, isTerminated: Bool, bundlePath: String?, executablePath: String?) {
            self.pid = pid
            self.isTerminated = isTerminated
            self.bundlePath = bundlePath
            self.executablePath = executablePath
        }
    }

    /// Copy workspace metadata only. Defer path normalization and symlink resolution to build.
    public static func snapshotRawRunningProcesses() -> [RawRunningProcess] {
        NSWorkspace.shared.runningApplications.map { app in
            RawRunningProcess(
                pid: app.processIdentifier,
                isTerminated: app.isTerminated,
                bundlePath: app.bundleURL?.path,
                executablePath: app.executableURL?.path
            )
        }
    }

    /// For display only. Quit operations always query live processes.
    public struct RunningAppIndex: Sendable {
        private let rawBundlePaths: Set<String>
        private let resolvedBundlePaths: Set<String>
        private let rawExecutablePaths: [String]
        private let resolvedExecutablePaths: [String]

        public static let empty = RunningAppIndex(
            rawBundlePaths: [], resolvedBundlePaths: [], rawExecutablePaths: [], resolvedExecutablePaths: []
        )

        public static func build(
            from processes: [RawRunningProcess], excludingPID: pid_t = getpid()
        ) -> RunningAppIndex {
            var rawBundles = Set<String>()
            var resolvedBundles = Set<String>()
            var rawExecutables = Set<String>()
            var resolvedExecutables = Set<String>()
            var standardized: [String: String] = [:]
            var resolved: [String: String] = [:]

            func paths(for path: String) -> (raw: String, resolved: String) {
                if let raw = standardized[path], let target = resolved[raw] {
                    return (raw, target)
                }
                let url = URL(filePath: path).standardizedFileURL
                let raw = url.path
                let target = resolved[raw] ?? url.resolvingSymlinksInPath().path
                standardized[path] = raw
                resolved[raw] = target
                return (raw, target)
            }

            for process in processes {
                guard process.pid > 0, process.pid != excludingPID, !process.isTerminated else { continue }
                if let path = process.bundlePath {
                    let bundle = paths(for: path)
                    rawBundles.insert(bundle.raw)
                    resolvedBundles.insert(bundle.resolved)
                }
                if let path = process.executablePath {
                    let executable = paths(for: path)
                    rawExecutables.insert(executable.raw)
                    resolvedExecutables.insert(executable.resolved)
                }
            }
            return RunningAppIndex(
                rawBundlePaths: rawBundles,
                resolvedBundlePaths: resolvedBundles,
                rawExecutablePaths: Array(rawExecutables),
                resolvedExecutablePaths: Array(resolvedExecutables)
            )
        }

        public static func capture() -> RunningAppIndex {
            build(from: snapshotRawRunningProcesses())
        }

        public func isRunning(appPath: String, resolvedAppPath: String? = nil) -> Bool {
            let url = URL(filePath: appPath).standardizedFileURL
            let raw = url.path
            let rawPrefix = raw + "/"
            if rawBundlePaths.contains(raw) || rawExecutablePaths.contains(where: { $0.hasPrefix(rawPrefix) }) {
                return true
            }
            let resolved = resolvedAppPath ?? url.resolvingSymlinksInPath().path
            let resolvedPrefix = resolved + "/"
            return resolvedBundlePaths.contains(resolved)
                || resolvedExecutablePaths.contains(where: { $0.hasPrefix(resolvedPrefix) })
        }

        /// Compute off the main thread so rows only need a set lookup.
        public func runningAppPaths(among appPaths: [String]) -> Set<String> {
            guard !rawBundlePaths.isEmpty || !rawExecutablePaths.isEmpty else { return [] }
            return Set(appPaths).filter { isRunning(appPath: $0) }
        }
    }

    static func matchesAppBundle(
        candidateBundlePath: String?,
        candidateExecutablePath: String?,
        rawAppPath: String,
        resolvedAppPath: String
    ) -> Bool {
        if let candidateBundlePath {
            let cleanRaw = URL(filePath: candidateBundlePath).standardizedFileURL.path
            let cleanResolved = URL(filePath: candidateBundlePath).standardizedFileURL.resolvingSymlinksInPath().path
            if cleanRaw == rawAppPath || cleanResolved == resolvedAppPath {
                return true
            }
        }
        if let candidateExecutablePath {
            let execRaw = URL(filePath: candidateExecutablePath).standardizedFileURL.path
            let execResolved = URL(filePath: candidateExecutablePath).standardizedFileURL.resolvingSymlinksInPath().path
            if execRaw.hasPrefix(rawAppPath + "/") || execResolved.hasPrefix(resolvedAppPath + "/") {
                return true
            }
        }
        return false
    }

    public static func runningInstances(bundleID: String, appURL: URL? = nil) -> [NSRunningApplication] {
        let selfPID = getpid()
        var seenPIDs = Set<pid_t>()
        var matches: [NSRunningApplication] = []

        func consider(_ app: NSRunningApplication) {
            let pid = app.processIdentifier
            guard pid > 0, pid != selfPID, !app.isTerminated, seenPIDs.insert(pid).inserted else {
                return
            }
            matches.append(app)
        }

        // When an explicit app bundle URL is provided, scope termination strictly to
        // processes belonging to that exact bundle path so sibling copies sharing the
        // same bundle identifier at another location are never terminated.
        if let appURL {
            let rawAppPath = appURL.standardizedFileURL.path
            let resolvedAppPath = appURL.standardizedFileURL.resolvingSymlinksInPath().path
            for app in NSWorkspace.shared.runningApplications {
                if matchesAppBundle(
                    candidateBundlePath: app.bundleURL?.path,
                    candidateExecutablePath: app.executableURL?.path,
                    rawAppPath: rawAppPath,
                    resolvedAppPath: resolvedAppPath
                ) {
                    consider(app)
                }
            }
            return matches
        }

        if !bundleID.isEmpty {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
                consider(app)
            }
        }

        return matches
    }

    public static func requestQuit(
        bundleID: String,
        appURL: URL? = nil,
        timeout: TimeInterval = 4.0
    ) async -> QuitOutcome {
        let initial = runningInstances(bundleID: bundleID, appURL: appURL)
        guard !initial.isEmpty else { return .alreadyStopped }

        for app in initial {
            _ = app.terminate()
        }

        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            let alive = aliveInstances(tracking: initial, bundleID: bundleID, appURL: appURL)
            if alive.isEmpty {
                return .terminated
            }
            if Date() >= deadline || Task.isCancelled {
                return .stillRunning(processNames: processNames(for: alive))
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    public static func forceQuit(
        bundleID: String,
        appURL: URL? = nil,
        timeout: TimeInterval = 3.0
    ) async -> QuitOutcome {
        let initial = runningInstances(bundleID: bundleID, appURL: appURL)
        guard !initial.isEmpty else { return .alreadyStopped }

        for app in initial {
            _ = app.forceTerminate()
        }

        let start = Date()
        let deadline = start.addingTimeInterval(max(0, timeout))
        let selfPID = getpid()
        var sigkillSent = false

        while true {
            let alive = aliveInstances(tracking: initial, bundleID: bundleID, appURL: appURL)
            if alive.isEmpty {
                return .terminated
            }
            let now = Date()
            if !sigkillSent && now.timeIntervalSince(start) >= sigkillFallbackDelay {
                sigkillSent = true
                for app in alive {
                    let pid = app.processIdentifier
                    if pid > 0 && pid != selfPID {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
            if now >= deadline || Task.isCancelled {
                return .stillRunning(processNames: processNames(for: alive))
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    private static func isProcessAlive(_ app: NSRunningApplication) -> Bool {
        if app.isTerminated { return false }
        let pid = app.processIdentifier
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private static func aliveInstances(
        tracking initial: [NSRunningApplication],
        bundleID: String,
        appURL: URL?
    ) -> [NSRunningApplication] {
        var seen = Set<pid_t>()
        var result: [NSRunningApplication] = []
        for app in initial + runningInstances(bundleID: bundleID, appURL: appURL) {
            let pid = app.processIdentifier
            if isProcessAlive(app) && seen.insert(pid).inserted {
                result.append(app)
            }
        }
        return result
    }

    private static func processNames(for apps: [NSRunningApplication]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for app in apps {
            let name = app.localizedName
                ?? app.executableURL?.lastPathComponent
                ?? app.bundleIdentifier
                ?? "PID \(app.processIdentifier)"
            if seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }
}
