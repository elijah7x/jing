import Darwin
import Foundation
import XCTest
@testable import JingCore

final class ManualStorageScannerTests: XCTestCase {
    func testOrderAndPerEntryHardLinkTotals() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        let folders = [".ollama/models", ".lmstudio/models", ".cache/lm-studio/models",
                       ".cache/huggingface/hub", "Documents/huggingface"]
        var expected = [(String, Int64)]()
        for (folder, count) in zip(folders, [1, 4, 2, 4, 3]) {
            let directory = home.appending(path: folder, directoryHint: .isDirectory)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: "model")
            try Data(repeating: 42, count: count * 65536).write(to: file)
            try fm.linkItem(at: file, to: directory.appending(path: "alias"))
            var info = stat()
            XCTAssertEqual(lstat(file.path, &info), 0)
            expected.append((directory.standardized.path, Int64(info.st_blocks) * 512))
        }
        expected.sort { $0.1 > $1.1 }
        let items = ManualStorageScanner.scan(home: home.path, usersRoot: root.appending(path: "Users").path,
                                              rootPath: root.path)
        XCTAssertEqual(items.map(\.path), expected.map { $0.0 })
        XCTAssertEqual(items.map(\.bytes), expected.map { $0.1 })
        XCTAssertEqual(items.reduce(Int64(0)) { $0 + $1.bytes }, expected.reduce(Int64(0)) { $0 + $1.1 })
        XCTAssertFalse(items.contains(where: \.isPartial))
    }
}
