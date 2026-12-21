import Foundation
import XCTest
@testable import JingCore

final class AppTerminatorTests: XCTestCase {
    func testExactBundleAndNestedExecutableMatchOnlyTheirApps() {
        let helper = "/Applications/Code Helper.app"
        let editor = "/Applications/Editor.app"
        let index = AppTerminator.RunningAppIndex.build(from: [
            .init(pid: 1, isTerminated: false, bundlePath: helper, executablePath: nil),
            .init(pid: 2, isTerminated: false, bundlePath: nil, executablePath: editor + "/Contents/MacOS/Editor")
        ], excludingPID: 99)

        XCTAssertTrue(index.isRunning(appPath: helper))
        XCTAssertTrue(index.isRunning(appPath: editor))
        XCTAssertFalse(index.isRunning(appPath: "/Applications/Code.app"))
        XCTAssertFalse(index.isRunning(appPath: "/Applications/Editor"))
        XCTAssertEqual(
            index.runningAppPaths(among: [helper, editor, helper, "/Applications/Code.app"]),
            Set([helper, editor])
        )
    }

    func testExcludesSelfTerminatedAndInvalidProcesses() {
        let index = AppTerminator.RunningAppIndex.build(from: [
            .init(pid: 99, isTerminated: false, bundlePath: "/Self.app", executablePath: nil),
            .init(pid: 1, isTerminated: true, bundlePath: nil, executablePath: "/Stopped.app/Contents/MacOS/App"),
            .init(pid: 0, isTerminated: false, bundlePath: "/Zero.app", executablePath: nil),
            .init(pid: -1, isTerminated: false, bundlePath: "/Invalid.app", executablePath: nil)
        ], excludingPID: 99)

        for path in ["/Self.app", "/Stopped.app", "/Zero.app", "/Invalid.app"] {
            XCTAssertFalse(index.isRunning(appPath: path))
        }
    }

    func testSymlinkMatchesInBothDirectionsAndPreservesInputPaths() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let app = root.appendingPathComponent("Real.app", isDirectory: true)
        let link = root.appendingPathComponent("Link.app", isDirectory: true)
        try manager.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createSymbolicLink(at: link, withDestinationURL: app)

        for path in [app.path, link.path] {
            let index = AppTerminator.RunningAppIndex.build(from: [
                .init(pid: 1, isTerminated: false, bundlePath: path, executablePath: nil)
            ], excludingPID: 99)
            XCTAssertEqual(
                index.runningAppPaths(among: [link.path, app.path, root.appendingPathComponent("Other.app").path]),
                Set([link.path, app.path])
            )
        }
    }
}
