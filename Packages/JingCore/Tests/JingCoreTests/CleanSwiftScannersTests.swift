import Darwin
import Foundation
import XCTest
@testable import JingCore

final class CleanSwiftScannersTests: XCTestCase {
    private struct Fixture {
        let home: String

        init() throws {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let physical = try XCTUnwrap(realpath(url.path, nil))
            defer { free(physical) }
            home = String(cString: physical)
        }

        func remove() { try? FileManager.default.removeItem(atPath: home) }

        func write(_ path: String, _ bytes: Int = 0, old: Bool = false) throws {
            let url = URL(fileURLWithPath: home + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x73, count: bytes).write(to: url)
            if old {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                                       ofItemAtPath: url.path)
            }
        }

        var projects: String { home + "/Projects" }

        func projectFile(_ path: String, _ bytes: Int = 0, old: Bool = false) throws {
            try write("Projects/" + path, bytes, old: old)
        }

        func purge() async -> [RawCleanRecord] {
            await PurgeScanner(home: home) { _ in
                (Data("p\(getpid())\nfcwd\nn/\n".utf8), Self.processTable)
            }.scan(customRoots: [projects])
        }

        static var processTable: Data { Data("\(getpid()) 1 test-runner\n".utf8) }

        func report(snapshot: @escaping PurgeScanner.Snapshot) async -> (records: [RawCleanRecord], complete: Bool) {
            let rules = MoleWhitelistStore.shared.snapshot(home: home)
            return await PurgeScanner(home: home, snapshot: snapshot)
                .scanReport(context: CleanScanContext(home: home, whitelist: rules), rules: rules)
        }
    }

    func testSnapshotTimeoutFailsClosed() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.projectFile("demo/package.json")
        try f.projectFile("demo/dist/output", 1_200_000)
        let report = await f.report { _ in nil }
        XCTAssertFalse(report.complete)
        XCTAssertTrue(report.records.isEmpty)
    }

    func testUnparsableSnapshotFailsClosed() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.projectFile("demo/package.json")
        try f.projectFile("demo/dist/output", 1_200_000)
        let report = await f.report { _ in
            (Data("p\(getpid())\nfcwd\nn/\ninvalid\n".utf8), Fixture.processTable)
        }
        XCTAssertFalse(report.complete)
        XCTAssertTrue(report.records.isEmpty)
    }

    func testLsofWarningContinuations() {
        let warning = "lsof: WARNING: can't stat() apfs file system /volume\n  Output may be incomplete.\n"
        XCTAssertTrue(CleanDisk.acceptsLsofErrors(Data(warning.utf8)))
        XCTAssertFalse(CleanDisk.acceptsLsofErrors(Data((warning + "lsof: unexpected").utf8)))
        XCTAssertFalse(CleanDisk.acceptsLsofErrors(Data((warning + "\n  unexpected").utf8)))
    }

    func testPurgeTargetsAndSafety() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.projectFile("demo/package.json")
        for name in ["dist", "build", "coverage", ".next", ".output", "vendor", "bin", "other"] {
            try f.projectFile("demo/\(name)/output", 1_200_000)
        }
        try f.projectFile("demo/.nuxt/output", 512)
        try f.projectFile("demo/dist/nested/.git")
        try f.projectFile("demo/build/nested/.git", 1)
        try f.projectFile("demo/coverage/sub/wallet-keypair.json")
        try f.projectFile("demo/.next/Cargo.toml")
        try f.projectFile("unmarked/dist/output", 1_200_000)
        let rows = await f.purge()
        XCTAssertEqual(Set(rows.map(\.path)), [f.projects + "/demo/dist", f.projects + "/demo/.output"])
        XCTAssertTrue(rows.allSatisfy { $0.sizeKB >= 1024 && $0.sizeKnown && $0.section == "Project purge"
            && $0.count == 1 && $0.identity.hasPrefix("inode:") })
    }

    func testNodeInstallAgeLockAndEdits() async throws {
        let f = try Fixture()
        defer { f.remove() }
        for name in ["old", "recent", "edited", "unlocked"] {
            try f.projectFile(name + "/package.json")
            if name != "unlocked" { try f.projectFile(name + "/package-lock.json") }
            try f.projectFile(name + "/node_modules/pkg/main.js", 1_200_000, old: name != "edited")
            try f.projectFile(name + "/node_modules/.package-lock.json", old: name != "recent")
        }
        try f.projectFile("old/node_modules/.vite/chunk")
        let rows = await f.purge()
        XCTAssertEqual(rows.map(\.path), [f.projects + "/old/node_modules"])
    }

    func testSwiftPMAndRelocatedDerivedData() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.projectFile("swift/Package.swift")
        try f.projectFile("swift/.build/checkouts/dependency/.git/HEAD")
        try f.projectFile("swift/.build/repositories/dependency/pack", 1_200_000)
        try f.projectFile("swift/.build/arm64-apple-macosx/debug/object", 1_200_000)
        try f.projectFile("swift/.build/index-build/checkouts/pkg/info")
        try f.projectFile("swift/.build/index-build/out/index", 1_200_000)
        for name in ["relocated", "mixed"] {
            try f.projectFile(name + "/Build/products", 1_200_000)
            let plist = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": f.projects + "/App.xcworkspace"],
                                                            format: .binary, options: 0)
            try plist.write(to: URL(fileURLWithPath: f.projects + "/" + name + "/info.plist"))
        }
        try f.projectFile("mixed/notes.txt")
        let rows = await f.purge()
        XCTAssertEqual(Set(rows.map(\.path)), [f.projects + "/swift/.build/arm64-apple-macosx",
                                              f.projects + "/swift/.build/index-build/out", f.projects + "/relocated"])
    }

    func testInstallersAndLogicalSize() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.write("Downloads/Image.DMG", 1025)
        try f.write("Downloads/sub/Setup.pkg", 1024)
        try f.write("Downloads/sub/deep/Skip.iso", 42)
        try f.write("Downloads/broken.zip", 32)
        try f.write("Downloads/Bundle.mpkg/Contents/info")
        try FileManager.default.createSymbolicLink(atPath: f.home + "/Downloads/link.dmg",
                                                   withDestinationPath: f.home + "/Downloads/Image.DMG")
        try f.write("payload.pkg", 500)
        try f.write("notes.txt", 20)
        try f.write("image.iso", 500)
        for (name, input) in [("setup", "payload.pkg"), ("ordinary", "notes.txt"), ("iso-only", "image.iso")] {
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = URL(fileURLWithPath: f.home)
            zip.environment = ["HOME": f.home, "PATH": "/usr/bin:/bin"]
            zip.arguments = ["-q", "Downloads/" + name + ".zip", input]
            try zip.run()
            zip.waitUntilExit()
            XCTAssertEqual(zip.terminationStatus, 0)
        }
        let rows = await InstallerScanner(home: f.home).scan(scanRoots: [f.home + "/Downloads"])
        let sizes = Dictionary(uniqueKeysWithValues: rows.map { (($0.path as NSString).lastPathComponent, $0.sizeKB) })
        XCTAssertEqual(sizes, ["Image.DMG": 2, "Setup.pkg": 1, "setup.zip": 1])
        XCTAssertTrue(rows.allSatisfy { $0.section == "Installers" && $0.sizeKnown && $0.identity.hasPrefix("inode:") })
    }
}
