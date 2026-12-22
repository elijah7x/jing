import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation

struct JingReleaseUpdate: Equatable, Sendable {
    let version: String
    let build: Int?
    let downloadURL: URL
    let assetName: String
    let expectedSize: Int64?
    let expectedSHA256: String?
}

enum JingUpdatePhase: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case available(JingReleaseUpdate)
    case downloading(progress: Double, release: JingReleaseUpdate)
    case installing(release: JingReleaseUpdate)
    case failed(String)
}

@MainActor
@Observable
final class JingUpdater {
    static let shared = JingUpdater()

    private(set) var phase: JingUpdatePhase = .idle

    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var activeCheckID: UUID?
    @ObservationIgnored private var installTask: Task<Void, Never>?
    @ObservationIgnored private var activeDownload: DownloadHandle?
    @ObservationIgnored private var activeInstallID: UUID?
    @ObservationIgnored private var autoTask: Task<Void, Never>?

    init() {
        if let swapError = JingUpdaterEngine.consumeSwapErrorMessage() {
            phase = .failed(swapError)
        }
        Task.detached(priority: .utility) {
            JingUpdaterEngine.cleanupStaleTempDirectories()
        }
    }

    var currentVersion: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "0.1.0" : trimmed
    }

    var currentBuild: Int {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
        if let number = raw as? Int, number >= 0 {
            return number
        }
        if let text = raw as? String,
           let parsed = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed >= 0 {
            return parsed
        }
        return 1
    }

    var currentVersionDisplay: String {
        let normalized = JingUpdaterEngine.stripVersionPrefix(currentVersion)
        return "v\(normalized) (\(currentBuild))"
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .installing:
            return true
        case .idle, .upToDate, .available, .failed:
            return false
        }
    }

    var hasAvailableUpdate: Bool {
        if case .available = phase {
            return true
        }
        return false
    }

    func checkForUpdates() {
        runCheck(silent: false)
    }

    /// Background auto-check loop: checks 8 seconds after launch and every 6 hours while
    /// enabled. Silent on failure; never installs automatically.
    func setAutomaticChecks(enabled: Bool) {
        autoTask?.cancel()
        autoTask = nil
        guard enabled else { return }
        autoTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let self else { return }
                if !self.isBusy {
                    self.runCheck(silent: true)
                }
                do {
                    try await Task.sleep(for: .seconds(Self.autoCheckInterval))
                } catch {
                    return
                }
            }
        }
    }

    private static let autoCheckInterval: TimeInterval = 6 * 60 * 60

    private func runCheck(silent: Bool) {
        guard !isBusy else { return }
        if silent {
            guard checkTask == nil else { return }
        } else {
            checkTask?.cancel()
            phase = .checking
        }

        let checkID = UUID()
        activeCheckID = checkID
        let version = currentVersion
        let build = currentBuild

        checkTask = Task { [weak self] in
            defer {
                if self?.activeCheckID == checkID {
                    self?.checkTask = nil
                    self?.activeCheckID = nil
                }
            }
            do {
                let update = try await JingUpdaterEngine.fetchLatestUpdate(
                    currentVersion: version,
                    currentBuild: build
                )
                guard let self, !Task.isCancelled, self.activeCheckID == checkID else { return }
                if silent {
                    guard !self.isBusy else { return }
                    if let update {
                        self.phase = .available(update)
                    } else if case .available = self.phase {
                        self.phase = .idle
                    }
                } else {
                    if let update {
                        self.phase = .available(update)
                    } else {
                        self.phase = .upToDate
                    }
                }
            } catch is CancellationError {
                guard let self, self.activeCheckID == checkID else { return }
                if !silent, case .checking = self.phase {
                    self.phase = .idle
                }
            } catch {
                guard let self, self.activeCheckID == checkID else { return }
                if !silent {
                    self.phase = .failed(JingUpdaterEngine.userMessage(for: error))
                }
            }
        }
    }

    @discardableResult
    func installAvailableUpdate(canInstall: @escaping @MainActor () -> Bool) -> Bool {
        guard case .available(let release) = phase else { return false }
        guard canInstall() else { return false }

        let appURL = Bundle.main.bundleURL.standardizedFileURL
        let parentURL = appURL.deletingLastPathComponent()
        guard appURL.pathExtension.lowercased() == "app",
              !appURL.path.contains("/AppTranslocation/") else {
            phase = .failed(String(localized: "请将 Jing 放入「应用程序」文件夹后再更新"))
            return false
        }

        guard FileManager.default.isWritableFile(atPath: parentURL.path) else {
            phase = .failed(String(localized: "当前账户没有应用所在目录的写入权限，无法更新"))
            return false
        }

        guard JingUpdaterEngine.isAllowedGitHubURL(release.downloadURL) else {
            phase = .failed(String(localized: "更新链接不受信任，已中止"))
            return false
        }

        let version = currentVersion
        let build = currentBuild
        let installID = UUID()
        activeInstallID = installID
        phase = .downloading(progress: 0, release: release)

        installTask = Task { [weak self] in
            guard let self else { return }
            var workDir: URL?
            var shouldCleanupWorkDir = true

            defer {
                if self.activeInstallID == installID {
                    self.activeDownload = nil
                    self.installTask = nil
                    self.activeInstallID = nil
                }
                if shouldCleanupWorkDir, let workDir {
                    try? FileManager.default.removeItem(at: workDir)
                }
            }

            do {
                let dir = try JingUpdaterEngine.makePrivateTempDirectory()
                workDir = dir
                let dmgURL = dir.appendingPathComponent("update.dmg", isDirectory: false)

                let handle = JingUpdaterEngine.makeDownload(
                    from: release.downloadURL,
                    to: dmgURL,
                    userAgent: "Jing/\(version)",
                    expectedSize: release.expectedSize,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeInstallID == installID else { return }
                            if case .downloading(_, let activeRelease) = self.phase,
                               activeRelease == release {
                                self.phase = .downloading(progress: progress, release: release)
                            }
                        }
                    }
                )
                self.activeDownload = handle

                let downloadedURL = try await withTaskCancellationHandler {
                    try await handle.run()
                } onCancel: {
                    handle.cancel()
                }

                guard self.activeInstallID == installID else {
                    throw CancellationError()
                }
                self.activeDownload = nil
                try Task.checkCancellation()

                self.phase = .installing(release: release)

                let stageTask = Task.detached(priority: .userInitiated) {
                    try JingUpdaterEngine.verifyAndStageUpdate(
                        dmgURL: downloadedURL,
                        workDir: dir,
                        release: release,
                        currentVersion: version,
                        currentBuild: build
                    )
                }
                let stagedAppURL = try await withTaskCancellationHandler {
                    try await stageTask.value
                } onCancel: {
                    stageTask.cancel()
                }

                try Task.checkCancellation()
                guard self.activeInstallID == installID else {
                    throw CancellationError()
                }

                while !canInstall() {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .seconds(1))
                    try Task.checkCancellation()
                    guard self.activeInstallID == installID else {
                        throw CancellationError()
                    }
                }

                let currentPID = ProcessInfo.processInfo.processIdentifier
                try await Task.detached(priority: .userInitiated) {
                    try JingUpdaterEngine.launchSwapper(
                        currentPID: currentPID,
                        stagedAppURL: stagedAppURL,
                        destinationAppURL: appURL,
                        workDir: dir
                    )
                }.value

                shouldCleanupWorkDir = false
                JingRelaunchState.markTerminating()
                NSApp.terminate(nil)
            } catch is CancellationError {
                guard self.activeInstallID == installID else { return }
                switch self.phase {
                case .downloading(_, let activeRelease) where activeRelease == release,
                     .installing(let activeRelease) where activeRelease == release:
                    self.phase = .available(release)
                default:
                    break
                }
            } catch {
                guard self.activeInstallID == installID else { return }
                self.phase = .failed(JingUpdaterEngine.userMessage(for: error))
            }
        }
        return true
    }

    func cancelDownload() {
        guard case .downloading(_, let release) = phase else { return }
        activeInstallID = nil
        activeDownload?.cancel()
        activeDownload = nil
        installTask?.cancel()
        installTask = nil
        phase = .available(release)
    }
}

// MARK: - Updater Engine

private enum JingUpdaterEngine {
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/elijah7x/jing/releases/latest")!
    static let expectedBundleID = "com.elijah7x.Jing"
    static let expectedAppName = "Jing.app"
    static let codeSignRequirement = #"anchor apple generic and identifier "com.elijah7x.Jing" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "5WF7HRPLRX""#
    static let checkTimeout: TimeInterval = 20
    static let downloadRequestTimeout: TimeInterval = 30
    static let downloadResourceTimeout: TimeInterval = 1800
    static let defaultProcessTimeout: TimeInterval = 120
    static let staleTempDirectoryAge: TimeInterval = 24 * 60 * 60
    static let hashChunkSize = 1024 * 1024 // 1 MiB
    static let allowedHosts: Set<String> = [
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "codeload.github.com",
    ]

    struct GitHubRelease: Decodable, Sendable {
        let tagName: String
        let draft: Bool
        let prerelease: Bool
        let assets: [GitHubAsset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case draft
            case prerelease
            case assets
        }
    }

    struct GitHubAsset: Decodable, Sendable {
        let name: String
        let browserDownloadURL: String
        let size: Int64?
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
            case digest
        }
    }

    enum UpdaterError: Error, Sendable {
        case httpStatus(Int)
        case releaseUnavailable
        case untrustedRedirect
        case invalidRelease
        case invalidVersion
        case missingAsset
        case decodeFailed
        case downloadIncomplete
        case sizeMismatch
        case checksumMismatch
        case mountFailed
        case appNotFoundInDMG
        case copyFailed
        case invalidAppBundle
        case bundleIDMismatch
        case notNewerVersion
        case codeSignFailed
        case gatekeeperRejected
        case processTimedOut
        case swapLaunchFailed
    }

    struct ProcessResult: Sendable {
        let exitCode: Int32
        let stderr: String
    }

    // MARK: URL & Version Helpers

    static func isAllowedGitHubURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              allowedHosts.contains(host),
              components.user == nil,
              components.password == nil else {
            return false
        }
        if let port = components.port, port != 443 {
            return false
        }
        return true
    }

    static func stripVersionPrefix(_ raw: String) -> String {
        if raw.hasPrefix("v") || raw.hasPrefix("V") {
            return String(raw.dropFirst())
        }
        return raw
    }

    static func parseStrictSemVer(_ stripped: String) -> [Int]? {
        guard !stripped.isEmpty else { return nil }
        let parts = stripped.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }

        var segments: [Int] = []
        segments.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(part.count > 1 && part.first == "0"),
                  let value = Int(part) else {
                return nil
            }
            segments.append(value)
        }
        return segments
    }

    static func compareVersionSegments(_ lhs: [Int], _ rhs: [Int]) -> Int {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b {
                return a < b ? -1 : 1
            }
        }
        return 0
    }

    static func isCandidateNewer(
        candidateVersion: [Int],
        candidateBuild: Int?,
        thanCurrentVersion currentVersion: [Int],
        currentBuild: Int
    ) -> Bool {
        let cmp = compareVersionSegments(candidateVersion, currentVersion)
        if cmp != 0 {
            return cmp > 0
        }
        if let candidateBuild {
            return candidateBuild > currentBuild
        }
        return false
    }

    static func parseExactAssetBuild(name: String, expectedVersion: String) -> Int? {
        let prefix = "Jing-\(expectedVersion)-"
        let suffix = ".dmg"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else {
            return nil
        }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        guard start < end else {
            return nil
        }
        let buildPart = name[start..<end]
        guard buildPart.allSatisfy({ $0.isASCII && $0.isNumber }),
              !(buildPart.count > 1 && buildPart.first == "0"),
              let build = Int(buildPart),
              build >= 0 else {
            return nil
        }
        return build
    }

    static func parseSHA256Digest(_ digest: String?) -> String? {
        guard let digest else { return nil }
        let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("sha256:") else { return nil }
        let hex = String(trimmed.dropFirst("sha256:".count))
        guard hex.count == 64,
              hex.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
            return nil
        }
        return hex
    }

    // MARK: Check for Updates

    static func fetchLatestUpdate(
        currentVersion: String,
        currentBuild: Int
    ) async throws -> JingReleaseUpdate? {
        let redirectDelegate = GitHubRedirectDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = checkTimeout
        config.timeoutIntervalForResource = checkTimeout
        config.waitsForConnectivity = false
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil

        let session = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: latestReleaseURL)
        request.httpMethod = "GET"
        request.timeoutInterval = checkTimeout
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Jing/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if redirectDelegate.wasRedirectBlocked {
                throw UpdaterError.untrustedRedirect
            }
            throw error
        }

        if redirectDelegate.wasRedirectBlocked {
            throw UpdaterError.untrustedRedirect
        }

        guard let http = response as? HTTPURLResponse else {
            throw UpdaterError.invalidRelease
        }
        if let finalURL = http.url, !isAllowedGitHubURL(finalURL) {
            throw UpdaterError.untrustedRedirect
        }

        if http.statusCode == 404 {
            throw UpdaterError.releaseUnavailable
        }
        guard http.statusCode == 200 else {
            throw UpdaterError.httpStatus(http.statusCode)
        }

        let release: GitHubRelease
        do {
            release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdaterError.decodeFailed
        }

        guard !release.draft,
              !release.prerelease,
              !release.tagName.contains("-") else {
            throw UpdaterError.invalidRelease
        }

        let strippedVersion = stripVersionPrefix(release.tagName)
        guard let candidateSegments = parseStrictSemVer(strippedVersion) else {
            throw UpdaterError.invalidVersion
        }

        guard let matched = selectDMGAsset(from: release.assets, expectedVersion: strippedVersion) else {
            throw UpdaterError.missingAsset
        }

        let candidateBuild = matched.build
        let currentSegments = parseStrictSemVer(stripVersionPrefix(currentVersion)) ?? [0, 1, 0]

        guard isCandidateNewer(
            candidateVersion: candidateSegments,
            candidateBuild: candidateBuild,
            thanCurrentVersion: currentSegments,
            currentBuild: currentBuild
        ) else {
            return nil
        }

        let expectedSize: Int64? = if let size = matched.asset.size, size > 0 { size } else { nil }
        let expectedSHA256 = parseSHA256Digest(matched.asset.digest)

        return JingReleaseUpdate(
            version: strippedVersion,
            build: candidateBuild,
            downloadURL: matched.url,
            assetName: matched.asset.name,
            expectedSize: expectedSize,
            expectedSHA256: expectedSHA256
        )
    }

    private static func selectDMGAsset(
        from assets: [GitHubAsset],
        expectedVersion: String
    ) -> (asset: GitHubAsset, url: URL, build: Int)? {
        var best: (asset: GitHubAsset, url: URL, build: Int)?
        for asset in assets {
            guard let build = parseExactAssetBuild(name: asset.name, expectedVersion: expectedVersion) else {
                continue
            }
            guard let url = URL(string: asset.browserDownloadURL),
                  isAllowedGitHubURL(url) else {
                continue
            }
            if let existing = best {
                if build > existing.build {
                    best = (asset, url, build)
                }
            } else {
                best = (asset, url, build)
            }
        }
        return best
    }

    // MARK: Download

    static func makeDownload(
        from url: URL,
        to destinationURL: URL,
        userAgent: String,
        expectedSize: Int64?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) -> DownloadHandle {
        let delegate = DownloadSessionDelegate(
            destinationURL: destinationURL,
            expectedSize: expectedSize,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = downloadRequestTimeout
        config.timeoutIntervalForResource = downloadResourceTimeout
        config.waitsForConnectivity = false
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = downloadRequestTimeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let task = session.downloadTask(with: request)
        return DownloadHandle(session: session, task: task, delegate: delegate)
    }

    // MARK: Verification & Staging

    static func makePrivateTempDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("jing-update-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    /// Removes leftovers of our own interrupted updates in NSTemporaryDirectory only
    /// (`jing-update-*` directories owned by the current user and older than one day).
    /// Never touches backup directories beside the installed app.
    static func cleanupStaleTempDirectories() {
        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: tempRoot,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }

        let currentUID = getuid()
        let cutoff = Date().addingTimeInterval(-staleTempDirectoryAge)

        for itemURL in entries {
            guard itemURL.lastPathComponent.hasPrefix("jing-update-") else {
                continue
            }
            guard let attrs = try? fm.attributesOfItem(atPath: itemURL.path),
                  (attrs[.type] as? FileAttributeType) == .typeDirectory,
                  let ownerID = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value,
                  ownerID == currentUID,
                  let modDate = attrs[.modificationDate] as? Date,
                  modDate < cutoff else {
                continue
            }

            let mountURL = itemURL.appendingPathComponent("mount", isDirectory: true)
            if fm.fileExists(atPath: mountURL.path),
               let dirVol = try? itemURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
               let mountVol = try? mountURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
               !dirVol.isEqual(mountVol) {
                continue
            }

            try? fm.removeItem(at: itemURL)
        }
    }

    static func verifyAndStageUpdate(
        dmgURL: URL,
        workDir: URL,
        release: JingReleaseUpdate,
        currentVersion: String,
        currentBuild: Int
    ) throws -> URL {
        let fm = FileManager.default

        // 1. Exact byte count verification
        if let expectedSize = release.expectedSize {
            let attrs = try fm.attributesOfItem(atPath: dmgURL.path)
            guard let actualSize = (attrs[.size] as? NSNumber)?.int64Value,
                  actualSize == expectedSize else {
                throw UpdaterError.sizeMismatch
            }
        }

        // 2. Streaming SHA-256 verification (1 MiB chunks)
        if let expectedSHA256 = release.expectedSHA256 {
            let actualSHA256 = try sha256Hex(of: dmgURL)
            guard actualSHA256 == expectedSHA256 else {
                throw UpdaterError.checksumMismatch
            }
        }

        // 3. Mount DMG into private 0700 directory, copy Jing.app via ditto, always detach
        let mountDir = workDir.appendingPathComponent("mount", isDirectory: true)
        let stageDir = workDir.appendingPathComponent("stage", isDirectory: true)
        try fm.createDirectory(at: mountDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let stagedAppURL = stageDir.appendingPathComponent(expectedAppName, isDirectory: true)

        do {
            var attachAttempted = false
            defer {
                if attachAttempted {
                    _ = try? runProcess(
                        executable: "/usr/bin/hdiutil",
                        arguments: ["detach", mountDir.path, "-force"],
                        timeout: 30
                    )
                }
            }

            attachAttempted = true
            let attachResult = try runProcess(
                executable: "/usr/bin/hdiutil",
                arguments: [
                    "attach",
                    "-readonly",
                    "-nobrowse",
                    "-noautoopen",
                    "-mountpoint",
                    mountDir.path,
                    dmgURL.path,
                ]
            )
            guard attachResult.exitCode == 0 else {
                throw UpdaterError.mountFailed
            }

            let mountedAppURL = mountDir.appendingPathComponent(expectedAppName, isDirectory: true)
            guard fm.fileExists(atPath: mountedAppURL.path) else {
                throw UpdaterError.appNotFoundInDMG
            }

            let lstatAttrs = try fm.attributesOfItem(atPath: mountedAppURL.path)
            let resourceValues = try mountedAppURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard (lstatAttrs[.type] as? FileAttributeType) == .typeDirectory,
                  resourceValues.isSymbolicLink != true,
                  resourceValues.isDirectory == true else {
                throw UpdaterError.appNotFoundInDMG
            }

            let copyResult = try runProcess(
                executable: "/usr/bin/ditto",
                arguments: [mountedAppURL.path, stagedAppURL.path]
            )
            guard copyResult.exitCode == 0 else {
                throw UpdaterError.copyFailed
            }
        }

        let stagedAttrs = try fm.attributesOfItem(atPath: stagedAppURL.path)
        guard (stagedAttrs[.type] as? FileAttributeType) == .typeDirectory else {
            throw UpdaterError.invalidAppBundle
        }

        // 4. Verify staged Info.plist bundle ID & forward-only version/build
        let infoPlistURL = stagedAppURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        let plistAttrs = try fm.attributesOfItem(atPath: infoPlistURL.path)
        guard (plistAttrs[.type] as? FileAttributeType) == .typeRegular else {
            throw UpdaterError.invalidAppBundle
        }

        let plistData = try Data(contentsOf: infoPlistURL)
        guard let plist = try PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any] else {
            throw UpdaterError.invalidAppBundle
        }

        guard let bundleID = plist["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleID else {
            throw UpdaterError.bundleIDMismatch
        }

        guard let rawStagedVersion = plist["CFBundleShortVersionString"] as? String,
              let stagedSegments = parseStrictSemVer(stripVersionPrefix(rawStagedVersion.trimmingCharacters(in: .whitespacesAndNewlines))) else {
            throw UpdaterError.invalidAppBundle
        }

        let stagedBuild: Int?
        if let intBuild = plist["CFBundleVersion"] as? Int, intBuild >= 0 {
            stagedBuild = intBuild
        } else if let strBuild = plist["CFBundleVersion"] as? String,
                  let parsed = Int(strBuild.trimmingCharacters(in: .whitespacesAndNewlines)),
                  parsed >= 0 {
            stagedBuild = parsed
        } else {
            stagedBuild = nil
        }

        let currentSegments = parseStrictSemVer(stripVersionPrefix(currentVersion)) ?? [0, 1, 0]
        guard isCandidateNewer(
            candidateVersion: stagedSegments,
            candidateBuild: stagedBuild,
            thanCurrentVersion: currentSegments,
            currentBuild: currentBuild
        ) else {
            throw UpdaterError.notNewerVersion
        }

        // 5. Verify Developer ID code signature against strict team + bundle requirement
        let verifyResult = try runProcess(
            executable: "/usr/bin/codesign",
            arguments: [
                "--verify",
                "--deep",
                "--strict",
                "-R=\(codeSignRequirement)",
                stagedAppURL.path,
            ]
        )
        guard verifyResult.exitCode == 0 else {
            throw UpdaterError.codeSignFailed
        }

        // 6. Verify Gatekeeper / notarization assessment via spctl
        let spctlResult = try runProcess(
            executable: "/usr/sbin/spctl",
            arguments: [
                "--assess",
                "--type",
                "execute",
                stagedAppURL.path,
            ]
        )
        guard spctlResult.exitCode == 0 else {
            throw UpdaterError.gatekeeperRejected
        }

        return stagedAppURL
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: hashChunkSize)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Atomic Swapper Launch

    static var swapErrorMarkerURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("Jing", isDirectory: true)
            .appendingPathComponent("update-swap-error.txt", isDirectory: false)
    }

    static func consumeSwapErrorMessage() -> String? {
        let url = swapErrorMarkerURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let message = (try? String(contentsOf: url, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try? FileManager.default.removeItem(at: url)
        return (message?.isEmpty == false) ? message : nil
    }

    static func launchSwapper(
        currentPID: Int32,
        stagedAppURL: URL,
        destinationAppURL: URL,
        workDir: URL
    ) throws {
        let errorMarkerURL = swapErrorMarkerURL
        try? FileManager.default.removeItem(at: errorMarkerURL)

        let readyFileURL = workDir.appendingPathComponent("swapper.ready", isDirectory: false)
        try? FileManager.default.removeItem(at: readyFileURL)

        let swapUUID = UUID().uuidString.lowercased()
        let backupPath = destinationAppURL.standardizedFileURL.deletingLastPathComponent()
            .appendingPathComponent(".jing-update-backup-\(swapUUID)/Jing.app").path
        let script = #"""
        # Logging out must not stop the swap between its two renames.
        trap '' HUP INT TERM
        umask 077

        if [ "$#" -lt 10 ]; then
            exit 1
        fi

        pid="$1"
        staged_src="$2"
        dest_app="$3"
        work_dir="$4"
        swap_id="$5"
        error_marker="$6"
        timeout_message="$8"
        recovery_failed_message="$9"
        restored_message="${10}"
        ready_file="$7"

        case "$pid" in
            ''|*[!0-9]*) exit 1 ;;
        esac
        case "$dest_app" in
            /*) ;;
            *) exit 1 ;;
        esac
        case "$swap_id" in
            ''|*/*) exit 1 ;;
        esac
        if [ -z "$staged_src" ] || [ -z "$work_dir" ] || [ -z "$error_marker" ] || [ -z "$ready_file" ]; then
            exit 1
        fi

        while [ "${dest_app%/}" != "$dest_app" ] && [ "$dest_app" != "/" ]; do
            dest_app="${dest_app%/}"
        done

        if ! printf 'ready\n' > "$ready_file"; then
            exit 1
        fi

        write_error() {
            local msg="$1"
            local marker_dir="${error_marker%/*}"
            if [ -n "$marker_dir" ] && [ "$marker_dir" != "$error_marker" ]; then
                /bin/mkdir -p -m 0700 -- "$marker_dir" 2>/dev/null || true
            fi
            printf '%s' "$msg" > "$error_marker" 2>/dev/null || true
        }

        reopen_app() {
            local app_path="$1"
            if [ -n "$app_path" ] && [ -e "$app_path" ]; then
                /usr/bin/open "$app_path" </dev/null >/dev/null 2>&1 || true
            fi
        }

        parent_dir="${dest_app%/*}"
        if [ -z "$parent_dir" ]; then
            parent_dir="/"
        fi
        same_vol_stage="$parent_dir/.jing-update-stage-$swap_id"
        backup_dir="$parent_dir/.jing-update-backup-$swap_id"
        backup_app="$backup_dir/Jing.app"

        waited=0
        exited=0
        while [ "$waited" -lt 300 ]; do
            if ! kill -0 "$pid" 2>/dev/null; then
                exited=1
                break
            fi
            /bin/sleep 0.1
            waited=$((waited + 1))
        done

        if [ "$exited" -ne 1 ]; then
            write_error "$timeout_message"
            /bin/rm -rf -- "$work_dir" 2>/dev/null || true
            exit 1
        fi

        created_stage=0
        created_backup_dir=0
        moved_old=0
        swapped_new=0
        restored_old=0

        fail_and_recover() {
            if [ "$moved_old" -eq 1 ] && [ "$swapped_new" -eq 0 ] && [ -e "$backup_app" ] && [ ! -e "$dest_app" ] && [ ! -L "$dest_app" ]; then
                if /bin/mv -- "$backup_app" "$dest_app" 2>/dev/null; then
                    restored_old=1
                else
                    restored_old=0
                fi
            fi
            if [ "$created_stage" -eq 1 ]; then
                /bin/rm -rf -- "$same_vol_stage" 2>/dev/null || true
            fi
            if [ "$created_backup_dir" -eq 1 ] && { [ "$moved_old" -eq 0 ] || [ "$restored_old" -eq 1 ]; }; then
                /bin/rm -rf -- "$backup_dir" 2>/dev/null || true
            fi
            /bin/rm -rf -- "$work_dir" 2>/dev/null || true
            if [ "$moved_old" -eq 1 ] && [ "$restored_old" -eq 0 ] && [ -e "$backup_app" ]; then
                write_error "$recovery_failed_message"
                reopen_app "$backup_app"
            else
                write_error "$restored_message"
                reopen_app "$dest_app"
            fi
            exit 1
        }

        if [ -e "$same_vol_stage" ] || [ -L "$same_vol_stage" ]; then
            fail_and_recover
        fi

        created_stage=1
        if ! /usr/bin/ditto "$staged_src" "$same_vol_stage" </dev/null >/dev/null 2>&1; then
            fail_and_recover
        fi

        if ! /bin/mkdir -m 0700 -- "$backup_dir" 2>/dev/null; then
            fail_and_recover
        fi
        created_backup_dir=1

        if ! /bin/mv -- "$dest_app" "$backup_app" 2>/dev/null; then
            fail_and_recover
        fi
        moved_old=1

        if [ -e "$dest_app" ] || [ -L "$dest_app" ]; then
            fail_and_recover
        fi

        if ! /bin/mv -- "$same_vol_stage" "$dest_app" 2>/dev/null; then
            fail_and_recover
        fi
        swapped_new=1

        /bin/rm -rf -- "$backup_dir" 2>/dev/null || true
        /bin/rm -rf -- "$work_dir" 2>/dev/null || true
        /bin/rm -f -- "$error_marker" 2>/dev/null || true
        reopen_app "$dest_app"
        """#

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [
            "-c",
            script,
            "jing-updater-swap",
            String(currentPID),
            stagedAppURL.path,
            destinationAppURL.standardizedFileURL.path,
            workDir.path,
            swapUUID,
            errorMarkerURL.path,
            readyFileURL.path,
            String(localized: "旧版本退出超时，未能完成更新安装"),
            String(localized: "更新失败且恢复原位未成功，旧版已保留在 \(backupPath)"),
            String(localized: "更新安装未完成，已恢复原版本"),
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw UpdaterError.swapLaunchFailed
        }

        let deadline = Date().addingTimeInterval(5.0)
        var isReady = false
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: readyFileURL.path) {
                isReady = true
                break
            }
            if !process.isRunning {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        if !isReady && !FileManager.default.fileExists(atPath: readyFileURL.path) {
            if process.isRunning {
                process.terminate()
            }
            throw UpdaterError.swapLaunchFailed
        }
    }

    // MARK: Process Execution & Error Messages

    static func runProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = defaultProcessTimeout
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        try process.run()

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let stderrBox = LockedBox(Data())
        let drainGroup = DispatchGroup()

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            while let chunk = try? stdoutHandle.read(upToCount: 65536), !chunk.isEmpty {
                // Drain continuously so a full stdout pipe can never deadlock the child.
            }
            try? stdoutHandle.close()
            drainGroup.leave()
        }

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            var collected = Data()
            let maxStderrBytes = 64 * 1024
            while let chunk = try? stderrHandle.read(upToCount: 65536), !chunk.isEmpty {
                if collected.count < maxStderrBytes {
                    let remaining = maxStderrBytes - collected.count
                    collected.append(chunk.prefix(remaining))
                }
            }
            try? stderrHandle.close()
            stderrBox.set(collected)
            drainGroup.leave()
        }

        let effectiveTimeout = max(timeout, 0.1)
        let waitResult = exitSemaphore.wait(timeout: .now() + effectiveTimeout)
        if waitResult == .timedOut {
            let pid = process.processIdentifier
            if process.isRunning {
                process.terminate()
                if exitSemaphore.wait(timeout: .now() + .seconds(2)) == .timedOut,
                   process.isRunning,
                   pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                    _ = exitSemaphore.wait(timeout: .now() + .seconds(2))
                }
            }
            _ = drainGroup.wait(timeout: .now() + .seconds(2))
            throw UpdaterError.processTimedOut
        }

        process.waitUntilExit()
        _ = drainGroup.wait(timeout: .now() + .seconds(5))

        let stderrText = String(data: stderrBox.get(), encoding: .utf8) ?? ""
        return ProcessResult(exitCode: process.terminationStatus, stderr: stderrText)
    }

    static func userMessage(for error: Error) -> String {
        if let updaterError = error as? UpdaterError {
            switch updaterError {
            case .httpStatus(403), .httpStatus(429):
                return String(localized: "检查更新过于频繁，请稍后再试")
            case .httpStatus(let code):
                return String(localized: "请求失败（HTTP \(code)）")
            case .releaseUnavailable:
                return String(localized: "暂未找到已发布版本，或更新源不可访问")
            case .untrustedRedirect:
                return String(localized: "更新链接不受信任，已中止")
            case .invalidRelease:
                return String(localized: "未找到可用的正式版本")
            case .invalidVersion:
                return String(localized: "版本号格式无效")
            case .missingAsset:
                return String(localized: "未找到可用的安装包")
            case .decodeFailed:
                return String(localized: "更新信息解析失败")
            case .downloadIncomplete:
                return String(localized: "安装包下载未完成")
            case .sizeMismatch:
                return String(localized: "安装包大小校验失败")
            case .checksumMismatch:
                return String(localized: "安装包摘要校验失败")
            case .mountFailed:
                return String(localized: "无法打开安装包映像")
            case .appNotFoundInDMG:
                return String(localized: "安装包中未找到有效的 Jing.app")
            case .copyFailed:
                return String(localized: "无法复制新版应用")
            case .invalidAppBundle:
                return String(localized: "新版应用信息无效")
            case .bundleIDMismatch:
                return String(localized: "新版应用身份不匹配")
            case .notNewerVersion:
                return String(localized: "安装包版本不高于当前版本")
            case .codeSignFailed:
                return String(localized: "新版应用签名校验失败")
            case .gatekeeperRejected:
                return String(localized: "新版应用未通过系统安全评估")
            case .processTimedOut:
                return String(localized: "更新校验或解压超时，请稍后再试")
            case .swapLaunchFailed:
                return String(localized: "无法启动更新安装程序")
            }
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .dataNotAllowed:
                return String(localized: "网络连接不可用，请检查网络后重试")
            case .timedOut:
                return String(localized: "网络请求超时，请稍后再试")
            case .secureConnectionFailed,
                 .serverCertificateUntrusted,
                 .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid:
                return String(localized: "安全连接验证失败")
            default:
                return String(localized: "网络请求失败，请稍后再试")
            }
        }

        return String(localized: "更新失败，请稍后再试")
    }
}

// MARK: - Concurrency & URLSession Delegates

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var blocked = false

    var wasRedirectBlocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return blocked
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, JingUpdaterEngine.isAllowedGitHubURL(url) else {
            lock.lock()
            blocked = true
            lock.unlock()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class DownloadHandle: Sendable {
    private let session: URLSession
    private let task: URLSessionDownloadTask
    private let delegate: DownloadSessionDelegate

    init(
        session: URLSession,
        task: URLSessionDownloadTask,
        delegate: DownloadSessionDelegate
    ) {
        self.session = session
        self.task = task
        self.delegate = delegate
    }

    func run() async throws -> URL {
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            delegate.attach(continuation: continuation)
            task.resume()
        }
    }

    func cancel() {
        delegate.markUserCancelled()
        task.cancel()
        session.invalidateAndCancel()
    }
}

private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let expectedSize: Int64?
    private let onProgress: @Sendable (Double) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var pendingResult: Result<URL, Error>?
    private var hasFinished = false
    private var movedFileURL: URL?
    private var moveError: Error?
    private var blockedRedirect = false
    private var userCancelled = false
    private var lastReportedProgress: Double = -1
    private var lastReportTime: CFAbsoluteTime = 0

    init(
        destinationURL: URL,
        expectedSize: Int64?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedSize = expectedSize
        self.onProgress = onProgress
    }

    func attach(continuation: CheckedContinuation<URL, Error>) {
        let immediateResult: Result<URL, Error>?
        lock.lock()
        if let pending = pendingResult {
            pendingResult = nil
            immediateResult = pending
        } else {
            self.continuation = continuation
            immediateResult = nil
        }
        lock.unlock()

        if let immediateResult {
            continuation.resume(with: immediateResult)
        }
    }

    func markUserCancelled() {
        lock.lock()
        userCancelled = true
        lock.unlock()
    }

    private func complete(with result: Result<URL, Error>) {
        let cont: CheckedContinuation<URL, Error>?
        lock.lock()
        guard !hasFinished else {
            lock.unlock()
            return
        }
        hasFinished = true
        if let existing = continuation {
            continuation = nil
            cont = existing
        } else {
            pendingResult = result
            cont = nil
        }
        lock.unlock()

        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, JingUpdaterEngine.isAllowedGitHubURL(url) else {
            lock.lock()
            blockedRedirect = true
            lock.unlock()
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let totalBytes: Int64
        if totalBytesExpectedToWrite > 0 {
            totalBytes = totalBytesExpectedToWrite
        } else if let expectedSize, expectedSize > 0 {
            totalBytes = expectedSize
        } else {
            return
        }

        let clamped = min(max(Double(totalBytesWritten) / Double(totalBytes), 0.0), 1.0)
        let now = CFAbsoluteTimeGetCurrent()

        let shouldEmit: Bool
        lock.lock()
        if userCancelled || hasFinished {
            shouldEmit = false
        } else if lastReportedProgress < 0
                    || clamped >= 1.0
                    || (clamped - lastReportedProgress) >= 0.01
                    || (now - lastReportTime) >= 0.08 {
            lastReportedProgress = clamped
            lastReportTime = now
            shouldEmit = true
        } else {
            shouldEmit = false
        }
        lock.unlock()

        if shouldEmit {
            onProgress(clamped)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let http = downloadTask.response as? HTTPURLResponse else {
            lock.lock()
            moveError = JingUpdaterEngine.UpdaterError.downloadIncomplete
            lock.unlock()
            return
        }
        guard http.statusCode == 200 else {
            lock.lock()
            moveError = JingUpdaterEngine.UpdaterError.httpStatus(http.statusCode)
            lock.unlock()
            return
        }

        if let finalURL = downloadTask.response?.url ?? downloadTask.currentRequest?.url,
           !JingUpdaterEngine.isAllowedGitHubURL(finalURL) {
            lock.lock()
            blockedRedirect = true
            lock.unlock()
            return
        }

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            lock.lock()
            movedFileURL = destinationURL
            lock.unlock()
        } catch {
            lock.lock()
            moveError = error
            lock.unlock()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let result: Result<URL, Error>
        lock.lock()
        let wasBlocked = blockedRedirect
        let wasCancelled = userCancelled
        let savedMoveError = moveError
        let savedFileURL = movedFileURL
        lock.unlock()

        if wasBlocked {
            result = .failure(JingUpdaterEngine.UpdaterError.untrustedRedirect)
        } else if wasCancelled {
            result = .failure(CancellationError())
        } else if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                result = .failure(CancellationError())
            } else {
                result = .failure(error)
            }
        } else if let savedMoveError {
            result = .failure(savedMoveError)
        } else if let savedFileURL {
            result = .success(savedFileURL)
        } else {
            result = .failure(JingUpdaterEngine.UpdaterError.downloadIncomplete)
        }

        complete(with: result)
    }

    func urlSession(
        _ session: URLSession,
        didBecomeInvalidWithError error: (any Error)?
    ) {
        lock.lock()
        let wasBlocked = blockedRedirect
        let wasCancelled = userCancelled
        lock.unlock()

        if wasBlocked {
            complete(with: .failure(JingUpdaterEngine.UpdaterError.untrustedRedirect))
        } else if wasCancelled {
            complete(with: .failure(CancellationError()))
        } else if let error {
            complete(with: .failure(error))
        } else {
            complete(with: .failure(CancellationError()))
        }
    }
}
