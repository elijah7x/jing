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

@Test func distinguishesZeroUnknownAndProtected() throws {
    let empty = try clean(Data())
    #expect(empty.items.isEmpty)
    var unknown = row("/home/unknown")
    unknown[3] = "false"
    let plan = try clean(records([unknown, row("/home/.Trash/old", size: "0")]))
    #expect(plan.unknownSizes == 1)
    #expect(plan.items[0].bytes == nil)
    #expect(plan.items[1].bytes == 0)
    #expect(throws: PlanError.unsafeSelection) { try plan.selected(paths: ["/home/.Trash/old"]) }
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
    let broad = try clean(records([row("/home/Library/Developer/Xcode/DerivedData")]))
    #expect(broad.items[0].availability == .previewOnly)
}

@Test func requiresOneReceiptPerRequest() throws {
    let ok = ["/tmp/a", "trashed", "ok"]
    let kept = ["/tmp/b", "skipped", "changed"]
    let paths: Set<String> = [ok[0], kept[0]]
    let results = try Receipt.decode(records([kept, ok]), expected: paths)
    #expect(results.map(\.status) == [.skipped, .trashed])
    for invalid in [[ok], [ok, ok], [ok, ["/tmp/c","failed","permission"]],
                    [ok,[kept[0],"unknown","changed"]], [ok,[kept[0],"skipped",""]]] {
        #expect(throws: PlanError.malformed) { try Receipt.decode(records(invalid), expected: paths) }
    }
}

@Test func snapshotMatchesBSDStatAndRejectsLinks() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appending(path: "app data")
    try Data("sample".utf8).write(to: target)
    let snapshot = try #require(FileStamp(target.path))
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(filePath: "/usr/bin/stat")
    p.arguments = ["-f%d:%i:%m", target.path]
    p.standardOutput = pipe
    try p.run()
    p.waitUntilExit()
    #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == snapshot.value + "\n")
    let link = root.appending(path: "link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    #expect(FileStamp(link.path) == nil)
}

@Test func fullPreviewSeparatesReviewFromProtection() throws {
    let samples = ["/home/Library/Developer/Xcode/DerivedData/Fixture",
                   "/home/Library/Developer/Xcode/Archives/Keep",
                   "/home/Library/Logs/DiagnosticReports",
                   "/home/Library/Logs/Crash.log",
                   "/home/Library/Preferences/Keep.plist",
                   "/home/Library/Caches/Foo.app/data",
                   "/home/Library/Logs/Other"].enumerated().map { i, path in
        var record = row(path)
        record[4] = i == 6 ? "App leftovers" : i < 2 ? "Developer tools" : "User essentials"
        return record
    }
    let plan = try clean(records(samples))
    #expect(plan.items.map(\.availability) == [.immediate, .protected, .protected, .immediate,
                                             .protected, .protected, .previewOnly])
    #expect(plan.items[0].policy == .review)
    #expect(plan.items[3].policy == .recommended)
}

@Test func roundTripsSelectionThroughBash() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "目录 with spaces ' $")
    try Data().write(to: file)
    let selected = try #require(FileStamp(file.path))
    let script = #"""
    set -eu
    [[ $1 == full ]]
    IFS= read -r -d '' path
    IFS= read -r -d '' stamp
    [[ $(/usr/bin/stat -f%d:%i:%m "$path") == "$stamp" ]]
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
