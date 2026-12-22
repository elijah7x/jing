import Foundation
import XCTest
@testable import JingCore

private struct RemnantFixture {
    let root: String
    var home: String { root + "/Users/test" }
    var scanner: UninstallRemnantScanner { .init(home: home, systemRoot: root) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try directory(home)
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    func directory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func write(_ path: String, _ data: Data) throws {
        let url = URL(fileURLWithPath: path)
        try directory(url.deletingLastPathComponent().path)
        try data.write(to: url)
    }

    func plist(_ path: String, _ fields: [String: Any]) throws {
        try write(path, PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0))
    }

    func app(_ name: String, _ id: String, token: String? = nil) throws -> JingAppInfo {
        let path = root + "/Applications/" + name + ".app"
        try plist(path + "/Contents/Info.plist", ["CFBundleIdentifier": id, "CFBundleExecutable": "FixtureProcess"])
        return JingAppInfo(path: path, name: name, bundleID: id, size: "",
                           source: token == nil ? "App" : "Homebrew", uninstallName: token ?? name)
    }

    func scan(_ app: JingAppInfo, others: [JingAppInfo] = []) async throws -> MolePlan {
        try await scanner.scan(app: app, installedApps: [app] + others)
    }
}

final class UninstallRemnantScannerTests: XCTestCase {
    func testItemContractAndBoundaries() async throws {
        let f = try RemnantFixture()
        defer { f.remove() }
        let app = try f.app("Moon Light", "org.acme.MoonLight")
        let library = f.home + "/Library/"
        let rows = [
            ("Caches/org.acme.MoonLight", "cache", "disposable"),
            ("Logs/MoonLight", "log", "disposable"),
            ("Application Support/Moon-Light", "data", "personalData"),
            ("Application Support/Moon_Light", "data", "personalData"),
            ("Application Support/Acme/MoonLight-Tools", "data", "personalData"),
            ("Containers/org.acme.MoonLight.extension", "container", "personalData"),
            ("Caches/SentryCrash/Moon Light", "cache", "disposable"),
            ("Caches/moon-light-updater", "cache", "disposable")
        ]
        for row in rows { try f.directory(library + row.0) }
        try f.directory(library + "Containers/org.acme.MoonLightOther")
        try f.directory(library + "Application Support/Acme/MoonLightOther")
        let settings = library + "Preferences/ByHost/org.acme.MoonLight.123.plist"
        try f.plist(settings, [:])
        let plan = try await f.scan(app)
        XCTAssertEqual(plan.items.count, rows.count + 2)
        let first = try XCTUnwrap(plan.items.first)
        XCTAssertEqual(first.path, app.path)
        XCTAssertEqual(first.section, "app")
        XCTAssertEqual(first.reason, "immediate")
        XCTAssertEqual(first.availability, .immediate)
        XCTAssertEqual(first.policy, .recommended)
        XCTAssertEqual(plan.items.first(where: { $0.path == settings })?.section, "settings")
        for (relative, section, reason) in rows {
            let item = try XCTUnwrap(plan.items.first { $0.path == library + relative })
            XCTAssertEqual(item.section, section)
            XCTAssertEqual(item.reason, reason)
            XCTAssertEqual(item.policy, reason == "disposable" ? .recommended : .review)
            XCTAssertEqual(item.availability, .immediate)
            XCTAssertEqual(item.bundleID, app.bundleID)
            XCTAssertEqual(item.count, 1)
            XCTAssertNil(item.coveredBy)
        }
        XCTAssertEqual(plan.knownBytes, plan.items.compactMap(\.bytes).reduce(0, +))
        XCTAssertEqual(plan.unknownSizes, plan.items.filter { $0.bytes == nil }.count)
    }

    func testDefaultPersonalDataPolicy() async throws {
        let f = try RemnantFixture()
        defer { f.remove() }
        let id = "org.acme.MoonLight"
        let app = try f.app("Moon Light", id)
        for key in [id + ".Widget", "org.acme.Shared"] {
            try f.plist(app.path + "/Contents/PlugIns/" + key + ".appex/Contents/Info.plist",
                        ["CFBundleIdentifier": key])
        }
        let cases: [(String, MolePolicy, String)] = [
            ("Preferences/" + id + ".plist", .recommended, "personalData"),
            ("Application Support/" + id, .recommended, "personalData"),
            ("Containers/" + id + ".Widget", .recommended, "personalData"),
            ("Containers/org.acme.Shared", .review, "personalData"),
            ("Containers/" + id + ".Other", .review, "personalData"),
            ("Application Support/Moon-Light", .review, "personalData"),
            ("Preferences/ByHost/" + id + ".123.plist", .review, "personalData"),
            ("Group Containers/TEAM." + id + ".shared", .review, "personalData"),
            ("Caches/" + id, .recommended, "disposable"),
            ("Logs/MoonLight", .recommended, "disposable")
        ]
        let library = f.home + "/Library/"
        for (relative, _, _) in cases {
            if relative.hasSuffix(".plist") { try f.plist(library + relative, [:]) }
            else { try f.directory(library + relative) }
        }
        let plan = try await f.scan(app)
        for (relative, policy, reason) in cases {
            let item = try XCTUnwrap(plan.items.first { $0.path == library + relative }, relative)
            XCTAssertEqual(item.policy, policy, relative)
            XCTAssertEqual(item.reason, reason, relative)
        }
    }

    func testDataHoldbacks() async throws {
        let f = try RemnantFixture()
        defer { f.remove() }
        for (name, id, relative) in [
            ("Chrome", "com.google.Chrome", "Library/Application Support/Google/Chrome Beta"),
            ("Firefox", "org.mozilla.firefox", "Library/Application Support/Firefox"),
            ("Arc", "company.thebrowser.Browser", "Library/Application Support/Arc"),
            ("Arc", "company.thebrowser.Browser", "Library/WebKit/company.thebrowser.Browser"),
            ("UTM", "com.utmapp.UTM", "Library/Containers/com.utmapp.UTM"),
            ("Whisky", "com.isaacmarovitz.Whisky", "Library/Containers/com.isaacmarovitz.Whisky"),
            ("LM Studio", "ai.lmstudio.app", ".cache/lm-studio"),
            ("OpenEmu", "org.openemu.OpenEmu", "Library/Application Support/OpenEmu"),
            ("Desk", "org.test.Desk", "Library/Group Containers/TEAM.org.test.Desk.shared")
        ] {
            let app = try f.app(name, id)
            let path = f.home + "/" + relative
            try f.directory(path)
            let plan = try await f.scan(app)
            let item = try XCTUnwrap(plan.items.first { $0.path == path }, relative)
            XCTAssertEqual(item.policy, .review, relative)
            XCTAssertEqual(item.reason, "personalData", relative)
        }
    }

    func testSharedRemnantsAndSystemHelpers() async throws {
        let f = try RemnantFixture()
        defer { f.remove() }
        let app = try f.app("Orbit Beta", "org.vendor.orbit")
        let daemon = f.root + "/Library/LaunchDaemons/org.vendor.orbit.helper.plist"
        try f.plist(daemon, [:])
        try f.plist(f.root + "/Library/LaunchDaemons/org.vendor.orbital.plist", [:])
        let cache = f.home + "/Library/Caches/org.vendor.orbit"
        let family = f.home + "/Library/Application Support/Orbit"
        try f.directory(cache)
        try f.directory(family)
        let solo = try await f.scan(app)
        let helper = try XCTUnwrap(solo.items.first { $0.path == daemon })
        XCTAssertEqual(helper.section, "helper")
        XCTAssertEqual(helper.availability, .adminRequired)
        XCTAssertEqual(helper.policy, .review)
        XCTAssertEqual(helper.reason, "adminRequired")
        XCTAssertTrue(solo.items.contains { $0.path == family })
        XCTAssertFalse(solo.items.contains { $0.path.hasSuffix("orbital.plist") })
        let channel = try f.app("Orbit", "org.other.app")
        let copy = try f.app("Another", "ORG.vendor.orbit.pro")
        for other in [channel, copy] {
            let plan = try await f.scan(app, others: [other])
            XCTAssertEqual(plan.items.first?.reason, "sharedDataKept")
            for path in [cache, daemon] {
                let row = try XCTUnwrap(plan.items.first { $0.path == path })
                XCTAssertEqual(row.policy, .blocked)
                XCTAssertEqual(row.reason, "shared")
                XCTAssertEqual(row.availability, .protected)
                XCTAssertThrowsError(try plan.selected(paths: [path]))
            }
            if other == channel { XCTAssertFalse(plan.items.contains { $0.path == family }) }
        }
    }

    func testMetadataAndProgramOwnership() async throws {
        let f = try RemnantFixture()
        defer { f.remove() }
        let app = try f.app("Beacon", "org.test.beacon")
        let library = f.home + "/Library/"
        let container = library + "Containers/" + UUID().uuidString
        try f.plist(container + "/.com.apple.containermanagerd.metadata.plist", ["MCMMetadataIdentifier": app.bundleID])
        let helper = app.path + "/Contents/MacOS/agent"
        try f.write(helper, Data())
        let agent = library + "LaunchAgents/other.plist"
        try f.plist(agent, ["ProgramArguments": [helper]])
        try f.plist(library + "LaunchAgents/decoy.plist", ["Label": app.bundleID, "Program": f.root + "/other"])
        let manifest = library + "Application Support/Vendor/Browser/NativeMessagingHosts/host.json"
        try f.write(manifest, JSONSerialization.data(withJSONObject: ["path": helper]))
        try f.plist(app.path + "/Contents/PlugIns/Foo.appex/Contents/Info.plist", ["CFBundleIdentifier": "org.test.foo"])
        let embedded = library + "Caches/org.test.foo"
        try f.directory(embedded)
        let report = library + "Logs/DiagnosticReports/FixtureProcess Helper-01.ips"
        try f.write(report, Data())
        let plan = try await f.scan(app)
        XCTAssertEqual(Set(plan.items.map(\.path)), [app.path, agent, container, embedded, report, manifest])
    }

    func testCaskRequiresOneDistinctArtifact() async throws {
        let f = try RemnantFixture()
        defer { f.remove() }
        let app = try f.app("Moon", "org.test.moon", token: "moon")
        let receipt = f.root + "/opt/homebrew/Caskroom/moon/.metadata/INSTALL_RECEIPT.json"
        for names in [[], ["Moon.app"], ["Moon.app", "Sun.app"]] {
            let data = try JSONSerialization.data(withJSONObject: ["uninstall_artifacts": names.map { ["app": [$0]] }])
            try f.write(receipt, data)
            let plan = try await f.scan(app)
            XCTAssertEqual(plan.items.first?.reason, names.count == 1 ? "homebrew" : "immediate")
        }
    }

    func testEligibilityAndOfficialUninstaller() async throws {
        let f = try RemnantFixture()
        defer { f.remove() }
        for (id, code) in [("com.apple.finder", Int32(77)), ("org..invalid", 65)] {
            let app = try f.app("Sample", id)
            do {
                _ = try await f.scan(app)
                XCTFail("Accepted \(id)")
            } catch let error as PlanError { XCTAssertEqual(error, .failed(code)) }
        }
        let vendor = try f.app("Protect", "com.jamf.protect")
        let plan = try await f.scan(vendor)
        XCTAssertEqual(plan.items.count, 1)
        XCTAssertEqual(plan.items.first?.policy, .blocked)
        XCTAssertEqual(plan.items.first?.reason, "officialUninstaller")
        XCTAssertEqual(plan.items.first?.availability, .protected)

        // Renamed .app whose CFBundleName or CFBundleDisplayName matches an official uninstaller rule.
        for key in ["CFBundleName", "CFBundleDisplayName"] {
            let renamedPath = f.root + "/Applications/Helper-\(key).app"
            try f.plist(renamedPath + "/Contents/Info.plist", [
                "CFBundleIdentifier": "org.renamed.\(key.lowercased())",
                key: "GlobalProtect"
            ])
            let renamed = JingAppInfo(path: renamedPath, name: "Helper-\(key)",
                                      bundleID: "org.renamed.\(key.lowercased())", size: "")
            let renamedPlan = try await f.scan(renamed)
            XCTAssertEqual(renamedPlan.items.count, 1)
            XCTAssertEqual(renamedPlan.items.first?.policy, .blocked)
            XCTAssertEqual(renamedPlan.items.first?.reason, "officialUninstaller")
        }

        // PlayCover flat bundle resolves root Info.plist for AppStamp and preview scanning.
        let playPath = f.home + "/Library/Containers/io.playcover.PlayCover/Applications/com.game.play.app"
        try f.plist(playPath + "/Info.plist", ["CFBundleIdentifier": "com.game.play"])
        XCTAssertEqual(AppStamp.infoPlistPath(for: playPath, home: f.home), playPath + "/Info.plist")
        let playApp = JingAppInfo(path: playPath, name: "PlayGame", bundleID: "com.game.play", size: "")
        let playPlan = try await f.scan(playApp)
        XCTAssertEqual(playPlan.items.first?.path, playPath)
        XCTAssertEqual(playPlan.items.first?.policy, .recommended)
    }
}
