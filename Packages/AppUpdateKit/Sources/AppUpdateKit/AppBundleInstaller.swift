import Foundation
import Security
import os

/// Extension of `AppBundleInstalling` for installers capable of spawning a detached
/// out-of-process live-handoff swapper before the host application terminates.
public protocol DetachedAppBundleInstalling: AppBundleInstalling {
    func launchDetached(_ request: AppBundleInstallRequest) throws
}

/// Clean-room out-of-process macOS application bundle installer implementing pre-flight validation,
/// code-signature and Info.plist verification, same-volume staging via `ditto`, atomic backup and
/// swap with mandatory rollback, quarantine stripping, completion markers, and relaunch modes.
public struct AppBundleInstaller: AppBundleInstalling, DetachedAppBundleInstalling, Sendable {
    /// Controls the code-signing requirement enforced during bundle verification.
    public enum SigningRequirementPolicy: Equatable, Sendable {
        /// Production policy pinning Apple generic trust anchor, designated bundle identifier,
        /// Developer ID Application intermediate/leaf OIDs, and leaf `subject.OU == teamIdentifier`.
        case developerID
        /// Designated-identifier-only requirement (`identifier "<bundleIdentifier>"`), intended
        /// for ad-hoc codesigned test bundles in temporary directories.
        case designatedIdentifierOnly
        /// Explicit `codesign` / `SecRequirement` requirement string.
        case custom(String)
    }

    /// Fault-injection hooks used to verify atomic rollback behavior in automated tests.
    public enum FaultInjection: String, Equatable, Sendable {
        /// Injects a failure during the final atomic rename into the destination bundle path,
        /// verifying mandatory rollback of the backed-up original bundle.
        case failSwapMove
    }

    public let signingPolicy: SigningRequirementPolicy
    public let faultInjection: FaultInjection?
    public let waitForParentTimeoutSeconds: Int
    public let executionTimeout: Duration

    public init(
        signingPolicy: SigningRequirementPolicy = .developerID,
        faultInjection: FaultInjection? = nil,
        waitForParentTimeoutSeconds: Int = 60,
        executionTimeout: Duration = .seconds(300)
    ) {
        self.signingPolicy = signingPolicy
        self.faultInjection = faultInjection
        self.waitForParentTimeoutSeconds = max(1, waitForParentTimeoutSeconds)
        self.executionTimeout = executionTimeout
    }

    // MARK: - AppBundleInstalling

    public func install(_ request: AppBundleInstallRequest) async throws -> AppBundleInstallResult {
        let destinationParent = request.destinationAppURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: destinationParent.path) else {
            throw UpdateError.destinationNotWritable(path: destinationParent.path)
        }

        let requirement = try Self.signingRequirementString(
            bundleIdentifier: request.bundleIdentifier,
            teamIdentifier: request.teamIdentifier,
            policy: signingPolicy
        )

        let arguments = buildSwapperArguments(request: request, signingRequirement: requirement)
        let output = try await SubprocessRunner.run(
            executableURL: Self.swapperShellURL,
            arguments: arguments,
            timeout: executionTimeout
        )

        if output.exitCode == 0 {
            return AppBundleInstallResult(
                installedAppURL: request.destinationAppURL,
                installedVersion: request.expectedVersion,
                relaunchMode: request.relaunchMode
            )
        }

        throw Self.mapSwapperError(
            exitCode: output.exitCode,
            stderr: output.stderr,
            request: request
        )
    }

    // MARK: - Detached Live-Handoff Mode

    public func launchDetached(_ request: AppBundleInstallRequest) throws {
        let destinationParent = request.destinationAppURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: destinationParent.path) else {
            throw UpdateError.destinationNotWritable(path: destinationParent.path)
        }

        try Self.verifyStagedBundleInfo(
            stagedAppURL: request.stagedAppURL,
            expectedBundleIdentifier: request.bundleIdentifier,
            expectedVersion: request.expectedVersion,
            releaseVersionInfoKey: request.releaseVersionInfoKey
        )

        try Self.verifyStagedBundleStaticCode(
            stagedAppURL: request.stagedAppURL,
            bundleIdentifier: request.bundleIdentifier,
            teamIdentifier: request.teamIdentifier,
            policy: signingPolicy
        )

        let requirement = try Self.signingRequirementString(
            bundleIdentifier: request.bundleIdentifier,
            teamIdentifier: request.teamIdentifier,
            policy: signingPolicy
        )

        let process = Process()
        process.executableURL = Self.swapperShellURL
        process.arguments = buildSwapperArguments(request: request, signingRequirement: requirement)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw UpdateError.ioFailure("Failed to launch installer process: \(error.localizedDescription)")
        }
    }

    // MARK: - Shared Validation Helpers (Spec Section 5)

    public static func signingRequirementString(
        bundleIdentifier: String,
        teamIdentifier: String,
        policy: SigningRequirementPolicy = .developerID
    ) throws -> String {
        switch policy {
        case .developerID:
            guard isSafeRequirementLiteral(bundleIdentifier),
                  isValidTeamIdentifier(teamIdentifier) else {
                throw UpdateError.invalidSigningRequirement
            }
            return """
            anchor apple generic and identifier "\(bundleIdentifier)" \
            and certificate 1[field.1.2.840.113635.100.6.2.6] \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] \
            and certificate leaf[subject.OU] = "\(teamIdentifier)"
            """

        case .designatedIdentifierOnly:
            guard isSafeRequirementLiteral(bundleIdentifier) else {
                throw UpdateError.invalidSigningRequirement
            }
            return #"identifier "\#(bundleIdentifier)""#

        case .custom(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw UpdateError.invalidSigningRequirement
            }
            return trimmed
        }
    }

    public static func verifyStagedBundleStaticCode(
        stagedAppURL: URL,
        bundleIdentifier: String,
        teamIdentifier: String,
        policy: SigningRequirementPolicy = .developerID
    ) throws {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(stagedAppURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw UpdateError.unsignedBundle
        }

        let requirementText = try signingRequirementString(
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: teamIdentifier,
            policy: policy
        )

        var requirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
        guard reqStatus == errSecSuccess, let requirement else {
            throw UpdateError.invalidSigningRequirement
        }

        let flags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures
                | kSecCSCheckNestedCode
                | kSecCSStrictValidate
        )
        let validityStatus = SecStaticCodeCheckValidityWithErrors(staticCode, flags, requirement, nil)
        guard validityStatus == errSecSuccess else {
            throw UpdateError.invalidCodeSignature(status: validityStatus)
        }
    }

    public static func verifyStagedBundleInfo(
        stagedAppURL: URL,
        expectedBundleIdentifier: String,
        expectedVersion: AppVersion,
        releaseVersionInfoKey: String?
    ) throws {
        let infoPlistURL = stagedAppURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist")

        let plistDict: [String: Any]
        do {
            let data = try Data(contentsOf: infoPlistURL)
            guard let parsed = try PropertyListSerialization.propertyList(
                from: data,
                format: nil
            ) as? [String: Any] else {
                throw UpdateError.bundleIdentifierMismatch(expected: expectedBundleIdentifier, actual: nil)
            }
            plistDict = parsed
        } catch let error as UpdateError {
            throw error
        } catch {
            throw UpdateError.bundleIdentifierMismatch(expected: expectedBundleIdentifier, actual: nil)
        }

        let actualBundleID = plistDict["CFBundleIdentifier"] as? String
        guard actualBundleID == expectedBundleIdentifier else {
            throw UpdateError.bundleIdentifierMismatch(
                expected: expectedBundleIdentifier,
                actual: actualBundleID
            )
        }

        let shortVersion = plistDict["CFBundleShortVersionString"] as? String
        let build = plistDict["CFBundleVersion"] as? String
        let releaseVersion = releaseVersionInfoKey.flatMap { plistDict[$0] as? String }
        let actualVersion = AppVersion.fromBundleInfo(
            shortVersion: shortVersion,
            releaseVersion: releaseVersion,
            build: build
        )
        guard actualVersion == expectedVersion else {
            throw UpdateError.bundleVersionMismatch(
                expected: expectedVersion,
                actual: actualVersion
            )
        }
    }

    static func isValidTeamIdentifier(_ teamID: String) -> Bool {
        !teamID.isEmpty && teamID.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
    }

    private static func isSafeRequirementLiteral(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return !value.contains("\"")
            && !value.contains("\\")
            && !value.contains("\n")
            && !value.contains("\r")
    }

    // MARK: - Swapper Invocation & Error Mapping

    private func buildSwapperArguments(
        request: AppBundleInstallRequest,
        signingRequirement: String
    ) -> [String] {
        [
            "-c",
            Self.swapperScript,
            "appupdatekit-swapper",
            "--staged", request.stagedAppURL.path,
            "--destination", request.destinationAppURL.path,
            "--bundle-id", request.bundleIdentifier,
            "--expected-short-version", request.expectedVersion.numericVersionString,
            "--expected-release-version", request.expectedVersion.releaseVersionString,
            "--expected-build", String(request.expectedVersion.build),
            "--release-version-key", request.releaseVersionInfoKey ?? "",
            "--signing-requirement", signingRequirement,
            "--relaunch-mode", request.relaunchMode.rawValue,
            "--wait-pid", String(request.waitForProcessID ?? 0),
            "--wait-timeout", String(waitForParentTimeoutSeconds),
            "--fault-inject", faultInjection?.rawValue ?? "",
        ]
    }

    private struct SwapperErrorPayload: Decodable {
        let code: String
        let detail: String?
        let actualBundleID: String?
        let actualShortVersion: String?
        let actualReleaseVersion: String?
        let actualBuild: String?
        let codesignStatus: Int32?
    }

    private static func mapSwapperError(
        exitCode: Int32,
        stderr: Data,
        request: AppBundleInstallRequest
    ) -> UpdateError {
        let stderrText = String(decoding: stderr, as: UTF8.self)
        let prefix = "APPUPDATEKIT_ERROR_JSON:"

        for line in stderrText.split(whereSeparator: \.isNewline).reversed() {
            if let range = line.range(of: prefix) {
                let jsonString = String(line[range.upperBound...])
                if let payload = try? JSONDecoder().decode(
                    SwapperErrorPayload.self,
                    from: Data(jsonString.utf8)
                ) {
                    let detail = payload.detail ?? ""
                    switch payload.code {
                    case "destination_not_writable":
                        let path = detail.isEmpty
                            ? request.destinationAppURL.deletingLastPathComponent().path
                            : detail
                        return .destinationNotWritable(path: path)

                    case "bundle_id_mismatch":
                        return .bundleIdentifierMismatch(
                            expected: request.bundleIdentifier,
                            actual: payload.actualBundleID
                        )

                    case "bundle_version_mismatch":
                        let actualVersion = AppVersion.fromBundleInfo(
                            shortVersion: payload.actualShortVersion,
                            releaseVersion: payload.actualReleaseVersion,
                            build: payload.actualBuild
                        )
                        return .bundleVersionMismatch(
                            expected: request.expectedVersion,
                            actual: actualVersion
                        )

                    case "invalid_code_signature":
                        return .invalidCodeSignature(status: payload.codesignStatus ?? exitCode)

                    case "staging_failed":
                        return .stagingFailed(detail)

                    case "backup_failed":
                        return .backupFailed(detail)

                    case "swap_failed":
                        return .swapFailed(detail)

                    case "rollback_failed":
                        return .rollbackFailed(detail)

                    case "wait_timeout":
                        return .relaunchTimedOut

                    default:
                        return .installHelperFailed(exitCode: exitCode)
                    }
                }
            }
        }

        return .installHelperFailed(exitCode: exitCode)
    }

    // MARK: - Out-of-Process Swapper

    /// The shell that runs the swapper.
    ///
    /// The swapper must work on a Mac that has never had Xcode or its command line tools, so it may
    /// call only programs that ship with macOS. Paths such as `/usr/bin/python3` and `/usr/bin/git`
    /// exist on every Mac but are placeholders that ask to install the developer tools and exit.
    static let swapperShellURL = URL(fileURLWithPath: "/bin/sh")

    /// Swapper executed as `/bin/sh -c <script> <name> <flag> <value>...` (POSIX shell syntax only).
    /// Paths and parameters arrive strictly through `argv`; nothing is interpolated into the script.
    static let swapperScript = #"""
error_prefix='APPUPDATEKIT_ERROR_JSON:'
staged='' destination='' bundle_id='' expected_short='' expected_release='' expected_build=''
release_key='' requirement='' relaunch_mode=none wait_pid=0 wait_timeout=60 fault=''

while [ "$#" -ge 2 ]; do
    case "$1" in
        --staged) staged=$2 ;;
        --destination) destination=$2 ;;
        --bundle-id) bundle_id=$2 ;;
        --expected-short-version) expected_short=$2 ;;
        --expected-release-version) expected_release=$2 ;;
        --expected-build) expected_build=$2 ;;
        --release-version-key) release_key=$2 ;;
        --signing-requirement) requirement=$2 ;;
        --relaunch-mode) relaunch_mode=$2 ;;
        --wait-pid) wait_pid=$2 ;;
        --wait-timeout) wait_timeout=$2 ;;
        --fault-inject) fault=$2 ;;
        *) exit 64 ;;
    esac
    shift 2
done

for required in "$staged" "$destination" "$bundle_id" "$expected_short" \
    "$expected_release" "$expected_build" "$requirement"; do
    [ -n "$required" ] || exit 64
done
case "$staged" in /?*) ;; *) exit 64 ;; esac
case "$destination" in /?*) ;; *) exit 64 ;; esac

staged_parent=${staged%/*}
destination_parent=${destination%/*}
[ -n "$destination_parent" ] || destination_parent=/
app_name=${destination##*/}
work_dir=''
backup_dir=''

path_exists() { [ -e "$1" ] || [ -L "$1" ]; }

remove_path() {
    [ -n "$1" ] && [ "$1" != / ] || return 0
    /bin/rm -rf "$1" >/dev/null 2>&1
    return 0
}

# Renames $1 to $2, never moving into an existing directory at $2.
rename_path() {
    if path_exists "$2"; then
        printf '%s already exists\n' "$2"
        return 1
    fi
    /bin/mv "$1" "$2" 2>&1
}

json_escape() {
    printf '%s' "$1" | LC_ALL=C /usr/bin/tr '\000-\037\177' ' ' \
        | LC_ALL=C /usr/bin/sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

json_field() {
    [ -z "$2" ] || printf ',"%s":"%s"' "$1" "$(json_escape "$2")"
}

mark_complete() {
    [ ! -d "$staged_parent" ] || : > "$staged_parent/install.complete"
}

relaunch() {
    path_exists "$destination" || return 0
    attempt=0
    while [ "$attempt" -lt 3 ]; do
        case "$relaunch_mode" in
            foreground) /usr/bin/open "$destination" >/dev/null 2>&1 && return 0 ;;
            background) /usr/bin/open -g "$destination" >/dev/null 2>&1 && return 0 ;;
            *) return 0 ;;
        esac
        attempt=$((attempt + 1))
        /bin/sleep 1
    done
    return 0
}

# fail <exit> <code> <detail> <discard-staged yes|no> <reopen yes|no> [extra JSON fields]
fail() {
    [ "$4" = no ] || remove_path "$staged"
    mark_complete
    [ "$5" = no ] || relaunch
    printf '%s{"code":"%s","detail":"%s"%s}\n' \
        "$error_prefix" "$2" "$(json_escape "$3")" "${6:-}" >&2
    exit "$1"
}

read_info() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$staged/Contents/Info.plist" 2>/dev/null
}

# Canonical spelling of a version: no surrounding space, "v" prefix or trailing ".0" components.
canonical_version() {
    value=$(printf '%s' "$1" | /usr/bin/sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^[vV]//')
    core=${value%%-*}
    suffix=${value#"$core"}
    while [ "$core" != "${core%.0}" ]; do core=${core%.0}; done
    printf '%s%s' "$core" "$suffix"
}

canonical_build() {
    printf '%s' "$1" | /usr/bin/sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^0*\([0-9]\)/\1/'
}

if [ "$wait_pid" -gt 0 ]; then
    trap '' HUP
    remaining=$((wait_timeout * 4))
    while /bin/kill -0 "$wait_pid" 2>/dev/null; do
        if [ "$remaining" -le 0 ]; then
            fail 10 wait_timeout "Process $wait_pid did not exit within ${wait_timeout}s" yes no
        fi
        remaining=$((remaining - 1))
        /bin/sleep 0.25
    done
fi

if [ ! -d "$destination_parent" ] || [ ! -w "$destination_parent" ] || [ ! -x "$destination_parent" ]; then
    fail 11 destination_not_writable "$destination_parent" no yes
fi

actual_id=$(read_info CFBundleIdentifier)
if [ "$actual_id" != "$bundle_id" ]; then
    fail 12 bundle_id_mismatch "Expected $bundle_id, got $actual_id" yes yes \
        "$(json_field actualBundleID "$actual_id")"
fi

actual_short=$(read_info CFBundleShortVersionString)
actual_build=$(read_info CFBundleVersion)
actual_release=''
[ -z "$release_key" ] || actual_release=$(read_info "$release_key")
case "$actual_release" in
    '' | '$('*) effective_release=$actual_short ;;
    *) effective_release=$actual_release ;;
esac
if [ "$(canonical_version "$actual_short")" != "$(canonical_version "$expected_short")" ] \
    || [ "$(canonical_version "$effective_release")" != "$(canonical_version "$expected_release")" ] \
    || [ "$(canonical_build "$actual_build")" != "$(canonical_build "$expected_build")" ]; then
    fail 13 bundle_version_mismatch 'Staged bundle version does not match expected version' yes yes \
        "$(json_field actualShortVersion "$actual_short")$(json_field actualReleaseVersion "$actual_release")$(json_field actualBuild "$actual_build")"
fi

output=$(/usr/bin/codesign --verify --deep --strict "-R=$requirement" "$staged" 2>&1)
status=$?
if [ "$status" -ne 0 ]; then
    fail 14 invalid_code_signature "$output" yes yes ",\"codesignStatus\":$status"
fi

if ! work_dir=$(/usr/bin/mktemp -d "$destination_parent/.appupdatekit-stage-XXXXXXXXXXXX" 2>/dev/null); then
    fail 20 staging_failed "Cannot create a staging directory in $destination_parent" yes yes
fi
if ! output=$(/usr/bin/ditto "$staged" "$work_dir/$app_name" 2>&1); then
    remove_path "$work_dir"
    fail 21 staging_failed "$output" yes yes
fi
if ! backup_dir=$(/usr/bin/mktemp -d "$destination_parent/.appupdatekit-backup-XXXXXXXXXXXX" 2>/dev/null); then
    remove_path "$work_dir"
    fail 22 backup_failed "Cannot create a backup directory in $destination_parent" yes yes
fi

# A logout must not interrupt the two renames, which would leave no app at the destination.
trap '' TERM
had_existing=no
if path_exists "$destination"; then
    had_existing=yes
    if ! output=$(rename_path "$destination" "$backup_dir/$app_name"); then
        remove_path "$work_dir"
        remove_path "$backup_dir"
        fail 23 backup_failed "$output" yes yes
    fi
fi

if [ "$fault" = failSwapMove ]; then
    output='Injected mid-swap move failure'
    swapped=no
elif output=$(rename_path "$work_dir/$app_name" "$destination"); then
    swapped=yes
else
    swapped=no
fi

if [ "$swapped" = no ]; then
    swap_detail=$output
    remove_path "$work_dir"
    if [ "$had_existing" = yes ]; then
        remove_path "$destination"
        if ! output=$(rename_path "$backup_dir/$app_name" "$destination"); then
            # The only copy of the previous app stays in the backup directory.
            fail 25 rollback_failed "Swap failed ($swap_detail); rollback failed ($output)" yes no
        fi
    fi
    remove_path "$backup_dir"
    fail 24 swap_failed "$swap_detail" yes yes
fi
trap - TERM

remove_path "$backup_dir"
remove_path "$work_dir"
remove_path "$staged"
/usr/bin/xattr -dr com.apple.quarantine "$destination" >/dev/null 2>&1
mark_complete
relaunch
exit 0
"""#
}

// MARK: - Supervised Subprocess Runner (Spec Section 4.10)

struct SubprocessOutput: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
}

private struct SubprocessBox<Value>: @unchecked Sendable {
    let value: Value
}

enum SubprocessRunner {
    static func run(
        executableURL: URL,
        arguments: [String],
        timeout: Duration
    ) async throws -> SubprocessOutput {
        try Task.checkCancellation()

        let controller = SupervisedProcessController(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                controller.start(continuation: continuation)
            }
        } onCancel: {
            controller.cancel()
        }
    }
}

private final class SupervisedProcessController: @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<SubprocessOutput, any Error>?
        var process: SubprocessBox<Process>?
        var timeoutTask: Task<Void, Never>?
        var finished = false
        var cancelled = false
    }

    private let executableURL: URL
    private let arguments: [String]
    private let timeout: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let stdoutBuffer = OSAllocatedUnfairLock(initialState: Data())
    private let stderrBuffer = OSAllocatedUnfairLock(initialState: Data())

    init(executableURL: URL, arguments: [String], timeout: Duration) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.timeout = timeout
    }

    func start(continuation: CheckedContinuation<SubprocessOutput, any Error>) {
        let shouldStart = state.withLock { current -> Bool in
            if current.cancelled || current.finished || Task.isCancelled {
                current.cancelled = true
                current.finished = true
                return false
            }
            current.continuation = continuation
            return true
        }

        guard shouldStart else {
            continuation.resume(throwing: CancellationError())
            return
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                self?.stdoutBuffer.withLock { $0.append(chunk) }
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                self?.stderrBuffer.withLock { $0.append(chunk) }
            }
        }

        let stdoutPipeBox = SubprocessBox(value: stdoutPipe)
        let stderrPipeBox = SubprocessBox(value: stderrPipe)

        process.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            stdoutPipeBox.value.fileHandleForReading.readabilityHandler = nil
            stderrPipeBox.value.fileHandleForReading.readabilityHandler = nil

            if let remainingOut = try? stdoutPipeBox.value.fileHandleForReading.readToEnd(), !remainingOut.isEmpty {
                self.stdoutBuffer.withLock { $0.append(remainingOut) }
            }
            if let remainingErr = try? stderrPipeBox.value.fileHandleForReading.readToEnd(), !remainingErr.isEmpty {
                self.stderrBuffer.withLock { $0.append(remainingErr) }
            }

            try? stdoutPipeBox.value.fileHandleForReading.close()
            try? stderrPipeBox.value.fileHandleForReading.close()

            let output = SubprocessOutput(
                exitCode: terminated.terminationStatus,
                stdout: self.stdoutBuffer.withLock { $0 },
                stderr: self.stderrBuffer.withLock { $0 }
            )
            self.finish(with: .success(output))
        }

        let processBox = SubprocessBox(value: process)
        let attached = state.withLock { current -> Bool in
            if current.cancelled || current.finished {
                return false
            }
            current.process = processBox
            return true
        }

        guard attached else {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            finish(with: .failure(UpdateError.ioFailure(error.localizedDescription)))
            return
        }

        let timeoutDuration = timeout
        let timeoutTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: timeoutDuration)
            } catch {
                return
            }
            self?.handleTimeout()
        }

        let keepTimeout = state.withLock { current -> Bool in
            if current.finished || current.cancelled {
                return false
            }
            current.timeoutTask = timeoutTask
            return true
        }
        if !keepTimeout {
            timeoutTask.cancel()
        }
    }

    func cancel() {
        let extracted: (
            continuation: CheckedContinuation<SubprocessOutput, any Error>?,
            process: SubprocessBox<Process>?,
            timeoutTask: Task<Void, Never>?
        ) = state.withLock { current in
            current.cancelled = true
            guard !current.finished else {
                return (nil, nil, nil)
            }
            current.finished = true
            let cont = current.continuation
            let proc = current.process
            let timer = current.timeoutTask
            current.continuation = nil
            current.process = nil
            current.timeoutTask = nil
            return (cont, proc, timer)
        }

        extracted.timeoutTask?.cancel()
        if let proc = extracted.process?.value, proc.isRunning {
            proc.terminate()
        }
        extracted.continuation?.resume(throwing: CancellationError())
    }

    private func handleTimeout() {
        let extracted: (
            continuation: CheckedContinuation<SubprocessOutput, any Error>?,
            process: SubprocessBox<Process>?
        ) = state.withLock { current in
            guard !current.finished else {
                return (nil, nil)
            }
            current.finished = true
            let cont = current.continuation
            let proc = current.process
            current.continuation = nil
            current.process = nil
            current.timeoutTask = nil
            return (cont, proc)
        }

        if let proc = extracted.process?.value, proc.isRunning {
            proc.terminate()
        }
        extracted.continuation?.resume(throwing: UpdateError.verificationTimedOut)
    }

    private func finish(with result: Result<SubprocessOutput, any Error>) {
        let extracted: (
            continuation: CheckedContinuation<SubprocessOutput, any Error>?,
            timeoutTask: Task<Void, Never>?
        ) = state.withLock { current in
            guard !current.finished else {
                return (nil, nil)
            }
            current.finished = true
            let cont = current.continuation
            let timer = current.timeoutTask
            current.continuation = nil
            current.process = nil
            current.timeoutTask = nil
            return (cont, timer)
        }

        extracted.timeoutTask?.cancel()
        switch result {
        case .success(let output):
            extracted.continuation?.resume(returning: output)
        case .failure(let error):
            extracted.continuation?.resume(throwing: error)
        }
    }
}
