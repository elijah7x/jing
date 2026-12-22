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

extension NativeCleanScannerTests {
    private func fixture(_ home: String, ids: Set<String>? = [], complete: Bool = true) -> CleanScanContext {
        CleanScanContext(home: home, whitelist: .empty, processes: .init(entries: [], complete: complete),
                         installedBundleIDs: ids, listingCache: DarwinRootListingCache(), hasFullDiskAccess: true)
    }

    func testInventoryAndSpotlightFailuresKeepOrphans() throws {
        let home = try temporaryHome()
        let cache = home + "/Library/Caches/com.jingfixture.gone"
        let vm = home + "/Library/Application Support/Claude/vm_bundles/test.bundle"
        for path in [cache, vm] {
            try write(path + "/data")
            for entry in [path + "/data", path] {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86400)],
                                                       ofItemAtPath: entry)
            }
        }
        let scanner = CleanAppsAndLeftoversScanner()
        let unknown = fixture(home, ids: nil)
        XCTAssertTrue(scanner.scanAppLeftovers(context: unknown, environment: [:]) { _ in
            XCTFail("Incomplete inventory must skip Spotlight")
            return Data()
        }.isEmpty)
        XCTAssertTrue(unknown.issues.values.contains(.appInventory))
        let known = fixture(home)
        XCTAssertTrue(scanner.scanAppLeftovers(context: known, environment: [:]) { _ in nil }.isEmpty)
        XCTAssertTrue(known.issues.values.contains(.appInventory))
        let rows = scanner.scanAppLeftovers(context: fixture(home), environment: [:]) { _ in Data() }
        XCTAssertTrue(rows.contains { $0.path == cache })
        XCTAssertTrue(rows.contains { $0.path == vm })
    }

    func testOrphanAgeAndZeroAllocation() throws {
        let home = try temporaryHome()
        let path = home + "/Library/Caches/com.jingfixture.orphan"
        try write(path)
        try write(path + ".empty", bytes: 0)
        let scanner = CleanAppsAndLeftoversScanner()
        XCTAssertTrue(scanner.scanAppLeftovers(context: fixture(home), environment: [:]) { _ in Data() }.isEmpty)
        let rows = scanner.scanAppLeftovers(context: fixture(home), environment: ["MOLE_ORPHAN_AGE_DAYS": "0"]) { _ in Data() }
        XCTAssertEqual(rows.map(\.path), [path])
        XCTAssertGreaterThan(rows.first?.sizeKB ?? 0, 0)
    }

    func testUnknownProcessTableProtectsTargets() throws {
        let home = try temporaryHome()
        let context = fixture(home, complete: false)
        XCTAssertTrue(context.issues.values.contains(.processState))
        XCTAssertTrue(context.isProcessRunning(exactCommand: "Mail"))
        XCTAssertTrue(context.isProcessRunning(substring: "/Claude.app/"))
        XCTAssertTrue(context.processes.isAppRunning(appPath: home + "/Applications/Test.app"))
        let path = home + "/Library/Caches/com.utmapp.UTM/file"
        try write(path)
        XCTAssertFalse(CleanAppsAndLeftoversScanner().scanVirtualization(context: context).contains { $0.path == path })
    }

    func testFlutterSiblingsAndNestedRepositories() async throws {
        let home = try temporaryHome()
        let project = home + "/Projects/sample"
        let dart = project + "/.dart_tool"
        let build = project + "/build"
        try write(dart + "/data")
        try write(build + "/output")
        func paths() async -> Set<String> {
            let rows = await CleanDeveloperScanner().scanDeveloperTools(context: fixture(home))
            return Set(rows.map(\.path))
        }
        let initial = await paths()
        XCTAssertTrue(initial.contains(build))
        try write(build + "/vendor/.git/config")
        let nested = await paths()
        XCTAssertFalse(nested.contains(build))
        XCTAssertTrue(nested.contains(dart))
        try FileManager.default.removeItem(atPath: build + "/vendor")
        try write(project + "/.git")
        let unknown = await paths()
        XCTAssertTrue(unknown.isDisjoint(with: [build, dart]))
        guard CleanDisk.hasDeveloperTools else { return }
        try FileManager.default.removeItem(atPath: project + "/.git")
        for args in [["init", "-q"], ["add", "-f", ".dart_tool/data"]] {
            _ = try XCTUnwrap(CleanDisk.run("/usr/bin/git", ["-C", project] + args,
                                            until: CleanDisk.now + 5, home: home))
        }
        let tracked = await paths()
        XCTAssertTrue(tracked.isDisjoint(with: [build, dart]))
    }

    func testProjectDepthAndTimeout() async throws {
        let home = try temporaryHome()
        let base = home + "/Projects/1/2/3/4/5/6/7/8"
        try write(base + "/__pycache__/file.pyc")
        try write(base + "/9/__pycache__/file.pyc")
        let rows = await CleanDeveloperScanner().scanDeveloperTools(context: fixture(home))
        XCTAssertTrue(rows.contains { $0.path == base + "/__pycache__" })
        XCTAssertFalse(rows.contains { $0.path == base + "/9/__pycache__" })
        let context = fixture(home)
        _ = await CleanDeveloperScanner(projectTimeout: 0).scanDeveloperTools(context: context)
        XCTAssertTrue(context.issues.values.contains(.unreadable))
    }

    func testFinderCapAndIncompleteTraversal() throws {
        let home = try temporaryHome()
        let whitelist = home + "/.config/mole/whitelist"
        try write(whitelist)
        try "# mole_whitelist_format=2\n".write(toFile: whitelist, atomically: true, encoding: .utf8)
        for i in 0...500 { try write(home + "/dir\(i)/.DS_Store", bytes: 1) }
        let scanner = CleanUserCachesScanner()
        let rows = scanner.scanUserEssentials(context: fixture(home)).filter { $0.path.hasSuffix("/.DS_Store") }
        XCTAssertEqual(rows.count, 500)
        XCTAssertTrue(rows.allSatisfy { $0.sizeKB == 1 })
        let denied = home + "/zzz"
        try write(denied + "/.DS_Store")
        guard geteuid() != 0 else { return }
        XCTAssertEqual(chmod(denied, 0), 0)
        defer { _ = chmod(denied, 0o700) }
        let context = fixture(home)
        XCTAssertFalse(scanner.scanUserEssentials(context: context).contains { $0.path.hasSuffix("/.DS_Store") })
        XCTAssertTrue(context.issues.values.contains(.unreadable))
    }

    func testUnreadableWhitelistFailsClosed() async throws {
        let home = try temporaryHome()
        try write(home + "/.config/mole/whitelist/child")
        let result = try await NativeCleanScanner(home: home).scan(full: false)
        XCTAssertTrue(result.items.isEmpty)
        XCTAssertEqual(result.issues, [.whitelist])
    }
}
