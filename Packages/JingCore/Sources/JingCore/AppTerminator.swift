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
