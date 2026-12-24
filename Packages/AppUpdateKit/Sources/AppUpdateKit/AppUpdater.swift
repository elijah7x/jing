import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import Observation
import Security
import os

/// Coordinates staging, disk image verification/extraction, code-signing and Gatekeeper checks,
/// silent idle-time and install-on-quit automatic updates, relaunch handoff, and launch notices.
@Observable
@MainActor
public final class AppUpdater {
    public enum Phase: Equatable, Sendable {
        case idle
        case downloading(fraction: Double)
        case verifying
        case ready(AvailableUpdate)
        case installing
        case failed(UpdateError)
    }

    public let configuration: UpdateConfiguration
    public let updatesRootDirectory: URL
    public private(set) var phase: Phase = .idle
    public private(set) var justUpdated: UpdateNotice?
    public private(set) var installedReleaseNotes: UpdateNotice?

    @ObservationIgnored public var canInstallSilently: @MainActor () -> Bool = { true }

    public var isSilentInstallTimerRunning: Bool {
        silentInstallTask != nil
    }

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let bundledChangelogProvider: @Sendable () -> String?
    @ObservationIgnored private let downloader: any UpdateDownloading
    @ObservationIgnored private let installer: any AppBundleInstalling
    @ObservationIgnored private let currentVersionProvider: @Sendable () -> AppVersion?
    @ObservationIgnored private let signingTeamProvider: @Sendable () -> String?
    @ObservationIgnored private let appBundleURLProvider: @Sendable () -> URL
    @ObservationIgnored private let idleSecondsProvider: @Sendable () -> TimeInterval
    @ObservationIgnored private let stagedBundleVerifier: (
        @Sendable (
            _ stagedAppURL: URL,
            _ expectedVersion: AppVersion,
            _ teamID: String,
            _ includeGatekeeper: Bool
        ) async throws -> Void
    )?
    @ObservationIgnored private let syncBundleVerifier: (
        @Sendable (
            _ stagedAppURL: URL,
            _ expectedVersion: AppVersion,
            _ teamID: String
        ) throws -> Void
    )?
    @ObservationIgnored private let diskImageExtractor: (
        @Sendable (
            _ dmgURL: URL,
            _ stagingDir: URL,
            _ appBundleName: String
        ) async throws -> URL
    )?
    @ObservationIgnored private let silentInstallCheckInterval: Duration
    @ObservationIgnored private let silentInstallCheckTolerance: Duration
    @ObservationIgnored private let silentInstallIdleThreshold: TimeInterval
    @ObservationIgnored private let relaunchWatchdogTimeout: Duration
    @ObservationIgnored private let defaultTerminateApp: @MainActor () -> Void
    @ObservationIgnored private let logger: Logger

    @ObservationIgnored private var activeChannel: UpdateChannel
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var prepareGeneration: UInt64 = 0
    @ObservationIgnored private var preparingVersion: AppVersion?
    @ObservationIgnored private var readyVersion: AppVersion?
    @ObservationIgnored private var silentInstallTask: Task<Void, Never>?
    @ObservationIgnored private var silentInstallGeneration: UInt64 = 0
    @ObservationIgnored private var relaunchWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var staleCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var handedOff = false
    @ObservationIgnored private var isPoweringOff = false
    @ObservationIgnored private var powerOffObserverToken: WorkspaceObserverToken?

    public init(
        configuration: UpdateConfiguration,
        updatesRootDirectory: URL,
        userDefaults: UserDefaults = .standard,
        bundledChangelogProvider: @escaping @Sendable () -> String? = { nil },
        downloader: any UpdateDownloading = UpdateDownloader(),
        installer: any AppBundleInstalling = AppBundleInstaller(),
        currentVersionProvider: (@Sendable () -> AppVersion?)? = nil,
        signingTeamProvider: (@Sendable () -> String?)? = nil,
        appBundleURLProvider: @escaping @Sendable () -> URL = { Bundle.main.bundleURL },
        idleSecondsProvider: @escaping @Sendable () -> TimeInterval = {
            AppUpdater.combinedUserIdleSeconds()
        },
        stagedBundleVerifier: (
            @Sendable (
                _ stagedAppURL: URL,
                _ expectedVersion: AppVersion,
                _ teamID: String,
                _ includeGatekeeper: Bool
            ) async throws -> Void
        )? = nil,
        syncBundleVerifier: (
            @Sendable (
                _ stagedAppURL: URL,
                _ expectedVersion: AppVersion,
                _ teamID: String
            ) throws -> Void
        )? = nil,
        diskImageExtractor: (
            @Sendable (
                _ dmgURL: URL,
                _ stagingDir: URL,
                _ appBundleName: String
            ) async throws -> URL
        )? = nil,
        silentInstallCheckInterval: Duration = .seconds(300),
        silentInstallCheckTolerance: Duration = .seconds(15),
        silentInstallIdleThreshold: TimeInterval = 600,
        relaunchWatchdogTimeout: Duration = .seconds(25),
        defaultTerminateApp: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
    ) {
        self.configuration = configuration
        self.updatesRootDirectory = updatesRootDirectory
        self.userDefaults = userDefaults
        self.bundledChangelogProvider = bundledChangelogProvider
        self.downloader = downloader
        self.installer = installer
        self.logger = Logger(subsystem: configuration.bundleIdentifier, category: "appUpdater")

        let releaseKey = configuration.releaseVersionInfoKey
        let resolvedVersionProvider: @Sendable () -> AppVersion? = currentVersionProvider ?? {
            UpdateChecker.bundleAppVersion(.main, releaseVersionInfoKey: releaseKey)
        }
        let expectedTeamID = configuration.teamIdentifier
        let resolvedSigningProvider: @Sendable () -> String? = signingTeamProvider ?? {
            UpdateChecker.signingTeamIdentifier(expectedTeamID: expectedTeamID)
        }

        self.currentVersionProvider = resolvedVersionProvider
        self.signingTeamProvider = resolvedSigningProvider
        self.appBundleURLProvider = appBundleURLProvider
        self.idleSecondsProvider = idleSecondsProvider
        self.stagedBundleVerifier = stagedBundleVerifier
        self.syncBundleVerifier = syncBundleVerifier
        self.diskImageExtractor = diskImageExtractor
        self.silentInstallCheckInterval = silentInstallCheckInterval
        self.silentInstallCheckTolerance = silentInstallCheckTolerance
        self.silentInstallIdleThreshold = silentInstallIdleThreshold
        self.relaunchWatchdogTimeout = relaunchWatchdogTimeout
        self.defaultTerminateApp = defaultTerminateApp

        let installed = resolvedVersionProvider()
        self.activeChannel = UpdateChannel.resolved(
            from: userDefaults.string(forKey: configuration.defaultsKeys.channel),
            fallback: installed?.channel ?? .stable
        )

        self.justUpdated = Self.loadValidatedNotice(
            forKey: configuration.defaultsKeys.justUpdated,
            userDefaults: userDefaults,
            installed: installed
        )
        self.installedReleaseNotes = Self.loadValidatedNotice(
            forKey: configuration.defaultsKeys.installedReleaseNotes,
            userDefaults: userDefaults,
            installed: installed
        )

        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWillPowerOff()
            }
        }
        self.powerOffObserverToken = WorkspaceObserverToken(observer: observer)
    }

    // MARK: - Channel & Preferences

    public func configureChannel(_ channel: UpdateChannel) {
        activeChannel = channel
    }

    public func automaticUpdatePreferenceChanged(enabled: Bool) {
        if !enabled {
            cancelSilentInstallTimer()
            return
        }
        if case .ready = phase {
            startSilentInstallTimer()
        }
    }

    public func updateChannelChanged(to newChannel: UpdateChannel) {
        activeChannel = newChannel

        guard !handedOff, phase != .installing else { return }

        if let preparing = preparingVersion,
           !(preparing.channel.map(newChannel.includes) ?? false) {
            prepareGeneration &+= 1
            prepareTask?.cancel()
            prepareTask = nil
            preparingVersion = nil
            phase = .idle
        }

        if case .ready(let staged) = phase,
           !(staged.version.channel.map(newChannel.includes) ?? false) {
            cancelSilentInstallTimer()
            let stagingDir = stagingDirectory(for: staged.version)
            try? FileManager.default.removeItem(at: stagingDir)
            if readyVersion == staged.version {
                readyVersion = nil
            }
            phase = .idle
        } else if let ready = readyVersion,
                  !(ready.channel.map(newChannel.includes) ?? false) {
            let stagingDir = stagingDirectory(for: ready)
            try? FileManager.default.removeItem(at: stagingDir)
            readyVersion = nil
        }

        if case .failed = phase {
            phase = .idle
        }
    }

    // MARK: - Update Preparation (Sections 2.5, 3, 4, 5)

    public func prepare(_ update: AvailableUpdate) {
        guard !handedOff, phase != .installing else { return }

        if case .ready(let existing) = phase, existing.version == update.version {
            startSilentInstallTimer()
            return
        }

        if preparingVersion == update.version, prepareTask != nil {
            return
        }

        guard update.version.channel.map(activeChannel.includes) == true else {
            return
        }

        guard let teamID = validatedRunningTeamID() else {
            phase = .failed(.unsupportedEnvironment)
            return
        }

        cancelSilentInstallTimer()
        prepareTask?.cancel()
        prepareGeneration &+= 1
        let generation = prepareGeneration
        preparingVersion = update.version
        phase = .downloading(fraction: 0.0)

        let config = configuration
        let updatesRoot = updatesRootDirectory
        let stagingDir = stagingDirectory(for: update.version)
        let stagedAppURL = stagingDir.appendingPathComponent(config.appBundleName, isDirectory: true)
        let completeMarkerURL = stagingDir.appendingPathComponent("install.complete")
        let downloader = self.downloader
        let customVerifier = self.stagedBundleVerifier
        let customExtractor = self.diskImageExtractor
        let currentReleaseString = currentVersionProvider()?.releaseVersionString ?? "0.1.0"
        let userAgent = "\(config.userAgentName)/\(currentReleaseString)"
        let logger = self.logger

        prepareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.prepareGeneration == generation {
                    self.prepareTask = nil
                    self.preparingVersion = nil
                }
            }

            do {
                try Self.ensurePrivateDirectory(updatesRoot)
            } catch {
                if self.prepareGeneration == generation && !Task.isCancelled {
                    self.phase = .failed(.ioFailure(error.localizedDescription))
                }
                return
            }

            let fm = FileManager.default

            // Section 3.2: Reuse previously staged bundle when install.complete is absent.
            if fm.fileExists(atPath: stagedAppURL.path) && !fm.fileExists(atPath: completeMarkerURL.path) {
                self.phase = .verifying
                do {
                    try await Self.verifyStagedBundle(
                        stagedAppURL: stagedAppURL,
                        expectedVersion: update.version,
                        teamID: teamID,
                        configuration: config,
                        includeGatekeeper: true,
                        customVerifier: customVerifier
                    )
                    guard self.prepareGeneration == generation && !Task.isCancelled else { return }
                    guard update.version.channel.map(self.activeChannel.includes) == true else {
                        try? fm.removeItem(at: stagingDir)
                        self.phase = .idle
                        return
                    }
                    self.readyVersion = update.version
                    self.phase = .ready(update)
                    self.startSilentInstallTimer()
                    return
                } catch is CancellationError {
                    return
                } catch UpdateError.cancelled {
                    return
                } catch {
                    logger.warning("Reused staged bundle failed verification; re-downloading: \(String(describing: error), privacy: .public)")
                    try? fm.removeItem(at: stagingDir)
                }
            } else if fm.fileExists(atPath: stagingDir.path) {
                try? fm.removeItem(at: stagingDir)
            }

            do {
                try Self.ensurePrivateDirectory(updatesRoot)
                try Self.ensurePrivateDirectory(stagingDir)
            } catch {
                if self.prepareGeneration == generation && !Task.isCancelled {
                    self.phase = .failed(.ioFailure(error.localizedDescription))
                }
                return
            }

            let candidateURLs = update.feed.downloadURLs
            let dmgURL = stagingDir.appendingPathComponent(
                "\(config.assetPrefix)-\(update.version.releaseVersionString)-\(update.version.build).dmg"
            )
            var mirrorErrors: [UpdateError] = []
            mirrorErrors.reserveCapacity(candidateURLs.count)

            for (index, candidateURL) in candidateURLs.enumerated() {
                if Task.isCancelled || self.prepareGeneration != generation {
                    try? fm.removeItem(at: dmgURL)
                    return
                }

                if index > 0 {
                    self.phase = .downloading(fraction: 0.0)
                    try? fm.removeItem(at: dmgURL)
                    try? fm.removeItem(at: stagedAppURL)
                }

                let hasRemainingMirror = index + 1 < candidateURLs.count
                do {
                    _ = try await downloader.download(
                        UpdateDownloadRequest(
                            url: candidateURL,
                            destinationURL: dmgURL,
                            allowedHosts: config.allowedDownloadHosts,
                            userAgent: userAgent,
                            throughputPolicy: hasRemainingMirror ? .defaultMirrorFailover : nil,
                            hasFallbackMirror: hasRemainingMirror
                        )
                    ) { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.prepareGeneration == generation,
                                  case .downloading = self.phase else {
                                return
                            }
                            self.phase = .downloading(fraction: fraction)
                        }
                    }

                    guard self.prepareGeneration == generation && !Task.isCancelled else {
                        try? fm.removeItem(at: dmgURL)
                        return
                    }

                    self.phase = .verifying

                    try await Self.verifyExtractAndValidateDiskImage(
                        dmgURL: dmgURL,
                        expectedSize: update.feed.size,
                        expectedSHA256: update.feed.sha256,
                        stagingDir: stagingDir,
                        expectedVersion: update.version,
                        teamID: teamID,
                        configuration: config,
                        customExtractor: customExtractor,
                        customVerifier: customVerifier
                    )

                    guard self.prepareGeneration == generation && !Task.isCancelled else {
                        return
                    }

                    guard update.version.channel.map(self.activeChannel.includes) == true else {
                        try? fm.removeItem(at: stagingDir)
                        self.phase = .idle
                        return
                    }

                    self.readyVersion = update.version
                    self.phase = .ready(update)
                    self.startSilentInstallTimer()
                    return
                } catch is CancellationError {
                    try? fm.removeItem(at: dmgURL)
                    return
                } catch UpdateError.cancelled {
                    try? fm.removeItem(at: dmgURL)
                    return
                } catch let updateError as UpdateError {
                    try? fm.removeItem(at: dmgURL)
                    try? fm.removeItem(at: stagedAppURL)
                    mirrorErrors.append(updateError)
                    if index + 1 < candidateURLs.count {
                        logger.warning("Update mirror \(candidateURL.absoluteString, privacy: .public) failed (\(String(describing: updateError), privacy: .public)); advancing to next mirror.")
                    }
                } catch {
                    try? fm.removeItem(at: dmgURL)
                    try? fm.removeItem(at: stagedAppURL)
                    let mapped = UpdateError.ioFailure(error.localizedDescription)
                    mirrorErrors.append(mapped)
                    if index + 1 < candidateURLs.count {
                        logger.warning("Update mirror \(candidateURL.absoluteString, privacy: .public) failed (\(error.localizedDescription, privacy: .public)); advancing to next mirror.")
                    }
                }
            }

            try? fm.removeItem(at: stagingDir)
            guard self.prepareGeneration == generation && !Task.isCancelled else { return }

            let finalError: UpdateError
            if mirrorErrors.count == 1, let single = mirrorErrors.first {
                finalError = single
            } else {
                finalError = .allDownloadMirrorsFailed(mirrorErrors)
            }
            self.phase = .failed(finalError)
        }
    }

    // MARK: - Installation & Handoff (Sections 6.5 & 7.1)

    public func installNowAndRelaunch(terminateApp: (@MainActor () -> Void)? = nil) {
        guard !handedOff else { return }
        guard case .ready(let update) = phase else { return }
        guard update.version.channel.map(activeChannel.includes) == true else { return }
        guard let teamID = validatedRunningTeamID() else {
            phase = .failed(.unsupportedEnvironment)
            return
        }

        performRelaunchHandoff(
            update: update,
            teamID: teamID,
            silent: false,
            relaunchMode: .foreground,
            terminateApp: terminateApp ?? defaultTerminateApp
        )
    }

    @discardableResult
    public func installStagedOnQuit() -> Bool {
        guard configuration.automaticInstallEnabled() else { return false }
        guard case .ready(let update) = phase else { return false }
        guard !handedOff else { return false }
        guard !isPoweringOff else { return false }
        guard update.version.channel.map(activeChannel.includes) == true else { return false }
        guard let teamID = validatedRunningTeamID() else { return false }

        let stagedAppURL = stagingDirectory(for: update.version)
            .appendingPathComponent(configuration.appBundleName, isDirectory: true)
        let destinationAppURL = appBundleURLProvider()

        do {
            try runSyncPreHandoffVerification(
                stagedAppURL: stagedAppURL,
                expectedVersion: update.version,
                teamID: teamID
            )
        } catch {
            logger.error("Staged bundle failed pre-quit verification: \(String(describing: error), privacy: .public)")
            try? FileManager.default.removeItem(at: stagedAppURL)
            phase = .failed(Self.asUpdateError(error))
            return false
        }

        let request = AppBundleInstallRequest(
            stagedAppURL: stagedAppURL,
            destinationAppURL: destinationAppURL,
            expectedVersion: update.version,
            bundleIdentifier: configuration.bundleIdentifier,
            teamIdentifier: teamID,
            releaseVersionInfoKey: configuration.releaseVersionInfoKey,
            relaunchMode: .none,
            waitForProcessID: ProcessInfo.processInfo.processIdentifier
        )

        persistPendingLaunchMarkers(for: update, silent: true)

        do {
            try launchInstallHandoff(request)
        } catch {
            clearPendingLaunchMarkers()
            logger.error("Failed to launch install-on-quit helper: \(String(describing: error), privacy: .public)")
            return false
        }

        handedOff = true
        cancelSilentInstallTimer()
        phase = .installing
        return true
    }

    // MARK: - Launch Markers & Stale Cleanup (Sections 3.3 & 7.4)

    public func consumeLaunchMarker() {
        let keys = configuration.defaultsKeys
        let pendingVersion = userDefaults.string(forKey: keys.pendingVersion)
        let pendingBuild = userDefaults.string(forKey: keys.pendingBuild)
        let pendingNotes = userDefaults.string(forKey: keys.pendingNotes)

        clearPendingLaunchMarkers()

        if let pendingVersion,
           let pendingBuild,
           let parsedPending = AppVersion(version: pendingVersion, build: pendingBuild),
           let installed = currentVersionProvider(),
           parsedPending == installed {
            let notesText = pendingNotes ?? ""
            let notice = UpdateNotice(version: installed.description, notes: notesText)
            justUpdated = notice
            Self.persistNotice(notice, forKey: keys.justUpdated, userDefaults: userDefaults)

            if !notesText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                installedReleaseNotes = notice
                Self.persistNotice(notice, forKey: keys.installedReleaseNotes, userDefaults: userDefaults)
            }
        }

        clearStaleUpdates()
    }

    public func dismissJustUpdated() {
        justUpdated = nil
        userDefaults.removeObject(forKey: configuration.defaultsKeys.justUpdated)
    }

    public func clearStaleUpdates() {
        guard !handedOff, phase != .installing else { return }

        var preserved = Set<String>()
        if let preparing = preparingVersion {
            preserved.insert(Self.stagingFolderName(for: preparing))
        }
        if let ready = readyVersion {
            preserved.insert(Self.stagingFolderName(for: ready))
        }
        if case .ready(let update) = phase {
            preserved.insert(Self.stagingFolderName(for: update.version))
        }

        let rootURL = updatesRootDirectory
        let preservedSnapshot = preserved

        staleCleanupTask?.cancel()
        staleCleanupTask = Task.detached(priority: .utility) {
            Self.removeStaleStagingDirectories(in: rootURL, preserving: preservedSnapshot)
        }
    }

    /// Awaits completion of any in-flight asynchronous stale staging directory cleanup.
    public func waitForPendingCleanup() async {
        await staleCleanupTask?.value
    }

    /// Resolves installed release notes combining persisted remote notes with the optional bundled changelog.
    public func resolvedInstalledReleaseNotes(
        languageCode: String = Locale.preferredLanguages.first ?? "en"
    ) -> String? {
        let versionText = installedReleaseNotes?.version
            ?? currentVersionProvider()?.releaseVersionString
            ?? ""
        return ReleaseNotesDigest.resolvedNotes(
            remoteNotes: installedReleaseNotes?.notes,
            bundledChangelog: bundledChangelogProvider(),
            versionText: versionText,
            languageCode: languageCode
        )
    }

    // MARK: - Silent Idle-Time Install Timer (Section 7.1)

    private func startSilentInstallTimer() {
        guard configuration.automaticInstallEnabled(),
              case .ready = phase,
              !handedOff,
              !isPoweringOff else {
            cancelSilentInstallTimer()
            return
        }

        guard silentInstallTask == nil else { return }

        silentInstallGeneration &+= 1
        let generation = silentInstallGeneration
        let interval = silentInstallCheckInterval
        let tolerance = silentInstallCheckTolerance
        let idleThreshold = silentInstallIdleThreshold

        silentInstallTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.silentInstallGeneration == generation {
                    self.silentInstallTask = nil
                }
            }

            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval, tolerance: tolerance)
                } catch {
                    break
                }
                guard !Task.isCancelled, self.silentInstallGeneration == generation else { break }

                guard self.configuration.automaticInstallEnabled(),
                      case .ready(let update) = self.phase,
                      !self.handedOff,
                      !self.isPoweringOff,
                      update.version.channel.map(self.activeChannel.includes) == true else {
                    break
                }

                let idleSeconds = self.idleSecondsProvider()
                guard idleSeconds >= idleThreshold, self.canInstallSilently() else {
                    continue
                }

                guard let teamID = self.validatedRunningTeamID() else {
                    break
                }

                self.performRelaunchHandoff(
                    update: update,
                    teamID: teamID,
                    silent: true,
                    relaunchMode: .background,
                    terminateApp: self.defaultTerminateApp
                )
                break
            }
        }
    }

    private func cancelSilentInstallTimer() {
        silentInstallGeneration &+= 1
        silentInstallTask?.cancel()
        silentInstallTask = nil
    }

    private func handleWillPowerOff() {
        isPoweringOff = true
        cancelSilentInstallTimer()
    }

    // MARK: - Private Handoff Helpers

    private func performRelaunchHandoff(
        update: AvailableUpdate,
        teamID: String,
        silent: Bool,
        relaunchMode: UpdateRelaunchMode,
        terminateApp: @MainActor () -> Void
    ) {
        let stagedAppURL = stagingDirectory(for: update.version)
            .appendingPathComponent(configuration.appBundleName, isDirectory: true)
        let destinationAppURL = appBundleURLProvider()

        do {
            try runSyncPreHandoffVerification(
                stagedAppURL: stagedAppURL,
                expectedVersion: update.version,
                teamID: teamID
            )
        } catch {
            try? FileManager.default.removeItem(at: stagedAppURL)
            phase = .failed(Self.asUpdateError(error))
            return
        }

        let request = AppBundleInstallRequest(
            stagedAppURL: stagedAppURL,
            destinationAppURL: destinationAppURL,
            expectedVersion: update.version,
            bundleIdentifier: configuration.bundleIdentifier,
            teamIdentifier: teamID,
            releaseVersionInfoKey: configuration.releaseVersionInfoKey,
            relaunchMode: relaunchMode,
            waitForProcessID: ProcessInfo.processInfo.processIdentifier
        )

        persistPendingLaunchMarkers(for: update, silent: silent)

        do {
            try launchInstallHandoff(request)
        } catch {
            clearPendingLaunchMarkers()
            phase = .failed(Self.asUpdateError(error))
            return
        }

        handedOff = true
        cancelSilentInstallTimer()
        phase = .installing

        let watchdogTimeout = relaunchWatchdogTimeout
        relaunchWatchdogTask?.cancel()
        relaunchWatchdogTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: watchdogTimeout)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.handedOff else { return }
            self.handedOff = false
            self.clearPendingLaunchMarkers()
            self.phase = .failed(.relaunchTimedOut)
        }

        terminateApp()
    }

    private func launchInstallHandoff(_ request: AppBundleInstallRequest) throws {
        if let detachedInstaller = installer as? any DetachedAppBundleInstalling {
            try detachedInstaller.launchDetached(request)
            return
        }

        let fallbackInstaller = installer
        Task.detached(priority: .userInitiated) {
            _ = try? await fallbackInstaller.install(request)
        }
    }

    private func runSyncPreHandoffVerification(
        stagedAppURL: URL,
        expectedVersion: AppVersion,
        teamID: String
    ) throws {
        if let syncBundleVerifier {
            try syncBundleVerifier(stagedAppURL, expectedVersion, teamID)
            return
        }

        try AppBundleInstaller.verifyStagedBundleStaticCode(
            stagedAppURL: stagedAppURL,
            bundleIdentifier: configuration.bundleIdentifier,
            teamIdentifier: teamID,
            policy: .developerID
        )
        try AppBundleInstaller.verifyStagedBundleInfo(
            stagedAppURL: stagedAppURL,
            expectedBundleIdentifier: configuration.bundleIdentifier,
            expectedVersion: expectedVersion,
            releaseVersionInfoKey: configuration.releaseVersionInfoKey
        )
    }

    private func persistPendingLaunchMarkers(for update: AvailableUpdate, silent: Bool) {
        let keys = configuration.defaultsKeys
        userDefaults.set(update.version.releaseVersionString, forKey: keys.pendingVersion)
        userDefaults.set(String(update.version.build), forKey: keys.pendingBuild)
        userDefaults.set(update.feed.notes, forKey: keys.pendingNotes)
        userDefaults.set(silent, forKey: keys.pendingSilent)
    }

    private func clearPendingLaunchMarkers() {
        let keys = configuration.defaultsKeys
        userDefaults.removeObject(forKey: keys.pendingVersion)
        userDefaults.removeObject(forKey: keys.pendingBuild)
        userDefaults.removeObject(forKey: keys.pendingNotes)
        userDefaults.removeObject(forKey: keys.pendingSilent)
    }

    private func validatedRunningTeamID() -> String? {
        guard let teamID = signingTeamProvider(),
              AppBundleInstaller.isValidTeamIdentifier(teamID) else {
            return nil
        }
        if let pinned = configuration.teamIdentifier, teamID != pinned {
            return nil
        }
        return teamID
    }

    public func stagingDirectory(for version: AppVersion) -> URL {
        updatesRootDirectory.appendingPathComponent(
            Self.stagingFolderName(for: version),
            isDirectory: true
        )
    }

    public nonisolated static func stagingFolderName(for version: AppVersion) -> String {
        "\(version.releaseVersionString)-\(version.build)"
    }

    public nonisolated static func combinedUserIdleSeconds() -> TimeInterval {
        let anyInputEvent = CGEventType(rawValue: ~0) ?? .tapDisabledByUserInput
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEvent)
    }

    // MARK: - Directory Permissions & Stale Cleanup Helpers (Section 3)

    public nonisolated static func ensurePrivateDirectory(_ directoryURL: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
    }

    private nonisolated static func removeStaleStagingDirectories(
        in updatesRoot: URL,
        preserving preservedNames: Set<String>
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: updatesRoot.path) else { return }

        guard let children = try? fm.contentsOfDirectory(
            at: updatesRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for child in children {
            guard !preservedNames.contains(child.lastPathComponent) else { continue }
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                continue
            }
            try? fm.removeItem(at: child)
        }
    }

    // MARK: - DMG Verification, Mounting, Extraction, and Gatekeeper (Sections 4 & 5)

    private nonisolated static func verifyExtractAndValidateDiskImage(
        dmgURL: URL,
        expectedSize: Int64,
        expectedSHA256: String,
        stagingDir: URL,
        expectedVersion: AppVersion,
        teamID: String,
        configuration: UpdateConfiguration,
        customExtractor: (@Sendable (_ dmgURL: URL, _ stagingDir: URL, _ appBundleName: String) async throws -> URL)?,
        customVerifier: (@Sendable (_ stagedAppURL: URL, _ expectedVersion: AppVersion, _ teamID: String, _ includeGatekeeper: Bool) async throws -> Void)?
    ) async throws {
        defer {
            try? FileManager.default.removeItem(at: dmgURL)
        }

        // Steps 2 & 3: Exact size + 1 MiB streaming SHA-256 off the main actor.
        try await Task.detached(priority: .userInitiated) {
            try verifyFileSizeAndSHA256(
                fileURL: dmgURL,
                expectedSize: expectedSize,
                expectedSHA256: expectedSHA256
            )
        }.value

        // Step 4: Cancellation check.
        try Task.checkCancellation()

        // Steps 5–10: Mount read-only nobrowse, verify non-symlink app bundle, extract via ditto, guaranteed unmount.
        let stagedAppURL: URL
        if let customExtractor {
            stagedAppURL = try await customExtractor(dmgURL, stagingDir, configuration.appBundleName)
        } else {
            stagedAppURL = try await mountAndExtractDiskImage(
                dmgURL: dmgURL,
                stagingDir: stagingDir,
                appBundleName: configuration.appBundleName
            )
        }

        // Step 11: Cancellation check + post-extraction SecStaticCode + Info.plist + Gatekeeper validation.
        try Task.checkCancellation()
        try await verifyStagedBundle(
            stagedAppURL: stagedAppURL,
            expectedVersion: expectedVersion,
            teamID: teamID,
            configuration: configuration,
            includeGatekeeper: true,
            customVerifier: customVerifier
        )
    }

    public nonisolated static func verifyFileSizeAndSHA256(
        fileURL: URL,
        expectedSize: Int64,
        expectedSHA256: String
    ) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        } catch {
            throw UpdateError.ioFailure(error.localizedDescription)
        }

        guard let actualSize = (attributes[.size] as? NSNumber)?.int64Value else {
            throw UpdateError.ioFailure("Unable to determine downloaded file size")
        }
        guard actualSize == expectedSize else {
            throw UpdateError.fileSizeMismatch(expected: expectedSize, actual: actualSize)
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw UpdateError.ioFailure(error.localizedDescription)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunkSize = 1024 * 1024 // 1 MiB
        while true {
            try Task.checkCancellation()
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: chunkSize)
            } catch {
                throw UpdateError.ioFailure(error.localizedDescription)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }

        let digest = hasher.finalize()
        var actualHex = ""
        actualHex.reserveCapacity(64)
        for byte in digest {
            let high = byte >> 4
            let low = byte & 0x0F
            actualHex.append(Character(UnicodeScalar(high < 10 ? 48 + high : 87 + high)))
            actualHex.append(Character(UnicodeScalar(low < 10 ? 48 + low : 87 + low)))
        }

        guard actualHex == expectedSHA256 else {
            throw UpdateError.checksumMismatch(expected: expectedSHA256, actual: actualHex)
        }
    }

    private nonisolated static func mountAndExtractDiskImage(
        dmgURL: URL,
        stagingDir: URL,
        appBundleName: String
    ) async throws -> URL {
        let fm = FileManager.default
        let mountPoint = fm.temporaryDirectory.appendingPathComponent(
            "AppUpdateKit-mount-\(UUID().uuidString)",
            isDirectory: true
        )

        do {
            try ensurePrivateDirectory(mountPoint)
        } catch {
            throw UpdateError.ioFailure("Failed to create mount point: \(error.localizedDescription)")
        }

        let detachGuard = OnceFlag()
        let detachMountOnce: @Sendable () async -> Void = {
            guard detachGuard.claim() else { return }
            await Task.detached(priority: .utility) {
                _ = try? await SubprocessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"),
                    arguments: ["detach", mountPoint.path, "-force"],
                    timeout: .seconds(60)
                )
            }.value
        }

        let removeMountDir: @Sendable () -> Void = {
            try? FileManager.default.removeItem(at: mountPoint)
        }

        let attachOutput: SubprocessOutput
        do {
            attachOutput = try await SubprocessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"),
                arguments: [
                    "attach",
                    "-readonly",
                    "-nobrowse",
                    "-noautoopen",
                    "-mountpoint", mountPoint.path,
                    dmgURL.path,
                ],
                timeout: .seconds(120)
            )
        } catch {
            await detachMountOnce()
            removeMountDir()
            throw error
        }

        guard attachOutput.exitCode == 0 else {
            removeMountDir()
            throw UpdateError.diskImageAttachFailed(exitCode: attachOutput.exitCode)
        }

        do {
            let mountedAppURL = mountPoint.appendingPathComponent(appBundleName, isDirectory: true)
            let resourceValues = try? mountedAppURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard fm.fileExists(atPath: mountedAppURL.path),
                  resourceValues?.isDirectory == true,
                  resourceValues?.isSymbolicLink != true else {
                await detachMountOnce()
                removeMountDir()
                throw UpdateError.missingAppBundleInDiskImage(expectedName: appBundleName)
            }

            let stagedAppURL = stagingDir.appendingPathComponent(appBundleName, isDirectory: true)
            if fm.fileExists(atPath: stagedAppURL.path) {
                try? fm.removeItem(at: stagedAppURL)
            }

            let dittoOutput = try await SubprocessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/ditto"),
                arguments: [mountedAppURL.path, stagedAppURL.path],
                timeout: .seconds(300)
            )

            await detachMountOnce()
            removeMountDir()

            guard dittoOutput.exitCode == 0 else {
                try? fm.removeItem(at: stagedAppURL)
                throw UpdateError.extractionFailed(exitCode: dittoOutput.exitCode)
            }

            return stagedAppURL
        } catch {
            await detachMountOnce()
            removeMountDir()
            throw error
        }
    }

    private nonisolated static func verifyStagedBundle(
        stagedAppURL: URL,
        expectedVersion: AppVersion,
        teamID: String,
        configuration: UpdateConfiguration,
        includeGatekeeper: Bool,
        customVerifier: (@Sendable (_ stagedAppURL: URL, _ expectedVersion: AppVersion, _ teamID: String, _ includeGatekeeper: Bool) async throws -> Void)?
    ) async throws {
        if let customVerifier {
            try await customVerifier(stagedAppURL, expectedVersion, teamID, includeGatekeeper)
            return
        }

        try await Task.detached(priority: .userInitiated) {
            try AppBundleInstaller.verifyStagedBundleStaticCode(
                stagedAppURL: stagedAppURL,
                bundleIdentifier: configuration.bundleIdentifier,
                teamIdentifier: teamID,
                policy: .developerID
            )
            try AppBundleInstaller.verifyStagedBundleInfo(
                stagedAppURL: stagedAppURL,
                expectedBundleIdentifier: configuration.bundleIdentifier,
                expectedVersion: expectedVersion,
                releaseVersionInfoKey: configuration.releaseVersionInfoKey
            )
        }.value

        guard includeGatekeeper else { return }

        try Task.checkCancellation()
        let spctlOutput = try await SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/sbin/spctl"),
            arguments: ["--assess", "--type", "execute", stagedAppURL.path],
            timeout: .seconds(120)
        )
        guard spctlOutput.exitCode == 0 else {
            throw UpdateError.gatekeeperRejected(exitCode: spctlOutput.exitCode)
        }
    }

    // MARK: - Persisted Notice Helpers

    private nonisolated static func loadValidatedNotice(
        forKey key: String,
        userDefaults: UserDefaults,
        installed: AppVersion?
    ) -> UpdateNotice? {
        guard let data = userDefaults.data(forKey: key),
              let notice = try? JSONDecoder().decode(UpdateNotice.self, from: data) else {
            if userDefaults.object(forKey: key) != nil {
                userDefaults.removeObject(forKey: key)
            }
            return nil
        }

        let fallbackVersionText = installed?.releaseVersionString ?? ""
        guard ReleaseNotesDigest.matchesInstalledVersion(
            notice.version,
            installed: installed,
            fallbackVersionText: fallbackVersionText
        ) else {
            userDefaults.removeObject(forKey: key)
            return nil
        }

        return notice
    }

    private nonisolated static func persistNotice(
        _ notice: UpdateNotice,
        forKey key: String,
        userDefaults: UserDefaults
    ) {
        if let encoded = try? JSONEncoder().encode(notice) {
            userDefaults.set(encoded, forKey: key)
        }
    }

    private nonisolated static func asUpdateError(_ error: any Error) -> UpdateError {
        if let updateError = error as? UpdateError {
            return updateError
        }
        if error is CancellationError {
            return .cancelled
        }
        return .ioFailure(error.localizedDescription)
    }
}

private final class OnceFlag: Sendable {
    private let claimed = OSAllocatedUnfairLock(initialState: false)

    func claim() -> Bool {
        claimed.withLock { already in
            if already { return false }
            already = true
            return true
        }
    }
}

private final class WorkspaceObserverToken: @unchecked Sendable {
    private let observer: NSObjectProtocol

    init(observer: NSObjectProtocol) {
        self.observer = observer
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
}
