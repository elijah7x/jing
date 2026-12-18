import Foundation

public struct JingAppInfo: Decodable, Identifiable, Hashable, Sendable {
    public let path, name, bundleID, size: String
    public var id: String { path }
    enum CodingKeys: String, CodingKey { case path, name, bundleID = "bundle_id", size }
    public init(path: String, name: String, bundleID: String, size: String) {
        self.path = path
        self.name = name
        self.bundleID = bundleID
        self.size = size
    }
}

public struct FileStamp: Equatable, Sendable {
    public let path: String
    public let inode: String
    let value: String

    public init?(_ path: String) {
        var s = stat()
        guard path.hasPrefix("/"), !path.utf8.contains(0), lstat(path, &s) == 0,
              [S_IFREG, S_IFDIR].contains(s.st_mode & S_IFMT) else { return nil }
        self.path = path
        inode = "\(s.st_dev):\(s.st_ino)"
        value = "\(inode):\(s.st_mtimespec.tv_sec)"
    }
    public func matches(_ item: MoleItem) -> Bool {
        path == item.path && (item.identity == nil || item.identity == "inode:" + inode)
    }
}

public struct AppStamp: Equatable, Sendable {
    public let app, info: FileStamp
    public let bundleID: String

    public init?(_ target: JingAppInfo) {
        guard let app = FileStamp(target.path), let info = FileStamp(target.path + "/Contents/Info.plist"),
              !target.bundleID.isEmpty, !target.bundleID.utf8.contains(0) else { return nil }
        self.app = app
        self.info = info
        bundleID = target.bundleID
    }
}

public struct Receipt: Sendable, Equatable {
    public enum Status: String, Sendable { case trashed, skipped, failed }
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
            $0.path.hasPrefix("/") && $0.path.hasSuffix(".app") && seen.insert($0.path).inserted
        }
    }

    public enum Operation: Sendable {
        case clean(full: Bool)
        case uninstall(AppStamp)
        case trashRemnants(AppStamp)
    }

    public func apply(_ operation: Operation, selection: [FileStamp]) throws -> [Receipt] {
        let paths = Set(selection.map(\.path))
        guard !paths.isEmpty, paths.count == selection.count else { throw PlanError.unsafeSelection }
        var input = Data()
        for item in selection {
            input.append(contentsOf: item.path.utf8)
            input.append(0)
            input.append(contentsOf: item.value.utf8)
            input.append(0)
        }
        let bytes: Data
        switch operation {
        case .clean(let full):
            bytes = try capture([full ? "full" : "user"], script: "clean-selected.sh", input: input)
        case .uninstall(let target), .trashRemnants(let target):
            var args = [target.app.path, target.bundleID, target.app.value, target.info.value]
            if case .trashRemnants = operation {
                let trash = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash").path
                guard (target.app.path as NSString).deletingLastPathComponent == trash,
                      !paths.contains(where: { $0 == trash || $0.hasPrefix(trash + "/") }) else {
                    throw PlanError.unsafeSelection
                }
                args.append("--trash-remnants")
            }
            bytes = try capture(args, script: "uninstall-selected.sh", input: input)
        }
        return try Receipt.decode(bytes, expected: paths)
    }
}
