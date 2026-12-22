import Foundation
import XCTest
@testable import JingCore

final class AppInventoryScannerTests: XCTestCase, @unchecked Sendable {
    private struct Fixture {
        let home: String
        let store: AppListCacheStore
        var root: String { home + "/Applications" }
        var file: String { home + "/cache/v1.json" }
        var scanner: AppInventoryScanner {
            AppInventoryScanner(home: home, vendorRevision: "fixture", systemAppsRoots: [root],
                                cacheStore: store, languages: ["zh-Hans-CN", "en-US"],
                                caskrooms: [home + "/Caskroom"])
        }

        init() throws {
            let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            home = base.path
            store = AppListCacheStore(url: base.appending(path: "cache/v1.json"))
            try mkdir(root)
        }

        func remove() { try? FileManager.default.removeItem(atPath: home) }

        func mkdir(_ path: String) throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }

        func write(_ text: String, _ path: String) throws {
            try mkdir((path as NSString).deletingLastPathComponent)
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }

        func info(_ path: String, _ fields: [String: Any]) throws {
            try mkdir((path as NSString).deletingLastPathComponent)
            let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }

        @discardableResult
        func app(_ relative: String, _ id: String, _ extra: [String: Any] = [:]) throws -> String {
            let path = root + "/" + relative
            var fields = extra
            fields["CFBundleIdentifier"] = id
            try info(path + "/Contents/Info.plist", fields)
            return path
        }

        func link(_ path: String, to target: String) throws {
            try mkdir((path as NSString).deletingLastPathComponent)
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        }

        func scan(_ prior: AppListCache? = nil) async -> AppInventoryScanResult {
            await scanner.scan(existingCache: prior, resolveMissingSizes: false)
        }
    }

    func testInventoryCompleteness() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try FileManager.default.removeItem(atPath: f.root)
        let missing = await f.scan()
        XCTAssertTrue(missing.isComplete)
        let cached = await f.scanner.loadCached()
        XCTAssertEqual(cached?.isComplete, false)

        try f.mkdir(f.root)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.root)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.root) }
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: f.root), "Process can bypass permissions")
        let unreadable = await f.scan()
        XCTAssertFalse(unreadable.isComplete)
    }

    func testWalkAndEligibility() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let direct = try f.app("Top.APP", "demo.top", ["LSBackgroundOnly": true])
        let second = try f.app("A/B.app", "demo.b")
        let third = try f.app("A/B/C.App", "demo.c")
        let hidden = try f.app(".Hidden.app", "demo.hidden")
        let allowed = try f.app("Xcode.app", "com.apple.dt.Xcode")
        try f.app("Top.APP/Contents/Inside.app", "demo.inside")
        try f.app("A/B/C/Fourth.app", "demo.fourth")
        try f.app(".updater/New.app", "demo.new")
        try f.app("Finder.app", "com.apple.finder")
        try f.app("Agent.app", "com.apple.security.agent")
        try f.app("A/Background.app", "demo.agent", ["LSBackgroundOnly": "YES"])
        try f.app("A/Daemon.app", "demo.daemon", ["LSBackgroundOnly": true])
        try f.app("Invalid|Name.app", "demo.pipe")
        let result = await f.scan()
        XCTAssertEqual(Set(result.apps.map(\.path)), Set([direct, second, third, hidden, allowed]))
    }

    func testSymlinksAndDuplicates() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let visible = try f.app("Demo.app", "demo")
        let variant = try f.app("Demo 2.app", "demo")
        try f.app(".Shadow.app", "demo")
        try f.app("A/Demo.app", "demo")
        try f.mkdir(f.root + "/A/Missing.app")
        try f.mkdir(f.root + "/B/Missing.app")
        try f.info(f.home + "/External/Real.app/Contents/Info.plist", ["CFBundleIdentifier": "external"])
        try f.link(f.root + "/Relative.app", to: "../External/Real.app")
        try f.link(f.root + "/Absolute.app", to: f.home + "/External/Real.app")
        try f.link(f.root + "/Duplicate.app", to: visible)
        try f.link(f.root + "/Broken.app", to: "../no-such")
        try f.link(f.root + "/Folder", to: "../External")
        let result = await f.scan()
        XCTAssertEqual(Set(result.apps.map(\.path)), Set([visible, variant, f.root + "/A/Missing.app",
            f.root + "/B/Missing.app", f.root + "/Relative.app", f.root + "/Absolute.app"]))
        XCTAssertEqual(result.stampsByPath[f.root + "/Relative.app"]?.linkTarget, "../External/Real.app")
    }

    func testLocalizedNamesAndSteam() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let game = try f.app("Game.app", "game", ["CFBundleExecutable": "run", "CFBundleName": "Fallback"])
        try f.write(#""CFBundleDisplayName" = "游戏|中文";"#,
                    game + "/Contents/Resources/zh_Hans.lproj/InfoPlist.strings")
        let ordinary = try f.app("Editor 3.app", "editor", ["CFBundleDevelopmentRegion": "English"])
        try f.info(ordinary + "/Contents/Resources/Base.lproj/InfoPlist.strings", ["CFBundleName": "Editor"])
        for (path, command) in [(game + "/Contents/MacOS/run", ""), (ordinary + "/Contents/MacOS/Editor 3", "echo more\n")] {
            try f.write("#!/usr/bin/env bash\n# shortcut\n" + command + "exec /usr/bin/open 'steam://run/123'\n", path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
        let result = await f.scan()
        let wrapper = try XCTUnwrap(result.apps.first { $0.path == game })
        XCTAssertEqual(wrapper.name, "游戏-中文")
        XCTAssertEqual(wrapper.size, "N/A (Steam-managed)")
        let editor = try XCTUnwrap(result.apps.first { $0.path == ordinary })
        XCTAssertEqual(editor.name, "Editor 3")
        XCTAssertNotEqual(editor.size, "N/A (Steam-managed)")
    }

    func testPlayCoverReceiptsAndBrew() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let ios = f.home + "/Library/Containers/io.playcover.PlayCover/Applications/iOS.app"
        try f.info(ios + "/Info.plist", ["CFBundleIdentifier": "ios", "CFBundleName": "Mobile"])
        try f.link(f.root + "/PlayCover/Alias.app/Info.plist", to: ios + "/Info.plist")
        let pkg = f.home + "/Other/Pkg.app"
        try f.mkdir(pkg)
        let cache = f.home + "/.cache/mole/"
        try f.write("#receipts:fixture\n" + pkg + "\n", cache + "pkg_receipt_apps_v2")
        try f.write(pkg + "|0|1024|0|0|pkg.id|Pkg|old\n", cache + "uninstall_app_metadata_v6")
        let brew = try f.app("Tool.app", "tool")
        try f.link(f.home + "/Caskroom/tool@beta/1/Tool.app", to: brew)
        let result = await f.scan()
        XCTAssertEqual(Set(result.apps.map(\.path)), Set([ios, pkg, brew]))
        XCTAssertEqual(result.apps.first { $0.path == ios }?.name, "Mobile")
        XCTAssertEqual(result.apps.first { $0.path == pkg }?.bundleID, "pkg.id")
        XCTAssertEqual(result.apps.first { $0.path == pkg }?.size, "1.0MB")
        XCTAssertEqual(result.apps.first { $0.path == brew }?.uninstallName, "tool@beta")
        try f.link(f.home + "/Caskroom/other/1/Tool.app", to: brew)
        let changed = await f.scan(result.cache)
        XCTAssertEqual(changed.apps.first { $0.path == brew }?.source, "App")
    }

    func testPersistentCacheAndIncrementalRefresh() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let a = try f.app("A.app", "one")
        let b = try f.app("B.app", "two")
        let initial = await f.scan()
        XCTAssertFalse(initial.fromCache)
        let attrs = try FileManager.default.attributesOfItem(atPath: f.file)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        let wrong = await f.store.load(expectedVendorRevision: "different",
                                       expectedLanguageSignature: initial.cache.languageSignature)
        XCTAssertNil(wrong)
        let loaded = await f.scanner.loadCached()
        XCTAssertEqual(loaded?.fromCache, true)
        XCTAssertEqual(loaded?.apps, initial.apps)
        var cache = try XCTUnwrap(loaded?.cache)
        let index = try XCTUnwrap(cache.entries.firstIndex { $0.app.path == b })
        cache.entries[index].sizeKB = 12345
        try f.app("A.app", "changed")
        let refreshed = await f.scan(cache)
        XCTAssertNotEqual(initial.stampsByPath[a], refreshed.stampsByPath[a])
        XCTAssertEqual(refreshed.stampsByPath[a]?.bundleID, "changed")
        XCTAssertEqual(initial.stampsByPath[b], refreshed.stampsByPath[b])
        XCTAssertEqual(refreshed.cache.entries.first { $0.app.path == b }?.sizeKB, 12345)
        try FileManager.default.removeItem(atPath: a)
        let filtered = await f.scanner.loadCached()
        XCTAssertEqual(filtered?.apps.map(\.path), [b])
        await f.store.clear()
        let cleared = await f.scanner.loadCached()
        XCTAssertNil(cleared)
    }

    func testLegacyJSONAndDecimalSizes() throws {
        let json = #"{"path":"/A.app","name":"A","bundle_id":"a","size":"--"}"#
        let app = try JSONDecoder().decode(JingAppInfo.self, from: Data(json.utf8))
        XCTAssertEqual(app.source, "App")
        XCTAssertEqual(app.uninstallName, "")
        XCTAssertEqual(AppInventoryScanner.formatDecimalSize(kb: 0), "--")
        XCTAssertEqual(AppInventoryScanner.formatDecimalSize(kb: 500), "512KB")
        XCTAssertEqual(AppInventoryScanner.formatDecimalSize(kb: 977), "1.0MB")
        XCTAssertEqual(AppInventoryScanner.formatDecimalSize(kb: 1048576), "1.07GB")
    }
}
