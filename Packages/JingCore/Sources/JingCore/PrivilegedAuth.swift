import Darwin
import Foundation

/// Zero-residue native macOS privilege elevation via `/usr/bin/osascript`
/// (`do shell script ... with administrator privileges`).
///
/// Security invariants:
/// - Never installs `/etc/sudoers.d` rules or persistent helper binaries.
/// - Never interpolates caller/user paths or dynamic arguments into AppleScript;
///   arguments and optional stdin payload are passed via private `0600` files
///   inside a `0700` `mkdtemp` directory that is removed on return.
/// - Validates that the target script stays strictly inside `engineDirectory`.
/// - Fails closed with `PlanError.failed(77)` in test / no-auth environments.
public enum PrivilegedAuth: Sendable {
    private static let fixedPath = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"

    static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func containsForbiddenControlChar(_ value: String) -> Bool {
        value.utf8.contains { $0 == 0 || $0 == 0x0A || $0 == 0x0D }
    }

    private static func validatedScriptPath(script: String, engineDirectory: URL) throws -> String {
        guard !script.isEmpty, !containsForbiddenControlChar(script) else {
            throw PlanError.unsafeSelection
        }
        var baseRaw = engineDirectory.standardizedFileURL.path
        while baseRaw.count > 1 && baseRaw.hasSuffix("/") { baseRaw.removeLast() }
        var baseResolved = engineDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        while baseResolved.count > 1 && baseResolved.hasSuffix("/") { baseResolved.removeLast() }
        let candidateURL = engineDirectory.appending(path: script).standardizedFileURL
        let candidateRaw = candidateURL.path
        guard candidateRaw.hasPrefix(baseRaw + "/") else {
            throw PlanError.unsafeSelection
        }
        var st = stat()
        guard lstat(candidateRaw, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PlanError.unsafeSelection
        }
        let candidateResolved = candidateURL.resolvingSymlinksInPath().path
        guard candidateResolved.hasPrefix(baseResolved + "/"),
              !containsForbiddenControlChar(candidateResolved) else {
            throw PlanError.unsafeSelection
        }
        return candidateResolved
    }

    private static func validatedInvokingContext() throws -> (uid: uid_t, gid: gid_t, user: String, home: String) {
        let uid = getuid()
        let gid = getgid()
        guard uid != 0, let pw = getpwuid(uid), let pwName = pw.pointee.pw_name else {
            throw PlanError.failed(77)
        }
        let user = String(cString: pwName)
        guard !user.isEmpty, user != "root", !containsForbiddenControlChar(user) else {
            throw PlanError.failed(77)
        }
        let envHome = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let rawHome = envHome
            ?? pw.pointee.pw_dir.map { String(cString: $0) }
            ?? NSHomeDirectory()
        var home = URL(filePath: rawHome).standardizedFileURL.path
        while home.count > 1 && home.hasSuffix("/") {
            home.removeLast()
        }
        var st = stat()
        guard home.hasPrefix("/"), home != "/",
              !containsForbiddenControlChar(home),
              lstat(home, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            throw PlanError.failed(77)
        }
        return (uid, gid, user, home)
    }

    private static func createPrivateFile(at path: String, contents: Data? = nil) throws {
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw PlanError.failed(74) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if let contents, !contents.isEmpty {
            try handle.write(contentsOf: contents)
        }
        try handle.close()
    }

    public static func runElevated(
        script: String,
        arguments: [String] = [],
        engineDirectory: URL,
        input: Data? = nil,
        process: Process? = nil
    ) throws -> Data {
        let env = ProcessInfo.processInfo.environment
        if env["MOLE_TEST_MODE"] == "1" || env["MOLE_TEST_NO_AUTH"] == "1" {
            throw PlanError.failed(77)
        }
        try Task.checkCancellation()

        let scriptPath = try validatedScriptPath(script: script, engineDirectory: engineDirectory)
        let ctx = try validatedInvokingContext()

        var encodedArgs = Data()
        for arg in arguments {
            guard !arg.utf8.contains(0) else { throw PlanError.unsafeSelection }
            encodedArgs.append(contentsOf: arg.utf8)
            encodedArgs.append(0)
        }

        let templatePath = (NSTemporaryDirectory() as NSString).appendingPathComponent("jing-auth.XXXXXX")
        var dirTemplate = Array(templatePath.utf8CString)
        guard let rawDir = mkdtemp(&dirTemplate) else {
            throw PlanError.failed(74)
        }
        let tempDir = String(cString: rawDir)
        defer {
            try? FileManager.default.removeItem(atPath: tempDir)
        }
        guard tempDir.hasPrefix("/"),
              !containsForbiddenControlChar(tempDir),
              chmod(tempDir, mode_t(0o700)) == 0 else {
            throw PlanError.failed(74)
        }

        let argsPath = tempDir + "/args"
        let inputPath = tempDir + "/in"
        let outputPath = tempDir + "/out"
        let statusPath = tempDir + "/rc"

        try createPrivateFile(at: argsPath, contents: encodedArgs)
        try createPrivateFile(at: inputPath, contents: input)
        try createPrivateFile(at: outputPath)
        try createPrivateFile(at: statusPath)

        let envPairs: [(String, String)] = [
            ("HOME", ctx.home),
            ("JING_USER_HOME", ctx.home),
            ("SUDO_USER", ctx.user),
            ("SUDO_UID", String(ctx.uid)),
            ("SUDO_GID", String(ctx.gid)),
            ("PATH", fixedPath),
            ("HOMEBREW_NO_AUTO_UPDATE", "1")
        ]
        let envPrefix = envPairs
            .map { "\($0.0)=\(shellSingleQuote($0.1))" }
            .joined(separator: " ")

        // Read NUL-delimited args from $1, execute script $2 with stdin $3 and stdout $4,
        // persist exit code in $5, and chown $4/$5 back to invoking uid:gid ($6).
        let wrapper = "_a=(); while IFS= read -r -d \"\" _x; do _a+=(\"$_x\"); done < \"$1\"; /bin/bash \"$2\" ${_a[@]+\"${_a[@]}\"} < \"$3\" > \"$4\"; _rc=$?; printf \"%s\\n\" \"$_rc\" > \"$5\"; /usr/sbin/chown \"$6\" \"$4\" \"$5\" 2>/dev/null || true; exit \"$_rc\""

        let shellCommand = [
            "/usr/bin/env -i",
            envPrefix,
            "/bin/bash -c",
            shellSingleQuote(wrapper),
            "_",
            shellSingleQuote(argsPath),
            shellSingleQuote(scriptPath),
            shellSingleQuote(inputPath),
            shellSingleQuote(outputPath),
            shellSingleQuote(statusPath),
            shellSingleQuote("\(ctx.uid):\(ctx.gid)")
        ].joined(separator: " ")

        let appleScript = "do shell script \"\(appleScriptEscape(shellCommand))\" with administrator privileges\n"

        let proc = (input == nil ? process : nil) ?? Process()
        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        proc.executableURL = URL(filePath: "/usr/bin/osascript")
        proc.arguments = ["-"]
        proc.standardInput = stdinPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe

        try Task.checkCancellation()
        try proc.run()
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(appleScript.utf8))
        try? stdinPipe.fileHandleForWriting.close()
        if Task.isCancelled && input == nil && proc.isRunning {
            proc.terminate()
        }
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let recordedStatus: Int32? = {
            guard let text = try? String(contentsOfFile: statusPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                return nil
            }
            return Int32(text)
        }()

        if proc.terminationStatus != 0 {
            if let rc = recordedStatus, rc != 0 {
                throw PlanError.failed(rc)
            }
            let stderrText = String(decoding: stderrData, as: UTF8.self).lowercased()
            if stderrText.contains("-128")
                || stderrText.contains("user canceled")
                || stderrText.contains("user cancelled") {
                throw PlanError.authCancelled
            }
            throw PlanError.failed(proc.terminationStatus)
        }

        if let rc = recordedStatus, rc != 0 {
            throw PlanError.failed(rc)
        }

        var outStat = stat()
        guard lstat(outputPath, &outStat) == 0,
              (outStat.st_mode & S_IFMT) == S_IFREG,
              outStat.st_uid == ctx.uid else {
            throw PlanError.failed(74)
        }
        return try Data(contentsOf: URL(filePath: outputPath))
    }
}
