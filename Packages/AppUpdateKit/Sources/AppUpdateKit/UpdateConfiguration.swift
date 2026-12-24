import Foundation

/// UserDefaults key names used by update checking and installation state persistence.
public struct UpdateDefaultsKeys: Equatable, Hashable, Sendable {
    public let channel: String
    public let lastCheckedAt: String
    public let justUpdated: String
    public let installedReleaseNotes: String
    public let pendingVersion: String
    public let pendingBuild: String
    public let pendingNotes: String
    public let pendingSilent: String

    public init(
        channel: String,
        lastCheckedAt: String,
        justUpdated: String,
        installedReleaseNotes: String,
        pendingVersion: String,
        pendingBuild: String,
        pendingNotes: String,
        pendingSilent: String
    ) {
        self.channel = channel
        self.lastCheckedAt = lastCheckedAt
        self.justUpdated = justUpdated
        self.installedReleaseNotes = installedReleaseNotes
        self.pendingVersion = pendingVersion
        self.pendingBuild = pendingBuild
        self.pendingNotes = pendingNotes
        self.pendingSilent = pendingSilent
    }

    /// Builds a consistent set of UserDefaults keys, optionally scoped by a dot-separated prefix.
    ///
    /// Pass `nil` or an empty string to use unprefixed keys (e.g. `"updateChannel"`).
    public static func prefixed(_ prefix: String? = nil) -> UpdateDefaultsKeys {
        let trimmed = prefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scope = trimmed.isEmpty ? "" : "\(trimmed)."
        return UpdateDefaultsKeys(
            channel: "\(scope)updateChannel",
            lastCheckedAt: "\(scope)updateChecker.lastCheckedAt",
            justUpdated: "\(scope)appUpdater.justUpdated",
            installedReleaseNotes: "\(scope)appUpdater.installedReleaseNotes",
            pendingVersion: "\(scope)appUpdater.pendingVersion",
            pendingBuild: "\(scope)appUpdater.pendingBuild",
            pendingNotes: "\(scope)appUpdater.pendingNotes",
            pendingSilent: "\(scope)appUpdater.pendingSilent"
        )
    }
}

/// Typed, UI-string-free errors surfaced across update checking, downloading,
/// verification, and bundle installation.
public enum UpdateError: Error, Equatable, Sendable {
    // Checking and feed fetching
    case unsupportedEnvironment
    case missingBundleVersion
    case invalidResponse
    case httpStatus(Int)
    case decodingFailed(String)
    case networkFailure(String)
    case pendingDigest(AppVersion)
    case allSourcesFailed([UpdateError])
    case cancelled

    // Downloading
    case disallowedDownloadURL(URL)
    case disallowedRedirect(URL)
    case downloadFailed(statusCode: Int?)
    case allDownloadMirrorsFailed([UpdateError])

    // Disk image verification and extraction
    case fileSizeMismatch(expected: Int64, actual: Int64)
    case checksumMismatch(expected: String, actual: String)
    case diskImageAttachFailed(exitCode: Int32)
    case missingAppBundleInDiskImage(expectedName: String)
    case extractionFailed(exitCode: Int32)
    case verificationTimedOut

    // Code signing and bundle validation
    case unsignedBundle
    case invalidSigningRequirement
    case invalidCodeSignature(status: Int32)
    case gatekeeperRejected(exitCode: Int32)
    case bundleIdentifierMismatch(expected: String, actual: String?)
    case bundleVersionMismatch(expected: AppVersion, actual: AppVersion?)

    // Atomic bundle swap and relaunch
    case destinationNotWritable(path: String)
    case stagingFailed(String)
    case backupFailed(String)
    case swapFailed(String)
    case rollbackFailed(String)
    case relaunchTimedOut
    case installHelperFailed(exitCode: Int32)
    case ioFailure(String)
}

/// Describes a resolved update candidate ready for display or staging.
public struct AvailableUpdate: Equatable, Sendable {
    public let version: AppVersion
    public let feed: UpdateFeed

    public init(version: AppVersion, feed: UpdateFeed) {
        self.version = version
        self.feed = feed
    }
}

/// Persisted release-notes notice shown after an update completes or when viewing
/// release notes for the currently installed build.
public struct UpdateNotice: Equatable, Hashable, Codable, Sendable {
    public let version: String
    public let notes: String

    public init(version: String, notes: String) {
        self.version = version
        self.notes = notes
    }
}

/// Host-supplied configuration parameterizing update checking, feed parsing,
/// download security policy, persistence keys, and automatic install gating.
public struct UpdateConfiguration: Sendable {
    public let bundleIdentifier: String
    public let teamIdentifier: String?
    public let assetPrefix: String
    public let appBundleName: String
    public let releaseVersionInfoKey: String?
    public let userAgentName: String
    public let staticFeedURLs: [URL]
    public let githubReleasesURL: URL?
    public let releasesPageURL: URL?
    public let allowedDownloadHosts: Set<String>
    public let defaultMinimumSystemVersion: String
    public let defaultsKeys: UpdateDefaultsKeys
    public let requestTimeout: TimeInterval
    public let pendingDigestRetryDelay: TimeInterval
    public let initialCheckDelay: TimeInterval
    public let checkInterval: TimeInterval
    public let checkTolerance: TimeInterval
    public let automaticCheckEnabled: @MainActor @Sendable () -> Bool
    public let automaticInstallEnabled: @MainActor @Sendable () -> Bool

    public init(
        bundleIdentifier: String,
        teamIdentifier: String? = nil,
        assetPrefix: String,
        appBundleName: String? = nil,
        releaseVersionInfoKey: String? = nil,
        userAgentName: String? = nil,
        staticFeedURLs: [URL] = [],
        githubReleasesURL: URL? = nil,
        releasesPageURL: URL? = nil,
        allowedDownloadHosts: Set<String>,
        defaultMinimumSystemVersion: String = "15.0",
        defaultsKeys: UpdateDefaultsKeys = .prefixed(),
        requestTimeout: TimeInterval = 10,
        pendingDigestRetryDelay: TimeInterval = 2,
        initialCheckDelay: TimeInterval = 15,
        checkInterval: TimeInterval = 6 * 60 * 60,
        checkTolerance: TimeInterval = 15 * 60,
        automaticCheckEnabled: @escaping @MainActor @Sendable () -> Bool = { false },
        automaticInstallEnabled: @escaping @MainActor @Sendable () -> Bool = { false }
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.assetPrefix = assetPrefix
        let normalizedPrefix = assetPrefix.hasSuffix("-") ? String(assetPrefix.dropLast()) : assetPrefix
        self.appBundleName = appBundleName ?? "\(normalizedPrefix).app"
        self.releaseVersionInfoKey = releaseVersionInfoKey
        self.userAgentName = userAgentName ?? normalizedPrefix
        self.staticFeedURLs = staticFeedURLs
        self.githubReleasesURL = githubReleasesURL
        self.releasesPageURL = releasesPageURL
        self.allowedDownloadHosts = allowedDownloadHosts
        self.defaultMinimumSystemVersion = defaultMinimumSystemVersion
        self.defaultsKeys = defaultsKeys
        self.requestTimeout = requestTimeout
        self.pendingDigestRetryDelay = pendingDigestRetryDelay
        self.initialCheckDelay = initialCheckDelay
        self.checkInterval = checkInterval
        self.checkTolerance = checkTolerance
        self.automaticCheckEnabled = automaticCheckEnabled
        self.automaticInstallEnabled = automaticInstallEnabled
    }
}

// MARK: - Clean-room Downloader & Installer Contracts

/// Sustained throughput floor policy used to fail over from a stalled or slow mirror
/// when an alternative mirror remains.
public struct UpdateDownloadThroughputPolicy: Equatable, Sendable {
    public let gracePeriod: Duration
    public let minimumBytesPerSecond: Double
    public let minimumRemainingBytes: Int64

    public init(
        gracePeriod: Duration = .seconds(5),
        minimumBytesPerSecond: Double = 256 * 1024,
        minimumRemainingBytes: Int64 = 2 * 1024 * 1024
    ) {
        self.gracePeriod = gracePeriod
        self.minimumBytesPerSecond = minimumBytesPerSecond
        self.minimumRemainingBytes = minimumRemainingBytes
    }

    public static let defaultMirrorFailover = UpdateDownloadThroughputPolicy()
}

/// Input parameters for downloading an update artifact across one or more mirror URLs.
public struct UpdateDownloadRequest: Equatable, Sendable {
    public let urls: [URL]
    public let destinationURL: URL
    public let allowedHosts: Set<String>
    public let userAgent: String
    public let throughputPolicy: UpdateDownloadThroughputPolicy?
    public let hasFallbackMirror: Bool

    public init(
        urls: [URL],
        destinationURL: URL,
        allowedHosts: Set<String>,
        userAgent: String,
        throughputPolicy: UpdateDownloadThroughputPolicy? = nil,
        hasFallbackMirror: Bool = false
    ) {
        self.urls = urls
        self.destinationURL = destinationURL
        self.allowedHosts = allowedHosts
        self.userAgent = userAgent
        self.throughputPolicy = throughputPolicy
        self.hasFallbackMirror = hasFallbackMirror
    }

    public init(
        url: URL,
        destinationURL: URL,
        allowedHosts: Set<String>,
        userAgent: String,
        throughputPolicy: UpdateDownloadThroughputPolicy? = nil,
        hasFallbackMirror: Bool = false
    ) {
        self.init(
            urls: [url],
            destinationURL: destinationURL,
            allowedHosts: allowedHosts,
            userAgent: userAgent,
            throughputPolicy: throughputPolicy,
            hasFallbackMirror: hasFallbackMirror
        )
    }
}

/// Outcome of a successful artifact download, identifying which mirror fulfilled it.
public struct UpdateDownloadResult: Equatable, Sendable {
    public let sourceURL: URL
    public let fileURL: URL

    public init(sourceURL: URL, fileURL: URL) {
        self.sourceURL = sourceURL
        self.fileURL = fileURL
    }
}

/// Clean-room protocol for downloading update artifacts with host pinning,
/// redirect validation, progress throttling, cancellation cleanup, and mirror fallback.
public protocol UpdateDownloading: Sendable {
    func download(
        _ request: UpdateDownloadRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> UpdateDownloadResult
}

/// Controls whether and how the destination bundle should be relaunched after replacement.
public enum UpdateRelaunchMode: String, Equatable, Hashable, Sendable {
    /// Do not relaunch after installation (used for install-on-quit and no-op test hooks).
    case none
    /// Relaunch the application in the foreground (interactive user-initiated update).
    case foreground
    /// Relaunch the application in the background without stealing focus (silent idle update).
    case background
}

/// Input parameters for validating and atomically installing a staged application bundle.
public struct AppBundleInstallRequest: Equatable, Sendable {
    public let stagedAppURL: URL
    public let destinationAppURL: URL
    public let expectedVersion: AppVersion
    public let bundleIdentifier: String
    public let teamIdentifier: String
    public let releaseVersionInfoKey: String?
    public let relaunchMode: UpdateRelaunchMode
    public let waitForProcessID: Int32?

    public init(
        stagedAppURL: URL,
        destinationAppURL: URL,
        expectedVersion: AppVersion,
        bundleIdentifier: String,
        teamIdentifier: String,
        releaseVersionInfoKey: String? = nil,
        relaunchMode: UpdateRelaunchMode = .none,
        waitForProcessID: Int32? = nil
    ) {
        self.stagedAppURL = stagedAppURL
        self.destinationAppURL = destinationAppURL
        self.expectedVersion = expectedVersion
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.releaseVersionInfoKey = releaseVersionInfoKey
        self.relaunchMode = relaunchMode
        self.waitForProcessID = waitForProcessID
    }
}

/// Outcome of a successful atomic application bundle replacement.
public struct AppBundleInstallResult: Equatable, Sendable {
    public let installedAppURL: URL
    public let installedVersion: AppVersion
    public let relaunchMode: UpdateRelaunchMode

    public init(
        installedAppURL: URL,
        installedVersion: AppVersion,
        relaunchMode: UpdateRelaunchMode
    ) {
        self.installedAppURL = installedAppURL
        self.installedVersion = installedVersion
        self.relaunchMode = relaunchMode
    }
}

/// Clean-room protocol for verifying a staged application bundle and atomically
/// swapping it into the destination path with backup and rollback guarantees.
public protocol AppBundleInstalling: Sendable {
    func install(_ request: AppBundleInstallRequest) async throws -> AppBundleInstallResult
}
