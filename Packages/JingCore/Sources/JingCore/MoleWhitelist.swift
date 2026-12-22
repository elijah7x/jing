import Foundation

/// Reads and updates Mole's shared clean whitelist (`<home>/.config/mole/whitelist`),
/// aligned with `Vendor/Mole/lib/core/base.sh` (`load_mole_whitelist` / `DEFAULT_WHITELIST_PATTERNS`),
/// `Vendor/Mole/lib/core/app_protection.sh` (`is_path_whitelisted`), and
/// `Vendor/Mole/lib/manage/whitelist.sh`.
public enum MoleWhitelist: Sendable {
    public enum WhitelistError: Error, LocalizedError, Equatable, Sendable {
        case invalidPath(String)

        public var errorDescription: String? {
            switch self {
            case .invalidPath(let path):
                return String(localized: "路径无法写入共享保护清单：\(path)")
            }
        }
    }

    public struct Rules: Sendable, Equatable {
        public static let empty = Rules(userExactPaths: [], exactPaths: [], globPatterns: [])
        /// Fail-closed ruleset returned when an existing whitelist file cannot be read or is a broken symlink.
        public static let failClosed = Rules(userExactPaths: [], exactPaths: [], globPatterns: [], protectsEverything: true)

        /// Exact literal paths explicitly present in the user's `~/.config/mole/whitelist` file.
        public let userExactPaths: Set<String>
        /// Glob patterns explicitly present in the user's `~/.config/mole/whitelist` file.
        public let userGlobPatterns: [String]
        /// Effective exact literal paths (including upstream defaults/safety patterns).
        public let exactPaths: Set<String>
        /// Effective glob patterns (including upstream defaults/safety patterns).
        public let globPatterns: [String]
        /// True when the whitelist file exists (or is a broken symlink) but cannot be read safely.
        public let protectsEverything: Bool
        private let foldedPaths: Set<String>
        private let preparedPatterns: [PreparedPattern]

        private enum PreparedPattern: Sendable, Equatable {
            case prefix(String)
            case segments([String])
        }

        public init(
            userExactPaths: Set<String>,
            userGlobPatterns: [String] = [],
            exactPaths: Set<String>,
            globPatterns: [String],
            protectsEverything: Bool = false
        ) {
            self.userExactPaths = userExactPaths
            self.userGlobPatterns = userGlobPatterns
            self.exactPaths = exactPaths
            self.globPatterns = globPatterns
            self.protectsEverything = protectsEverything
            foldedPaths = Set(exactPaths.map(MoleWhitelist.asciiLowercased))
            preparedPatterns = globPatterns.compactMap { raw in
                let clean = MoleWhitelist.normalizeTargetPath(MoleWhitelist.unescapeSlashes(raw))
                guard !clean.isEmpty else { return nil }
                if clean.hasSuffix("*"), !clean.contains("\\"),
                   !clean.dropLast().contains(where: { $0 == "*" || $0 == "?" || $0 == "[" }) {
                    return .prefix(MoleWhitelist.asciiLowercased(String(clean.dropLast())))
                }
                return .segments(clean.split(separator: "/").map { part in
                    let value = MoleWhitelist.escapeUnclosedBrackets(String(part))
                    return MoleWhitelist.hasUnescapedBracket(value) ? value : MoleWhitelist.asciiLowercased(value)
                })
            }
        }

        public func protects(_ rawPath: String) -> Bool {
            let target = MoleWhitelist.normalizeTargetPath(rawPath)
            guard !target.isEmpty else { return false }
            if protectsEverything { return true }
            let foldedTarget = MoleWhitelist.asciiLowercased(target)

            for foldedExact in foldedPaths {
                if foldedTarget == foldedExact ||
                    foldedTarget.hasPrefix(foldedExact == "/" ? "/" : foldedExact + "/") ||
                    foldedExact.hasPrefix(foldedTarget == "/" ? "/" : foldedTarget + "/") {
                    return true
                }
            }

            let ancestor = foldedTarget == "/" ? "/" : foldedTarget + "/"
            var segments: [String]?
            for pattern in preparedPatterns {
                switch pattern {
                case .prefix(let prefix):
                    if foldedTarget.hasPrefix(prefix) || prefix.hasPrefix(ancestor) { return true }
                case .segments(let parts):
                    let targetParts = segments ?? target.split(separator: "/").map(String.init)
                    segments = targetParts
                    if targetParts.isEmpty || MoleWhitelist.segmentsOverlap(targetParts, parts) { return true }
                }
            }
            return false
        }
    }

    private static let sentinels: Set<String> = ["FINDER_METADATA", "DS_STORE"]

    private static let defaultHeaderLines: [String] = [
        "# Mole Whitelist - Protected paths won't be deleted",
        "# mole_whitelist_format=2",
        "# Saved selections replace optional defaults; built-in safety protections still apply.",
        "# Add one pattern per line to keep items safe."
    ]

    /// Upstream `SAFETY_WHITELIST_PATTERNS` from `Vendor/Mole/lib/core/base.sh` (unconditionally merged).
    public static let safetyEntries: [String] = [
        "~/Library/Caches/com.apple.FontRegistry*",
        "~/Library/Caches/com.apple.spotlight*",
        "~/Library/Caches/com.apple.Spotlight*",
        "~/Library/Caches/CloudKit*",
        "~/Library/Caches/kitty",
        "~/Library/Caches/pypoetry/virtualenvs*",
        "~/Library/Caches/org.R-project.R/R/renv/*",
        "~/Library/Caches/pnpm/dlx*",
        "~/Library/Caches/pdm/packages*",
        "~/Library/Caches/pdm/plugins*",
        "~/Library/Caches/llama.cpp",
        "~/Library/Caches/Buzz"
    ]

    /// Upstream `DEFAULT_WHITELIST_PATTERNS` from `Vendor/Mole/lib/core/base.sh`.
    public static let defaultEntries: [String] = [
        "~/Library/Caches/ms-playwright",
        "~/Library/Caches/camoufox*",
        "~/Library/Caches/Cypress*",
        "~/.gradle/caches/*",
        "~/.gradle/daemon/*",
        "~/.ollama/models/*",
        "~/Library/Caches/com.nssurge.surge-mac/*",
        "~/Library/Application Support/com.nssurge.surge-mac/*",
        "~/Library/Caches/org.R-project.R/R/renv/*",
        "~/Library/Caches/JetBrains*",
        "~/Library/Caches/com.jetbrains.toolbox*",
        "~/Library/Caches/tealdeer/tldr-pages",
        "~/Library/Caches/tlrc",
        "~/Library/Application Support/JetBrains*",
        "~/Library/Caches/com.apple.finder",
        "~/Library/Mobile Documents*",
        "FINDER_METADATA",
        "DS_STORE"
    ]

    public static var defaultHome: String {
        ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    }

    public static func fileURL(home: String = defaultHome) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appending(path: ".config", directoryHint: .isDirectory)
            .appending(path: "mole", directoryHint: .isDirectory)
            .appending(path: "whitelist", directoryHint: .notDirectory)
    }

    public static func loadExactPaths(home: String = defaultHome) -> Set<String> {
        loadRules(home: home).userExactPaths
    }

    public static func loadRules(home: String = defaultHome) -> Rules {
        let url = fileURL(home: home)
        let lines: [String]
        let hasUserFile: Bool
        var entryStat = stat()
        let entryExists = lstat(url.path, &entryStat) == 0
        let statErrno = entryExists ? 0 : errno
        if let data = try? Data(contentsOf: url),
           let text = String(data: data, encoding: .utf8) {
            lines = splitLines(text)
            hasUserFile = true
        } else if entryExists || statErrno != ENOENT {
            // Broken symlink, unreadable file, or unreadable parent directory: fail closed like upstream base.sh.
            return .failClosed
        } else {
            lines = defaultEntries
            hasUserFile = false
        }

        var userExactPaths = Set<String>()
        var userGlobPatterns: [String] = []
        var exactPaths = Set<String>()
        var globPatterns: [String] = []
        for line in lines {
            let migrated = migrateLegacyPattern(line)
            switch parseEntry(migrated, home: home) {
            case .exact(let path):
                exactPaths.insert(path)
                if hasUserFile {
                    userExactPaths.insert(path)
                }
            case .glob(let pattern):
                globPatterns.append(pattern)
                if hasUserFile && !userGlobPatterns.contains(pattern) {
                    userGlobPatterns.append(pattern)
                }
            case .ignored:
                break
            }
        }
        for line in safetyEntries {
            switch parseEntry(line, home: home) {
            case .exact(let path):
                exactPaths.insert(path)
            case .glob(let pattern):
                if !globPatterns.contains(pattern) {
                    globPatterns.append(pattern)
                }
            case .ignored:
                break
            }
        }
        return Rules(
            userExactPaths: userExactPaths,
            userGlobPatterns: userGlobPatterns,
            exactPaths: exactPaths,
            globPatterns: globPatterns
        )
    }

    public static func add(_ path: String, home: String = defaultHome) throws {
        let normalized = try validateLiteralInput(path, home: home)
        let target = try resolveLinkChain(fileURL(home: home))
        let existing = try readExistingLines(at: target)
        var lines = existing ?? seededDefaultLines()
        if lines.contains(where: { entryExactPath($0, home: home) == normalized }) {
            return
        }
        lines.append(formatForWrite(normalized, home: home))
        try atomicWrite(lines, to: target)
    }

    public static func remove(_ path: String, home: String = defaultHome) throws {
        let normalized = try validateLiteralInput(path, home: home)
        let target = try resolveLinkChain(fileURL(home: home))
        guard let existing = try readExistingLines(at: target) else { return }
        let filtered = existing.filter { entryExactPath(migrateLegacyPattern($0), home: home) != normalized }
        guard filtered.count != existing.count else { return }
        try atomicWrite(filtered, to: target)
    }

    public static func removeGlob(_ pattern: String, home: String = defaultHome) throws {
        guard case .glob(let targetGlob) = parseEntry(migrateLegacyPattern(pattern), home: home) else {
            throw WhitelistError.invalidPath(pattern)
        }
        let target = try resolveLinkChain(fileURL(home: home))
        guard let existing = try readExistingLines(at: target) else { return }
        let filtered = existing.filter { line in
            if case .glob(let existingGlob) = parseEntry(migrateLegacyPattern(line), home: home) {
                return existingGlob != targetGlob
            }
            return true
        }
        guard filtered.count != existing.count else { return }
        try atomicWrite(filtered, to: target)
    }

    public static func migrateLegacy(_ paths: [String], home: String = defaultHome) throws {
        guard !paths.isEmpty else { return }
        var validated: [String] = []
        for rawPath in paths {
            validated.append(try validateLiteralInput(rawPath, home: home))
        }
        let target = try resolveLinkChain(fileURL(home: home))
        let existing = try readExistingLines(at: target)
        var lines = existing ?? seededDefaultLines()
        var seen = Set(lines.compactMap { entryExactPath($0, home: home) })
        var changed = false
        for normalized in validated {
            guard seen.insert(normalized).inserted else { continue }
            lines.append(formatForWrite(normalized, home: home))
            changed = true
        }
        guard changed else { return }
        try atomicWrite(lines, to: target)
    }

    // MARK: - Normalization, Escaping & Glob Matching

    private enum ParsedEntry {
        case exact(String)
        case glob(String)
        case ignored
    }

    private static func seededDefaultLines() -> [String] {
        defaultHeaderLines + [""] + defaultEntries
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func migrateLegacyPattern(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "~/Library/Caches/ms-playwright*":
            return "~/Library/Caches/ms-playwright"
        case "~/Library/Developer/Xcode/iOS DeviceSupport":
            return "~/Library/Developer/Xcode/* DeviceSupport"
        default:
            return line
        }
    }

    private static func normalizeTargetPath(_ path: String) -> String {
        var result = path
        while result.contains("//") {
            result = result.replacingOccurrences(of: "//", with: "/")
        }
        let dataVolumePrefix = "/System/Volumes/Data/"
        if result.hasPrefix(dataVolumePrefix) {
            result = "/" + String(result.dropFirst(dataVolumePrefix.count))
        }
        result = stripTrailingSlashes(result)
        return result.hasPrefix("/") ? result : ""
    }

    private static func asciiLowercased(_ value: String) -> String {
        String(value.unicodeScalars.map { scalar in
            if scalar.value >= 65 && scalar.value <= 90 {
                return Character(UnicodeScalar(scalar.value + 32)!)
            }
            return Character(scalar)
        })
    }

    private static func expandHome(_ trimmed: String, home: String) -> String {
        let cleanHome = stripTrailingSlashes(home)
        guard !cleanHome.isEmpty else { return trimmed }
        let prefix = cleanHome == "/" ? "" : cleanHome
        var expanded = trimmed
        if expanded == "~" {
            expanded = cleanHome
        } else if expanded.hasPrefix("~/") {
            expanded = prefix + String(expanded.dropFirst(1))
        }
        expanded = expanded.replacingOccurrences(of: "${HOME}", with: cleanHome)
        expanded = expanded.replacingOccurrences(of: "$HOME", with: cleanHome)
        return expanded
    }

    private static func hasProtectedSystemPrefix(_ path: String) -> Bool {
        let blocked = ["/", "/System", "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/etc", "/var/db"]
        return blocked.contains { root in
            if root == "/" { return path == "/" }
            return path == root || path.hasPrefix(root + "/")
        }
    }

    private static func hasPathTraversal(_ path: String) -> Bool {
        path.contains("..")
    }

    private static func hasUnescapedGlobMeta(_ pattern: String) -> Bool {
        var escaped = false
        for ch in pattern {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "*" || ch == "?" || ch == "[" {
                return true
            }
        }
        return false
    }

    private static func hasEscapedGlobMeta(_ pattern: String) -> Bool {
        var escaped = false
        for ch in pattern {
            if escaped {
                if ch == "*" || ch == "?" || ch == "[" {
                    return true
                }
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
            }
        }
        return false
    }

    private static func unescapeLiteralGlobMeta(_ pattern: String) -> String {
        var output = ""
        output.reserveCapacity(pattern.count)
        var escaped = false
        for ch in pattern {
            if escaped {
                output.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            output.append(ch)
        }
        if escaped {
            output.append("\\")
        }
        return output
    }

    private static func escapeForWhitelist(_ path: String) -> String {
        guard path.contains(where: { $0 == "*" || $0 == "?" || $0 == "[" }) else {
            return path
        }
        var output = ""
        output.reserveCapacity(path.count + 4)
        for ch in path {
            if ch == "\\" || ch == "*" || ch == "?" || ch == "[" {
                output.append("\\")
            }
            output.append(ch)
        }
        return output
    }

    private static func validateLiteralInput(_ path: String, home: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("#"),
              !sentinels.contains(trimmed),
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw WhitelistError.invalidPath(path)
        }
        let expanded = expandHome(trimmed, home: home)
        let normalized = stripTrailingSlashes(expanded)
        guard normalized.hasPrefix("/"),
              !normalized.contains("//"),
              !hasPathTraversal(normalized),
              !hasProtectedSystemPrefix(normalized) else {
            throw WhitelistError.invalidPath(path)
        }
        return normalized
    }

    private static func parseEntry(_ line: String, home: String) -> ParsedEntry {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("#"),
              !sentinels.contains(trimmed),
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return .ignored
        }

        let expanded = expandHome(trimmed, home: home)
        let normalized = stripTrailingSlashes(expanded)
        guard normalized.hasPrefix("/"),
              !normalized.contains("//"),
              !hasPathTraversal(normalized),
              !hasProtectedSystemPrefix(normalized) else {
            return .ignored
        }

        if hasUnescapedGlobMeta(normalized) {
            return .glob(normalized)
        }
        let literal = hasEscapedGlobMeta(normalized) ? unescapeLiteralGlobMeta(normalized) : normalized
        return .exact(stripTrailingSlashes(literal))
    }

    private static func entryExactPath(_ line: String, home: String) -> String? {
        if case .exact(let path) = parseEntry(line, home: home) {
            return path
        }
        return nil
    }

    private static func formatForWrite(_ normalized: String, home: String) -> String {
        let cleanHome = stripTrailingSlashes(home)
        let shortened: String
        if !cleanHome.isEmpty && cleanHome != "/" {
            if normalized == cleanHome {
                shortened = "~"
            } else if normalized.hasPrefix(cleanHome + "/") {
                shortened = "~" + String(normalized.dropFirst(cleanHome.count))
            } else {
                shortened = normalized
            }
        } else {
            shortened = normalized
        }
        return escapeForWhitelist(shortened)
    }

    private static func unescapeSlashes(_ pattern: String) -> String {
        pattern.replacingOccurrences(of: "\\/", with: "/")
    }

    /// Match upstream app_protection.sh: unclosed `[` is treated as a literal character rather than an invalid bracket expression.
    private static func escapeUnclosedBrackets(_ segment: String) -> String {
        let chars = Array(segment)
        var output = ""
        output.reserveCapacity(chars.count + 2)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count {
                output.append(chars[i])
                output.append(chars[i + 1])
                i += 2
                continue
            }
            if chars[i] == "[" {
                var j = i + 1
                if j < chars.count && (chars[j] == "!" || chars[j] == "^") { j += 1 }
                if j < chars.count && chars[j] == "]" { j += 1 }
                var closed = false
                while j < chars.count {
                    if chars[j] == "\\", j + 1 < chars.count {
                        j += 2
                        continue
                    }
                    if chars[j] == "]" {
                        closed = true
                        break
                    }
                    j += 1
                }
                if !closed {
                    output.append("\\[")
                    i += 1
                    continue
                }
            }
            output.append(chars[i])
            i += 1
        }
        return output
    }

    /// True if `targetSegs` matches `patternSegs`, is a descendant of a prefix matching `patternSegs`,
    /// or is an ancestor of a path that could match `patternSegs` (so deleting `target` cannot wipe
    /// protected descendants).
    private static func segmentsOverlap(_ target: [String], _ pattern: [String]) -> Bool {
        let n = target.count
        let m = pattern.count
        var dp = Array(repeating: Array(repeating: false, count: m + 1), count: n + 1)
        dp[0][0] = true
        for j in 0..<m where pattern[j] == "**" {
            dp[0][j + 1] = dp[0][j]
        }
        for i in 1...n {
            for j in 1...m {
                if pattern[j - 1] == "**" {
                    dp[i][j] = dp[i][j - 1] || dp[i - 1][j]
                } else if dp[i - 1][j - 1], segmentMatches(target[i - 1], pattern: pattern[j - 1]) {
                    dp[i][j] = true
                }
            }
        }
        // 1. Exact match or target is descendant of pattern (some prefix of target matched full pattern).
        for i in 1...n where dp[i][m] {
            return true
        }
        // 2. Target is ancestor of pattern (full target matched some prefix of pattern).
        for j in 1...m where dp[n][j] {
            return true
        }
        return false
    }

    private static func segmentMatches(_ targetSegment: String, pattern: String) -> Bool {
        let sanitized = pattern
        let hasBracket = hasUnescapedBracket(sanitized)
        if hasBracket {
            return fnmatch(sanitized, targetSegment, 0) == 0
        }
        return fnmatch(sanitized, asciiLowercased(targetSegment), 0) == 0
    }

    private static func hasUnescapedBracket(_ segment: String) -> Bool {
        var escaped = false
        for ch in segment {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "[" {
                return true
            }
        }
        return false
    }

    // MARK: - Line I/O & Atomic Replacement

    private static func splitLines(_ content: String) -> [String] {
        guard !content.isEmpty else { return [] }
        var raw = content
        if raw.hasSuffix("\n") {
            raw.removeLast()
        }
        return raw.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
        }
    }

    private static func resolveLinkChain(_ url: URL) throws -> URL {
        let fm = FileManager.default
        var current = url.path
        for _ in 0..<40 {
            var st = stat()
            guard lstat(current, &st) == 0 else {
                if errno == ENOENT {
                    return URL(fileURLWithPath: current)
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard (st.st_mode & S_IFMT) == S_IFLNK else {
                return URL(fileURLWithPath: current)
            }
            let dest = try fm.destinationOfSymbolicLink(atPath: current)
            if dest.hasPrefix("/") {
                current = dest
            } else {
                let dir = (current as NSString).deletingLastPathComponent
                current = (dir as NSString).appendingPathComponent(dest)
            }
        }
        throw POSIXError(.ELOOP)
    }

    private static func readExistingLines(at target: URL) throws -> [String]? {
        var st = stat()
        if lstat(target.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let data = try Data(contentsOf: target)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return splitLines(text)
    }

    private static func atomicWrite(_ lines: [String], to target: URL) throws {
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let existingMode: mode_t? = {
            var st = stat()
            guard lstat(target.path, &st) == 0 else { return nil }
            return st.st_mode & 0o7777
        }()

        let tempURL = parent.appending(path: ".\(target.lastPathComponent).XXXXXX", directoryHint: .notDirectory)
        var template = Array(tempURL.path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let tempPath = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        var renamed = false
        defer {
            if !renamed {
                unlink(tempPath)
            }
        }

        let output = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: Data(output.utf8))
            try handle.close()
        }

        _ = chmod(tempPath, existingMode ?? 0o644)

        guard rename(tempPath, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
    }
}
