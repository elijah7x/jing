import Foundation

public enum ReleaseNoteCategory: String, CaseIterable, Identifiable, Sendable, Hashable {
    case newFeatures
    case refinements
    case bugFixes

    public var id: String { rawValue }
}

public struct ReleaseNotesDigest: Equatable, Hashable, Sendable {
    public struct Section: Equatable, Hashable, Identifiable, Sendable {
        public let category: ReleaseNoteCategory
        public let bullets: [String]

        public var id: ReleaseNoteCategory { category }

        public init(category: ReleaseNoteCategory, bullets: [String]) {
            self.category = category
            self.bullets = bullets
        }
    }

    public struct ChangelogEntry: Equatable, Hashable, Sendable {
        public let versionText: String
        public let version: AppVersion
        public let body: String

        public init(versionText: String, version: AppVersion, body: String) {
            self.versionText = versionText
            self.version = version
            self.body = body
        }
    }

    public let sections: [Section]
    public let hasUnparsedContent: Bool

    public init(sections: [Section], hasUnparsedContent: Bool = false) {
        self.sections = sections
        self.hasUnparsedContent = hasUnparsedContent
    }

    public var isEmpty: Bool {
        totalBulletCount == 0
    }

    /// True when the notes parsed into at least one recognized category without dropping
    /// unrecognized sections or prose outside excluded metadata sections (such as Thanks).
    public var isStructuredOnly: Bool {
        !isEmpty && !hasUnparsedContent
    }

    public var totalBulletCount: Int {
        sections.reduce(0) { $0 + $1.bullets.count }
    }

    public func section(for category: ReleaseNoteCategory) -> Section? {
        sections.first { $0.category == category }
    }

    public func bullets(for category: ReleaseNoteCategory) -> [String] {
        section(for: category)?.bullets ?? []
    }

    public func count(for category: ReleaseNoteCategory) -> Int {
        bullets(for: category).count
    }

    public static func hasChineseSection(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let split = splitLanguageSections(trimmed)
        return hasMeaningfulContent(in: split.chineseLines)
    }

    public static func selectedNotes(_ raw: String?, languageCode: String) -> String? {
        guard let raw else { return nil }
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else { return nil }

        let split = splitLanguageSections(trimmedRaw)
        guard split.hasLanguageSection else {
            return trimmedRaw
        }

        if languageCode.lowercased().hasPrefix("zh"),
           hasMeaningfulContent(in: split.chineseLines) {
            let chinese = split.chineseLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !chinese.isEmpty {
                return chinese
            }
        }

        let english = split.englishLines
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !english.isEmpty {
            return english
        }

        return trimmedRaw
    }

    public static func parse(_ notes: String?) -> ReleaseNotesDigest {
        guard let notes else { return ReleaseNotesDigest(sections: []) }
        let lines = splitLines(notes)

        var buckets: [ReleaseNoteCategory: [String]] = [:]
        var seenByCategory: [ReleaseNoteCategory: Set<String>] = [:]
        var currentCategory: ReleaseNoteCategory?
        var inExcludedSection = false
        var hasUnparsedContent = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if isHorizontalRule(trimmed) { continue }

            if let bulletRaw = extractBulletText(from: trimmed) {
                if inExcludedSection { continue }
                let cleaned = cleanBulletText(bulletRaw)
                guard !cleaned.isEmpty else { continue }
                guard let category = currentCategory else {
                    hasUnparsedContent = true
                    continue
                }

                let dedupKey = cleaned.lowercased()
                if seenByCategory[category, default: []].insert(dedupKey).inserted {
                    buckets[category, default: []].append(cleaned)
                }
                continue
            }

            switch classifyHeadingLine(trimmed) {
            case .category(let category):
                inExcludedSection = false
                currentCategory = category
            case .excludedHeading:
                inExcludedSection = true
                currentCategory = nil
            case .ignorableMetadataHeading:
                inExcludedSection = false
                currentCategory = nil
            case .otherHeading:
                inExcludedSection = false
                currentCategory = nil
                hasUnparsedContent = true
            case .notAHeading:
                if !inExcludedSection {
                    hasUnparsedContent = true
                }
            }
        }

        let orderedSections = ReleaseNoteCategory.allCases.compactMap { category -> Section? in
            guard let bullets = buckets[category], !bullets.isEmpty else { return nil }
            return Section(category: category, bullets: bullets)
        }
        return ReleaseNotesDigest(sections: orderedSections, hasUnparsedContent: hasUnparsedContent)
    }

    public static func parseChangelog(_ markdown: String) -> [ChangelogEntry] {
        let lines = splitLines(markdown)
        var entries: [ChangelogEntry] = []

        var activeVersionText: String?
        var activeVersion: AppVersion?
        var activeLines: [String] = []

        func flushActiveEntry() {
            defer {
                activeVersionText = nil
                activeVersion = nil
                activeLines.removeAll(keepingCapacity: true)
            }
            guard let versionText = activeVersionText,
                  let version = activeVersion else {
                return
            }
            let body = activeLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            entries.append(ChangelogEntry(versionText: versionText, version: version, body: body))
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let token = parseChangelogBracketToken(from: trimmed) {
                flushActiveEntry()

                if token.caseInsensitiveCompare("Unreleased") == .orderedSame {
                    continue
                }
                guard let parsedVersion = AppVersion(string: token) else {
                    continue
                }
                activeVersionText = token
                activeVersion = parsedVersion
                continue
            }

            if activeVersion != nil {
                activeLines.append(line)
            }
        }

        flushActiveEntry()
        return entries
    }

    public static func entry(forVersionText versionText: String, in markdown: String) -> ChangelogEntry? {
        let normalizedQuery = normalizeVersionText(versionText)
        guard !normalizedQuery.isEmpty else { return nil }

        let entries = parseChangelog(markdown)
        let lowercasedQuery = normalizedQuery.lowercased()

        if let exactMatch = entries.first(where: {
            normalizeVersionText($0.versionText).lowercased() == lowercasedQuery
        }) {
            return exactMatch
        }

        guard let queryVersion = AppVersion(string: normalizedQuery) else {
            return nil
        }

        return entries.first { versionsMatchIgnoringBuild($0.version, queryVersion) }
    }

    /// Returns true when a persisted notice version (such as `"0.2.0 (10)"` or `"0.2.0"`)
    /// matches the currently installed app version.
    ///
    /// When `installed` is available and `noticeVersion` includes a numeric build suffix in parentheses,
    /// both version and build must match. Otherwise normalized marketing + prerelease versions are compared.
    public static func matchesInstalledVersion(
        _ noticeVersion: String,
        installed: AppVersion?,
        fallbackVersionText: String = ""
    ) -> Bool {
        let trimmed = noticeVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let parsedNotice = parseNoticeVersionComponents(trimmed)
        let normalizedNotice = normalizeVersionText(parsedNotice.versionText)
        guard !normalizedNotice.isEmpty else { return false }

        if let installed {
            if let noticeBuild = parsedNotice.build,
               let fullNotice = AppVersion(version: normalizedNotice, build: noticeBuild) {
                return fullNotice == installed
            }
            if let noticeWithoutBuild = AppVersion(string: normalizedNotice) {
                return versionsMatchIgnoringBuild(noticeWithoutBuild, installed)
            }
            return normalizedNotice.lowercased() == installed.releaseVersionString.lowercased()
        }

        let normalizedFallback = normalizeVersionText(fallbackVersionText)
        guard !normalizedFallback.isEmpty else { return false }

        if normalizedNotice.lowercased() == normalizedFallback.lowercased() {
            return true
        }
        if let lhs = AppVersion(string: normalizedNotice),
           let rhs = AppVersion(string: normalizedFallback) {
            return versionsMatchIgnoringBuild(lhs, rhs)
        }
        return false
    }

    public static func resolvedNotes(
        remoteNotes: String?,
        bundledChangelog: String?,
        versionText: String,
        languageCode: String
    ) -> String? {
        let trimmedRemote = remoteNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRemote = trimmedRemote?.isEmpty == false
        let prefersChinese = languageCode.lowercased().hasPrefix("zh")

        if hasRemote && (!prefersChinese || hasChineseSection(remoteNotes)) {
            return selectedNotes(remoteNotes, languageCode: languageCode)
        }

        if let bundledChangelog,
           let bundledEntry = entry(forVersionText: versionText, in: bundledChangelog),
           !hasRemote || hasChineseSection(bundledEntry.body) {
            return selectedNotes(bundledEntry.body, languageCode: languageCode)
        }

        return selectedNotes(remoteNotes, languageCode: languageCode)
    }

    // MARK: - Language Section Scanning

    private enum LanguageSectionMarker {
        case english
        case chinese
        case thanks
    }

    private struct LanguageSplit {
        var hasLanguageSection = false
        var englishLines: [String] = []
        var chineseLines: [String] = []
    }

    private static func splitLanguageSections(_ text: String) -> LanguageSplit {
        var result = LanguageSplit()
        var activeSection: LanguageSectionMarker?

        for line in splitLines(text) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let marker = languageSectionMarker(from: trimmed) {
                switch marker {
                case .english:
                    result.hasLanguageSection = true
                    activeSection = .english
                case .chinese:
                    result.hasLanguageSection = true
                    activeSection = .chinese
                case .thanks:
                    activeSection = nil
                }
                continue
            }

            switch activeSection {
            case .english:
                result.englishLines.append(line)
            case .chinese:
                result.chineseLines.append(line)
            case .thanks, nil:
                break
            }
        }

        return result
    }

    private static func languageSectionMarker(from trimmedLine: String) -> LanguageSectionMarker? {
        guard let heading = parseMarkdownHeading(trimmedLine),
              heading.level == 2 || heading.level == 3 else {
            return nil
        }
        let cleaned = normalizeHeadingLabel(heading.title)
        if cleaned == "english" {
            return .english
        }
        if cleaned == "简体中文" {
            return .chinese
        }
        if isExcludedHeadingLabel(cleaned) {
            return .thanks
        }
        return nil
    }

    private static func hasMeaningfulContent(in lines: [String]) -> Bool {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if isHorizontalRule(trimmed) { continue }
            if case .category = classifyHeadingLine(trimmed) {
                continue
            }
            return true
        }
        return false
    }

    // MARK: - Heading & Category Classification

    private enum HeadingClassification {
        case category(ReleaseNoteCategory)
        case excludedHeading
        case ignorableMetadataHeading
        case otherHeading
        case notAHeading
    }

    private static let categoryLookup: [String: ReleaseNoteCategory] = [
        "new features": .newFeatures,
        "new": .newFeatures,
        "added": .newFeatures,
        "新功能": .newFeatures,
        "新增": .newFeatures,

        "refinements": .refinements,
        "improvements": .refinements,
        "changed": .refinements,
        "removed": .refinements,
        "优化改进": .refinements,
        "优化": .refinements,
        "变更": .refinements,
        "移除": .refinements,

        "bug fixes": .bugFixes,
        "fixes": .bugFixes,
        "bugs": .bugFixes,
        "fixed": .bugFixes,
        "问题修复": .bugFixes,
        "修复": .bugFixes,
    ]

    private static func classifyHeadingLine(_ trimmedLine: String) -> HeadingClassification {
        if let heading = parseMarkdownHeading(trimmedLine) {
            let normalized = normalizeHeadingLabel(heading.title)
            if let category = categoryLookup[normalized] {
                return .category(category)
            }
            if isExcludedHeadingLabel(normalized) {
                return .excludedHeading
            }
            if isIgnorableMetadataHeading(normalized) {
                return .ignorableMetadataHeading
            }
            return .otherHeading
        }

        if let boldInner = extractStandaloneBoldHeading(trimmedLine) {
            let normalized = normalizeHeadingLabel(boldInner)
            if let category = categoryLookup[normalized] {
                return .category(category)
            }
            if isExcludedHeadingLabel(normalized) {
                return .excludedHeading
            }
            return .otherHeading
        }

        let normalizedBare = normalizeHeadingLabel(trimmedLine)
        if let category = categoryLookup[normalizedBare] {
            return .category(category)
        }
        if isExcludedHeadingLabel(normalizedBare) {
            return .excludedHeading
        }

        return .notAHeading
    }

    private static func isIgnorableMetadataHeading(_ normalized: String) -> Bool {
        if normalized == "english" || normalized == "简体中文" {
            return true
        }
        return isReleaseTitleHeading(normalized)
    }

    /// Recognizes generic release-title headings without hardcoding application names:
    /// - Keep a Changelog bracketed headings such as `[0.6.0] - 2026-12-07` or `[0.1.0-beta.1]`
    /// - Release title headings whose trailing token is a valid multi-component version
    ///   (optionally followed by a parenthesized build number or ISO date suffix),
    ///   such as `Token Taken 0.6.0`, `Markode 0.1.0-beta.1`, or `v1.2.0`.
    private static func isReleaseTitleHeading(_ normalized: String) -> Bool {
        if let bracketToken = extractBracketVersionToken(from: normalized) {
            return isReleaseVersionToken(bracketToken)
        }

        let strippedBuild = parseNoticeVersionComponents(normalized).versionText
        if hasTrailingReleaseVersionToken(strippedBuild) {
            return true
        }

        if let withoutDate = stripTrailingDateSuffix(strippedBuild),
           hasTrailingReleaseVersionToken(withoutDate) {
            return true
        }

        return false
    }

    private static func extractBracketVersionToken(from title: String) -> String? {
        guard title.hasPrefix("["),
              let closeBracket = title.firstIndex(of: "]") else {
            return nil
        }
        let tokenStart = title.index(after: title.startIndex)
        let token = title[tokenStart..<closeBracket].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        let remainder = title[title.index(after: closeBracket)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if remainder.isEmpty
            || remainder.hasPrefix("-")
            || remainder.hasPrefix("–")
            || remainder.hasPrefix("—")
            || remainder.hasPrefix("(") {
            return token
        }
        return nil
    }

    private static func hasTrailingReleaseVersionToken(_ text: String) -> Bool {
        let tokens = text.split(whereSeparator: { $0.isWhitespace })
        guard let last = tokens.last else { return false }
        return isReleaseVersionToken(String(last))
    }

    private static func isReleaseVersionToken(_ token: String) -> Bool {
        guard let parsed = AppVersion(string: token) else { return false }
        // Require at least major.minor so headings like "Phase 2" or "Q4 2026" are not misclassified.
        return parsed.marketing.count >= 2
    }

    private static func stripTrailingDateSuffix(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle parenthesized ISO date: "... (2026-12-07)"
        if trimmed.hasSuffix(")"), let openParen = trimmed.lastIndex(of: "(") {
            let inside = trimmed[trimmed.index(after: openParen)..<trimmed.index(before: trimmed.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isISODate(inside) {
                return trimmed[..<openParen].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Handle dash-separated ISO date: "... - 2026-12-07"
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace })
        if tokens.count >= 3,
           let last = tokens.last,
           isISODate(String(last)) {
            let separator = tokens[tokens.count - 2]
            if separator == "-" || separator == "–" || separator == "—" {
                return tokens.dropLast(2).joined(separator: " ")
            }
        }

        return nil
    }

    private static func isISODate(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2 else {
            return false
        }
        return parts.allSatisfy { part in
            part.utf8.allSatisfy { (48...57).contains($0) }
        }
    }

    private static func isExcludedHeadingLabel(_ normalized: String) -> Bool {
        normalized == "thanks"
            || normalized == "鸣谢"
            || normalized == "thanks / 鸣谢"
            || normalized == "thanks/鸣谢"
    }

    private static func normalizeHeadingLabel(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = stripTrailingColon(text)
        if let unwrapped = unwrapOuterBold(text) {
            text = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
            text = stripTrailingColon(text)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func extractStandaloneBoldHeading(_ trimmedLine: String) -> String? {
        let withoutColon = stripTrailingColon(trimmedLine)
        return unwrapOuterBold(withoutColon)
    }

    private static func unwrapOuterBold(_ text: String) -> String? {
        guard text.count >= 5, text.hasPrefix("**"), text.hasSuffix("**") else {
            return nil
        }
        let innerStart = text.index(text.startIndex, offsetBy: 2)
        let innerEnd = text.index(text.endIndex, offsetBy: -2)
        let inner = text[innerStart..<innerEnd]
        guard !inner.contains("**") else { return nil }
        return String(inner)
    }

    private static func stripTrailingColon(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasSuffix(":") || result.hasSuffix("：") {
            result.removeLast()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    private static func parseMarkdownHeading(_ trimmedLine: String) -> (level: Int, title: String)? {
        var level = 0
        var cursor = trimmedLine.startIndex
        while cursor < trimmedLine.endIndex, trimmedLine[cursor] == "#" {
            level += 1
            cursor = trimmedLine.index(after: cursor)
        }
        guard (1...6).contains(level),
              cursor < trimmedLine.endIndex,
              trimmedLine[cursor] == " " || trimmedLine[cursor] == "\t" else {
            return nil
        }

        var title = trimmedLine[cursor...].trimmingCharacters(in: .whitespacesAndNewlines)
        while title.hasSuffix("#") {
            let withoutHash = title.dropLast()
            if withoutHash.isEmpty
                || withoutHash.last == " "
                || withoutHash.last == "\t"
                || withoutHash.last == "#" {
                title = String(withoutHash).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        return (level, title)
    }

    private static func isHorizontalRule(_ trimmedLine: String) -> Bool {
        let compact = trimmedLine.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first else { return false }
        guard first == "-" || first == "*" || first == "_" else { return false }
        return compact.allSatisfy { $0 == first }
    }

    // MARK: - Bullet Extraction & Markdown Cleaning

    private static let bulletMarkers: Set<Character> = ["-", "–", "—", "−", "*", "•"]

    private static func extractBulletText(from trimmedLine: String) -> String? {
        guard let first = trimmedLine.first, bulletMarkers.contains(first) else {
            return nil
        }
        let afterMarker = trimmedLine.dropFirst()
        if afterMarker.isEmpty {
            return ""
        }
        guard let next = afterMarker.first, next == " " || next == "\t" else {
            return nil
        }
        return String(afterMarker).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanBulletText(_ text: String) -> String {
        let withoutLinks = stripMarkdownLinks(text)
        let withoutBold = stripBoldMarkers(withoutLinks)
        let withoutCode = stripInlineCodeSpans(withoutBold)
        return withoutCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripMarkdownLinks(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        var index = input.startIndex

        while index < input.endIndex {
            if input[index] == "[" {
                let labelStart = input.index(after: index)
                if let closeBracket = findClosingBracket(in: input, from: labelStart) {
                    let afterBracket = input.index(after: closeBracket)
                    if afterBracket < input.endIndex, input[afterBracket] == "(" {
                        let urlStart = input.index(after: afterBracket)
                        if let closeParen = findClosingParen(in: input, from: urlStart) {
                            output.append(contentsOf: input[labelStart..<closeBracket])
                            index = input.index(after: closeParen)
                            continue
                        }
                    }
                }
            }
            output.append(input[index])
            index = input.index(after: index)
        }

        return output
    }

    private static func findClosingBracket(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var cursor = start
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == "[" {
                depth += 1
            } else if ch == "]" {
                if depth == 0 {
                    return cursor
                }
                depth -= 1
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func findClosingParen(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var cursor = start
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                if depth == 0 {
                    return cursor
                }
                depth -= 1
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func stripBoldMarkers(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        var index = input.startIndex

        while index < input.endIndex {
            let next = input.index(after: index)
            if input[index] == "*", next < input.endIndex, input[next] == "*" {
                let contentStart = input.index(after: next)
                if let closeRange = input.range(of: "**", range: contentStart..<input.endIndex) {
                    output.append(contentsOf: input[contentStart..<closeRange.lowerBound])
                    index = closeRange.upperBound
                    continue
                }
            }
            output.append(input[index])
            index = next
        }

        return output
    }

    private static func stripInlineCodeSpans(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        var index = input.startIndex

        while index < input.endIndex {
            if input[index] == "`" {
                var tickEnd = index
                while tickEnd < input.endIndex, input[tickEnd] == "`" {
                    tickEnd = input.index(after: tickEnd)
                }
                let delimiter = String(input[index..<tickEnd])
                if let closeRange = input.range(of: delimiter, range: tickEnd..<input.endIndex) {
                    output.append(contentsOf: input[tickEnd..<closeRange.lowerBound])
                    index = closeRange.upperBound
                    continue
                }
                output.append(delimiter)
                index = tickEnd
                continue
            }
            output.append(input[index])
            index = input.index(after: index)
        }

        return output
    }

    // MARK: - Changelog & Version Normalization

    private static func parseChangelogBracketToken(from trimmedLine: String) -> String? {
        guard let heading = parseMarkdownHeading(trimmedLine), heading.level == 2 else {
            return nil
        }
        return extractBracketVersionToken(from: heading.title)
    }

    private static func parseNoticeVersionComponents(_ raw: String) -> (versionText: String, build: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let openParen = trimmed.lastIndex(of: "("),
              trimmed.hasSuffix(")") else {
            return (trimmed, nil)
        }
        let inside = trimmed[trimmed.index(after: openParen)..<trimmed.index(before: trimmed.endIndex)]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !inside.isEmpty, inside.utf8.allSatisfy({ (48...57).contains($0) }) {
            let prefix = trimmed[..<openParen].trimmingCharacters(in: .whitespacesAndNewlines)
            return (prefix, inside)
        }
        return (trimmed, nil)
    }

    private static func normalizeVersionText(_ raw: String) -> String {
        var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }

        if let openParen = normalized.lastIndex(of: "("),
           normalized.hasSuffix(")") {
            let inside = normalized[normalized.index(after: openParen)..<normalized.index(before: normalized.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inside.isEmpty, inside.utf8.allSatisfy({ (48...57).contains($0) }) {
                normalized = normalized[..<openParen].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if let first = normalized.first,
           (first == "v" || first == "V") {
            let rest = normalized.dropFirst()
            if let second = rest.first,
               let ascii = second.asciiValue,
               (48...57).contains(ascii) {
                normalized = String(rest)
            }
        }

        return normalized
    }

    private static func versionsMatchIgnoringBuild(_ lhs: AppVersion, _ rhs: AppVersion) -> Bool {
        lhs.normalizedMarketing == rhs.normalizedMarketing
            && lhs.prerelease == rhs.prerelease
    }

    private static func splitLines(_ text: String) -> [String] {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }
}
