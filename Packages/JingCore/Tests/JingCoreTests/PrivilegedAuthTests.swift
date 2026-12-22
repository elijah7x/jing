import Foundation
import Testing
@testable import JingCore

// Runs the production wrapper without root: ownership changes and the switch back to
// the invoking user are the only steps it skips.
private struct ElevationFixture {
    let root: URL
    let bundle: URL
    let hash: String

    init(script: String) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "jing 'auth' \"q\" 测试 \(UUID().uuidString)")
        bundle = root.appending(path: "Fix $HOME.app")
        let macOS = bundle.appending(path: "Contents/MacOS"), engine = bundle.appending(path: "Contents/Resources/Engine")
        for folder in [macOS, engine] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: macOS.appending(path: "Fix"))
        let info = ["CFBundleExecutable": "Fix", "CFBundleIdentifier": "org.jing.fix", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appending(path: "Contents/Info.plist"))
        try Data(script.utf8).write(to: engine.appending(path: "run.sh"))
        _ = try Self.run("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path])
        let details = try Self.run("/usr/bin/codesign", ["-dvvv", "--arch", Self.arch, bundle.path])
        hash = try #require(details.split(separator: "\n").first { $0.hasPrefix("CDHash=") }).dropFirst(7).description
    }

    static var arch: String {
        #if arch(x86_64)
        "x86_64"
        #else
        "arm64"
        #endif
    }

    static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func execute(arguments: [String] = [], input: String = "", hash: String? = nil, digest: String? = nil) throws -> Data {
        let args = Data(arguments.flatMap { Array($0.utf8) + [0] })
        let argsFile = root.appending(path: "args"), inputFile = root.appending(path: "in")
        try args.write(to: argsFile)
        try Data(input.utf8).write(to: inputFile)
        let command = PrivilegedAuth.shellCommand(environment: [("PATH", "/usr/bin:/bin"), ("HOME", root.path)], parameters: [
            argsFile.path, inputFile.path,
            digest ?? PrivilegedAuth.digest(args) + ":" + PrivilegedAuth.digest(Data(input.utf8)),
            String(getuid()), bundle.path, hash ?? self.hash, Self.arch, "Contents/Resources/Engine/run.sh"
        ])
        return try PrivilegedAuth.decodeResult(Data(Self.run("/bin/sh", ["-c", command]).utf8))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private let echoScript = """
dir="$(cd "$(dirname "$0")" && pwd)"
printf '%s\\0' "$dir" "$@"
cat
"""

@Test func elevatedCopyRunsVerifiedScriptAndCleansUp() throws {
    let fixture = try ElevationFixture(script: echoScript)
    defer { fixture.remove() }
    let arguments = ["it's", "a \"b\" \\ $HOME `x`", "", "中文 é"]
    let output = try fixture.execute(arguments: arguments, input: "body\n")
    let fields = output.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    #expect(fields.count == 6)
    #expect(fields[0].hasPrefix("/private/tmp/jing-elevated."))
    #expect(Array(fields[1...4]) == arguments)
    #expect(fields[5] == "body\n")
    let copy = fields[0].components(separatedBy: "/Jing.app/")[0]
    #expect(!FileManager.default.fileExists(atPath: copy))
}

@Test func elevatedCopyRefusesTampering() throws {
    let fixture = try ElevationFixture(script: echoScript)
    defer { fixture.remove() }
    #expect(throws: PlanError.failed(76)) { try fixture.execute(hash: String(repeating: "0", count: 40)) }
    #expect(throws: PlanError.failed(76)) { try fixture.execute(digest: "x:y") }
    try Data("echo owned".utf8).write(to: fixture.bundle.appending(path: "Contents/Resources/Engine/run.sh"))
    #expect(throws: PlanError.failed(76)) { try fixture.execute() }
}

@Test func elevatedCopyRefusesAddedFile() throws {
    let fixture = try ElevationFixture(script: echoScript)
    defer { fixture.remove() }
    try Data("x".utf8).write(to: fixture.bundle.appending(path: "Contents/Resources/Engine/extra.sh"))
    #expect(throws: PlanError.failed(76)) { try fixture.execute() }
}

@Test func elevatedScriptStatusReachesCaller() throws {
    let fixture = try ElevationFixture(script: "echo partial; exit 9")
    defer { fixture.remove() }
    #expect(throws: PlanError.failed(9)) { try fixture.execute() }
}

@Test func elevatedLogsAreAppendedAsTheUser() throws {
    let fixture = try ElevationFixture(script: """
    d="$JING_PRIVATE_DIR/Library/Logs/mole"; mkdir -p "$d"
    echo new > "$d/operations.log"; echo new > "$d/deletions.log"; printf '%s' "$JING_PRIVATE_DIR"; exit 0
    """)
    defer { fixture.remove() }
    let logs = fixture.root.appending(path: "Library/Logs/mole"), target = fixture.root.appending(path: "target")
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    try Data("old\n".utf8).write(to: logs.appending(path: "operations.log"))
    try Data("keep\n".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: logs.appending(path: "deletions.log"), withDestinationURL: target)
    let directory = String(decoding: try fixture.execute(), as: UTF8.self)
    #expect(directory.hasPrefix("/private/tmp/jing-elevated.") && directory.hasSuffix("/state"))
    #expect(!FileManager.default.fileExists(atPath: directory))
    #expect(try String(contentsOf: logs.appending(path: "operations.log"), encoding: .utf8) == "old\nnew\n")
    #expect(try String(contentsOf: target, encoding: .utf8) == "keep\n")
}

@Test func elevationNeedsTheRunningBundle() throws {
    let hash = try #require(PrivilegedAuth.runningCodeHash())
    #expect(hash.count == 40)
    let bundle = URL(filePath: "/Applications/Jing.app")
    #expect(PrivilegedAuth.relativeScript("/tmp/Engine/run.sh", in: bundle) == nil)
    #expect(PrivilegedAuth.relativeScript("/Applications/Jing.app2/run.sh", in: bundle) == nil)
    let outside = FileManager.default.temporaryDirectory.appending(path: "jing-outside-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: outside) }
    try Data().write(to: outside.appending(path: "run.sh"))
    #expect(throws: PlanError.failed(77)) {
        try PrivilegedAuth.runElevated(script: "run.sh", engineDirectory: outside)
    }
}
