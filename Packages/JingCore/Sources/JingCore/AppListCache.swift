import Darwin
import Foundation

/// Inventory freshness only. Execution continues to require AppStamp.
public struct AppListStamp: Codable, Equatable, Hashable, Sendable {
    public let path: String
    public let device, inode: UInt64
    public let mtimeSec, mtimeNSec: Int64
    public let infoDevice, infoInode: UInt64?
    public let infoMtimeSec, infoMtimeNSec, infoSize: Int64?
    public let linkTarget: String?
    public private(set) var bundleID: String

    public init?(path: String, bundleID: String, isPlayCoverRootPlist: Bool = false) {
        var app = stat(), info = stat()
        guard path.hasPrefix("/"), !path.utf8.contains(0), lstat(path, &app) == 0 else { return nil }
        self.path = path
        self.bundleID = bundleID
        device = UInt64(UInt32(bitPattern: app.st_dev))
        inode = app.st_ino
        mtimeSec = Int64(app.st_mtimespec.tv_sec)
        mtimeNSec = Int64(app.st_mtimespec.tv_nsec)
        if app.st_mode & S_IFMT == S_IFLNK {
            linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: path)
        } else {
            linkTarget = nil
        }
        let found = lstat(path + (isPlayCoverRootPlist ? "/Info.plist" : "/Contents/Info.plist"), &info) == 0
        infoDevice = found ? UInt64(UInt32(bitPattern: info.st_dev)) : nil
        infoInode = found ? info.st_ino : nil
        infoMtimeSec = found ? Int64(info.st_mtimespec.tv_sec) : nil
        infoMtimeNSec = found ? Int64(info.st_mtimespec.tv_nsec) : nil
        infoSize = found ? info.st_size : nil
    }

    mutating func recordBundleID(_ id: String) { bundleID = id }
}

public struct AppListCache: Codable, Sendable {
    public static let currentSchema = 1
    public let schema: Int
    public let vendorRevision, languageSignature: String
    public let generatedAt: Date
    public let roots: [String]
    public let receiptFingerprint, brewFingerprint: String
    public var entries: [Entry]

    public struct Entry: Codable, Sendable {
        public var app: JingAppInfo
        public let stamp: AppListStamp
        public var sizeKB: Int64
        public let lastUsedEpoch, updatedEpoch: Int64
        public let sourceVerified: Bool

        public init(app: JingAppInfo, stamp: AppListStamp, sizeKB: Int64, lastUsedEpoch: Int64,
                    updatedEpoch: Int64, sourceVerified: Bool) {
            self.app = app
            self.stamp = stamp
            self.sizeKB = sizeKB
            self.lastUsedEpoch = lastUsedEpoch
            self.updatedEpoch = updatedEpoch
            self.sourceVerified = sourceVerified
        }
    }

    public init(vendorRevision: String, languageSignature: String, generatedAt: Date = Date(),
                roots: [String], receiptFingerprint: String, brewFingerprint: String, entries: [Entry]) {
        schema = Self.currentSchema
        self.vendorRevision = vendorRevision
        self.languageSignature = languageSignature
        self.generatedAt = generatedAt
        self.roots = roots
        self.receiptFingerprint = receiptFingerprint
        self.brewFingerprint = brewFingerprint
        self.entries = entries
    }
}

public actor AppListCacheStore {
    public static let shared = AppListCacheStore()
    private let url: URL
    private var sizes = [AppListStamp: Int64]()

    private func rememberSizes(_ cache: AppListCache) {
        sizes.removeAll(keepingCapacity: true)
        for entry in cache.entries where entry.sizeKB > 0 { sizes[entry.stamp] = entry.sizeKB }
    }

    func sizeKB(for stamp: AppListStamp) -> Int64? { sizes[stamp] }

    public init(url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Caches/com.elijah7x.Jing/AppList/v1.json")) {
        self.url = url
    }

    public func load(expectedVendorRevision: String, expectedLanguageSignature: String) -> AppListCache? {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(AppListCache.self, from: data),
              cache.schema == AppListCache.currentSchema,
              cache.vendorRevision == expectedVendorRevision,
              cache.languageSignature == expectedLanguageSignature,
              cache.entries.allSatisfy({ $0.app.path == $0.stamp.path && $0.app.bundleID == $0.stamp.bundleID })
        else { return nil }
        rememberSizes(cache)
        return cache
    }

    public func save(_ cache: AppListCache) {
        rememberSizes(cache)
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appending(path: UUID().uuidString).path
        do {
            let data = try JSONEncoder().encode(cache)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            defer { unlink(temporary) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
            rename(temporary, url.path)
        } catch {
            // A cache miss on the next launch is recoverable.
        }
    }

    public func clear() {
        sizes.removeAll()
        unlink(url.path)
    }
}
