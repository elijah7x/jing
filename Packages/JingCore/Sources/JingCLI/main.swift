import Foundation
import JingCore

let args = Array(CommandLine.arguments.dropFirst())
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
guard args.count >= 2, geteuid() != 0 else { exit(64) }
let engine = MoleEngine(directory: URL(filePath: args[0], directoryHint: .isDirectory))
do {
    let plan: MolePlan
    switch Array(args.dropFirst()) {
    case ["clean"], ["clean", "--full"]:
        plan = try engine.clean(full: args.last == "--full")
    case let a where a.count == 2 && a[0] == "uninstall" && a[1].hasPrefix("/") && a[1].hasSuffix(".app"):
        plan = try engine.uninstall(app: URL(filePath: a[1]))
    default:
        FileHandle.standardError.write(Data("See bin/jing --help\n".utf8))
        exit(64)
    }
    FileHandle.standardOutput.write(try encoder.encode(plan) + Data([10]))
} catch {
    FileHandle.standardError.write(Data("Jing could not prepare a complete plan: \(error)\n".utf8))
    exit(1)
}
