import CryptoKit
import Darwin
import Foundation

/// Zero-residue native macOS privilege elevation via `/usr/bin/osascript`
/// (`do shell script ... with administrator privileges`).
///
/// Security invariants:
/// - Never installs `/etc/sudoers.d` rules or persistent helper binaries.
/// - Never interpolates caller/user paths or dynamic arguments into AppleScript;
///   arguments and optional stdin payload are passed via private `0600` files
///   inside a `0700` `mkdtemp` directory that is removed on return. Root reads them
///   with the invoking user's rights and checks their digests.
/// - Never runs the app's own files as root: they are writable by the user. Root copies
///   the bundle into a directory only it can write, verifies the copy against the code
///   hash of this running process, and executes the script from that copy.
/// - Root never opens a user-writable path for writing. Results return through stdout; log
///   lines are appended to the user's files with the user's rights.
/// - Root's PATH holds system directories only: the user can write to Homebrew's.
/// - Fails closed with `PlanError.failed(77)` in test / no-auth environments.
public enum PrivilegedAuth: Sendable {
    private static let fixedPath = "/usr/bin:/bin:/usr/sbin:/sbin"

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

    /// The kernel's code hash for this process. Security.framework only reports the hash of
    /// the file on disk, which may have been replaced since launch.
    static func runningCodeHash() -> String? {
        typealias CSOps = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer, Int) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") else { return nil }
        let csops = unsafeBitCast(symbol, to: CSOps.self)
        var hash = [UInt8](repeating: 0, count: 20)
        guard csops(getpid(), 5, &hash, hash.count) == 0, hash.contains(where: { $0 != 0 }) else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    static func relativeScript(_ scriptPath: String, in bundle: URL) -> String? {
        let root = bundle.standardizedFileURL.resolvingSymlinksInPath().path
        guard root.hasSuffix(".app"), scriptPath.hasPrefix(root + "/") else { return nil }
        return String(scriptPath.dropFirst(root.count + 1))
    }

    private static var architecture: String {
        #if arch(x86_64)
        "x86_64"
        #else
        "arm64"
        #endif
    }

    static let copyFailed: Int32 = 73
    static let verificationFailed: Int32 = 76
    static let resultPrefix = "JING-RESULT:"

    // $1 args  $2 stdin  $3 their SHA-256 digests joined by ":"  $4 uid
    // $5 bundle  $6 code hash  $7 architecture  $8 script path inside the bundle
    static let wrapper = #"""
    umask 077
    _root=""; _rc=1; _sent=0; _uid="$4"
    _append="umask 077; [[ ! -L \"\$1\" ]] && [[ -f \"\$1\" || ! -e \"\$1\" ]] || exit 1
        /bin/mkdir -p \"\${1%/*}\" && /bin/cat >> \"\$1\""
    _as_user() {
        if [[ $EUID -eq 0 ]]; then
            /usr/bin/sudo -n -u "#$_uid" "$@"
        else
            "$@"
        fi
    }
    _finish() {
        # A closed pipe must not skip the cleanup below.
        trap "" HUP INT TERM PIPE
        if [[ $_sent -eq 0 ]]; then
            _sent=1
            printf "JING-RESULT:%s:" "$_rc"
            [[ -n "$_root" && -f "$_root/out" ]] && /usr/bin/base64 -i "$_root/out" | /usr/bin/tr -d "\n"
            printf "\n"
        fi
        if [[ -n "$_root" ]]; then
            for _log in mole.log operations.log deletions.log; do
                [[ -s "$_root/state/Library/Logs/mole/$_log" ]] || continue
                _as_user /bin/bash -c "$_append" _ "$HOME/Library/Logs/mole/$_log" \
                    < "$_root/state/Library/Logs/mole/$_log" > /dev/null 2>&1 && continue
                # Keep the record in the system log when the file cannot take it.
                {
                    echo "Cannot write $_log; its new lines follow"
                    /bin/cat "$_root/state/Library/Logs/mole/$_log"
                } | /usr/bin/logger -p user.error -t Jing > /dev/null 2>&1
            done
        fi
        if [[ "$_root" == /private/tmp/jing-elevated.* && -d "$_root" && ! -L "$_root" ]]; then
            /bin/rm -rf "$_root"
        fi
        exit 0
    }
    trap _finish EXIT
    trap "_rc=129; exit" HUP
    trap "_rc=130; exit" INT
    trap "_rc=143; exit" TERM
    _fail() { _rc=$1; exit; }
    _digest() { /usr/bin/shasum -a 256 < "$1" | /usr/bin/cut -c 1-64; }

    _root="$(/usr/bin/mktemp -d /private/tmp/jing-elevated.XXXXXXXXXX)" || _fail 73
    _as_user /bin/cat "$1" > "$_root/args" || _fail 73
    _as_user /bin/cat "$2" > "$_root/in" || _fail 73
    [[ "$(_digest "$_root/args"):$(_digest "$_root/in")" == "$3" ]] || _fail 76
    /usr/bin/ditto --noacl "$5" "$_root/Jing.app" || _fail 73
    /usr/bin/codesign --verify --strict --arch "$7" -R="cdhash H\"$6\"" "$_root/Jing.app" || _fail 76
    if [[ $EUID -eq 0 ]]; then
        /usr/sbin/chown -RhP root:wheel "$_root/Jing.app" || _fail 73
    fi
    /bin/chmod -RP go-w,go+rX "$_root/Jing.app" || _fail 73
    # Helpers started with sudo -u source files from this copy.
    /bin/chmod 0711 "$_root" || _fail 73
    /bin/mkdir -m 0700 "$_root/state" || _fail 73
    _args=()
    while IFS= read -r -d "" _arg; do _args+=("$_arg"); done < "$_root/args"
    cd / || _fail 73
    umask 022
    (umask 077; : > "$_root/out") || _fail 73
    JING_PRIVATE_DIR="$_root/state" /bin/bash "$_root/Jing.app/$8" ${_args[@]+"${_args[@]}"} < "$_root/in" > "$_root/out"
    _rc=$?
    exit
    """#

    static func shellCommand(environment: [(String, String)], parameters: [String]) -> String {
        let environment = environment.map { "\($0.0)=\(shellSingleQuote($0.1))" }.joined(separator: " ")
        return (["/usr/bin/env -i", environment, "/bin/bash -c", shellSingleQuote(wrapper), "_"]
            + parameters.map(shellSingleQuote)).joined(separator: " ")
    }

    static func decodeResult(_ output: Data) throws -> Data {
        let text = String(decoding: output, as: UTF8.self)
        guard let start = text.range(of: resultPrefix, options: .backwards) else { throw PlanError.failed(74) }
        let fields = text[start.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == 2, let status = Int32(fields[0]) else { throw PlanError.failed(74) }
        guard status == 0 else { throw PlanError.failed(status) }
        guard let data = Data(base64Encoded: String(fields[1])) else { throw PlanError.failed(74) }
        return data
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        let bundle = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard let relative = relativeScript(scriptPath, in: bundle),
              !containsForbiddenControlChar(bundle.path),
              let codeHash = runningCodeHash() else { throw PlanError.failed(77) }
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
        try createPrivateFile(at: argsPath, contents: encodedArgs)
        try createPrivateFile(at: inputPath, contents: input)

        let command = shellCommand(environment: [
            ("HOME", ctx.home),
            ("JING_USER_HOME", ctx.home),
            ("SUDO_USER", ctx.user),
            ("SUDO_UID", String(ctx.uid)),
            ("SUDO_GID", String(ctx.gid)),
            ("PATH", fixedPath),
            ("HOMEBREW_NO_AUTO_UPDATE", "1")
        ], parameters: [
            argsPath, inputPath, digest(encodedArgs) + ":" + digest(input ?? Data()), String(ctx.uid),
            bundle.path, codeHash, architecture, relative
        ])
        let appleScript = "do shell script \"\(appleScriptEscape(command))\" with administrator privileges without altering line endings\n"

        let proc = (input == nil ? process : nil) ?? Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.executableURL = URL(filePath: "/usr/bin/osascript")
        proc.arguments = ["-"]
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try Task.checkCancellation()
        try proc.run()
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(appleScript.utf8))
        try? stdinPipe.fileHandleForWriting.close()
        if Task.isCancelled && input == nil && proc.isRunning {
            proc.terminate()
        }
        // The wrapper reports failures through stdout and exits 0, so stderr only ever
        // holds a short osascript error and cannot fill its pipe.
        let result = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            let stderrText = String(decoding: stderrData, as: UTF8.self).lowercased()
            if stderrText.contains("-128")
                || stderrText.contains("user canceled")
                || stderrText.contains("user cancelled") {
                throw PlanError.authCancelled
            }
            throw PlanError.failed(proc.terminationStatus)
        }
        return try decodeResult(result)
    }
}
