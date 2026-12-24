import Foundation

public enum UpdateChannel: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case stable
    case preview
    case beta

    public var id: String { rawValue }

    public static func resolved(
        from rawValue: String?,
        fallback: UpdateChannel = .stable
    ) -> UpdateChannel {
        rawValue.flatMap(Self.init(rawValue:)) ?? fallback
    }

    public func includes(_ releaseChannel: UpdateChannel) -> Bool {
        switch self {
        case .stable:
            releaseChannel == .stable
        case .preview:
            releaseChannel == .stable || releaseChannel == .preview
        case .beta:
            true
        }
    }
}

public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let marketing: [Int]
    public let prerelease: [String]
    public let build: Int

    public init?(version: String, build: String) {
        var trimmedVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedVersion.hasPrefix("v") || trimmedVersion.hasPrefix("V") {
            trimmedVersion.removeFirst()
        }
        guard !trimmedVersion.isEmpty else { return nil }

        let versionSections = trimmedVersion.split(
            separator: "-",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        let numericParts = versionSections[0].split(separator: ".", omittingEmptySubsequences: false)
        var parsedMarketing: [Int] = []
        parsedMarketing.reserveCapacity(numericParts.count)
        for part in numericParts {
            guard !part.isEmpty,
                  part.utf8.allSatisfy(Self.isASCIIDigit),
                  !(part.utf8.count > 1 && part.utf8.first == 48),
                  let number = Int(part) else {
                return nil
            }
            parsedMarketing.append(number)
        }

        var parsedPrerelease: [String] = []
        if versionSections.count == 2 {
            let prereleaseParts = versionSections[1].split(separator: ".", omittingEmptySubsequences: false)
            parsedPrerelease.reserveCapacity(prereleaseParts.count)
            for part in prereleaseParts {
                guard !part.isEmpty,
                      part.utf8.allSatisfy(Self.isPrereleaseIdentifierByte) else {
                    return nil
                }
                if Self.isASCIINumeric(part), part.utf8.count > 1, part.utf8.first == 48 {
                    return nil
                }
                parsedPrerelease.append(String(part))
            }
        }

        let trimmedBuild = build.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBuild.isEmpty,
              trimmedBuild.utf8.allSatisfy(Self.isASCIIDigit),
              let parsedBuild = Int(trimmedBuild) else {
            return nil
        }

        self.marketing = parsedMarketing
        self.prerelease = parsedPrerelease
        self.build = parsedBuild
    }

    /// Parses a version string without a build number (defaulting `build` to `0`).
    public init?(string: String) {
        self.init(version: string, build: "0")
    }

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public var numericVersionString: String {
        marketing.map(String.init).joined(separator: ".")
    }

    /// Marketing version string normalized to at least three components, normalizing legacy 2-part versions such as `"0.6"` to `"0.6.0"`.
    public var canonicalMarketingVersionString: String {
        var components = marketing
        while components.count < 3 {
            components.append(0)
        }
        return components.map(String.init).joined(separator: ".")
    }

    public var releaseVersionString: String {
        guard isPrerelease else { return numericVersionString }
        return "\(numericVersionString)-\(prerelease.joined(separator: "."))"
    }

    public var description: String {
        "\(releaseVersionString) (\(build))"
    }

    public var channel: UpdateChannel? {
        guard isPrerelease else { return .stable }
        guard prerelease.count == 2, Self.isPositiveASCIIInteger(prerelease[1]) else {
            return nil
        }
        switch prerelease[0].lowercased() {
        case "preview":
            return .preview
        case "beta":
            return .beta
        default:
            return nil
        }
    }

    /// Positive prerelease ordinal for supported prerelease channels (`preview.N` / `beta.N`), or `nil` otherwise.
    public var prereleaseNumber: Int? {
        guard let resolved = channel, resolved != .stable else { return nil }
        return Int(prerelease[1])
    }

    /// Parses a client release version and build pair matching Markode's client parser
    /// (`AppVersion(version:build:)` with a supported `stable`, `preview.N`, or `beta.N` channel).
    public static func parseClientRelease(version: String, build: String) -> AppVersion? {
        guard let parsed = AppVersion(version: version, build: build),
              parsed.channel != nil else {
            return nil
        }
        return parsed
    }

    public static func fromBundleInfo(
        shortVersion: String?,
        releaseVersion: String?,
        build: String?
    ) -> AppVersion? {
        guard let shortVersion,
              let build,
              let shortParsed = AppVersion(version: shortVersion, build: build),
              !shortParsed.isPrerelease else {
            return nil
        }

        let trimmedRelease = releaseVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedRelease.isEmpty || trimmedRelease.hasPrefix("$(") {
            return shortParsed
        }

        guard let releaseParsed = AppVersion(version: trimmedRelease, build: build),
              releaseParsed.normalizedMarketing == shortParsed.normalizedMarketing else {
            return nil
        }
        return releaseParsed
    }

    public static func releaseChannel(
        for version: AppVersion,
        isGitHubPrerelease: Bool
    ) -> UpdateChannel? {
        guard let channel = version.channel else { return nil }
        if (channel == .stable) == isGitHubPrerelease {
            return nil
        }
        return channel
    }

    public func isEligibleUpdate(over current: AppVersion, channel: UpdateChannel) -> Bool {
        self > current && (self.channel.map(channel.includes) ?? false)
    }

    var normalizedMarketing: [Int] {
        var result = marketing
        while result.last == 0 {
            result.removeLast()
        }
        return result
    }

    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.build == rhs.build
            && lhs.normalizedMarketing == rhs.normalizedMarketing
            && lhs.prerelease == rhs.prerelease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(normalizedMarketing)
        hasher.combine(prerelease)
        hasher.combine(build)
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.marketing.count, rhs.marketing.count)
        for index in 0..<count {
            let left = index < lhs.marketing.count ? lhs.marketing[index] : 0
            let right = index < rhs.marketing.count ? rhs.marketing[index] : 0
            if left != right {
                return left < right
            }
        }
        switch comparePrerelease(lhs.prerelease, rhs.prerelease) {
        case .orderedAscending:
            return true
        case .orderedDescending:
            return false
        case .orderedSame:
            return lhs.build < rhs.build
        }
    }

    private static func comparePrerelease(_ lhs: [String], _ rhs: [String]) -> ComparisonResult {
        if lhs.isEmpty && rhs.isEmpty { return .orderedSame }
        if lhs.isEmpty { return .orderedDescending }
        if rhs.isEmpty { return .orderedAscending }

        let count = min(lhs.count, rhs.count)
        for index in 0..<count {
            let left = lhs[index]
            let right = rhs[index]
            if left == right { continue }

            let leftIsNumeric = isASCIINumeric(left)
            let rightIsNumeric = isASCIINumeric(right)
            switch (leftIsNumeric, rightIsNumeric) {
            case (true, false):
                return .orderedAscending
            case (false, true):
                return .orderedDescending
            case (true, true):
                if left.utf8.count != right.utf8.count {
                    return left.utf8.count < right.utf8.count ? .orderedAscending : .orderedDescending
                }
                return left.utf8.lexicographicallyPrecedes(right.utf8) ? .orderedAscending : .orderedDescending
            case (false, false):
                return left.utf8.lexicographicallyPrecedes(right.utf8) ? .orderedAscending : .orderedDescending
            }
        }

        if lhs.count != rhs.count {
            return lhs.count < rhs.count ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    private static func isPrereleaseIdentifierByte(_ byte: UInt8) -> Bool {
        isASCIIDigit(byte)
            || (65...90).contains(byte)
            || (97...122).contains(byte)
            || byte == 45
    }

    private static func isASCIINumeric<S: StringProtocol>(_ value: S) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy(isASCIIDigit)
    }

    private static func isPositiveASCIIInteger(_ value: String) -> Bool {
        guard let first = value.utf8.first, (49...57).contains(first) else { return false }
        return value.utf8.allSatisfy(isASCIIDigit)
    }
}

public struct UpdateFeed: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var version: String
    public var build: String
    public var minimumSystemVersion: String
    public var downloadURL: URL
    public var sha256: String
    public var size: Int64
    public var notes: String
    public var publishedAt: String?
    public var channel: UpdateChannel?
    public var fallbackDownloadURLs: [URL] = []

    public init(
        schemaVersion: Int,
        version: String,
        build: String,
        minimumSystemVersion: String,
        downloadURL: URL,
        sha256: String,
        size: Int64,
        notes: String,
        publishedAt: String? = nil,
        channel: UpdateChannel? = nil,
        fallbackDownloadURLs: [URL] = []
    ) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.build = build
        self.minimumSystemVersion = minimumSystemVersion
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.size = size
        self.notes = notes
        self.publishedAt = publishedAt
        self.channel = channel
        self.fallbackDownloadURLs = fallbackDownloadURLs
    }

    public var downloadURLs: [URL] {
        var urls: [URL] = [downloadURL]
        for url in fallbackDownloadURLs where !urls.contains(url) {
            urls.append(url)
        }
        return urls
    }

    public var appVersion: AppVersion? {
        AppVersion(version: version, build: build)
    }

    public var resolvedChannel: UpdateChannel? {
        guard let versionChannel = appVersion?.channel else { return nil }
        if let explicit = channel, explicit != versionChannel {
            return nil
        }
        return versionChannel
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case version
        case build
        case minimumSystemVersion = "minimum_system_version"
        case downloadURL = "download_url"
        case sha256
        case size
        case notes
        case publishedAt = "published_at"
        case channel
    }
}

public enum UpdateCheckOutcome: Sendable, Equatable {
    case available(UpdateFeed, newerPendingDigest: Bool)
    case pendingDigest(AppVersion)
    case upToDate
}

public enum UpdateSourceOutcome: Sendable, Equatable {
    case feeds(GitHubReleasesParseResult)
    case noData
    case failed(UpdateError)

    public static func failed(_ detail: String) -> UpdateSourceOutcome {
        .failed(.networkFailure(detail))
    }
}

public enum UpdateCheckEvaluation: Sendable, Equatable {
    case checked(UpdateCheckOutcome)
    case failed(UpdateError)

    public static func failed(_ detail: String) -> UpdateCheckEvaluation {
        .failed(.networkFailure(detail))
    }
}

public enum UpdateSourceKind: Sendable, Equatable {
    case staticFeed
    case githubReleases
}

public enum UpdateFeedSelection {
    private static let preferredGitHubDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    public static func newest(
        _ feeds: [UpdateFeed],
        newerThan current: AppVersion,
        channel: UpdateChannel = .stable,
        systemVersion: OperatingSystemVersion,
        allowedDownloadHosts: Set<String>
    ) -> UpdateFeed? {
        let allowedHosts = Set(allowedDownloadHosts.map { $0.lowercased() })
        let currentSystem = [
            systemVersion.majorVersion,
            systemVersion.minorVersion,
            systemVersion.patchVersion,
        ]

        var groupedByVersion: [AppVersion: [(feed: UpdateFeed, minimumSystem: [Int])]] = [:]

        for feed in feeds {
            guard feed.schemaVersion == 1,
                  let version = feed.appVersion,
                  version.build > 0,
                  feed.resolvedChannel.map(channel.includes) == true,
                  isAllowedDownloadURL(feed.downloadURL, normalizedAllowedHosts: allowedHosts),
                  isLowercaseSHA256Hex(feed.sha256),
                  feed.size > 0,
                  let minimumSystem = parseSystemVersion(feed.minimumSystemVersion) else {
                continue
            }
            groupedByVersion[version, default: []].append((feed, minimumSystem))
        }

        var best: (version: AppVersion, feed: UpdateFeed)?
        for (version, candidates) in groupedByVersion {
            guard version > current else { continue }
            guard let highestMinimumSystem = candidates.map(\.minimumSystem).max(by: {
                compareVersionComponents($0, $1) == .orderedAscending
            }),
                  compareVersionComponents(highestMinimumSystem, currentSystem) != .orderedDescending else {
                continue
            }
            let hashes = Set(candidates.map(\.feed.sha256))
            let sizes = Set(candidates.map(\.feed.size))
            // Conflicting checksums or sizes for the same version cannot be trusted from any source.
            guard hashes.count == 1, sizes.count == 1, var chosen = candidates.first?.feed else { continue }
            var mergedURLs: [URL] = []
            for candidate in candidates {
                for url in candidate.feed.downloadURLs where !mergedURLs.contains(url) {
                    mergedURLs.append(url)
                }
            }
            if !mergedURLs.isEmpty {
                var preferredURLs: [URL] = []
                var otherURLs: [URL] = []
                for url in mergedURLs {
                    if let host = url.host?.lowercased(), preferredGitHubDownloadHosts.contains(host) {
                        preferredURLs.append(url)
                    } else {
                        otherURLs.append(url)
                    }
                }
                let orderedURLs = preferredURLs + otherURLs
                chosen.downloadURL = orderedURLs[0]
                chosen.fallbackDownloadURLs = Array(orderedURLs.dropFirst())
            }
            if let existing = best, existing.version >= version { continue }
            best = (version, chosen)
        }
        return best?.feed
    }

    public static func resolve(
        _ feeds: [UpdateFeed],
        pendingDigestVersions: [AppVersion],
        newerThan current: AppVersion,
        channel: UpdateChannel = .stable,
        systemVersion: OperatingSystemVersion,
        allowedDownloadHosts: Set<String>
    ) -> UpdateCheckOutcome {
        let selected = newest(
            feeds,
            newerThan: current,
            channel: channel,
            systemVersion: systemVersion,
            allowedDownloadHosts: allowedDownloadHosts
        )
        let highestPending = pendingDigestVersions
            .filter { $0.isEligibleUpdate(over: current, channel: channel) }
            .max()

        if let selected, let selectedVersion = selected.appVersion {
            let newerPending = highestPending.map { $0 > selectedVersion } ?? false
            return .available(selected, newerPendingDigest: newerPending)
        }
        if let highestPending {
            return .pendingDigest(highestPending)
        }
        return .upToDate
    }

    public static func evaluateCheck(
        staticFeed: UpdateSourceOutcome,
        githubReleases: UpdateSourceOutcome,
        newerThan current: AppVersion,
        channel: UpdateChannel,
        systemVersion: OperatingSystemVersion,
        allowedDownloadHosts: Set<String>
    ) -> UpdateCheckEvaluation {
        evaluateCheck(
            staticFeeds: [staticFeed],
            githubReleases: githubReleases,
            newerThan: current,
            channel: channel,
            systemVersion: systemVersion,
            allowedDownloadHosts: allowedDownloadHosts
        )
    }

    public static func evaluateCheck(
        staticFeeds: [UpdateSourceOutcome],
        githubReleases: UpdateSourceOutcome,
        newerThan current: AppVersion,
        channel: UpdateChannel,
        systemVersion: OperatingSystemVersion,
        allowedDownloadHosts: Set<String>
    ) -> UpdateCheckEvaluation {
        let normalizedAllowedHosts = Set(allowedDownloadHosts.map { $0.lowercased() })
        var allFeeds: [UpdateFeed] = []
        var allPendingDigestVersions: [AppVersion] = []
        var validStaticStableFeeds: [UpdateFeed] = []
        var firstStaticFailure: UpdateError?

        for staticFeed in staticFeeds {
            switch staticFeed {
            case .feeds(let parsed):
                // Static updates.json feeds serve Stable releases only; ignore non-stable or malformed entries.
                let stableFeeds = parsed.feeds.filter { feed in
                    feed.resolvedChannel == .stable
                        && isStructurallyValidFeed(feed, normalizedAllowedHosts: normalizedAllowedHosts)
                }
                validStaticStableFeeds.append(contentsOf: stableFeeds)
                allFeeds.append(contentsOf: stableFeeds)
            case .noData:
                break
            case .failed(let error):
                if firstStaticFailure == nil {
                    firstStaticFailure = error
                }
            }
        }

        if case .feeds(let parsed) = githubReleases {
            allFeeds.append(contentsOf: parsed.feeds)
            allPendingDigestVersions.append(contentsOf: parsed.pendingDigestVersions)
        }

        let resolved = resolve(
            allFeeds,
            pendingDigestVersions: allPendingDigestVersions,
            newerThan: current,
            channel: channel,
            systemVersion: systemVersion,
            allowedDownloadHosts: allowedDownloadHosts
        )

        if !validStaticStableFeeds.isEmpty {
            switch githubReleases {
            case .failed(let error):
                if channel == .stable {
                    return .checked(resolved)
                }
                if case .available = resolved {
                    return .checked(resolved)
                }
                return .failed(error)
            case .feeds, .noData:
                return .checked(resolved)
            }
        }

        if let staticFailure = firstStaticFailure {
            switch githubReleases {
            case .failed, .noData:
                return .failed(staticFailure)
            case .feeds(let parsed):
                if !parsed.feeds.isEmpty || parsed.hasPendingDigestCandidate(newerThan: current, channel: channel) {
                    return .checked(resolved)
                }
                return .failed(staticFailure)
            }
        }

        switch githubReleases {
        case .failed(let error):
            return .failed(error)
        case .feeds, .noData:
            return .checked(resolved)
        }
    }

    public static func isAllowedDownloadURL(_ url: URL, allowedDownloadHosts: Set<String>) -> Bool {
        let normalized = Set(allowedDownloadHosts.map { $0.lowercased() })
        return isAllowedDownloadURL(url, normalizedAllowedHosts: normalized)
    }

    static func isAllowedDownloadURL(_ url: URL, normalizedAllowedHosts: Set<String>) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              normalizedAllowedHosts.contains(host) else {
            return false
        }
        return true
    }

    public static func isLowercaseSHA256Hex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }

    public static func isStructurallyValidFeed(
        _ feed: UpdateFeed,
        allowedDownloadHosts: Set<String>
    ) -> Bool {
        let normalized = Set(allowedDownloadHosts.map { $0.lowercased() })
        return isStructurallyValidFeed(feed, normalizedAllowedHosts: normalized)
    }

    static func isStructurallyValidFeed(
        _ feed: UpdateFeed,
        normalizedAllowedHosts: Set<String>
    ) -> Bool {
        guard feed.schemaVersion == 1,
              let version = feed.appVersion,
              version.build > 0 else {
            return false
        }
        return isAllowedDownloadURL(feed.downloadURL, normalizedAllowedHosts: normalizedAllowedHosts)
            && isLowercaseSHA256Hex(feed.sha256)
            && feed.size > 0
            && parseSystemVersion(feed.minimumSystemVersion) != nil
    }

    private static func parseSystemVersion(_ raw: String) -> [Int]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        var components: [Int] = []
        components.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty,
                  part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(part) else {
                return nil
            }
            components.append(number)
        }
        return components
    }

    private static func compareVersionComponents(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left < right { return .orderedAscending }
            if left > right { return .orderedDescending }
        }
        return .orderedSame
    }
}

public enum UpdateFeedRequest {
    public static func cachePolicy(isManual: Bool) -> URLRequest.CachePolicy {
        isManual ? .reloadIgnoringLocalAndRemoteCacheData : .reloadIgnoringLocalCacheData
    }

    public static func makeSessionConfiguration(
        isManual: Bool,
        timeoutInterval: TimeInterval = 10
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = cachePolicy(isManual: isManual)
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = timeoutInterval
        configuration.timeoutIntervalForResource = timeoutInterval
        configuration.waitsForConnectivity = false
        return configuration
    }

    public static func makeRequest(
        url: URL,
        kind: UpdateSourceKind,
        userAgent: String,
        timeoutInterval: TimeInterval = 10,
        isManual: Bool
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = cachePolicy(isManual: isManual)
        request.timeoutInterval = timeoutInterval
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        switch kind {
        case .staticFeed:
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        case .githubReleases:
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }

        if isManual {
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        }

        return request
    }
}

public struct GitHubRelease: Decodable, Sendable, Equatable {
    public struct Asset: Decodable, Sendable, Equatable {
        public let name: String
        public let browserDownloadURL: String
        public let size: Int64?
        public let digest: String?

        public init(
            name: String,
            browserDownloadURL: String,
            size: Int64?,
            digest: String?
        ) {
            self.name = name
            self.browserDownloadURL = browserDownloadURL
            self.size = size
            self.digest = digest
        }

        private enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
            case digest
        }
    }

    public let body: String?
    public let publishedAt: String?
    public let draft: Bool
    public let prerelease: Bool
    public let assets: [Asset]

    public init(
        body: String? = nil,
        publishedAt: String? = nil,
        draft: Bool = false,
        prerelease: Bool = false,
        assets: [Asset]
    ) {
        self.body = body
        self.publishedAt = publishedAt
        self.draft = draft
        self.prerelease = prerelease
        self.assets = assets
    }

    private enum CodingKeys: String, CodingKey {
        case body
        case publishedAt = "published_at"
        case draft
        case prerelease
        case assets
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        body = try container.decodeIfPresent(String.self, forKey: .body)
        publishedAt = try container.decodeIfPresent(String.self, forKey: .publishedAt)
        draft = try container.decodeIfPresent(Bool.self, forKey: .draft) ?? false
        prerelease = try container.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
        assets = try container.decodeIfPresent([Asset].self, forKey: .assets) ?? []
    }
}

public struct GitHubReleasesParseResult: Sendable, Equatable {
    public let feeds: [UpdateFeed]
    public let pendingDigestVersions: [AppVersion]

    public init(feeds: [UpdateFeed], pendingDigestVersions: [AppVersion] = []) {
        self.feeds = feeds
        self.pendingDigestVersions = pendingDigestVersions
    }

    public func hasPendingDigestCandidate(
        newerThan currentVersion: AppVersion,
        channel: UpdateChannel = .stable
    ) -> Bool {
        let highestValidVersion = feeds
            .filter { $0.resolvedChannel.map(channel.includes) == true }
            .compactMap(\.appVersion)
            .max()
        return pendingDigestVersions.contains { candidate in
            guard candidate.isEligibleUpdate(over: currentVersion, channel: channel) else {
                return false
            }
            if let highestValidVersion, candidate <= highestValidVersion {
                return false
            }
            return true
        }
    }
}

public enum GitHubReleasesFeedParser {
    public static func parse(
        data: Data,
        configuration: UpdateConfiguration,
        channel: UpdateChannel = .stable
    ) throws -> GitHubReleasesParseResult {
        try parse(
            data: data,
            assetPrefix: configuration.assetPrefix,
            defaultMinimumSystemVersion: configuration.defaultMinimumSystemVersion,
            allowedDownloadHosts: configuration.allowedDownloadHosts,
            channel: channel
        )
    }

    public static func parse(
        releases: [GitHubRelease],
        configuration: UpdateConfiguration,
        channel: UpdateChannel = .stable
    ) -> GitHubReleasesParseResult {
        parse(
            releases: releases,
            assetPrefix: configuration.assetPrefix,
            defaultMinimumSystemVersion: configuration.defaultMinimumSystemVersion,
            allowedDownloadHosts: configuration.allowedDownloadHosts,
            channel: channel
        )
    }

    public static func parse(
        data: Data,
        assetPrefix: String,
        defaultMinimumSystemVersion: String = "15.0",
        allowedDownloadHosts: Set<String>,
        channel: UpdateChannel = .stable
    ) throws -> GitHubReleasesParseResult {
        let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        return parse(
            releases: releases,
            assetPrefix: assetPrefix,
            defaultMinimumSystemVersion: defaultMinimumSystemVersion,
            allowedDownloadHosts: allowedDownloadHosts,
            channel: channel
        )
    }

    public static func parse(
        releases: [GitHubRelease],
        assetPrefix: String,
        defaultMinimumSystemVersion: String = "15.0",
        allowedDownloadHosts: Set<String>,
        channel: UpdateChannel = .stable
    ) -> GitHubReleasesParseResult {
        let normalizedAllowedHosts = Set(allowedDownloadHosts.map { $0.lowercased() })
        var feeds: [UpdateFeed] = []
        var pendingDigestVersions: [AppVersion] = []

        for release in releases {
            guard !release.draft else { continue }

            var releasePendingVersions: [AppVersion] = []
            var releaseValidVersions: Set<AppVersion> = []

            for asset in release.assets {
                guard let parsed = parseAssetName(asset.name, assetPrefix: assetPrefix),
                      parsed.appVersion.build > 0,
                      let releaseChannel = AppVersion.releaseChannel(
                          for: parsed.appVersion,
                          isGitHubPrerelease: release.prerelease
                      ),
                      channel.includes(releaseChannel),
                      let downloadURL = URL(string: asset.browserDownloadURL),
                      UpdateFeedSelection.isAllowedDownloadURL(
                          downloadURL,
                          normalizedAllowedHosts: normalizedAllowedHosts
                      ),
                      let size = asset.size,
                      size > 0 else {
                    continue
                }

                switch parseDigest(asset.digest) {
                case .valid(let sha256):
                    feeds.append(
                        UpdateFeed(
                            schemaVersion: 1,
                            version: parsed.version,
                            build: parsed.build,
                            minimumSystemVersion: defaultMinimumSystemVersion,
                            downloadURL: downloadURL,
                            sha256: sha256,
                            size: size,
                            notes: release.body ?? "",
                            publishedAt: release.publishedAt,
                            channel: releaseChannel
                        )
                    )
                    releaseValidVersions.insert(parsed.appVersion)
                case .missing:
                    releasePendingVersions.append(parsed.appVersion)
                case .invalid:
                    continue
                }
            }

            for pendingVersion in releasePendingVersions where !releaseValidVersions.contains(pendingVersion) {
                pendingDigestVersions.append(pendingVersion)
            }
        }

        return GitHubReleasesParseResult(
            feeds: feeds,
            pendingDigestVersions: pendingDigestVersions
        )
    }

    public static func parseAssetName(
        _ name: String,
        assetPrefix: String
    ) -> (version: String, build: String, appVersion: AppVersion)? {
        let trimmedPrefix = assetPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrefix.isEmpty else { return nil }
        let prefix = trimmedPrefix.hasSuffix("-") ? trimmedPrefix : "\(trimmedPrefix)-"
        let suffix = ".dmg"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        guard start < end else { return nil }
        let stem = name[start..<end]
        guard let dashIndex = stem.lastIndex(of: "-") else { return nil }
        let versionPart = String(stem[..<dashIndex])
        let buildPart = String(stem[stem.index(after: dashIndex)...])
        guard let appVersion = AppVersion(version: versionPart, build: buildPart) else { return nil }
        return (versionPart, buildPart, appVersion)
    }

    private enum DigestStatus {
        case valid(String)
        case missing
        case invalid
    }

    private static func parseDigest(_ rawDigest: String?) -> DigestStatus {
        guard let rawDigest else { return .missing }
        let trimmed = rawDigest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .missing }

        let prefix = "sha256:"
        guard trimmed.count >= prefix.count,
              trimmed.prefix(prefix.count).lowercased() == prefix else {
            return .invalid
        }
        let hex = String(trimmed.dropFirst(prefix.count)).lowercased()
        guard !hex.isEmpty else { return .missing }
        guard UpdateFeedSelection.isLowercaseSHA256Hex(hex) else { return .invalid }
        return .valid(hex)
    }
}
