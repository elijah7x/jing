import Darwin
import Foundation
import XCTest
@testable import JingCore

final class FastDiskKitTests: XCTestCase {
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        try body(root)
    }

    private func blocks(_ url: URL) throws -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        return info.st_blocks
    }

    func testFileAndSymlink() throws {
        try withDirectory { root in
            let file = root.appendingPathComponent("payload")
            let link = root.appendingPathComponent("alias")
            try Data(repeating: 42, count: 65_537).write(to: file)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            XCTAssertEqual(FastDiskKit.physicalSizeKB(at: file.path), (try blocks(file) + 1) / 2)
            XCTAssertEqual(FastDiskKit.logicalSizeBytes(at: file.path), 65_537)
            XCTAssertEqual(FastDiskKit.physicalSizeKB(at: link.path), (try blocks(link) + 1) / 2)
            XCTAssertEqual(FastDiskKit.logicalSizeBytes(at: link.path), Int64(file.path.utf8.count))
            XCTAssertNil(FastDiskKit.physicalSizeKB(at: root.path, timeoutSeconds: 0))
            XCTAssertNil(FastDiskKit.physicalSizeKB(at: root.appendingPathComponent("missing").path))
        }
    }

    func testNestedDirectoryCountsHardLinksOnceAndDoesNotFollowSymlinks() throws {
        try withDirectory { root in
            let nested = root.appendingPathComponent("nested", isDirectory: true)
            let file = root.appendingPathComponent("original")
            let alias = nested.appendingPathComponent("hard link")
            let loop = nested.appendingPathComponent("back")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            try Data(repeating: 3, count: 131_073).write(to: file)
            try FileManager.default.linkItem(at: file, to: alias)
            try FileManager.default.createSymbolicLink(at: loop, withDestinationURL: root)
            let total = try [root, nested, file, loop].map(blocks).reduce(0, +)
            XCTAssertGreaterThan(try blocks(file), 0)
            XCTAssertEqual(FastDiskKit.physicalSizeKB(at: root.path), (total + 1) / 2)
        }
    }

    func testCacheHitAndDirectoryMtimeInvalidation() throws {
        try withDirectory { root in
            let defaultCache = DarwinRootListingCache()
            let scanCache = DarwinRootListingCache(cacheMutableMetadata: true)
            let file = root.appendingPathComponent("z")
            let manager = FileManager.default
            try Data([1]).write(to: file)
            let original = Date(timeIntervalSince1970: 1_700_000_000)
            try manager.setAttributes([.modificationDate: original], ofItemAtPath: root.path)
            let first = defaultCache.entries(in: root.path)
            XCTAssertEqual(first.map(\.name), ["z"])
            XCTAssertEqual(first.first?.logicalSize, 1)
            XCTAssertEqual(first.first?.isRegularFile, true)

            let scanFirst = scanCache.entries(in: root.path)
            XCTAssertEqual(scanFirst.first?.logicalSize, 1)

            // Modifying an existing child without changing parent mtime must be visible
            // immediately to default entries(in:), while structuralEntries / single-scan cache stay cached.
            try Data([1, 2]).write(to: file)
            try manager.setAttributes([.modificationDate: original.addingTimeInterval(10)], ofItemAtPath: file.path)
            try manager.setAttributes([.modificationDate: original], ofItemAtPath: root.path)
            let fresh = defaultCache.entries(in: root.path)
            XCTAssertEqual(fresh.first?.logicalSize, 2)
            XCTAssertEqual(fresh.first?.mtimeSec, 1_700_000_010)
            XCTAssertEqual(scanCache.entries(in: root.path), scanFirst)

            try manager.setAttributes([.modificationDate: original.addingTimeInterval(2)], ofItemAtPath: root.path)
            XCTAssertEqual(scanCache.entries(in: root.path).first?.logicalSize, 2)

            try manager.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: false)
            let updated = defaultCache.structuralEntries(in: root.path)
            XCTAssertEqual(updated.map(\.name), ["a", "z"])
            XCTAssertEqual(updated.first?.isDirectory, true)
            try Data([1, 2, 3]).write(to: file)
            scanCache.invalidate(directory: root.path)
            XCTAssertEqual(scanCache.entries(in: root.path).last?.logicalSize, 3)
        }
    }

    func testCaptureFindsCurrentProcess() throws {
        let snapshot = ProcessSnapshot.capture()
        let current = try XCTUnwrap(snapshot.entries.first { $0.pid == getpid() })
        XCTAssertFalse(current.executablePath.isEmpty)
        let name = (current.executablePath as NSString).lastPathComponent
        XCTAssertTrue(snapshot.matches(exactCommand: name.uppercased()))
        XCTAssertTrue(snapshot.matches(argumentSubstring: current.executablePath))
    }

    func testAppMatchingRespectsBundleBoundary() {
        let path = "/Applications/Code Helper.app/Contents/MacOS/Code Helper"
        let snapshot = ProcessSnapshot(entries: [
            .init(pid: 42, executablePath: path, commandName: "Code Helper", arguments: path + " --flag")
        ])
        XCTAssertFalse(snapshot.matches(exactCommand: "Code"))
        XCTAssertFalse(snapshot.isAppRunning(appPath: "/Applications/Code.app", executableName: "Code"))
        XCTAssertTrue(snapshot.isAppRunning(appPath: "/Applications/Code Helper.app"))
        XCTAssertTrue(snapshot.matches(argumentSubstring: "--FLAG"))
    }
}
