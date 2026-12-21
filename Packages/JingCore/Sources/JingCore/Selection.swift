import Foundation

public struct JingAppInfo: Codable, Identifiable, Hashable, Sendable {
    public let path, name, bundleID, size: String
    public var id: String { path }
    public let source, uninstallName: String
    enum CodingKeys: String, CodingKey {
        case path, name, bundleID = "bundle_id", size, source, uninstallName = "uninstall_name"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(path: fields.decode(String.self, forKey: .path),
                      name: fields.decode(String.self, forKey: .name),
                      bundleID: fields.decode(String.self, forKey: .bundleID),
                      size: fields.decode(String.self, forKey: .size),
                      source: fields.decodeIfPresent(String.self, forKey: .source) ?? "App",
                      uninstallName: fields.decodeIfPresent(String.self, forKey: .uninstallName) ?? "")
    }

    public init(path: String, name: String, bundleID: String, size: String,
                source: String = "App", uninstallName: String = "") {
        self.path = path
        self.name = name
        self.bundleID = bundleID
        self.size = size
        self.source = source
        self.uninstallName = uninstallName
    }
}

public struct FileStamp: Equatable, Sendable {
    public let path: String
    public let inode: String
    public let size: Int64?
    let value: String
    var cleanValue: String { size.map { "\(value):\($0)" } ?? value }

    public init?(_ path: String) {
        var s = stat()
        guard path.hasPrefix("/"), !path.utf8.contains(0), lstat(path, &s) == 0,
              [S_IFREG, S_IFDIR, S_IFLNK].contains(s.st_mode & S_IFMT) else { return nil }
        self.path = path
        inode = "\(s.st_dev):\(s.st_ino)"
        size = (s.st_mode & S_IFMT) == S_IFREG ? Int64(s.st_size) : nil
        value = "\(inode):\(s.st_mtimespec.tv_sec)"
    }
    public func matches(_ item: MoleItem) -> Bool {
        path == item.path && (item.identity == nil || item.identity == "inode:" + inode)
    }
}

public struct AppStamp: Equatable, Sendable {
    public let app, info: FileStamp
    public let bundleID: String

    public static func infoPlistPath(
        for appPath: String,
        home: String = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    ) -> String {
        let playRoot = home + "/Library/Containers/io.playcover.PlayCover/Applications"
        if (appPath as NSString).deletingLastPathComponent == playRoot {
            var appStat = stat(), contentsStat = stat(), plistStat = stat()
            if lstat(appPath, &appStat) == 0, (appStat.st_mode & S_IFMT) == S_IFDIR,
               lstat(appPath + "/Contents", &contentsStat) != 0, errno == ENOENT,
               lstat(appPath + "/Info.plist", &plistStat) == 0, (plistStat.st_mode & S_IFMT) == S_IFREG {
                return appPath + "/Info.plist"
            }
        }
        return appPath + "/Contents/Info.plist"
    }

    public init?(_ target: JingAppInfo) {
        let plistPath = Self.infoPlistPath(for: target.path)
        guard let app = FileStamp(target.path), let info = FileStamp(plistPath),
              !target.bundleID.isEmpty, !target.bundleID.utf8.contains(0) else { return nil }
        self.app = app
        self.info = info
        bundleID = target.bundleID
    }
}

public struct Receipt: Sendable, Equatable {
    public enum Status: String, Sendable { case trashed, deleted, uninstalled, skipped, failed }
    public let path: String
    public let status: Status
    public let reason: String

    static func decode(_ data: Data, expected: Set<String>) throws -> [Self] {
        var remaining = expected
        let results = try MolePlan.rows(data, width: 3).map { row in
            guard remaining.remove(row[0]) != nil, let status = Status(rawValue: row[1]),
                  !row[2].isEmpty else { throw PlanError.malformed }
            return Receipt(path: row[0], status: status, reason: row[2])
        }
        guard remaining.isEmpty else { throw PlanError.malformed }
        return results
    }
}

extension MoleEngine {
    public func applications() throws -> [JingAppInfo] {
        let bytes = try capture(["--list"], script: "../Vendor/Mole/bin/uninstall.sh")
        var seen = Set<String>()
        return try JSONDecoder().decode([JingAppInfo].self, from: bytes).filter {
            $0.path.hasPrefix("/") && $0.path.lowercased().hasSuffix(".app") && seen.insert($0.path).inserted
        }
    }

    public enum Operation: Sendable {
        case clean(full: Bool)
        case cleanSystem
        case uninstall(AppStamp, homebrew: Bool = false, privileged: Bool = false)
        case trashRemnants(AppStamp, privileged: Bool = false)
    }

    public func apply(_ operation: Operation, selection: [FileStamp]) throws -> [Receipt] {
        let paths = Set(selection.map(\.path))
        guard !paths.isEmpty, paths.count == selection.count else { throw PlanError.unsafeSelection }
        let includeFileSize: Bool
        switch operation {
        case .clean, .cleanSystem: includeFileSize = true
        case .uninstall, .trashRemnants: includeFileSize = false
        }
        var input = Data()
        for item in selection {
            input.append(contentsOf: item.path.utf8)
            input.append(0)
            input.append(contentsOf: (includeFileSize ? item.cleanValue : item.value).utf8)
            input.append(0)
        }
        let bytes: Data
        switch operation {
        case .clean(let full):
            bytes = try capture([full ? "full" : "user"], script: "clean-selected.sh", input: input)
        case .cleanSystem:
            bytes = try PrivilegedAuth.runElevated(
                script: "clean-selected.sh",
                arguments: ["system"],
                engineDirectory: directory,
                input: input
            )
        case .uninstall(let target, let homebrew, let privileged):
            var args = [target.app.path, target.bundleID, target.app.value, target.info.value]
            if homebrew {
                args.append("--homebrew")
            }
            if privileged {
                args.append("--privileged")
                bytes = try PrivilegedAuth.runElevated(
                    script: "uninstall-selected.sh",
                    arguments: args,
                    engineDirectory: directory,
                    input: input
                )
            } else {
                bytes = try capture(args, script: "uninstall-selected.sh", input: input)
            }
        case .trashRemnants(let target, let privileged):
            var args = [target.app.path, target.bundleID, target.app.value, target.info.value]
            let trash = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash").path
            guard (target.app.path as NSString).deletingLastPathComponent == trash,
                  !paths.contains(where: { $0 == trash || $0.hasPrefix(trash + "/") }) else {
                throw PlanError.unsafeSelection
            }
            args.append("--trash-remnants")
            if privileged {
                args.append("--privileged")
                bytes = try PrivilegedAuth.runElevated(
                    script: "uninstall-selected.sh",
                    arguments: args,
                    engineDirectory: directory,
                    input: input
                )
            } else {
                bytes = try capture(args, script: "uninstall-selected.sh", input: input)
            }
        }
        return try Receipt.decode(bytes, expected: paths)
    }
}
