import Foundation
import Testing
@testable import JingCore

private func records(_ rows: [[String]]) -> Data {
    Data(rows.flatMap { $0 }.flatMap { Array($0.utf8) + [0] })
}

private func row(_ path: String, size: String = "12", parent: String = "") -> [String] {
    ["inode:1:2", size, "1", "true", "Test", path, parent]
}

private func clean(_ data: Data) throws -> MolePlan {
    try .parseClean(data, home: "/home")
}

@Test func respectsNestedSelectionAndCoverage() throws {
    let parent = "/home/Library/Caches/Some App"
    let child = parent + "/sub\nfolder"
    let plan = try clean(records([row(parent), row(child, size: "4", parent: parent)]))
    #expect(plan.knownBytes == 12 * 1024)
    #expect(plan.items.last?.path == child)
    #expect(throws: PlanError.unsafeSelection) { try plan.selected(paths: [parent]) }
    #expect(throws: PlanError.unsafeSelection) { try plan.selected(paths: ["/tmp/missing"]) }
    let both = try plan.selected(paths: [parent, child])
    #expect(both.map(\.path) == [parent])
    let only = try plan.selected(paths: [child])
    #expect(only.map(\.path) == [child])
}

@Test func rejectsDamagedAndAmbiguousRecords() {
    let example = row("/home/cache")
    let big = String(Int64.max / 1024)
    for data in [records([example]).dropLast(), records([example, example]),
                 records([row("relative")]), records([row("/home/../escape")]),
                 records([row("/home", size: "-1")]), records([row("/home", size: String(Int64.max))]),
                 records([row("/one", size: big), row("/two", size: big)]),
                 records([row("/a/b", parent: "/another")]), Data([255,0])] {
        #expect(throws: PlanError.self) { try clean(Data(data)) }
    }
}

@Test func distinguishesZeroUnknownAndTrash() throws {
    let empty = try clean(Data())
    #expect(empty.items.isEmpty)
    var unknown = row("/home/unknown")
    unknown[3] = "false"
    let plan = try clean(records([unknown, row("/home/.Trash/old", size: "0")]))
    #expect(plan.unknownSizes == 1)
    #expect(plan.items[0].bytes == nil)
    #expect(plan.items[1].bytes == 0)
    #expect(plan.items[1].policy == .review)
    #expect(plan.items[1].availability == .immediate)
    #expect(plan.items[1].reason == "trash")
    let selected = try plan.selected(paths: ["/home/.Trash/old"])
    #expect(selected.map(\.path) == ["/home/.Trash/old"])
}

@Test func communicationItemsDefaultToReviewAcrossSections() throws {
    let home = "/Users/lark"
    let cases: [(String, String, MolePolicy)] = [
        ("Apps & utilities", "Library/Containers/com.tencent.xinWeChat/Data/Documents/app_data/log/mm_20260528.xlog", .review),
        ("Application Support", "Library/Application Support/LarkShell/GraphiteDawnCache/data_1", .review),
        ("Communication", "Library/Logs/Legcord/session.log", .review),
        ("App caches", "Library/Caches/com.tencent.WeWorkMac/blob", .review),
        ("App caches", "Library/Caches/com.skype.skype/cache.db", .review),
        ("App caches", "Library/Caches/com.tencent.meeting/cache.db", .review),
        ("App caches", "Library/Application Support/legcord/Cache/data_0", .review),
        ("App caches", "Library/Caches/dd.work.exclusive4aliding/data", .review),
        ("App caches", "Library/Caches/com.tencent.qq/avatar", .review),
        ("App caches", "Library/Caches/com.tencent.QQMusic/song", .recommended),
        ("Browsers", "Library/Caches/com.tencent.QQBrowser3/cache", .recommended),
        ("Developer tools", ".cache/opencode/npm", .recommended),
        ("Application Support", "Library/Application Support/Cursor/logs/foo", .recommended),
        ("Application Support", "Library/Application Support/Cursor/logs/slack", .recommended),
        ("App caches", "Library/Caches/Example", .recommended)
    ]
    let data = records(cases.map { section, path, _ in
        ["inode:1:2", "12", "1", "true", section, home + "/" + path, ""]
    })
    let plan = try MolePlan.parseClean(data, home: home)
    #expect(plan.items.map(\.policy) == cases.map { $0.2 })
    #expect(plan.items.allSatisfy { $0.availability == .immediate })
    #expect(plan.items.prefix(3).map(\.reason) == ["cache", "cache", "log"])
}

@Test func protectsSharedUninstallData() throws {
    let app = ["app","/Applications/Test.app","org.jing.Test","recommended","immediate","1"]
    let prefs = ["settings","/home/preferences","org.jing.Test","review","personalData","unknown"]
    var shared = ["container","/home/group","org.jing.Test","blocked","shared","2"]
    let plan = try MolePlan.parseUninstall(records([app,prefs,shared]))
    #expect(throws: PlanError.unsafeSelection) { try plan.selected(paths: [shared[1]]) }
    let kept = try plan.selected(paths: [prefs[1]])
    #expect(kept.first?.policy == .review)
    shared[3] = "guess"
    #expect(throws: PlanError.malformed) { try MolePlan.parseUninstall(records([app,shared])) }
}

@Test func executionStatusIsSeparateFromRecommendation() throws {
    let plan = try MolePlan.parseUninstall(records([
        ["app", "/Applications/Test.app", "org.jing.Test", "recommended", "running", "1"],
        ["helper", "/Library/Helpers/Test", "org.jing.Test", "blocked", "system", "unknown"]
    ]))
    #expect(plan.items[0].policy == .recommended)
    #expect(plan.items[0].availability == .running)
    #expect(plan.items[1].availability == .protected)
    var systemRow = row("/Library/Caches/SystemCache")
    systemRow[4] = "System"
    var timeMachineRow = row("/Volumes/Disk/.MobileBackups")
    timeMachineRow[4] = "Time Machine"
    let cleanPlan = try clean(records([systemRow, timeMachineRow]))
    #expect(cleanPlan.items.map(\.availability) == [.adminRequired, .previewOnly])
    #expect(cleanPlan.items.map(\.policy) == [.recommended, .review])
    #expect(cleanPlan.items.map(\.reason) == ["system", "previewOnly"])
}

@Test func parseCleanMapsProjectPurgeAsReviewPolicyAndSelectable() throws {
    let path = "/home/project/node_modules"
    let plan = try clean(records([
        ["inode:1:2", "12", "1", "true", "Project purge", path, ""],
        ["inode:bad", "3", "1", "true", "Project purge", "/home/project/build", ""],
        ["inode:1:3", "4", "1", "true", "Project purge", "/home/other\nproject/build", ""]
    ]))
    let item = plan.items[0]
    #expect(item.policy == .review)
    #expect(item.availability == .immediate)
    #expect(item.reason == "purge")
    #expect(item.identity == "inode:1:2")
    #expect(item.blockingAppName == nil)
    let selected = try plan.selected(paths: [path])
    #expect(selected == [item])
    for preview in plan.items.dropFirst() {
        #expect(preview.availability == .previewOnly)
        #expect(preview.policy == .review)
    }
}

@Test func parseCleanMapsInstallersAsReviewPolicyAndSelectable() throws {
    let path = "/home/Downloads/Example.dmg"
    let plan = try clean(records([
        ["inode:1:2", "12", "1", "true", "Installers", path, ""],
        ["inode:bad", "3", "1", "true", "Installers", "/home/Downloads/Other.pkg", ""],
        ["inode:1:3", "4", "1", "true", "Installers", "/home/Downloads/New\nApp.dmg", ""]
    ]))
    let item = plan.items[0]
    #expect(item.policy == .review)
    #expect(item.availability == .immediate)
    #expect(item.reason == "installer")
    #expect(item.identity == "inode:1:2")
    #expect(item.blockingAppName == nil)
    let selected = try plan.selected(paths: [path])
    #expect(selected == [item])
    for preview in plan.items.dropFirst() {
        #expect(preview.availability == .previewOnly)
        #expect(preview.policy == .review)
    }
}

@Test func parseCleanMapsRunningLockedRecordAsBlockedWithBlockingApp() throws {
    let parent = "/home/Library/Caches"
    let path = parent + "/Feishu"
    let locked = ["running:飞书", "4", "2", "true", "Caches", path, parent]
    let plan = try clean(records([row(parent), locked]))
    let item = plan.items[1]
    #expect(item.policy == .blocked)
    #expect(item.availability == .running)
    #expect(item.reason == "running")
    #expect(item.identity == nil)
    #expect(item.blockingAppName == "飞书")
    #expect(item.coveredBy == parent)
    #expect(item.bytes == 4096)
    #expect(item.count == 2)
    #expect(throws: PlanError.unsafeSelection) { try plan.selected(paths: [path]) }
    #expect(throws: PlanError.unsafeSelection) { try plan.selected(paths: [parent]) }
    #expect(throws: PlanError.unsafeSelection) { try plan.selected(paths: [parent, path]) }
    var invalid = locked
    invalid[5] += "\n"
    #expect(throws: PlanError.malformed) { try clean(records([row(parent), invalid])) }
}

@Test func mergingPrefersBlockedRunningItemOnPathCollision() throws {
    let path = "/home/Library/Caches/Feishu"
    let selectable = try clean(records([row(path), row("/home/other", size: "2")]))
    let locked = try clean(records([
        ["running: 飞书\n", "0", "1", "false", "Caches", path, ""]
    ]))
    for plan in [selectable.merging(locked), locked.merging(selectable)] {
        #expect(plan.items == [locked.items[0], selectable.items[1]])
        #expect(plan.items[0].policy == .blocked)
        #expect(plan.items[0].availability == .running)
        #expect(plan.items[0].blockingAppName == "飞书")
        #expect(plan.knownBytes == 2048)
        #expect(plan.unknownSizes == 1)
    }
}

@Test func mergingDeduplicatesByPathAndSumsCoveredBytes() throws {
    let parent = "/home/Library/Caches/Family"
    let child = parent + "/child"
    let first = try clean(records([
        row(parent, size: "10"),
        row(child, size: "4", parent: parent),
        row("/home/Library/Logs/one", size: "2")
    ]))
    let second = try clean(records([
        row(parent, size: "99"),
        row("/home/Library/Logs/two", size: "3")
    ]))
    let merged = first.merging(second)
    #expect(merged.items.map(\.path) == [
        parent, child, "/home/Library/Logs/one", "/home/Library/Logs/two"
    ])
    #expect(merged.items.first?.bytes == Int64(10 * 1024))
    #expect(merged.knownBytes == Int64((10 + 2 + 3) * 1024))
    #expect(merged.unknownSizes == 0)

    let reversed = second.merging(first)
    #expect(reversed.items.first?.path == parent)
    #expect(reversed.items.first?.bytes == Int64(99 * 1024))
    #expect(reversed.knownBytes == Int64((99 + 3 + 2) * 1024))
    #expect(reversed.unknownSizes == 0)
}

@Test func parseUninstallMapsAdminRequiredHelperRow() throws {
    let plan = try MolePlan.parseUninstall(records([
        ["app", "/Applications/Test.app", "org.jing.Test", "recommended", "immediate", "1"],
        ["helper", "/Library/Helpers/Test", "org.jing.Test", "review", "adminRequired", "unknown"]
    ]))
    #expect(plan.items.count == 2)
    #expect(plan.items[1].section == "helper")
    #expect(plan.items[1].policy == .review)
    #expect(plan.items[1].availability == .adminRequired)
    #expect(plan.items[1].reason == "adminRequired")
    #expect(plan.items[1].bytes == nil)
    #expect(plan.knownBytes == 1024)
    #expect(plan.unknownSizes == 1)
}

@Test func appTerminatorPathMatchExcludesSiblingCopies() {
    let target = "/Applications/Demo.app"
    #expect(AppTerminator.matchesAppBundle(
        candidateBundlePath: target,
        candidateExecutablePath: "/Applications/Demo.app/Contents/MacOS/Demo",
        rawAppPath: target,
        resolvedAppPath: target
    ))
    #expect(AppTerminator.matchesAppBundle(
        candidateBundlePath: nil,
        candidateExecutablePath: "/Applications/Demo.app/Contents/Helpers/Helper.app/Contents/MacOS/Helper",
        rawAppPath: target,
        resolvedAppPath: target
    ))
    #expect(!AppTerminator.matchesAppBundle(
        candidateBundlePath: "/Users/test/Applications/Demo.app",
        candidateExecutablePath: "/Users/test/Applications/Demo.app/Contents/MacOS/Demo",
        rawAppPath: target,
        resolvedAppPath: target
    ))
}

@Test func privilegedAuthEscapesShellAndAppleScriptValues() {
    #expect(PrivilegedAuth.shellSingleQuote("plain") == "'plain'")
    #expect(PrivilegedAuth.shellSingleQuote("a b") == "'a b'")
    #expect(PrivilegedAuth.shellSingleQuote("it's") == "'it'\\''s'")
    #expect(PrivilegedAuth.shellSingleQuote("a\"b\\c") == "'a\"b\\c'")
    #expect(PrivilegedAuth.appleScriptEscape("plain") == "plain")
    #expect(PrivilegedAuth.appleScriptEscape("a'b") == "a'b")
    #expect(PrivilegedAuth.appleScriptEscape("a\\b\"c") == "a\\\\b\\\"c")
    #expect(PrivilegedAuth.appleScriptEscape("say \"hi\"") == "say \\\"hi\\\"")
}

@Test func requiresOneReceiptPerRequest() throws {
    let ok = ["/tmp/a", "trashed", "ok"]
    let kept = ["/tmp/b", "skipped", "changed"]
    let brew = ["/tmp/c", "uninstalled", "brewUninstalled"]
    let deleted = ["/tmp/d", "deleted", "ok"]
    let paths: Set<String> = [ok[0], kept[0]]
    let results = try Receipt.decode(records([kept, ok]), expected: paths)
    #expect(results.map(\.status) == [.skipped, .trashed])
    let brewResults = try Receipt.decode(records([brew, ok]), expected: [brew[0], ok[0]])
    #expect(brewResults.map(\.status) == [.uninstalled, .trashed])
    let deletedResults = try Receipt.decode(records([deleted, ok]), expected: [deleted[0], ok[0]])
    #expect(deletedResults.map(\.status) == [.deleted, .trashed])
    #expect(deletedResults.first?.reason == "ok")
    for invalid in [[ok], [ok, ok], [ok, ["/tmp/c","failed","permission"]],
                    [ok,[kept[0],"unknown","changed"]], [ok,[kept[0],"skipped",""]]] {
        #expect(throws: PlanError.malformed) { try Receipt.decode(records(invalid), expected: paths) }
    }
}

@Test func snapshotMatchesBSDStatAndAcceptsLinks() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appending(path: "app data")
    try Data("sample".utf8).write(to: target)
    let snapshot = try #require(FileStamp(target.path))
    func bsdStat(_ path: String) throws -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(filePath: "/usr/bin/stat")
        p.arguments = ["-f%d:%i:%m", path]
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
    #expect(try bsdStat(target.path) == snapshot.value + "\n")
    let link = root.appending(path: "link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let linkSnapshot = try #require(FileStamp(link.path))
    #expect(linkSnapshot.path == link.path)
    #expect(linkSnapshot.inode != snapshot.inode)
    #expect(try bsdStat(link.path) == linkSnapshot.value + "\n")
}

@Test func fullPreviewAlignsWithMoleContract() throws {
    let cases: [(path: String, section: String)] = [
        ("/home/Library/Developer/Xcode/DerivedData/Fixture", "Developer tools"),
        ("/var/folders/xx/yy/C/clang/ModuleCache", "Developer tools"),
        ("/home/Library/Caches/Google/Chrome/Old.app/Contents/Cache", "Browsers"),
        ("/home/Library/Logs/Crash.log", "User essentials"),
        ("/home/.Trash/OldFile", "User essentials"),
        ("/home/Library/Application Support/OrphanApp", "App leftovers"),
        ("/Library/Caches/com.apple.system", "System"),
        ("/Volumes/Macintosh HD/.MobileBackups", "Time Machine"),
        ("/home/Downloads/Big.dmg", "Large files"),
        ("/home/Projects/app/node_modules", "Project artifacts")
    ]
    let samples = cases.map { item -> [String] in
        var record = row(item.path)
        record[4] = item.section
        return record
    }
    let plan = try clean(records(samples))
    #expect(plan.items.map(\.availability) == [
        .immediate, .immediate, .immediate, .immediate,
        .immediate, .immediate,
        .adminRequired, .previewOnly, .previewOnly, .previewOnly
    ])
    #expect(plan.items.map(\.policy) == [
        .recommended, .recommended, .recommended, .recommended,
        .review, .review,
        .recommended, .review, .review, .review
    ])
    #expect(plan.items.map(\.reason) == [
        "cache", "cache", "cache", "log",
        "trash", "leftover",
        "system", "previewOnly", "previewOnly", "previewOnly"
    ])
}

@Test func roundTripsSelectionThroughBash() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "目录 with spaces ' $")
    try Data("abc".utf8).write(to: file)
    let selected = try #require(FileStamp(file.path))
    #expect(selected.size == 3)
    let script = #"""
    set -eu
    [[ $1 == full ]]
    IFS= read -r -d '' path
    IFS= read -r -d '' stamp
    [[ $(/usr/bin/stat -f%d:%i:%m:%z "$path") == "$stamp" ]]
    printf '%s\0' "$path" skipped protected
    """#
    try Data(script.utf8).write(to: root.appending(path: "clean-selected.sh"))
    let engine = MoleEngine(directory: root)
    let receipts = try engine.apply(.clean(full: true), selection: [selected])
    #expect(receipts.map(\.path) == [file.path])
    #expect(receipts.first?.status == .skipped)
    #expect(throws: PlanError.unsafeSelection) {
        try engine.apply(.clean(full: true), selection: [selected, selected])
    }
}

@Test func cleanApplyNeverForwardsReuseLedger() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "cache.dat")
    try Data("x".utf8).write(to: file)
    let selected = try #require(FileStamp(file.path))
    let script = #"""
    set -eu
    mode="$1"
    IFS= read -r -d '' path
    IFS= read -r -d '' stamp
    if [[ -n "${JING_REUSE_LEDGER:-}" || -n "${JING_REUSE_LEDGER_MODE:-}" ]]; then
        reason="leaked"
    else
        reason="fresh_${mode}"
    fi
    printf '%s\0' "$path" skipped "$reason"
    """#
    try Data(script.utf8).write(to: root.appending(path: "clean-selected.sh"))
    let engine = MoleEngine(directory: root)
    let fullRes = try engine.apply(.clean(full: true), selection: [selected])
    #expect(fullRes.first?.reason == "fresh_full")
    let userRes = try engine.apply(.clean(full: false), selection: [selected])
    #expect(userRes.first?.reason == "fresh_user")
}

@Test func whitelistExpandsHomeAndSkipsGlobsAndComments() throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    let url = MoleWhitelist.fileURL(home: home.path)
    #expect(url.path == home.appending(path: ".config/mole/whitelist").path)
    #expect(MoleWhitelist.loadExactPaths(home: home.path).isEmpty)

    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let raw = """
    # Mole Whitelist - Protected paths won't be deleted
      # Indented comment

      \t
    ~/Library/Caches/Foo/
      ~  
    $HOME/Library/Caches/Bar/
    $HOME
    ${HOME}/Library/Caches/Baz
    /Library/Caches/Global/
    /
    ~/Library/Caches/camoufox*
    $HOME/.gradle/caches/*
    ~/Library/Caches/Single?Char
    ~/Library/Caches/Range[0-9]
    FINDER_METADATA
    DS_STORE
    """ + "\n"
    try Data(raw.utf8).write(to: url)

    let loaded = MoleWhitelist.loadExactPaths(home: home.path)
    #expect(loaded == [
        home.path,
        home.path + "/Library/Caches/Foo",
        home.path + "/Library/Caches/Bar",
        home.path + "/Library/Caches/Baz",
        "/Library/Caches/Global"
    ])
}

@Test func whitelistAddRemoveRoundTripPreservesCommentsAndGlobs() throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    let url = MoleWhitelist.fileURL(home: home.path)
    try MoleWhitelist.remove(home.path + "/Library/Caches/Missing", home: home.path)
    #expect(!FileManager.default.fileExists(atPath: url.path))

    // Adding when parent directories do not exist yet creates them and seeds upstream defaults.
    let bootstrapPath = home.path + "/Library/Caches/Bootstrap"
    try MoleWhitelist.add(bootstrapPath, home: home.path)
    let seededText = try String(contentsOf: url, encoding: .utf8)
    #expect(seededText.contains("# mole_whitelist_format=2"))
    #expect(seededText.contains("~/.gradle/caches/*"))
    #expect(seededText.contains("~/Library/Caches/Bootstrap\n"))
    #expect(MoleWhitelist.loadExactPaths(home: home.path).contains(bootstrapPath))

    let initial = """
    # Header comment

    ~/Library/Caches/camoufox*
    $HOME/.gradle/caches/*
    FINDER_METADATA
    $HOME/Library/Caches/FromEnv/
    \(home.path)/Library/Caches/FromAbs
    ~/Library/Caches/KeepMe
    """ + "\n"
    try Data(initial.utf8).write(to: url)

    let addedLocal = home.path + "/Library/Caches/AddedLocal"
    let addedExternal = "/Library/Caches/AddedExternal"
    try MoleWhitelist.add(addedLocal + "/", home: home.path)
    try MoleWhitelist.add("~/Library/Caches/AddedLocal", home: home.path)
    try MoleWhitelist.add(addedExternal + "/", home: home.path)

    let afterAdd = try String(contentsOf: url, encoding: .utf8)
    let addedLines = afterAdd.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    #expect(addedLines.contains("# Header comment"))
    #expect(addedLines.contains(""))
    #expect(addedLines.contains("~/Library/Caches/camoufox*"))
    #expect(addedLines.contains("$HOME/.gradle/caches/*"))
    #expect(addedLines.contains("FINDER_METADATA"))
    #expect(addedLines.filter { $0 == "~/Library/Caches/AddedLocal" }.count == 1)
    #expect(addedLines.filter { $0 == "/Library/Caches/AddedExternal" }.count == 1)
    #expect(MoleWhitelist.loadExactPaths(home: home.path) == [
        home.path + "/Library/Caches/FromEnv",
        home.path + "/Library/Caches/FromAbs",
        home.path + "/Library/Caches/KeepMe",
        addedLocal,
        addedExternal
    ])

    try MoleWhitelist.remove(addedLocal, home: home.path)
    try MoleWhitelist.remove(home.path + "/Library/Caches/FromEnv", home: home.path)
    try MoleWhitelist.remove("~/Library/Caches/FromAbs/", home: home.path)
    try MoleWhitelist.remove(addedExternal, home: home.path)

    let afterRemove = try String(contentsOf: url, encoding: .utf8)
    #expect(afterRemove == """
    # Header comment

    ~/Library/Caches/camoufox*
    $HOME/.gradle/caches/*
    FINDER_METADATA
    ~/Library/Caches/KeepMe
    """ + "\n")
    #expect(MoleWhitelist.loadExactPaths(home: home.path) == [home.path + "/Library/Caches/KeepMe"])
}

@Test func whitelistMigrateLegacyDeduplicatesAndPreservesExisting() throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    let url = MoleWhitelist.fileURL(home: home.path)
    try MoleWhitelist.migrateLegacy([], home: home.path)
    #expect(!FileManager.default.fileExists(atPath: url.path))

    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let existing = """
    # Existing Mole whitelist

    ~/Library/Caches/JetBrains*
    $HOME/Library/Caches/Alpha/
    ~/Library/Caches/Beta
    """ + "\n"
    try Data(existing.utf8).write(to: url)

    try MoleWhitelist.migrateLegacy([
        home.path + "/Library/Caches/Alpha",
        "~/Library/Caches/Beta/",
        home.path + "/Library/Caches/Gamma/",
        home.path + "/Library/Caches/Gamma",
        home.path + "/Library/Caches/Literal[1]*?",
        "/Library/Caches/Delta/"
    ], home: home.path)

    let migrated = try String(contentsOf: url, encoding: .utf8)
    #expect(migrated == """
    # Existing Mole whitelist

    ~/Library/Caches/JetBrains*
    $HOME/Library/Caches/Alpha/
    ~/Library/Caches/Beta
    ~/Library/Caches/Gamma
    ~/Library/Caches/Literal\\[1]\\*\\?
    /Library/Caches/Delta
    """ + "\n")
    #expect(MoleWhitelist.loadExactPaths(home: home.path) == [
        home.path + "/Library/Caches/Alpha",
        home.path + "/Library/Caches/Beta",
        home.path + "/Library/Caches/Gamma",
        home.path + "/Library/Caches/Literal[1]*?",
        "/Library/Caches/Delta"
    ])
}

@Test func whitelistFirstWriteSeedsUpstreamDefaultsAndMatchesGlobs() throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    // Before file creation, loadRules enforces upstream defaults (including globs).
    let defaultRules = MoleWhitelist.loadRules(home: home.path)
    #expect(defaultRules.userExactPaths.isEmpty)
    #expect(defaultRules.protects(home.path + "/Library/Application Support/JetBrains/IdeaIC"))
    #expect(defaultRules.protects(home.path + "/Library/Application Support"))
    #expect(defaultRules.protects(home.path + "/.ollama/models/blobs"))
    #expect(!defaultRules.protects(home.path + "/Library/Caches/org.jing.Unrelated"))

    // First write creates the file WITH upstream defaults preserved.
    let custom = home.path + "/Library/Caches/Custom [v1]*"
    try MoleWhitelist.add(custom, home: home.path)
    let text = try String(contentsOf: MoleWhitelist.fileURL(home: home.path), encoding: .utf8)
    #expect(text.contains("# mole_whitelist_format=2"))
    #expect(text.contains("~/.gradle/caches/*"))
    #expect(text.contains("~/.ollama/models/*"))
    #expect(text.contains("FINDER_METADATA"))
    #expect(text.contains("DS_STORE"))
    #expect(text.contains("~/Library/Caches/Custom \\[v1]\\*"))

    // Escaped literal path round-trips and removes cleanly.
    let rules = MoleWhitelist.loadRules(home: home.path)
    #expect(rules.userExactPaths.contains(custom))
    #expect(rules.protects(custom))
    #expect(!rules.protects(home.path + "/Library/Caches/Custom [v1]Other"))
    try MoleWhitelist.remove(custom, home: home.path)
    #expect(!MoleWhitelist.loadExactPaths(home: home.path).contains(custom))

    // Invalid paths throw instead of silently returning.
    #expect(throws: MoleWhitelist.WhitelistError.self) {
        try MoleWhitelist.add("relative/path", home: home.path)
    }
    #expect(throws: MoleWhitelist.WhitelistError.self) {
        try MoleWhitelist.add("/System/Library", home: home.path)
    }
}

@Test func whitelistUserGlobsLoadAndRemoveCleanly() throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    // Default rules without a user file expose no user-managed glob entries.
    #expect(MoleWhitelist.loadRules(home: home.path).userGlobPatterns.isEmpty)

    let fileURL = MoleWhitelist.fileURL(home: home.path)
    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let content = """
    # User whitelist
    ~/Library/Caches/CustomApp*
    ~/Library/Caches/KeepExact
    ~/Library/Developer/Xcode/iOS DeviceSupport
    """
    try content.write(to: fileURL, atomically: true, encoding: .utf8)

    let loaded = MoleWhitelist.loadRules(home: home.path)
    let customGlob = home.path + "/Library/Caches/CustomApp*"
    let migratedGlob = home.path + "/Library/Developer/Xcode/* DeviceSupport"
    #expect(loaded.userExactPaths == [home.path + "/Library/Caches/KeepExact"])
    #expect(loaded.userGlobPatterns == [customGlob, migratedGlob])

    try MoleWhitelist.removeGlob(customGlob, home: home.path)
    try MoleWhitelist.removeGlob(migratedGlob, home: home.path)

    let after = MoleWhitelist.loadRules(home: home.path)
    #expect(after.userGlobPatterns.isEmpty)
    #expect(after.userExactPaths == [home.path + "/Library/Caches/KeepExact"])
    let updatedText = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(updatedText.contains("# User whitelist"))
    #expect(updatedText.contains("~/Library/Caches/KeepExact"))
}

@Test func reviewOnlyPathsRespectComponentBoundariesAndAvailability() throws {
    let heavy = [
        ".gradle", ".m2/repository", ".conda/pkgs", ".cargo/registry", ".cargo/git", ".cache/nix",
        ".npm/_cacache", ".npm/_npx", ".cache/pnpm", ".yarn/berry/cache", ".bun/install/cache",
        ".nuget/packages", ".tart/cache", "go/pkg/mod", "Library/Caches/CloudKit/com.apple.bird",
        "Library/Caches/JetBrains", "Library/Caches/CocoaPods", "Library/Application Support/JetBrains",
        "Library/Application Support/Code/User/workspaceStorage", "Library/Application Support/Cursor/User/workspaceStorage",
        "Library/Developer/Xcode/iOS DeviceSupport", "Library/Developer/Xcode/xrOS DeviceSupport",
        "Library/iTunes/iPhone Software Updates", "Library/Mail Downloads",
        "Library/Containers/com.apple.mail/Data/Library/Mail Downloads"
    ].map { "/home/" + $0 }
    let system = ["/macOS Install Data", "/Applications/Install macOS Sequoia.app",
                  "/private/var/db/diagnostics/Persist", "/System/Volumes/Data/.adobeTemp"]
    for root in heavy + system {
        let rows = [root, root + "/one", root + "/one/two", root + ".old"].map { path in
            var entry = row(path)
            if system.contains(root) { entry[4] = "System" }
            return entry
        }
        let items = try clean(records(rows)).items
        #expect(items.map(\.policy) == [.review, .review, .review, .recommended], "\(root)")
        let admin = system.contains(root)
        #expect(items.allSatisfy { $0.availability == (admin ? .adminRequired : .immediate) })
        #expect(items.allSatisfy { $0.reason == (admin ? "system" : "cache") })
    }
}

@Test func lightweightDeveloperCachesRemainRecommended() throws {
    let paths = [
        ".cache/uv", ".cache/pip", ".cache/ruff", ".cache/mypy", "Library/Caches/Homebrew/downloads",
        "Library/Application Support/Code/Code Cache", "Library/Application Support/Code/GPUCache",
        "Library/Application Support/Cursor/Code Cache", "Library/Application Support/Cursor/GPUCache",
        "Library/Developer/Xcode/DerivedData", "Library/Developer/CoreSimulator/Caches",
        "Library/Caches/com.example.App", "Library/Logs/App.log"
    ].map { "/home/" + $0 } + ["/Applications/Install macOS Beta/files.app", "/home2/.gradle"]
    let items = try clean(records(paths.map { row($0) })).items
    #expect(items.allSatisfy { $0.policy == .recommended && $0.availability == .immediate })
    #expect(items[12].reason == "log")
}

private struct StorageFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    var users: URL { root.appending(path: "Users") }
    var home: URL { users.appending(path: "Current") }

    func scan(timeout: TimeInterval = 4) -> [ManualStorageItem] {
        ManualStorageScanner.scan(home: home.path, usersRoot: users.path, rootPath: root.path, timeoutPerEntry: timeout)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func write(_ path: String, _ data: Data = Data(repeating: 42, count: 16384), base: URL? = nil) throws -> URL {
        let url = (base ?? home).appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }
}

@Test func manualBackupMetadataAndFallback() throws {
    let fixture = StorageFixture()
    defer { fixture.remove() }
    let folder = "Library/Application Support/MobileSync/Backup/"
    let date = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2025, month: 7, day: 9, hour: 12)))
    let plist = try PropertyListSerialization.data(fromPropertyList: [
        "Device Name": "  My iPad\n", "Last Backup Date": date
    ] as [String: Any], format: .binary, options: 0)
    try fixture.write(folder + "a/Info.plist", plist)
    try fixture.write(folder + "a/data")
    try fixture.write(folder + "b/Info.plist")
    try fixture.write(folder + "c/Info.plist", Data("<plist><dict><key>Device Name</key><string> </string></dict></plist>".utf8))
    try fixture.write(folder + "c/data")
    let items = fixture.scan()
    #expect(items.count == 3)
    #expect(items.allSatisfy { $0.kind == .iosBackup && $0.action == .revealInFinder })
    let named = try #require(items.first { $0.title == "My iPad 备份" })
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
    formatter.dateStyle = .medium
    #expect(named.guidance == "上次备份于 \(formatter.string(from: date))，可在访达设备管理中清理")
    #expect(items.filter { $0.title == "iPhone / iPad 备份" && $0.guidance == "可在访达设备管理中清理" }.count == 2)
}

@Test func manualModelsRecordingsAndAllocatedBytes() throws {
    let fixture = StorageFixture()
    defer { fixture.remove() }
    let file = try fixture.write(".ollama/models/blobs/model")
    let baseline = try #require(fixture.scan().first)
    try FileManager.default.linkItem(at: file, to: fixture.home.appending(path: ".ollama/models/linked"))
    let outside = try fixture.write("outside", Data(repeating: 1, count: 131072))
    try FileManager.default.createSymbolicLink(at: file.deletingLastPathComponent().appending(path: "alias"),
                                               withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(at: fixture.home.appending(path: ".lmstudio"),
                                               withDestinationURL: fixture.home.appending(path: ".ollama"))
    try fixture.write(".cache/lm-studio/models/empty", Data())
    #expect(fixture.scan() == [baseline])
    #expect(baseline.title == "Ollama 本地模型")
    #expect(baseline.bytes > 0)
    for path in [".cache/lm-studio/models", ".cache/huggingface/hub", "Documents/huggingface",
                 ".local/share/ting/models", "Library/Containers/com.liuliu.draw-things/Data/Documents/Models"] {
        try fixture.write(path + "/data")
    }
    try fixture.write(".local/share/ting/logs/recording", Data(repeating: 3, count: 262144))
    let items = fixture.scan()
    #expect(items.filter { $0.kind == .aiModel }.count == 6)
    #expect(items.first?.kind == .recordings)
    #expect(items.map(\.bytes) == items.map(\.bytes).sorted(by: >))
    #expect(fixture.scan(timeout: 0).isEmpty)
}

@Test func manualMachinesRequireMarkersAndDeduplicateParallelsRegistry() throws {
    let fixture = StorageFixture()
    defer { fixture.remove() }
    for path in ["Parallels/Win.pvm/disk", "Custom/Linux.pvm/disk", "Virtual Machines.localized/Mac.vmwarevm/disk",
                 "VirtualBox VMs/A/A.vbox", "VirtualBox VMs/B/disk", ".lima/test/lima.yaml", ".lima/missing/disk",
                 "Library/Containers/com.utmapp.UTM/Data/Documents/Test.utm/disk", ".orbstack/data/disk",
                 ".local/share/containers/podman/machine/disk", ".tart/vms/disk",
                 "Library/Containers/com.docker.docker/Data/vms/disk"] {
        try fixture.write(path)
    }
    let xml = "<VMs><VmHome>\(fixture.home.path)/Parallels/Win.pvm/config.pvs</VmHome><VM path=\"\(fixture.home.path)/Custom/Linux.pvm\"/></VMs>"
    try fixture.write("Library/Preferences/Parallels/vmdirectorylist.desktop.xml", Data(xml.utf8))
    try FileManager.default.createSymbolicLink(at: fixture.home.appending(path: "Parallels/Alias.pvm"),
                                               withDestinationURL: fixture.home.appending(path: "Custom/Linux.pvm"))
    let items = fixture.scan()
    #expect(items.count == 10)
    #expect(items.allSatisfy { $0.kind == .virtualMachine && $0.action == .revealInFinder })
    #expect(Set(items.map(\.title)) == ["Parallels（Win）", "Parallels（Linux）", "VMware Fusion（Mac）",
        "VirtualBox（A）", "Lima（test）", "UTM（Test）", "OrbStack 虚拟磁盘", "Podman 虚拟磁盘",
        "Tart 虚拟磁盘", "Docker Desktop 虚拟磁盘"])
}

@Test func manualUsersCloudAndSystemLocations() throws {
    let fixture = StorageFixture()
    defer { fixture.remove() }
    for name in ["Current", "Shared", ".hidden", "Deleted Users", "Other"] {
        try fixture.write(name + "/data", base: fixture.users)
    }
    try fixture.write("file", base: fixture.users)
    try FileManager.default.createDirectory(at: fixture.users.appending(path: "Guest"), withIntermediateDirectories: true)
    for path in ["Library/Mobile Documents", "Library/CloudStorage", "Library/Metadata/CoreSpotlight",
                 "Library/Caches/CloudKit", "Library/Application Support/app_shell_cache_123",
                 "Library/Application Support/app_shell_cache_", "Library/Application Support/app_shell_cache_12a"] {
        try fixture.write(path + "/data")
    }
    try fixture.write("Library/Application Support/app_shell_cache_456")
    for path in ["private/var/db/powerlog", "private/var/db/uuidtext", "Library/Developer/CoreSimulator/Images/Inbox"] {
        try fixture.write(path + "/data", base: fixture.root)
    }
    let items = fixture.scan()
    #expect(items.count == 7)
    #expect(items.filter { $0.kind == .otherUser && $0.action == .openUsersSettings }.map(\.title) == ["其他账户 Other"])
    #expect(items.first { $0.kind == .deletedUsers }?.action == .revealInFinder)
    #expect(items.first { $0.kind == .iCloudDrive }?.action == .openICloudSettings)
    #expect(items.filter { $0.kind == .systemManaged && $0.action == .openStorageSettings }.count == 4)
    #expect(!items.contains { $0.path.contains("CoreSimulator/Images/Inbox") || $0.path.contains("app_shell_cache_") })
    try fixture.write("Guest/data", base: fixture.users)
    #expect(fixture.scan().contains { $0.title == "其他账户 Guest" })
}

@Test func manualPartialMeasurementReportsLowerBound() throws {
    let fixture = StorageFixture()
    defer { fixture.remove() }
    try fixture.write("Library/Mobile Documents/visible/data", Data(repeating: 7, count: 8192))
    let locked = fixture.home.appending(path: "Library/Mobile Documents/locked")
    try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
    try fixture.write("Library/Mobile Documents/locked/secret", Data(repeating: 9, count: 8192))
    #expect(chmod(locked.path, 0o000) == 0)
    defer { _ = chmod(locked.path, 0o755) }

    let items = fixture.scan()
    let cloud = try #require(items.first { $0.kind == .iCloudDrive })
    #expect(cloud.bytes > 0)
    #expect(cloud.isPartial)
}

@Test func cleanScanIssuesSurviveMerging() throws {
    var a = try clean(Data())
    var b = try clean(Data())
    #expect(a.issues.isEmpty)
    a.issues = [.projectScan, .unreadable]
    b.issues = [.appInventory, .unreadable, .processState, .whitelist]
    #expect(a.merging(b).issues == Set(CleanScanIssue.allCases))
}
