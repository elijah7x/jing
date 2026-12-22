import AppKit
import AppUpdateKit
import Foundation

/// Connects Jing to the shared updater in `Packages/AppUpdateKit`.
@MainActor
enum JingUpdates {
    nonisolated static let releaseVersionInfoKey = "JingReleaseVersion"
    nonisolated static let releasesURL = URL(string: "https://github.com/elijah7x/jing/releases")!
    nonisolated private static let defaultsKeys = UpdateDefaultsKeys.prefixed("Jing")

    nonisolated private static let configuration = UpdateConfiguration(
        bundleIdentifier: "com.elijah7x.Jing",
        teamIdentifier: "5WF7HRPLRX",
        assetPrefix: "Jing",
        appBundleName: "Jing.app",
        releaseVersionInfoKey: releaseVersionInfoKey,
        userAgentName: "Jing",
        staticFeedURLs: [
            URL(string: "https://elijah7x.github.io/jing/updates.json")!,
            URL(string: "https://raw.githubusercontent.com/elijah7x/jing/gh-pages/updates.json")!,
        ],
        githubReleasesURL: URL(string: "https://api.github.com/repos/elijah7x/jing/releases?per_page=50")!,
        releasesPageURL: releasesURL,
        allowedDownloadHosts: [
            "github.com",
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com",
        ],
        defaultMinimumSystemVersion: "14.0",
        defaultsKeys: defaultsKeys,
        automaticCheckEnabled: { JingPreferences.shared.autoUpdateEnabled },
        automaticInstallEnabled: { JingPreferences.shared.autoUpdateEnabled }
    )

    static let updater = AppUpdater(
        configuration: configuration,
        updatesRootDirectory: URL.applicationSupportDirectory
            .appendingPathComponent("Jing/Updates", isDirectory: true),
        bundledChangelogProvider: { bundledChangelog }
    )

    static let checker = UpdateChecker(
        configuration: configuration,
        onUpdateAvailable: { JingUpdates.updater.prepare($0) },
        onChannelChanged: { JingUpdates.updater.updateChannelChanged(to: $0) }
    )

    nonisolated private static let bundledChangelog: String? = Bundle.main
        .url(forResource: "CHANGELOG", withExtension: "md")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    private static var started = false

    enum Status {
        case idle
        case checking
        case upToDate
        case available(AvailableUpdate)
        case downloading(fraction: Double)
        case verifying
        case ready(AvailableUpdate)
        case installing
        case failed(UpdateError)
        case unsupported
    }

    static var status: Status {
        switch updater.phase {
        case .downloading(let fraction): return .downloading(fraction: fraction)
        case .verifying: return .verifying
        case .ready(let update): return .ready(update)
        case .installing: return .installing
        case .failed(let error): return .failed(error)
        case .idle: break
        }
        switch checker.state {
        case .idle: return .idle
        case .checking: return .checking
        case .upToDate: return .upToDate
        case .available(let update): return .available(update)
        case .pendingDigest(let version): return .failed(.pendingDigest(version))
        case .failed(let error): return .failed(error)
        case .unsupported: return .unsupported
        }
    }

    static var hasAvailableUpdate: Bool {
        switch status {
        case .available, .ready: true
        default: false
        }
    }

    static var installedVersion: String {
        UpdateChecker.bundleReleaseVersionString(.main, releaseVersionInfoKey: releaseVersionInfoKey)
    }

    static var installedBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    static var channel: UpdateChannel {
        get {
            UpdateChannel.resolved(
                from: UserDefaults.standard.string(forKey: defaultsKeys.channel),
                fallback: checker.currentVersion?.channel ?? .stable
            )
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKeys.channel)
            checker.channelChanged(to: newValue)
        }
    }

    /// Starts background checks once per launch.
    static func start(canInstallSilently: @escaping @MainActor () -> Bool) {
        guard !started else { return }
        started = true
        updater.consumeLaunchMarker()
        updater.canInstallSilently = canInstallSilently
        updater.configureChannel(channel)
        checker.start(channel: channel)
    }

    static func automaticUpdatesChanged(enabled: Bool) {
        updater.automaticUpdatePreferenceChanged(enabled: enabled)
        if enabled, case .available(let update) = checker.state {
            updater.prepare(update)
        }
    }

    static func checkNow() {
        if case .failed = updater.phase {
            // Clears the failure so the result of this check becomes visible.
            updater.updateChannelChanged(to: channel)
        }
        Task { await checker.checkNow() }
    }

    static func download() {
        guard case .available(let update) = checker.state else { return }
        updater.prepare(update)
    }

    static func retry() {
        if case .available = checker.state {
            download()
        } else {
            checkNow()
        }
    }

    static func installAndRelaunch() {
        updater.installNowAndRelaunch { NSApp.terminate(nil) }
    }

    static func installOnQuit() {
        updater.installStagedOnQuit()
    }

    /// Notes for the update on offer, otherwise for the installed version.
    static func releaseNotes(languageCode: String) -> (version: String, digest: ReleaseNotesDigest)? {
        let version: String
        let text: String?
        switch status {
        case .available(let update), .ready(let update):
            version = update.version.releaseVersionString
            text = ReleaseNotesDigest.selectedNotes(update.feed.notes, languageCode: languageCode)
        default:
            version = installedVersion
            text = updater.resolvedInstalledReleaseNotes(languageCode: languageCode)
        }
        let digest = ReleaseNotesDigest.parse(text)
        return digest.isEmpty ? nil : (version, digest)
    }
}

extension UpdateChannel {
    var title: String {
        switch self {
        case .stable: String(localized: "稳定版")
        case .preview: String(localized: "预览版")
        case .beta: String(localized: "测试版")
        }
    }
}

extension ReleaseNoteCategory {
    var title: String {
        switch self {
        case .newFeatures: String(localized: "新功能")
        case .refinements: String(localized: "优化改进")
        case .bugFixes: String(localized: "问题修复")
        }
    }
}

extension UpdateError {
    /// Downloading again cannot help when Jing may not replace itself or could not be restored.
    var needsManualDownload: Bool {
        switch self {
        case .destinationNotWritable, .rollbackFailed: true
        default: false
        }
    }

    var message: String {
        switch self {
        case .unsupportedEnvironment, .missingBundleVersion:
            String(localized: "当前版本不支持应用内更新")
        case .pendingDigest:
            String(localized: "新版本正在发布中，请稍后再试")
        case .httpStatus(403), .httpStatus(429):
            String(localized: "检查更新过于频繁，请稍后再试")
        case .allSourcesFailed(let errors):
            errors.first?.message ?? String(localized: "无法检查更新，请稍后再试")
        case .invalidResponse, .httpStatus, .decodingFailed, .networkFailure, .cancelled:
            String(localized: "无法检查更新，请稍后再试")
        case .downloadFailed, .allDownloadMirrorsFailed, .ioFailure:
            String(localized: "更新下载未完成，请稍后再试")
        case .disallowedDownloadURL, .disallowedRedirect:
            String(localized: "更新链接不受信任，已中止")
        case .fileSizeMismatch, .checksumMismatch, .diskImageAttachFailed, .missingAppBundleInDiskImage,
             .extractionFailed, .verificationTimedOut, .unsignedBundle, .invalidSigningRequirement,
             .invalidCodeSignature, .gatekeeperRejected, .bundleIdentifierMismatch, .bundleVersionMismatch:
            String(localized: "更新包未通过安全校验，已中止")
        case .destinationNotWritable:
            String(localized: "当前账户没有应用所在目录的写入权限，请从下载页面手动更新")
        case .rollbackFailed:
            String(localized: "更新失败且未能恢复旧版，请从下载页面重新安装")
        case .stagingFailed, .backupFailed, .swapFailed, .installHelperFailed:
            String(localized: "更新安装未完成，请稍后再试")
        case .relaunchTimedOut:
            String(localized: "Jing 未能退出，更新尚未安装")
        }
    }
}
