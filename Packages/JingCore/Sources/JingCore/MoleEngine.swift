import Foundation

/// Synchronous adapter. Call from a worker task, never the main actor.
public struct MoleEngine: Sendable {
    public let directory: URL
    private let scanProcess: Process?

    public init(directory: URL, scanProcess: Process? = nil) {
        self.directory = directory
        self.scanProcess = scanProcess
    }

    public func clean(full: Bool = false) throws -> MolePlan {
        let bytes = try capture(["clean", full ? "full" : "user"])
        return try .parseClean(bytes, home: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory())
    }

    public func uninstall(app: URL) throws -> MolePlan {
        try .parseUninstall(capture(["uninstall", app.path]))
    }

    func capture(_ arguments: [String], script: String = "preview.sh", input: Data? = nil) throws -> Data {
        let process = (input == nil ? scanProcess : nil) ?? Process(), output = Pipe()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [directory.appending(path: script).standardizedFileURL.path] + arguments
        process.standardOutput = output
        // A private unlinked file avoids blocking on a full stdin pipe while the
        // worker is producing results and never exposes selections in argv.
        if let input {
            var name = Array((NSTemporaryDirectory() + "/jing.XXXXXX").utf8CString)
            let fd = mkstemp(&name)
            guard fd >= 0 else { throw PlanError.failed(74) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard unlink(name) == 0 else { throw PlanError.failed(74) }
            try handle.write(contentsOf: input)
            try handle.seek(toOffset: 0)
            process.standardInput = handle
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardError = FileHandle.standardError
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("MOLE_") && !$0.key.hasPrefix("_MOLE_") && !$0.key.hasPrefix("BASH_FUNC_")
        }
        for key in ["BASH_ENV", "ENV", "SUDO_USER", "CDPATH"] { env[key] = nil }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        process.environment = env
        try Task.checkCancellation()
        try process.run()
        if Task.isCancelled && input == nil && process.isRunning { process.terminate() }
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw PlanError.failed(process.terminationStatus) }
        return result
    }
}
