import AppKit
import Foundation
import Observation
import Security
import os

/// Typed state machine for update checking without embedded UI strings.
public enum UpdateCheckState: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case available(AvailableUpdate)
    case pendingDigest(AppVersion)
    case failed(UpdateError)
    case unsupported
}

/// Coordinates manual and periodic update checks parameterized by `UpdateConfiguration`.
@Observable
@MainActor
public final class UpdateChecker {
    private struct UpdateSource: Sendable {
        let kind: UpdateSourceKind
        let url: URL
    }

    private enum FetchTaskKey: Sendable {
        case staticFeed(Int)
        case githubReleases
    }

    private struct SourceFetchOutcomes: Sendable {
        let staticFeeds: [UpdateSourceOutcome]
        let githubReleases: UpdateSourceOutcome
    }

    private enum HTTPDataResult: Sendable {
        case data(Data)
        case noData
        case failed(UpdateError)
    }

    public let configuration: UpdateConfiguration
    public private(set) var state: UpdateCheckState
    public private(set) var lastCheckedAt: Date?
    public private(set) var channel: UpdateChannel
    public var isChecking: Bool { state == .checking }
    public var currentVersion: AppVersion? { currentVersionProvider() }

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let currentVersionProvider: @Sendable () -> AppVersion?
    @ObservationIgnored private let signingTeamProvider: @Sendable () -> String?
    @ObservationIgnored private let systemVersionProvider: @Sendable () -> OperatingSystemVersion
    @ObservationIgnored private let sessionFactory: @Sendable (Bool, TimeInterval) -> URLSession
    @ObservationIgnored private let onUpdateAvailable: (@MainActor @Sendable (AvailableUpdate) -> Void)?
    @ObservationIgnored private let onChannelChanged: (@MainActor @Sendable (UpdateChannel) -> Void)?
    @ObservationIgnored private let isSupported: Bool
    @ObservationIgnored private var automaticCheck: (@MainActor @Sendable () -> Bool)?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var activeCheckTask: Task<Void, Never>?
    @ObservationIgnored private var activeCheckIsManual = false
    @ObservationIgnored private var checkGeneration: UInt64 = 0
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private let logger: Logger

    public init(
        configuration: UpdateConfiguration,
        userDefaults: UserDefaults = .standard,
        currentVersionProvider: (@Sendable () -> AppVersion?)? = nil,
        signingTeamProvider: (@Sendable () -> String?)? = nil,
        systemVersionProvider: @escaping @Sendable () -> OperatingSystemVersion = {
            ProcessInfo.processInfo.operatingSystemVersion
        },
        sessionFactory: (@Sendable (_ isManual: Bool, _ timeoutInterval: TimeInterval) -> URLSession)? = nil,
        onUpdateAvailable: (@MainActor @Sendable (AvailableUpdate) -> Void)? = nil,
        onChannelChanged: (@MainActor @Sendable (UpdateChannel) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.userDefaults = userDefaults
        self.logger = Logger(subsystem: configuration.bundleIdentifier, category: "updater")

        let releaseKey = configuration.releaseVersionInfoKey
        let resolvedVersionProvider: @Sendable () -> AppVersion? = currentVersionProvider ?? {
            Self.bundleAppVersion(.main, releaseVersionInfoKey: releaseKey)
        }
        let expectedTeamID = configuration.teamIdentifier
        let resolvedSigningProvider: @Sendable () -> String? = signingTeamProvider ?? {
            Self.signingTeamIdentifier(expectedTeamID: expectedTeamID)
        }

        self.currentVersionProvider = resolvedVersionProvider
        self.signingTeamProvider = resolvedSigningProvider
        self.systemVersionProvider = systemVersionProvider
        self.sessionFactory = sessionFactory ?? { isManual, timeout in
            URLSession(
                configuration: UpdateFeedRequest.makeSessionConfiguration(
                    isManual: isManual,
                    timeoutInterval: timeout
                )
            )
        }
        self.onUpdateAvailable = onUpdateAvailable
        self.onChannelChanged = onChannelChanged

        self.lastCheckedAt = userDefaults.object(forKey: configuration.defaultsKeys.lastCheckedAt) as? Date
        let bundleVersion = resolvedVersionProvider()
        self.channel = UpdateChannel.resolved(
            from: userDefaults.string(forKey: configuration.defaultsKeys.channel),
            fallback: bundleVersion?.channel ?? .stable
        )

        let detectedTeamID = resolvedSigningProvider()
        let teamMatches = detectedTeamID != nil && (expectedTeamID == nil || detectedTeamID == expectedTeamID)
        let supported = teamMatches && bundleVersion != nil
        self.isSupported = supported
        self.state = supported ? .idle : .unsupported
    }

    public func start(
        automatic: (@MainActor @Sendable () -> Bool)? = nil,
        channel: UpdateChannel? = nil
    ) {
        automaticCheck = automatic ?? configuration.automaticCheckEnabled
        if let channel {
            self.channel = channel
        }
        onChannelChanged?(self.channel)
        guard isSupported, checkTask == nil else { return }

        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.handleDidBecomeActive()
                }
            }
        }

        let initialDelay = configuration.initialCheckDelay
        let checkInterval = configuration.checkInterval
        let checkTolerance = configuration.checkTolerance

        checkTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(initialDelay), tolerance: .seconds(2))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.automaticCheck?() == true, !self.isChecking {
                let checkedRecently = self.lastCheckedAt.map { Date.now.timeIntervalSince($0) < 60 } ?? false
                if !checkedRecently {
                    await self.performCheck(isManual: false)
                }
            }

            while !Task.isCancelled {
                let delay: TimeInterval
                if let lastCheckedAt = self.lastCheckedAt {
                    let remaining = checkInterval - Date.now.timeIntervalSince(lastCheckedAt)
                    delay = remaining > 0 ? remaining : checkInterval
                } else {
                    delay = checkInterval
                }
                do {
                    try await Task.sleep(
                        for: .seconds(delay),
                        tolerance: .seconds(checkTolerance)
                    )
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                guard self.automaticCheck?() == true, !self.isChecking else { continue }
                if let lastCheckedAt = self.lastCheckedAt,
                   Date.now.timeIntervalSince(lastCheckedAt) < checkInterval {
                    continue
                }
                await self.performCheck(isManual: false)
            }
        }
    }

    public func stop() {
        checkTask?.cancel()
        checkTask = nil
        activeCheckTask?.cancel()
        activeCheckTask = nil
        activeCheckIsManual = false
        if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
            activationObserver = nil
        }
    }

    @discardableResult
    public func checkNow() async -> UpdateCheckState {
        guard isSupported else {
            state = .unsupported
            return state
        }
        await performCheck(isManual: true)
        return state
    }

    public func channelChanged(to newChannel: UpdateChannel, triggerCheck: Bool = true) {
        guard newChannel != channel else { return }
        channel = newChannel
        userDefaults.set(newChannel.rawValue, forKey: configuration.defaultsKeys.channel)
        checkGeneration &+= 1
        activeCheckTask?.cancel()
        activeCheckTask = nil
        activeCheckIsManual = false
        lastCheckedAt = nil
        userDefaults.removeObject(forKey: configuration.defaultsKeys.lastCheckedAt)
        onChannelChanged?(newChannel)
        guard isSupported else {
            state = .unsupported
            return
        }
        state = .idle
        if triggerCheck {
            Task { [weak self] in
                await self?.checkNow()
            }
        }
    }

    // MARK: - Stateless Check Helper

    /// Performs a one-shot fetch and evaluation against the configured sources without mutating UI state.
    public nonisolated static func fetchAndEvaluate(
        configuration: UpdateConfiguration,
        currentVersion: AppVersion,
        channel: UpdateChannel,
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        isManual: Bool,
        sessionFactory: (@Sendable (_ isManual: Bool, _ timeoutInterval: TimeInterval) -> URLSession)? = nil
    ) async -> UpdateCheckEvaluation {
        let resolvedSessionFactory = sessionFactory ?? { isManual, timeout in
            URLSession(
                configuration: UpdateFeedRequest.makeSessionConfiguration(
                    isManual: isManual,
                    timeoutInterval: timeout
                )
            )
        }
        let outcomes = await fetchAllSources(
            configuration: configuration,
            currentVersion: currentVersion,
            channel: channel,
            isManual: isManual,
            sessionFactory: resolvedSessionFactory
        )
        return UpdateFeedSelection.evaluateCheck(
            staticFeeds: outcomes.staticFeeds,
            githubReleases: outcomes.githubReleases,
            newerThan: currentVersion,
            channel: channel,
            systemVersion: systemVersion,
            allowedDownloadHosts: configuration.allowedDownloadHosts
        )
    }

    // MARK: - Checking

    private func handleDidBecomeActive() async {
        guard isSupported, automaticCheck?() == true, !isChecking else { return }
        let stale = lastCheckedAt.map { Date.now.timeIntervalSince($0) >= configuration.checkInterval } ?? true
        if stale {
            await performCheck(isManual: false)
        }
    }

    private func performCheck(isManual: Bool) async {
        guard isSupported, let currentVersion else {
            if isManual { state = .unsupported }
            return
        }

        if let existingTask = activeCheckTask {
            if isManual && !activeCheckIsManual {
                checkGeneration &+= 1
                existingTask.cancel()
                activeCheckTask = nil
                activeCheckIsManual = false
            } else if isManual {
                await existingTask.value
                return
            } else {
                return
            }
        }

        checkGeneration &+= 1
        let generation = checkGeneration
        let targetChannel = channel
        let previousState = state == .checking ? .idle : state
        state = .checking
        activeCheckIsManual = isManual

        let config = configuration
        let systemVersion = systemVersionProvider()
        let makeSession = sessionFactory

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.checkGeneration == generation {
                    self.activeCheckTask = nil
                    self.activeCheckIsManual = false
                    if self.state == .checking {
                        self.state = previousState
                    }
                }
            }

            let outcomes = await Self.fetchAllSources(
                configuration: config,
                currentVersion: currentVersion,
                channel: targetChannel,
                isManual: isManual,
                sessionFactory: makeSession
            )

            guard generation == self.checkGeneration, !Task.isCancelled else {
                return
            }

            let evaluation = UpdateFeedSelection.evaluateCheck(
                staticFeeds: outcomes.staticFeeds,
                githubReleases: outcomes.githubReleases,
                newerThan: currentVersion,
                channel: targetChannel,
                systemVersion: systemVersion,
                allowedDownloadHosts: config.allowedDownloadHosts
            )

            switch evaluation {
            case .failed(let error):
                self.logger.error("Update check failed: \(String(describing: error), privacy: .public)")
                if isManual {
                    self.state = .failed(error)
                } else {
                    self.state = previousState
                }
            case .checked(let outcome):
                switch outcome {
                case .available(let selected, let newerPendingDigest):
                    if !newerPendingDigest {
                        let now = Date.now
                        self.lastCheckedAt = now
                        self.userDefaults.set(now, forKey: config.defaultsKeys.lastCheckedAt)
                    }
                    if let version = selected.appVersion {
                        let update = AvailableUpdate(version: version, feed: selected)
                        self.state = .available(update)
                        if self.automaticCheck?() == true {
                            self.onUpdateAvailable?(update)
                        }
                    } else {
                        self.state = .upToDate
                    }
                case .pendingDigest(let pendingVersion):
                    self.logger.info("Newer release \(pendingVersion.description, privacy: .public) still has a pending SHA-256 digest; deferring check timestamp.")
                    if isManual {
                        self.state = .pendingDigest(pendingVersion)
                    } else {
                        self.state = previousState
                    }
                case .upToDate:
                    let now = Date.now
                    self.lastCheckedAt = now
                    self.userDefaults.set(now, forKey: config.defaultsKeys.lastCheckedAt)
                    self.state = .upToDate
                }
            }
        }

        activeCheckTask = task
        await task.value
    }

    // MARK: - Fetching

    private nonisolated static func fetchAllSources(
        configuration: UpdateConfiguration,
        currentVersion: AppVersion,
        channel: UpdateChannel,
        isManual: Bool,
        sessionFactory: @Sendable (Bool, TimeInterval) -> URLSession
    ) async -> SourceFetchOutcomes {
        let session = sessionFactory(isManual, configuration.requestTimeout)
        defer { session.invalidateAndCancel() }

        let redirectDelegate = OriginPinnedRedirectDelegate()
        let userAgent = "\(configuration.userAgentName)/\(currentVersion.releaseVersionString)"
        let staticSources = configuration.staticFeedURLs.map { UpdateSource(kind: .staticFeed, url: $0) }
        let githubSource = configuration.githubReleasesURL.map { UpdateSource(kind: .githubReleases, url: $0) }

        return await withTaskGroup(
            of: (FetchTaskKey, UpdateSourceOutcome).self,
            returning: SourceFetchOutcomes.self
        ) { group in
            for (index, source) in staticSources.enumerated() {
                group.addTask {
                    let outcome = await fetchSource(
                        source,
                        configuration: configuration,
                        session: session,
                        redirectDelegate: redirectDelegate,
                        userAgent: userAgent,
                        currentVersion: currentVersion,
                        channel: channel,
                        isManual: isManual
                    )
                    return (.staticFeed(index), outcome)
                }
            }

            if let githubSource {
                group.addTask {
                    let outcome = await fetchSource(
                        githubSource,
                        configuration: configuration,
                        session: session,
                        redirectDelegate: redirectDelegate,
                        userAgent: userAgent,
                        currentVersion: currentVersion,
                        channel: channel,
                        isManual: isManual
                    )
                    return (.githubReleases, outcome)
                }
            }

            var staticFeeds = Array(repeating: UpdateSourceOutcome.noData, count: staticSources.count)
            var githubReleases: UpdateSourceOutcome = .noData
            for await (key, outcome) in group {
                switch key {
                case .staticFeed(let index):
                    staticFeeds[index] = outcome
                case .githubReleases:
                    githubReleases = outcome
                }
            }
            return SourceFetchOutcomes(staticFeeds: staticFeeds, githubReleases: githubReleases)
        }
    }

    private nonisolated static func fetchSource(
        _ source: UpdateSource,
        configuration: UpdateConfiguration,
        session: URLSession,
        redirectDelegate: OriginPinnedRedirectDelegate,
        userAgent: String,
        currentVersion: AppVersion,
        channel: UpdateChannel,
        isManual: Bool
    ) async -> UpdateSourceOutcome {
        let request = UpdateFeedRequest.makeRequest(
            url: source.url,
            kind: source.kind,
            userAgent: userAgent,
            timeoutInterval: configuration.requestTimeout,
            isManual: isManual
        )

        switch source.kind {
        case .staticFeed:
            return await fetchStaticFeed(
                request: request,
                session: session,
                redirectDelegate: redirectDelegate
            )
        case .githubReleases:
            return await fetchGitHubReleases(
                request: request,
                configuration: configuration,
                session: session,
                redirectDelegate: redirectDelegate,
                currentVersion: currentVersion,
                channel: channel,
                isManual: isManual
            )
        }
    }

    private nonisolated static func fetchHTTPData(
        request: URLRequest,
        session: URLSession,
        redirectDelegate: OriginPinnedRedirectDelegate
    ) async -> HTTPDataResult {
        do {
            let (data, response) = try await session.data(for: request, delegate: redirectDelegate)
            guard let http = response as? HTTPURLResponse else {
                return .failed(.invalidResponse)
            }
            if http.statusCode == 404 {
                return .noData
            }
            guard (200...299).contains(http.statusCode) else {
                return .failed(.httpStatus(http.statusCode))
            }
            return .data(data)
        } catch is CancellationError {
            return .noData
        } catch let error as URLError where error.code == .cancelled {
            return .noData
        } catch {
            return .failed(.networkFailure(error.localizedDescription))
        }
    }

    private nonisolated static func fetchStaticFeed(
        request: URLRequest,
        session: URLSession,
        redirectDelegate: OriginPinnedRedirectDelegate
    ) async -> UpdateSourceOutcome {
        switch await fetchHTTPData(request: request, session: session, redirectDelegate: redirectDelegate) {
        case .data(let data):
            do {
                let feed = try JSONDecoder().decode(UpdateFeed.self, from: data)
                return .feeds(GitHubReleasesParseResult(feeds: [feed]))
            } catch let error as DecodingError {
                return .failed(.decodingFailed(String(describing: error)))
            } catch {
                return .failed(.networkFailure(error.localizedDescription))
            }
        case .noData:
            return .noData
        case .failed(let error):
            return .failed(error)
        }
    }

    private nonisolated static func fetchGitHubReleases(
        request: URLRequest,
        configuration: UpdateConfiguration,
        session: URLSession,
        redirectDelegate: OriginPinnedRedirectDelegate,
        currentVersion: AppVersion,
        channel: UpdateChannel,
        isManual: Bool
    ) async -> UpdateSourceOutcome {
        let initial: GitHubReleasesParseResult
        switch await fetchHTTPData(request: request, session: session, redirectDelegate: redirectDelegate) {
        case .data(let data):
            do {
                initial = try GitHubReleasesFeedParser.parse(
                    data: data,
                    configuration: configuration,
                    channel: channel
                )
            } catch let error as DecodingError {
                return .failed(.decodingFailed(String(describing: error)))
            } catch {
                return .failed(.networkFailure(error.localizedDescription))
            }
        case .noData:
            return .noData
        case .failed(let error):
            return .failed(error)
        }

        guard isManual, initial.hasPendingDigestCandidate(newerThan: currentVersion, channel: channel) else {
            return .feeds(initial)
        }

        do {
            try await Task.sleep(for: .seconds(configuration.pendingDigestRetryDelay))
        } catch {
            return .noData
        }

        guard !Task.isCancelled else {
            return .noData
        }

        switch await fetchHTTPData(request: request, session: session, redirectDelegate: redirectDelegate) {
        case .data(let retryData):
            if let retried = try? GitHubReleasesFeedParser.parse(
                data: retryData,
                configuration: configuration,
                channel: channel
            ) {
                return .feeds(retried)
            }
            return .feeds(initial)
        case .noData:
            return Task.isCancelled ? .noData : .feeds(initial)
        case .failed:
            return .feeds(initial)
        }
    }

    // MARK: - Shared Signature & Bundle Helpers

    public nonisolated static func bundleAppVersion(
        _ bundle: Bundle,
        releaseVersionInfoKey: String? = nil
    ) -> AppVersion? {
        let releaseVersion = releaseVersionInfoKey.flatMap {
            bundle.object(forInfoDictionaryKey: $0) as? String
        }
        return AppVersion.fromBundleInfo(
            shortVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            releaseVersion: releaseVersion,
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }

    public nonisolated static func bundleReleaseVersionString(
        _ bundle: Bundle,
        releaseVersionInfoKey: String? = nil,
        fallback: String = "0.1.0"
    ) -> String {
        bundleAppVersion(bundle, releaseVersionInfoKey: releaseVersionInfoKey)?.releaseVersionString
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? fallback)
    }

    public nonisolated static func signingTeamIdentifier(expectedTeamID: String? = nil) -> String? {
        #if DEBUG
        return nil
        #else
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty,
              teamID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else {
            return nil
        }
        if let expectedTeamID, teamID != expectedTeamID {
            return nil
        }
        // Require Developer ID Application signing rather than ad-hoc or Apple Development.
        let requirementText = """
        anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] \
        and certificate leaf[subject.OU] = "\(teamID)"
        """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidityWithErrors(staticCode, [], requirement, nil) == errSecSuccess else {
            return nil
        }
        return teamID
        #endif
    }
}

private final class OriginPinnedRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url,
              let redirected = request.url,
              redirected.scheme?.lowercased() == "https",
              redirected.host?.lowercased() == original.host?.lowercased(),
              redirected.port == nil || redirected.port == 443 else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
