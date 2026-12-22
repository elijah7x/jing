import Darwin
import Foundation
import os

public enum ManualStorageKind: String, Sendable, Equatable, CaseIterable {
    case iosBackup, iCloudDrive, otherUser, deletedUsers, virtualMachine, aiModel, systemManaged, recordings
}

public enum ManualStorageAction: String, Sendable, Equatable {
    case revealInFinder, openICloudSettings, openUsersSettings, openStorageSettings
}

public struct ManualStorageItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let path: String
    public let title: String
    public let guidance: String
    public let bytes: Int64
    public let isPartial: Bool
    public let kind: ManualStorageKind
    public let action: ManualStorageAction

    public init(id: String, path: String, title: String, guidance: String, bytes: Int64,
                isPartial: Bool = false, kind: ManualStorageKind, action: ManualStorageAction) {
        self.id = id
        self.path = path
        self.title = title
        self.guidance = guidance
        self.bytes = bytes
        self.isPartial = isPartial
        self.kind = kind
        self.action = action
    }
}

public struct ManualStorageScanner: Sendable {
    public static func scan(home: String = NSHomeDirectory(), usersRoot: String = "/Users",
                            rootPath: String = "/", timeoutPerEntry: TimeInterval = 15.0) -> [ManualStorageItem] {
        guard timeoutPerEntry > 0, !Task.isCancelled else { return [] }
        var scanner = Self(home: URL(fileURLWithPath: home, isDirectory: true).standardized)
        guard withoutDownloads({
            scanner.discover(users: URL(fileURLWithPath: usersRoot, isDirectory: true).standardized,
                             root: URL(fileURLWithPath: rootPath, isDirectory: true).standardized)
        }) else { return [] }
        return measure(scanner.candidates, timeout: timeoutPerEntry)
    }

    private static func withoutDownloads(_ body: () -> Void) -> Bool {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = Darwin.getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0,
              Darwin.setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { return false }
        defer { _ = Darwin.setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }

        body()
        return true
    }

    private struct Candidate: Sendable {
        let path, title, guidance: String
        let kind: ManualStorageKind
        let action: ManualStorageAction
    }

    private static func measure(_ candidates: [Candidate], timeout: TimeInterval) -> [ManualStorageItem] {
        guard !candidates.isEmpty, !Task.isCancelled else { return [] }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let results = OSAllocatedUnfairLock(initialState: Array<ManualStorageItem?>(repeating: nil, count: candidates.count))
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let group = DispatchGroup()
        for _ in 0..<min(4, candidates.count) {
            DispatchQueue.global(qos: .utility).async(group: group) {
                _ = withoutDownloads {
                    while !cancelled.withLock({ $0 }) {
                        let index = next.withLock { value in
                            defer { value += 1 }
                            return value
                        }
                        guard index < candidates.count else { break }
                        let item = candidates[index]
                        // Hard links and clones have always been deduplicated per entry.
                        var sizer = StorageSizer(deadline: ProcessInfo.processInfo.systemUptime + timeout,
                                                 allowPartial: item.kind == .iCloudDrive, cancelled: cancelled)
                        let size = sizer.measure(item.path)
                        guard size.bytes > 0 else { continue }
                        results.withLock {
                            $0[index] = ManualStorageItem(id: item.path, path: item.path, title: item.title,
                                guidance: item.guidance, bytes: size.bytes, isPartial: size.isPartial,
                                kind: item.kind, action: item.action)
                        }
                    }
                }
            }
        }
        // Dispatch workers do not inherit the caller's Swift task cancellation.
        while group.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
            if Task.isCancelled {
                cancelled.withLock { $0 = true }
                group.wait()
                break
            }
        }
        return results.withLock { $0.compactMap { $0 } }.sorted { $0.bytes > $1.bytes }
    }

    private let home: URL
    private var seen = Set<String>()
    private var candidates = [Candidate]()

    private mutating func add(_ url: URL, _ kind: ManualStorageKind, _ title: String,
                              _ guidance: String, _ action: ManualStorageAction = .revealInFinder,
                              anchor: URL? = nil) {
        let path = url.standardized.path
        let anchorPath = (anchor ?? home).standardized.path
        guard !Task.isCancelled, !hasSymlinkComponent(from: anchorPath, to: path),
              seen.insert(path).inserted else { return }
        candidates.append(Candidate(path: path, title: title, guidance: guidance, kind: kind, action: action))
    }

    private mutating func discover(users: URL, root: URL) {
        for backup in children(home.appending(path: "Library/Application Support/MobileSync/Backup")) {
            let info = readMetadata(backup.appending(path: "Info.plist")).flatMap {
                try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
            }
            let name = (info?["Device Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = name.flatMap { $0.isEmpty ? nil : String(localized: "\($0) 备份") } ?? String(localized: "iPhone / iPad 备份")
            var guidance = String(localized: "可在访达设备管理中清理")
            if let date = info?["Last Backup Date"] as? Date {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
                formatter.dateStyle = .medium
                guidance = String(localized: "上次备份于 \(formatter.string(from: date))，可在访达设备管理中清理")
            }
            add(backup, .iosBackup, title, guidance)
        }
        add(home.appending(path: "Library/Mobile Documents"), .iCloudDrive, String(localized: "iCloud 云盘本地副本"),
            String(localized: "可在「系统设置 › Apple 账户 › iCloud」开启优化储存空间"), .openICloudSettings)
        for user in children(users) {
            let name = user.lastPathComponent
            guard name != home.lastPathComponent, name != "Shared", !name.hasPrefix(".") else { continue }
            if name == "Deleted Users" {
                add(user, .deletedUsers, String(localized: "已删除的用户"), String(localized: "已删除账户遗留的磁盘映像，确认无需后可在访达中移除"), anchor: users)
            } else {
                add(user, .otherUser, String(localized: "其他账户 \(name)"), String(localized: "可在「系统设置 › 用户与群组」中管理"), .openUsersSettings, anchor: users)
            }
        }
        discoverMachines()
        for (path, provider) in [
            (".ollama/models", "Ollama"), (".lmstudio/models", "LM Studio"),
            (".cache/lm-studio/models", "LM Studio"), (".cache/huggingface/hub", "Hugging Face"),
            ("Documents/huggingface", "Hugging Face"), (".local/share/ting/models", "Ting"),
            ("Library/Containers/com.liuliu.draw-things/Data/Documents/Models", "Draw Things")
        ] {
            add(home.appending(path: path), .aiModel, String(localized: "\(provider) 本地模型"), String(localized: "建议在对应 AI 工具中管理或删除不再使用的模型"))
        }
        add(home.appending(path: ".local/share/ting/logs"), .recordings, String(localized: "Ting 录音记录"), String(localized: "含录音与转写记录，请在 Ting 内管理"))
        for (url, title, anchor) in [
            (root.appending(path: "private/var/db/powerlog"), String(localized: "系统电源日志"), root),
            (root.appending(path: "private/var/db/uuidtext"), String(localized: "系统日志索引"), root),
            (home.appending(path: "Library/Metadata/CoreSpotlight"), String(localized: "聚焦搜索索引"), home),
            (home.appending(path: "Library/Caches/CloudKit"), String(localized: "CloudKit 同步缓存"), home)
        ] {
            add(url, .systemManaged, title, String(localized: "由 macOS 自动管理，无需手动清理"), .openStorageSettings, anchor: anchor)
        }
    }

    private static func machineTitle(_ provider: String, _ name: String) -> String {
        String(localized: "\(provider)（\(name)）")
    }

    private mutating func discoverMachines() {
        let guidance = String(localized: "建议在对应虚拟化工具中删除不再使用的虚拟机或镜像")
        for (folder, ext, provider) in [
            ("Parallels", "pvm", "Parallels"), ("Documents/Parallels", "pvm", "Parallels"),
            ("Virtual Machines.localized", "vmwarevm", "VMware Fusion"),
            ("Documents/Virtual Machines.localized", "vmwarevm", "VMware Fusion"),
            ("Library/Containers/com.utmapp.UTM/Data/Documents", "utm", "UTM")
        ] {
            for url in children(home.appending(path: folder)) where url.pathExtension == ext {
                add(url, .virtualMachine, Self.machineTitle(provider, url.deletingPathExtension().lastPathComponent), guidance)
            }
        }
        let registry = home.appending(path: "Library/Preferences/Parallels/vmdirectorylist.desktop.xml")
        if let data = readMetadata(registry), let xml = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
           let values = try? xml.nodes(forXPath: "//text() | //@*") {
            for value in values {
                guard let path = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      path.hasPrefix("/") else { continue }
                var url = URL(fileURLWithPath: path, isDirectory: false).standardized
                while url.path != "/" && url.pathExtension != "pvm" { url.deleteLastPathComponent() }
                guard url.pathExtension == "pvm" else { continue }
                add(url, .virtualMachine, Self.machineTitle("Parallels", url.deletingPathExtension().lastPathComponent), guidance)
            }
        }
        for (folder, provider) in [("VirtualBox VMs", "VirtualBox"), (".lima", "Lima")] {
            for url in children(home.appending(path: folder)) {
                let marked = children(url, directories: false).contains {
                    provider == "Lima" ? $0.lastPathComponent == "lima.yaml" : $0.pathExtension == "vbox"
                }
                if marked { add(url, .virtualMachine, Self.machineTitle(provider, url.lastPathComponent), guidance) }
            }
        }
        for (path, provider) in [
            (".orbstack/data", "OrbStack"), ("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data", "OrbStack"),
            (".local/share/containers/podman/machine", "Podman"), (".tart/vms", "Tart"),
            ("Library/Containers/com.docker.docker/Data/vms", "Docker Desktop")
        ] {
            add(home.appending(path: path), .virtualMachine, String(localized: "\(provider) 虚拟磁盘"), guidance)
        }
    }
}

private func hasSymlinkComponent(from base: String, to path: String) -> Bool {
    var info = stat()
    guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else { return true }
    let prefix = base == "/" ? "/" : base + "/"
    guard path.hasPrefix(prefix) else { return false }
    var current = base == "/" ? "" : base
    for part in path.dropFirst(prefix.count).split(separator: "/") {
        current += "/" + part
        guard lstat(current, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else { return true }
    }
    return false
}

private func children(_ url: URL, directories: Bool = true) -> [URL] {
    guard !Task.isCancelled else { return [] }
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { return [] }
    guard let stream = fdopendir(fd) else { close(fd); return [] }
    defer { closedir(stream) }
    var result = [URL]()
    while !Task.isCancelled, let entry = readdir(stream) {
        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        var info = stat()
        guard name != ".", name != "..", fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == (directories ? S_IFDIR : S_IFREG) else { continue }
        result.append(url.appending(component: name, directoryHint: directories ? .isDirectory : .notDirectory))
    }
    return result
}

private func readMetadata(_ url: URL) -> Data? {
    guard !Task.isCancelled else { return nil }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return try? file.readToEnd()
}

private struct StorageSizer {
    let deadline: TimeInterval
    let allowPartial: Bool
    let cancelled: OSAllocatedUnfairLock<Bool>
    private var isCancelled: Bool { cancelled.withLock { $0 } }
    var links = Set<UInt64>()
    var clones = Set<UInt64>()
    var total: Int64 = 0
    var hadPartial = false
    var pending = [String]()

    private var timedOut: Bool {
        ProcessInfo.processInfo.systemUptime >= deadline
    }

    private var stopped: Bool {
        isCancelled || timedOut
    }

    mutating func measure(_ root: String) -> (bytes: Int64, isPartial: Bool) {
        var info = stat()
        guard !stopped, lstat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return (0, false) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 8)
        defer { buffer.deallocate() }
        pending.append(root)
        while let path = pending.popLast() {
            if isCancelled { return (0, false) }
            if timedOut {
                return total > 0 ? (total, true) : (0, false)
            }
            if !visit(path, device: info.st_dev, buffer: buffer) {
                if isCancelled { return (0, false) }
                if timedOut {
                    return total > 0 ? (total, true) : (0, false)
                }
                if !allowPartial { return (0, false) }
                hadPartial = true
            }
        }
        if isCancelled { return (0, false) }
        return (total, hadPartial || timedOut)
    }

    private mutating func visit(_ path: String, device: dev_t, buffer: UnsafeMutableRawBufferPointer) -> Bool {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return false }
        guard info.st_dev == device else { return true }

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR)
            | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_FILEID)
        request.fileattr = UInt32(ATTR_FILE_LINKCOUNT) | UInt32(ATTR_FILE_ALLOCSIZE)
        request.forkattr = UInt32(ATTR_CMNEXT_CLONEID) | UInt32(ATTR_CMNEXT_EXT_FLAGS)
        var options = UInt64(FSOPT_ATTR_CMN_EXTENDED)
        while !stopped {
            let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, options)
            if count < 0 && errno == EINVAL && options != 0 {
                options = 0
                request.forkattr = 0
                continue
            }
            guard count > 0 else { return count == 0 }
            var offset = 0
            for _ in 0..<count {
                guard offset <= buffer.count - 4, !isCancelled else { return false }
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard length >= 24, length <= buffer.count - offset else { return false }
                let record = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(buffer)[offset..<(offset + length)])
                if !consume(record, parent: path, device: device) {
                    if !allowPartial { return false }
                    hadPartial = true
                }
                offset += length
            }
        }
        return false
    }

    // Darwin packs only returned fields, aligned to four bytes even for 64-bit values.
    private mutating func consume(_ record: UnsafeRawBufferPointer, parent: String, device: dev_t) -> Bool {
        var cursor = 4
        func read<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            guard cursor <= record.count - MemoryLayout<T>.size else { return nil }
            defer { cursor += MemoryLayout<T>.size }
            return record.loadUnaligned(fromByteOffset: cursor, as: T.self)
        }
        guard let common = read(UInt32.self), read(UInt32.self) != nil, read(UInt32.self) != nil,
              let file = read(UInt32.self), let extended = read(UInt32.self) else { return false }
        if common & UInt32(ATTR_CMN_ERROR) != 0, read(UInt32.self) != 0 { return false }
        let reference = cursor
        guard common & UInt32(ATTR_CMN_NAME) != 0,
              let displacement = read(Int32.self), let size = read(UInt32.self) else { return false }
        if common & UInt32(ATTR_CMN_DEVID) != 0, read(Int32.self) != device { return true }
        guard common & UInt32(ATTR_CMN_OBJTYPE) != 0, let type = read(UInt32.self) else { return false }
        if type == 2 { // VDIR
            let start = reference + Int(displacement)
            let end = start + Int(size)
            guard start >= cursor, size > 1, end <= record.count, record[end - 1] == 0,
                  let name = String(bytes: record[start..<(end - 1)], encoding: .utf8),
                  name != ".", name != "..", !name.contains("/") else { return false }
            pending.append(parent + "/" + name)
            return true
        }
        guard type == 1 else { return true } // VREG only
        let id = common & UInt32(ATTR_CMN_FILEID) != 0 ? read(UInt64.self) : nil
        let linkCount = file & UInt32(ATTR_FILE_LINKCOUNT) != 0 ? read(UInt32.self) : nil
        guard file & UInt32(ATTR_FILE_ALLOCSIZE) != 0, let bytes = read(Int64.self), bytes > 0 else { return true }
        if let id, let linkCount, linkCount > 1, !links.insert(id).inserted { return true }
        if extended & UInt32(ATTR_CMNEXT_CLONEID) != 0, extended & UInt32(ATTR_CMNEXT_EXT_FLAGS) != 0,
           let clone = read(UInt64.self), let flags = read(UInt64.self),
           clone != 0, flags & 0x40 != 0, !clones.insert(clone).inserted { return true }
        total += bytes
        return true
    }
}
