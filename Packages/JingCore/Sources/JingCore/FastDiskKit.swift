import CoreServices
import Darwin
import Foundation

public enum FastDiskKit {
    // Thread policy must be restored before any suspension point.
    public static func withNoDatalessMaterialization<T>(_ body: () throws -> T) rethrows -> T {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0,
              setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { return try body() }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }
        return try body()
    }

    public static func physicalSizeKB(at path: String, timeoutSeconds: TimeInterval = 5.0) -> Int64? {
        measure(path, timeoutSeconds) { Task.isCancelled }
    }

    private static func measure(_ path: String, _ timeout: TimeInterval, cancelled: () -> Bool) -> Int64? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        func stopped() -> Bool { cancelled() || ProcessInfo.processInfo.systemUptime >= deadline }
        guard timeout > 0, !stopped() else { return nil }
        return withNoDatalessMaterialization {
            var root = stat()
            guard lstat(path, &root) == 0, !stopped() else { return nil }
            switch root.st_mode & S_IFMT {
            case S_IFREG, S_IFLNK:
                return (root.st_blocks + 1) / 2
            case S_IFDIR: break
            default: return nil
            }

            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 * 1024, alignment: 8)
            defer { buffer.deallocate() }
            var pending = [path]
            var bytes: Int64 = 0
            // All accepted entries have root.st_dev, so inode alone is unique here.
            var links = Set<ino_t>()
            do {
                while let parent = pending.popLast() {
                    guard !stopped() else { return nil }
                    try BulkDirectory.read(parent, buffer: buffer, listing: false, accept: { info in
                        guard info.st_dev == root.st_dev else { return false }
                        bytes += info.st_blocks * 512
                        return true
                    }) { record in
                        guard !stopped() else { throw BulkDirectory.Failure.incomplete }
                        if let device = record.device, device != root.st_dev { return }
                        if record.type == 2 {
                            if let name = try record.name() { pending.append(childPath(parent, name)) }
                            return
                        }
                        guard record.type == 1 || record.type == 5 else { return }
                        let allocation: Int64
                        let count: UInt32
                        let inode: ino_t
                        if record.type == 1, record.device != nil, let size = record.allocation,
                           let n = record.links, let id = record.inode {
                            allocation = size
                            count = n
                            inode = id
                        } else {
                            // Symlinks need the link's own blocks, never its target's.
                            guard let name = try record.name() else { return }
                            var info = stat()
                            guard lstat(childPath(parent, name), &info) == 0 else {
                                throw BulkDirectory.Failure.incomplete
                            }
                            guard info.st_dev == root.st_dev else { return }
                            allocation = info.st_blocks * 512
                            count = UInt32(info.st_nlink)
                            inode = info.st_ino
                        }
                        if count <= 1 || links.insert(inode).inserted { bytes += allocation }
                    }
                }
            } catch { return nil }
            return stopped() ? nil : (bytes + 1023) / 1024
        }
    }

    public static func logicalSizeBytes(at path: String) -> Int64? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG, S_IFLNK: return info.st_size
        default: return nil
        }
    }

    public static func batchPhysicalSizeKB(paths: [String], maxConcurrency: Int = 8,
                                           perPathTimeoutSeconds: TimeInterval = 5.0) async -> [String: Int64] {
        await withTaskGroup(of: (String, Int64?).self) { group in
            var result = [String: Int64]()
            var iterator = paths.makeIterator()
            func enqueue(_ path: String) {
                group.addTask {
                    let cancellation = Cancellation()
                    let size: Int64? = await withTaskCancellationHandler {
                        await withCheckedContinuation { continuation in
                            DispatchQueue.global(qos: .userInitiated).async {
                                continuation.resume(returning: measure(path, perPathTimeoutSeconds) {
                                    cancellation.isCancelled
                                })
                            }
                        }
                    } onCancel: {
                        cancellation.cancel()
                    }
                    return (path, size)
                }
            }
            for _ in 0..<min(paths.count, max(1, maxConcurrency)) {
                if let path = iterator.next() { enqueue(path) }
            }
            for await (path, size) in group {
                if let size { result[path] = size }
                if !Task.isCancelled, let next = iterator.next() { enqueue(next) }
            }
            return result
        }
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    public static func spotlightPhysicalSizeKB(at path: String) -> Int64? {
        // mdls exposes this attribute by name even on SDKs without a public constant.
        let kMDItemPhysicalSize = "kMDItemPhysicalSize" as CFString
        guard let item = MDItemCreate(kCFAllocatorDefault, path as CFString),
              let bytes = MDItemCopyAttribute(item, kMDItemPhysicalSize) as? Int64,
              bytes > 0 else { return nil }
        return (bytes - 1) / 1024 + 1
    }

    public static func spotlightDisplayName(at path: String) -> String? {
        guard let item = MDItemCreate(kCFAllocatorDefault, path as CFString) else { return nil }
        return MDItemCopyAttribute(item, kMDItemDisplayName) as? String
    }
}

private func childPath(_ parent: String, _ name: String) -> String {
    parent.hasSuffix("/") ? parent + name : parent + "/" + name
}

private enum BulkDirectory {
    enum Failure: Error { case incomplete }

    // Record borrows the current bulk buffer only for the duration of visit.
    struct Record {
        let data: UnsafeRawBufferPointer
        let nameStart: Int
        let nameEnd: Int
        let device: dev_t?
        let type: UInt32
        let seconds: Int64?
        let nanos: Int64?
        let inode: UInt64?
        let links: UInt32?
        let logical: Int64?
        let allocation: Int64?

        init(_ bytes: UnsafeRawBufferPointer) throws {
            var cursor = 4
            func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
                guard cursor <= bytes.count - MemoryLayout<T>.size else { throw Failure.incomplete }
                defer { cursor += MemoryLayout<T>.size }
                return bytes.loadUnaligned(fromByteOffset: cursor, as: T.self)
            }
            data = bytes
            let common = try read(UInt32.self)
            _ = try read(UInt32.self) // volume
            _ = try read(UInt32.self) // directory
            let file = try read(UInt32.self)
            _ = try read(UInt32.self) // fork
            if common & UInt32(ATTR_CMN_ERROR) != 0, try read(UInt32.self) != 0 { throw Failure.incomplete }
            guard common & UInt32(ATTR_CMN_NAME) != 0,
                  common & UInt32(ATTR_CMN_OBJTYPE) != 0 else { throw Failure.incomplete }
            let reference = cursor
            nameStart = reference + Int(try read(Int32.self))
            nameEnd = nameStart + Int(try read(UInt32.self))
            device = common & UInt32(ATTR_CMN_DEVID) != 0 ? try read(Int32.self) : nil
            type = try read(UInt32.self)
            seconds = common & UInt32(ATTR_CMN_MODTIME) != 0 ? try read(Int64.self) : nil
            nanos = common & UInt32(ATTR_CMN_MODTIME) != 0 ? try read(Int64.self) : nil
            inode = common & UInt32(ATTR_CMN_FILEID) != 0 ? try read(UInt64.self) : nil
            links = file & UInt32(ATTR_FILE_LINKCOUNT) != 0 ? try read(UInt32.self) : nil
            logical = file & UInt32(ATTR_FILE_TOTALSIZE) != 0 ? try read(Int64.self) : nil
            allocation = file & UInt32(ATTR_FILE_ALLOCSIZE) != 0 ? try read(Int64.self) : nil
            guard nameStart >= cursor, nameEnd > nameStart + 1, nameEnd <= bytes.count,
                  bytes[nameEnd - 1] == 0 else { throw Failure.incomplete }
        }

        func name() throws -> String? {
            guard let name = String(bytes: data[nameStart..<(nameEnd - 1)], encoding: .utf8),
                  !name.contains("/"), !name.contains("\0") else { throw Failure.incomplete }
            return name == "." || name == ".." ? nil : name
        }
    }

    static func read(_ path: String, buffer: UnsafeMutableRawBufferPointer, listing: Bool,
                     accept: (stat) -> Bool, visit: (Record) throws -> Void) throws {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.incomplete }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.incomplete }
        guard accept(info) else { return }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR)
            | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_FILEID)
        request.fileattr = UInt32(ATTR_FILE_ALLOCSIZE)
        if listing {
            request.commonattr |= UInt32(ATTR_CMN_MODTIME)
            request.fileattr |= UInt32(ATTR_FILE_TOTALSIZE)
        } else {
            request.fileattr |= UInt32(ATTR_FILE_LINKCOUNT)
        }
        var options = UInt64(FSOPT_ATTR_CMN_EXTENDED)
        while true {
            let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, options)
            if count < 0, errno == EINVAL, options != 0 {
                options = 0
                continue
            }
            guard count >= 0 else { throw Failure.incomplete }
            if count == 0 { return }
            var offset = 0
            for _ in 0..<count {
                guard offset <= buffer.count - 4 else { throw Failure.incomplete }
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard length >= 24, length <= buffer.count - offset else { throw Failure.incomplete }
                let bytes = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(buffer)[offset..<(offset + length)])
                try visit(Record(bytes))
                offset += length
            }
        }
    }
}

public struct DarwinDirEntry: Sendable, Hashable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let isRegularFile: Bool
    public let device: UInt64
    public let inode: UInt64
    public let mtimeSec: Int64
    public let mtimeNSec: Int64
    public let allocSize: Int64
    public let logicalSize: Int64
}

public final class DarwinRootListingCache: @unchecked Sendable {
    public static let shared = DarwinRootListingCache()

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    private let lock = NSLock()
    private let cacheMutableMetadata: Bool
    private var cache = [String: (Stamp, [DarwinDirEntry])]()
    private var generation: UInt64 = 0

    /// Set `cacheMutableMetadata: true` only for short-lived single-scan caches.
    /// Shared/long-lived caches default to `false` so modifying an existing child
    /// file (which does not change parent directory mtime) never returns stale mtime/size.
    public init(cacheMutableMetadata: Bool = false) {
        self.cacheMutableMetadata = cacheMutableMetadata
    }

    /// Returns immediate directory children with fresh mtime/size metadata when
    /// `cacheMutableMetadata` is `false`, or cached within a single scan when `true`.
    public func entries(in directory: String) -> [DarwinDirEntry] {
        readDirectory(directory, allowCached: cacheMutableMetadata)
    }

    /// Returns cached directory entries keyed by parent directory stamp.
    /// Safe only for callers that inspect structural fields (name/path/type/dev/ino),
    /// because adding, removing, or renaming children updates parent directory mtime.
    public func structuralEntries(in directory: String) -> [DarwinDirEntry] {
        readDirectory(directory, allowCached: true)
    }

    func entries(in directory: String, onFailure: (Int32) -> Void) -> [DarwinDirEntry] {
        readDirectory(directory, allowCached: cacheMutableMetadata, onFailure: onFailure)
    }

    private func readDirectory(_ directory: String, allowCached: Bool, onFailure: (Int32) -> Void = { _ in }) -> [DarwinDirEntry] {
        FastDiskKit.withNoDatalessMaterialization {
            var info = stat()
            guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return [] }
            let stamp = Stamp(info)
            let (cached, version) = lock.withLock { (cache[directory], generation) }
            if allowCached, let cached, cached.0 == stamp { return cached.1 }

            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 * 1024, alignment: 8)
            defer { buffer.deallocate() }
            var entries = [DarwinDirEntry]()
            do {
                errno = 0
                try BulkDirectory.read(directory, buffer: buffer, listing: true, accept: {
                    Stamp($0) == stamp
                }) { record in
                    guard let name = try record.name() else { return }
                    let path = childPath(directory, name)
                    var fallback = stat()
                    if record.device == nil || record.inode == nil || record.seconds == nil ||
                        record.allocation == nil || record.logical == nil {
                        guard lstat(path, &fallback) == 0 else { throw BulkDirectory.Failure.incomplete }
                    }
                    entries.append(DarwinDirEntry(
                        name: name, path: path, isDirectory: record.type == 2,
                        isSymlink: record.type == 5, isRegularFile: record.type == 1,
                        device: UInt64(UInt32(bitPattern: record.device ?? fallback.st_dev)),
                        inode: record.inode ?? fallback.st_ino,
                        mtimeSec: record.seconds ?? Int64(fallback.st_mtimespec.tv_sec),
                        mtimeNSec: record.nanos ?? Int64(fallback.st_mtimespec.tv_nsec),
                        allocSize: record.allocation ?? fallback.st_blocks * 512,
                        logicalSize: record.logical ?? fallback.st_size
                    ))
                }
            } catch {
                onFailure(errno)
                return []
            }
            entries.sort { $0.name < $1.name }
            if lstat(directory, &info) == 0, Stamp(info) == stamp {
                lock.withLock {
                    if generation == version { cache[directory] = (stamp, entries) }
                }
            }
            return entries
        }
    }

    public func invalidate(directory: String? = nil) {
        lock.withLock {
            generation &+= 1
            if let directory { cache[directory] = nil }
            else { cache.removeAll() }
        }
    }
}

public struct ProcessSnapshot: Sendable {
    public struct Entry: Sendable {
        public let pid: Int32
        public let executablePath: String
        public let commandName: String
        public let arguments: String
    }

    public let entries: [Entry]

    public let complete: Bool

    init(entries: [Entry], complete: Bool = true) {
        self.entries = entries
        self.complete = complete
    }

    public static func capture() -> ProcessSnapshot {
        var complete = false
        let capacity = max(0, Int(proc_listallpids(nil, 0))) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var byPID = [pid_t: Entry]()
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
            let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress!, UInt32($0.count)) }
            guard length > 0 else { continue }
            let path = String(decoding: buffer.prefix(Int(length)).prefix { $0 != 0 }, as: UTF8.self)
            byPID[pid] = Entry(pid: pid, executablePath: path,
                               commandName: (path as NSString).lastPathComponent, arguments: "")
        }

        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,comm=,args="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        do {
            try ps.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            complete = ps.terminationReason == .exit && ps.terminationStatus == 0 && !data.isEmpty
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let fields = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                guard fields.count == 2, let pid = Int32(fields[0]) else {
                    complete = false
                    continue
                }
                guard pid > 0 else { continue }
                let rest = fields[1].drop(while: { $0.isWhitespace })
                let known = byPID[pid]
                // Darwin comm can contain spaces. Prefer the full libproc path when available.
                let command = [known?.executablePath, known?.commandName].compactMap { $0 }.first {
                    !$0.isEmpty && rest.hasPrefix($0) && rest.dropFirst($0.count).first?.isWhitespace == true
                } ?? String(rest.prefix { !$0.isWhitespace })
                let args = rest.dropFirst(command.count).drop(while: { $0.isWhitespace })
                byPID[pid] = Entry(pid: pid, executablePath: known?.executablePath ?? command,
                                   commandName: (command as NSString).lastPathComponent,
                                   arguments: String(args))
            }
        } catch {
            // libproc still gives executable paths when ps cannot launch.
        }
        return ProcessSnapshot(entries: byPID.values.sorted { $0.pid < $1.pid }, complete: complete && !byPID.isEmpty)
    }

    public func isAppRunning(appPath: String, executableName: String? = nil, bundleID: String? = nil) -> Bool {
        guard complete else { return true }
        guard !appPath.isEmpty else { return false }
        let resolved = URL(fileURLWithPath: appPath).resolvingSymlinksInPath().path
        let roots = Set([appPath, resolved]).map { childPath($0, "Contents/") }
        // A bundle identifier alone cannot distinguish two installations.
        return entries.contains { entry in
            roots.contains { root in
                if entry.executablePath.hasPrefix(root) || entry.arguments.hasPrefix(root) { return true }
                guard let executableName, !executableName.isEmpty,
                      entry.executablePath.hasPrefix(String(root.dropLast("Contents/".count))) else { return false }
                return entry.commandName == executableName ||
                    (entry.executablePath as NSString).lastPathComponent == executableName
            }
        }
    }

    public func matches(exactCommand: String) -> Bool {
        guard !exactCommand.isEmpty else { return false }
        return entries.contains {
            $0.commandName.caseInsensitiveCompare(exactCommand) == .orderedSame ||
                ($0.executablePath as NSString).lastPathComponent.caseInsensitiveCompare(exactCommand) == .orderedSame
        }
    }

    public func matches(argumentSubstring: String) -> Bool {
        guard !argumentSubstring.isEmpty else { return false }
        return entries.contains {
            $0.arguments.localizedCaseInsensitiveContains(argumentSubstring) ||
                $0.executablePath.localizedCaseInsensitiveContains(argumentSubstring)
        }
    }
}
