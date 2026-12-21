import Darwin
import Foundation
import XCTest
@testable import JingCore

final class NativeCleanScannerTests: XCTestCase {
    private func temporaryHome() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let physical = try XCTUnwrap(realpath(url.path, nil))
        defer { free(physical) }
        return String(cString: physical)
    }

    private func write(_ path: String, bytes: Int = 8192) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 73, count: bytes).write(to: url)
    }

    func testEssentialsAndFullScan() async throws {
        let home = try temporaryHome()
        let scanner = NativeCleanScanner(home: home, installerRoots: [home + "/Downloads"])
        let cache = home + "/Library/Caches/JingFixture"
        let log = home + "/Library/Logs/JingFixture.log"
        let trash = home + "/.Trash/discarded"
        let npm = home + "/.npm/_cacache"
        let installer = home + "/Downloads/Fixture.dmg"
        let project = home + "/Projects/demo"
        try write(cache + "/payload")
        try write(log)
        try write(trash)
        try write(npm + "/content-v2/payload")
        try write(installer, bytes: 1025)
        try write(project + "/package.json")
        try write(project + "/dist/output", bytes: 1_200_000)

        let essentials = try await scanner.scan(full: false)
        let rows = Dictionary(uniqueKeysWithValues: essentials.items.map { ($0.path, $0) })
        XCTAssertEqual(rows[cache]?.policy, .recommended)
        XCTAssertGreaterThan(rows[cache]?.bytes ?? 0, 0)
        XCTAssertEqual(rows[log]?.reason, "log")
        XCTAssertEqual(rows[trash]?.reason, "trash")
        XCTAssertEqual(rows[trash]?.policy, .review)
        XCTAssertNil(rows[installer])
        XCTAssertFalse(essentials.items.contains { $0.path.hasPrefix(npm) })

        let full = try await scanner.scan()
        let image = try XCTUnwrap(full.items.first { $0.path == installer })
        XCTAssertEqual(image.bytes, 2048)
        XCTAssertEqual(image.reason, "installer")
        XCTAssertEqual(image.policy, .review)
        XCTAssertEqual(full.items.first { $0.path == project + "/dist" }?.reason, "purge")
        XCTAssertTrue(full.items.contains { $0.path.hasPrefix(npm) && $0.policy == .review })
    }

    func testPriorityCoverageAndRunningRows() async throws {
        let home = try temporaryHome()
        let scanner = NativeCleanScanner(home: home)
        func row(_ path: String, _ id: String, _ section: String = "App caches") -> RawCleanRecord {
            RawCleanRecord(identity: id, sizeKB: 10, sizeKnown: true, section: section, path: home + "/" + path)
        }
        try write(home + "/busy/sub/file")
        try write(home + "/setup.dmg")
        try FileManager.default.linkItem(atPath: home + "/setup.dmg", toPath: home + "/alias")
        var info = stat()
        XCTAssertEqual(lstat(home + "/setup.dmg", &info), 0)
        let installerID = CleanDisk.identity(info)
        let plan = try await scanner.plan([
            [row("setup.dmg", installerID, "Installers")],
            [row("dist", "inode:1:1", "Project purge")],
            [row("cached", installerID), row("dist//", "inode:1:2"), row("other", "inode:1:1"),
             row("a/b/c", "inode:1:3"), row("a", "inode:1:4"), row("a/b", "inode:1:5"),
             row("busy/sub", "running:Editor"), row("alias", "running:Editor"), row("busy", "running:Editor")]
        ], rules: .empty, hasFullDiskAccess: false)
        XCTAssertEqual(plan.items.map(\.path), ["setup.dmg", "dist", "a/b/c", "a", "a/b", "busy", "busy/sub"]
            .map { home + "/" + $0 })
        XCTAssertEqual(plan.items.prefix(2).map(\.reason), ["installer", "purge"])
        XCTAssertEqual(plan.items.first { $0.path == home + "/a/b/c" }?.coveredBy, home + "/a/b")
        XCTAssertEqual(plan.items.last?.coveredBy, home + "/busy")
        XCTAssertEqual(plan.items.last?.blockingAppName, "Editor")
        XCTAssertEqual(plan.items.last?.policy, .blocked)
        XCTAssertEqual(plan.knownBytes, 40 * 1024)
    }
}
