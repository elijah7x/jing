import Foundation
import Testing
@testable import JingCore

private func fixture(_ body: (URL, InventoryScanner) async throws -> Void) async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: home.appending(path: "Library/Caches"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: home) }
    let apps = home.appending(path: "Applications")
    try fm.createDirectory(at: apps, withIntermediateDirectories: true)
    try await body(home, InventoryScanner(home: home, applicationRoots: [apps, apps]))
}

@Test func ignoresLinksAndMeasuresOnlyRegularFiles() async throws {
    try await fixture { home, scanner in
        let base = home.appending(path: "Library/Caches")
        let cache = base.appending(path: "org.example.App")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        try Data([1,2,3]).write(to: cache.appending(path: "payload"))
        try FileManager.default.createSymbolicLink(at: cache.appending(path: "loop"), withDestinationURL: home)
        try FileManager.default.createSymbolicLink(at: base.appending(path: "alias"), withDestinationURL: cache)
        let found = try await scanner.caches()
        #expect(found.entries.count == 1)
        #expect(found.skipped == 1)
        let entry = try #require(found.entries.first)
        let bytes = try await scanner.logicalSize(of: entry)
        #expect(bytes == 3)
    }
}

@Test func findsExactDataOnly() async throws {
    try await fixture { home, scanner in
        let root = home.appending(path: "Applications/Example.app/Contents")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let id = "org.example.app"
        try PropertyListEncoder().encode(["CFBundleIdentifier": id, "CFBundlePackageType":"APPL"])
            .write(to: root.appending(path: "Info.plist"))
        for name in [id, id + ".beta"] {
            try fm.createDirectory(at: home.appending(path: "Library/Caches/" + name), withIntermediateDirectories: true)
        }
        let scan = try await scanner.applications()
        #expect(scan.entries.count == 1)
        let app = try #require(scan.entries.first)
        #expect(app.bundleID == id)
        let matches = try await scanner.related(to: app)
        #expect(matches.entries.map(\.name) == [id])
        #expect(matches.skipped == 0)
    }
}

@Test func rejectsUntrustedBundleIdentifiers() async throws {
    try await fixture { home, scanner in
        for id in ["..", "../../Applications", "", "org/app"] {
            let app = Entry(kind: .application, url: home, bundleID: id)
            let matches = try await scanner.related(to: app)
            #expect(matches.entries.isEmpty)
        }
    }
}

@Test func refusesLinkedLibraryAndDataRoots() async throws {
    try await fixture { home, scanner in
        let fm = FileManager.default
        let app = Entry(kind: .application, url: home, bundleID: "org.example.app")
        let root = home.appending(path: "Library/Preferences")
        try fm.createSymbolicLink(at: root, withDestinationURL: home)
        let found = try await scanner.related(to: app)
        #expect(found.skipped == 1)
        #expect(found.entries.isEmpty)
        let library = home.appending(path: "Library")
        try fm.moveItem(at: library, to: home.appending(path: "old"))
        try fm.createSymbolicLink(at: library, withDestinationURL: home.appending(path: "old"))
        await #expect(throws: CocoaError.self) { try await scanner.caches() }
    }
}
