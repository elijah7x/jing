import Foundation

public struct Entry: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable { case application, cache, data, settings }
    public let kind: Kind
    public let url: URL
    public let bundleID: String?
    public var id: URL { url }
    public var name: String {
        kind == .application ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
    }
}

public struct Inventory: Sendable {
    public internal(set) var entries: [Entry] = []
    public internal(set) var skipped = 0
    public init() {}
}

/// Discovery only. Exact bundle IDs suggest associations, never proof of ownership.
public actor InventoryScanner {
    let home: URL
    let apps: [URL]
    private let fm = FileManager.default

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, applicationRoots: [URL]? = nil) {
        self.home = home
        apps = applicationRoots ?? [URL(filePath: "/Applications"), home.appending(path: "Applications")]
    }

    private func item(_ url: URL, directory: Bool) throws -> Bool {
        let v = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        return v.isSymbolicLink == false && (directory ? v.isDirectory == true : v.isRegularFile == true)
    }

    private func list(_ roots: [URL], appsOnly: Bool) throws -> Inventory {
        var result = Inventory()
        var known = Set<URL>()
        for root in roots {
            try Task.checkCancellation()
            do {
                guard try item(root, directory: true) else { result.skipped += 1; continue }
                for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                    try Task.checkCancellation()
                    guard !appsOnly || url.pathExtension.lowercased() == "app", known.insert(url).inserted else { continue }
                    do {
                        guard try item(url, directory: true) else { result.skipped += 1; continue }
                        let id = appsOnly ? Bundle(url: url)?.bundleIdentifier : nil
                        result.entries.append(Entry(kind: appsOnly ? .application : .cache, url: url, bundleID: id))
                    } catch { result.skipped += 1 }
                }
            } catch is CancellationError { throw CancellationError() }
            catch CocoaError.fileReadNoSuchFile { continue }
            catch { result.skipped += 1 }
        }
        try Task.checkCancellation()
        result.entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return result
    }

    public func applications() throws -> Inventory { try list(apps, appsOnly: true) }
    public func caches() throws -> Inventory {
        let library = home.appending(path: "Library")
        guard try item(library, directory: true) else { throw CocoaError(.fileReadNoPermission) }
        return try list([library.appending(path: "Caches")], appsOnly: false)
    }

    public func related(to app: Entry) throws -> Inventory {
        guard app.kind == .application, let id = app.bundleID,
              id.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil
        else { return Inventory() }
        var result = Inventory()
        let library = home.appending(path: "Library")
        guard try item(library, directory: true) else { throw CocoaError(.fileReadNoPermission) }
        let locations: [(String, Entry.Kind)] = [
            ("Caches", .cache), ("Preferences", .settings), ("Application Support", .data)
        ]
        for (folder, kind) in locations {
            try Task.checkCancellation()
            do {
                let parent = library.appending(path: folder)
                guard try item(parent, directory: true) else { result.skipped += 1; continue }
                let path = parent.appending(component: kind == .settings ? id + ".plist" : id)
                guard try item(path, directory: kind != .settings) else { result.skipped += 1; continue }
                result.entries.append(Entry(kind: kind, url: path, bundleID: id))
            } catch CocoaError.fileReadNoSuchFile { continue }
            catch { result.skipped += 1 }
        }
        return result
    }

    /// Count regular file lengths for display. Never treat logical bytes as reclaimable space.
    public func logicalSize(of entry: Entry) throws -> Int64 {
        let root = URL(filePath: entry.url.path)
        guard try item(root, directory: true) else { throw CocoaError(.fileReadNoPermission) }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var partial = false
        guard let files = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [],
                                        errorHandler: { _, _ in partial = true; return false }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        var total: Int64 = 0
        for case let file as URL in files {
            try Task.checkCancellation()
            let v = try file.resourceValues(forKeys: keys)
            guard v.isSymbolicLink == false, v.isRegularFile == true else { continue }
            guard let bytes = v.fileSize else { throw CocoaError(.fileReadUnknown) }
            total += Int64(bytes)
        }
        if partial { throw CocoaError(.fileReadNoPermission) }
        return total
    }
}
