import Darwin
import Foundation

public struct InstallerScanner: Sendable {
    private let home: String
    private let whitelist: MoleWhitelistStore

    public init(home: String = NSHomeDirectory(), whitelist: MoleWhitelistStore = .shared) {
        self.home = home
        self.whitelist = whitelist
    }

    private var defaults: [String] {
        [home + "/Downloads", home + "/Desktop", home + "/Documents", home + "/Public",
         home + "/Library/Downloads", "/Users/Shared", "/Users/Shared/Downloads",
         home + "/Library/Caches/Homebrew", home + "/Library/Mobile Documents/com~apple~CloudDocs/Downloads",
         home + "/Library/Containers/com.apple.mail/Data/Library/Mail Downloads",
         home + "/Library/Application Support/Telegram Desktop", home + "/Downloads/Telegram Desktop"]
    }

    private static let extensions: Set<String> = ["dmg", "pkg", "mpkg", "iso", "xip"]
    private static let archiveExtensions: Set<String> = ["app", "pkg", "dmg", "xip"]

    private func installerZip(_ path: String, until deadline: TimeInterval) -> Bool {
        // Info-ZIP interprets wildcards even in parent directories. Use only
        // the escaped basename, relative to the child's working directory.
        let name = (path as NSString).lastPathComponent
        var argument = name
        if name.contains(where: { "[*?".contains($0) }) {
            argument = name.map { character in
                switch character {
                case "\\": return "\\\\"
                case "[": return "[[]"
                case "*": return "[*]"
                case "?": return "[?]"
                default: return String(character)
                }
            }.joined()
        }
        if argument.hasPrefix("-") { argument = "./" + argument }
        guard let data = CleanDisk.run("/usr/bin/zipinfo", ["-1", argument], until: min(deadline, CleanDisk.now + 3),
                                       cwd: (path as NSString).deletingLastPathComponent, home: home, lines: 50)
        else { return false }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains { entry in
            entry.split(separator: "/").contains { component in
                Self.archiveExtensions.contains { component.hasSuffix("." + $0) }
            }
        }
    }

    public func scan(scanRoots: [String]? = nil) async -> [RawCleanRecord] {
        let deadline = CleanDisk.now + 30
        let rules = FastDiskKit.withNoDatalessMaterialization { whitelist.snapshot(home: home) }
        guard !rules.protectsEverything else { return [] }
        return await withTaskGroup(of: [RawCleanRecord].self) { group in
            for root in Set(scanRoots ?? defaults) where CleanDisk.valid(root) {
                group.addTask {
                    FastDiskKit.withNoDatalessMaterialization {
                        var result = [RawCleanRecord]()
                        var pending = [(root, 0)]
                        while let (dir, depth) = pending.popLast() {
                            guard let names = CleanDisk.names(dir, until: deadline) else { continue }
                            for name in names {
                                if Task.isCancelled || CleanDisk.now >= deadline { return result }
                                let path = (dir as NSString).appendingPathComponent(name)
                                guard CleanDisk.valid(path) else { continue }
                                if depth == 0, CleanDisk.local(path, S_IFDIR) != nil {
                                    pending.append((path, 1))
                                    continue
                                }
                                let ext = (name as NSString).pathExtension.lowercased()
                                guard Self.extensions.contains(ext) || ext == "zip",
                                      let info = CleanDisk.local(path, S_IFREG), !rules.protects(path),
                                      ext != "zip" || installerZip(path, until: deadline),
                                      let bytes = FastDiskKit.logicalSizeBytes(at: path), bytes >= 0,
                                      let current = CleanDisk.local(path, S_IFREG),
                                      CleanDisk.identity(info) == CleanDisk.identity(current) else { continue }
                                result.append(RawCleanRecord(identity: CleanDisk.identity(info),
                                    sizeKB: bytes / 1024 + (bytes % 1024 == 0 ? 0 : 1), sizeKnown: true,
                                    section: "Installers", path: path))
                            }
                        }
                        return result
                    }
                }
            }
            var records = [String: RawCleanRecord]()
            for await batch in group {
                for row in batch { records[row.path] = row }
            }
            return records.values.sorted { $0.path < $1.path }
        }
    }
}
