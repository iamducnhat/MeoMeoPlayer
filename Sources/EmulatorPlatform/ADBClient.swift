import Foundation
import EmulatorCore

/// The small process boundary used by `ADBClient`. Keeping it injectable makes
/// the developer pane testable without starting an emulator, while the default
/// runner executes the SDK's `adb` binary directly with an argv array.
public protocol ADBProcessRunner: Sendable {
    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult
}

public struct ADBProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// A Foundation-backed runner for the local SDK binary. It never invokes a
/// shell and never owns or resets the adb server. The collector has a hard
/// safety cap so a malformed command cannot accumulate unbounded output.
public final class LocalADBProcessRunner: ADBProcessRunner, @unchecked Sendable {
    public static let defaultOutputLimit = 16 * 1_048_576

    public init() {}

    public func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ADBProcessResult, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe
                    try process.run()

                    let outputGroup = DispatchGroup()
                    let stdoutCollector = PipeCollector(
                        handle: stdoutPipe.fileHandleForReading,
                        process: process,
                        limit: Self.defaultOutputLimit
                    )
                    let stderrCollector = PipeCollector(
                        handle: stderrPipe.fileHandleForReading,
                        process: process,
                        limit: Self.defaultOutputLimit
                    )

                    outputGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stdoutCollector.collect()
                        outputGroup.leave()
                    }
                    outputGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stderrCollector.collect()
                        outputGroup.leave()
                    }

                    process.waitUntilExit()
                    outputGroup.wait()
                    continuation.resume(returning: ADBProcessResult(
                        exitCode: process.terminationStatus,
                        stdout: stdoutCollector.data,
                        stderr: stderrCollector.data
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Adapter for the platform-wide `ProcessRunner` owned by the runtime layer.
/// It keeps the ADB transport bounded and drains both pipes before returning.
public struct ProcessRunnerADBAdapter: ADBProcessRunner, Sendable {
    private enum RaceResult: Sendable {
        case process(ProcessResult)
        case timeout
    }

    public let timeout: TimeInterval
    public let outputLimit: Int

    public init(timeout: TimeInterval = 30, outputLimit: Int = LocalADBProcessRunner.defaultOutputLimit) {
        self.timeout = timeout
        self.outputLimit = outputLimit
    }

    public func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        guard timeout > 0, timeout.isFinite else {
            throw ProcessRunnerError.invalidTimeout(timeout)
        }
        guard outputLimit > 0 else {
            throw ADBClientError.invalidArgument(name: "outputLimit")
        }
        let effectiveTimeout = timeoutFor(arguments: arguments)
        let running = try ProcessRunner.launch(
            executable: executable,
            arguments: arguments,
            outputLimit: outputLimit
        )
        let result: ProcessResult
        do {
            result = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: RaceResult.self) { group in
                    group.addTask {
                        .process(await running.result())
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(effectiveTimeout * 1_000_000_000))
                        return .timeout
                    }
                    guard let first = try await group.next() else {
                        throw CancellationError()
                    }
                    group.cancelAll()
                    switch first {
                    case .process(let processResult):
                        return processResult
                    case .timeout:
                        _ = await running.terminateAndDrain()
                        throw ProcessRunnerError.timedOut(
                            executable: executable,
                            timeout: effectiveTimeout
                        )
                    }
                }
            } onCancel: {
                running.requestTerminate()
            }
        } catch {
            if running.isRunning {
                _ = await running.terminateAndDrain()
            }
            throw error
        }
        try Task.checkCancellation()
        return ADBProcessResult(
            exitCode: result.status,
            stdout: result.stdout,
            stderr: result.stderr
        )
    }

    /// Package installation can legitimately spend several minutes in the
    /// guest package manager. Keep the normal short transport timeout for
    /// shell, input, observation, and memory commands, but identify install
    /// after adb's `-s <serial>` pair and give it at least five minutes.
    private func timeoutFor(arguments: [String]) -> TimeInterval {
        guard let serialIndex = arguments.firstIndex(of: "-s") else {
            return timeout
        }
        let commandIndex = serialIndex + 2
        guard commandIndex < arguments.endIndex else { return timeout }
        switch arguments[commandIndex] {
        case "install", "install-multiple", "install-multi-package":
            return max(timeout, 300)
        default:
            return timeout
        }
    }
}

private final class PipeCollector: @unchecked Sendable {
    private let handle: FileHandle
    private let process: Process
    private let limit: Int
    private(set) var data = Data()

    init(handle: FileHandle, process: Process, limit: Int) {
        self.handle = handle
        self.process = process
        self.limit = limit
    }

    func collect() {
        var exceeded = false
        while true {
            let chunk = handle.readData(ofLength: 64 * 1024)
            if chunk.isEmpty { break }
            if data.count < limit {
                let remaining = limit - data.count
                data.append(chunk.prefix(remaining))
            }
            if data.count >= limit && chunk.count > max(0, limit - data.count) && !exceeded {
                exceeded = true
                process.terminate()
            }
        }
    }
}

public struct ADBRootStatus: Codable, Equatable, Sendable {
    public let uid: Int?
    public let gid: Int?
    public let groups: [Int]
    public let isRoot: Bool
    public let adbdIsRoot: Bool?
    public let roDebuggable: Bool?
    public let bootID: String?
    public let rawIdentity: String

    public init(
        uid: Int?,
        gid: Int?,
        groups: [Int] = [],
        isRoot: Bool? = nil,
        adbdIsRoot: Bool? = nil,
        roDebuggable: Bool? = nil,
        bootID: String? = nil,
        rawIdentity: String = ""
    ) {
        self.uid = uid
        self.gid = gid
        self.groups = groups
        self.isRoot = isRoot ?? (uid.map { $0 == 0 } ?? false)
        self.adbdIsRoot = adbdIsRoot
        self.roDebuggable = roDebuggable
        self.bootID = bootID
        self.rawIdentity = rawIdentity
    }
}

/// An internal, immutable view of the client fence used by startup handshakes.
/// The revision detects a fence being cleared and replaced during an async
/// broker request, including the nil-to-non-nil case.
struct ADBSessionFenceSnapshot: Equatable, Sendable {
    let fence: MemorySessionFence?
    let revision: UInt64
}

public enum ADBNetworkService: String, Codable, CaseIterable, Sendable {
    case wifi
    case data
    case airplaneMode = "airplane-mode"
}

public enum ADBClientError: LocalizedError, Equatable, Sendable {
    case invalidArgument(name: String)
    case commandFailed(arguments: [String], exitCode: Int32, stderr: String)
    case outputLimitExceeded
    case invalidOutput
    case fontScaleReadbackMismatch(requested: Double, observed: String)
    case sessionNotReady
    case sessionChanged
    case processChanged
    case mappingChanged
    case mappingRequired
    case unmappedAddress
    case permissionDenied
    case localFileMissing

    public var errorDescription: String? {
        switch self {
        case .invalidArgument(let name): return "Invalid adb argument: \(name)."
        case .commandFailed(let arguments, let code, let stderr):
            let command = arguments.joined(separator: " ")
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "adb command failed (\(code)): \(command)" : "adb command failed (\(code)): \(detail)"
        case .outputLimitExceeded: return "The adb command output exceeded its safety limit."
        case .invalidOutput: return "The adb command returned invalid output."
        case let .fontScaleReadbackMismatch(requested, observed):
            let requestedText = DeviceConfiguration.serializedFontScale(requested)
            let observedText = observed.isEmpty ? "no value" : observed
            return "Android reported font scale \(observedText) after requesting \(requestedText). Restart the device and try again."
        case .sessionNotReady: return "The guest session has no non-empty boot id yet."
        case .sessionChanged: return "The guest session changed while the operation was being fenced."
        case .processChanged: return "The process exited or its PID was reused."
        case .mappingChanged: return "The process memory map changed since the snapshot."
        case .mappingRequired: return "A maps snapshot is required before a fenced memory read."
        case .unmappedAddress: return "The requested address is outside a readable mapped region."
        case .permissionDenied: return "The guest denied access to the requested resource."
        case .localFileMissing: return "The local file does not exist."
        }
    }
}

/// A serial-scoped, read-only developer client. It deliberately does not
/// expose `adb kill-server`; every command is sent to the selected serial so
/// an existing MuMu or emulator session remains intact.
public actor ADBClient {
    /// A constant guest-side script. It contains no caller data and emits one
    /// `/proc/<pid>/stat` record per line, reducing a process refresh from
    /// hundreds of ADB transports to one bounded shell request.
    private static let processStatBatchCommand = #"for d in /proc/[0-9]*; do p=${d##*/}; if IFS= read -r stat < "$d/stat"; then printf "%s\t%s\n" "$p" "$stat"; fi; done 2>/dev/null"#
    private static let rootTransitionTimeout: TimeInterval = 10
    private static let adbRootDenialMessage = "adbd cannot run as root in production builds"

    public let adb: URL
    public let serial: String
    /// Optional per-instance adb server port. `nil` keeps adb's normal
    /// environment-selected server; a runtime-owned isolated server should
    /// provide its port here.
    public let serverPort: Int?

    private let runner: any ADBProcessRunner
    private var sessionFence: MemorySessionFence?
    private var sessionFenceRevision: UInt64 = 0
    private var latestMapsGenerations: [MapKey: UInt64] = [:]

    private struct MapKey: Hashable {
        let instanceID: UUID
        let sessionEpoch: UUID
        let pid: Int32
        let startTimeTicks: UInt64

        init(_ process: MemoryProcess) {
            self.instanceID = process.session.instanceID
            self.sessionEpoch = process.session.sessionEpoch
            self.pid = process.pid
            self.startTimeTicks = process.startTimeTicks
        }
    }

    public init(
        adb: URL,
        serial: String,
        runner: any ADBProcessRunner = ProcessRunnerADBAdapter(),
        sessionFence: MemorySessionFence? = nil,
        serverPort: Int? = nil
    ) {
        self.adb = adb
        self.serial = serial
        self.serverPort = serverPort
        self.runner = runner
        self.sessionFence = sessionFence
    }

    /// Alias retained for callers that name the executable URL explicitly.
    public init(
        adbURL: URL,
        serial: String,
        runner: any ADBProcessRunner = ProcessRunnerADBAdapter(),
        sessionFence: MemorySessionFence? = nil,
        serverPort: Int? = nil
    ) {
        self.init(adb: adbURL, serial: serial, runner: runner, sessionFence: sessionFence, serverPort: serverPort)
    }

    public func waitUntilBooted(timeout: TimeInterval = 60) async throws {
        guard timeout > 0, timeout.isFinite else { throw ADBClientError.invalidArgument(name: "timeout") }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if (try? await isBooted()) == true { return }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw OrbitError.message("Android did not reconnect within \(Int(timeout)) seconds.")
    }

    public func setSessionFence(_ fence: MemorySessionFence?) {
        sessionFence = fence
        sessionFenceRevision &+= 1
        latestMapsGenerations.removeAll(keepingCapacity: true)
    }

    /// Internal startup support. The stored fence stays private so callers
    /// cannot mutate it without going through `setSessionFence` and advancing
    /// the revision used by async readiness handshakes.
    func managedRootReadinessFenceSnapshot() -> ADBSessionFenceSnapshot {
        ADBSessionFenceSnapshot(fence: sessionFence, revision: sessionFenceRevision)
    }

    /// Verify one captured fence without accepting a newer fence installed by
    /// another task while an ADB request was in flight. This lives beside the
    /// private `ensureSession` implementation so the root helper can reuse the
    /// same boot-id/session checks without exposing the stored fence.
    func verifyManagedRootReadinessFence(_ snapshot: ADBSessionFenceSnapshot) async throws {
        guard sessionFence == snapshot.fence,
              sessionFenceRevision == snapshot.revision else {
            throw ADBClientError.sessionChanged
        }
        if let fence = snapshot.fence {
            try await ensureSession(fence)
        }
        guard sessionFence == snapshot.fence,
              sessionFenceRevision == snapshot.revision else {
            throw ADBClientError.sessionChanged
        }
    }

    @discardableResult
    public func root() async throws -> ADBRootStatus {
        // `adb root` can return a non-zero status on a production image even
        // though the transport is healthy. Always query identity afterwards so
        // the result reports the actual UID instead of treating the request as
        // proof that adbd became root. A successful request restarts adbd, so
        // the first identity response may still come from the old shell
        // transport. Do not publish that stale UID as a successful root
        // transition.
        try Task.checkCancellation()
        let expectedFence = managedRootReadinessFenceSnapshot()
        try await verifyManagedRootReadinessFence(expectedFence)
        let request = try await executeRaw(["root"], maxOutputBytes: 64 * 1024)
        // AOSP's adb client returns success when the daemon sends a
        // non-restarting response. Production adbd uses that path for its
        // root denial, so the exit code alone is not an authority signal.
        let requestDenied = request.exitCode != 0 || Self.isADBRootDenial(request)
        let deadline = ProcessInfo.processInfo.systemUptime + Self.rootTransitionTimeout
        var lastError: Error?
        var lastStatus: ADBRootStatus?
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            do {
                // Check the fence before and after the status read. This
                // closes the race where a replacement guest reports UID 0
                // while a root request for the previous guest is still in
                // flight.
                try await verifyManagedRootReadinessFence(expectedFence)
                let status = try await rootStatus()
                try await verifyManagedRootReadinessFence(expectedFence)
                try Task.checkCancellation()

                // A denied production-image request must still expose the
                // actual current identity to callers. They can then show the
                // correct non-root state instead of treating an adb error as
                // proof that the guest is unavailable.
                if requestDenied {
                    return status
                }
                if status.uid == 0, status.isRoot {
                    return status
                }
                lastStatus = status
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ADBClientError {
                if error == .sessionChanged {
                    throw error
                }
                lastError = error
            } catch {
                lastError = error
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            try await Task.sleep(
                nanoseconds: UInt64(min(0.2, remaining) * 1_000_000_000)
            )
        }
        if request.exitCode != 0 {
            // This is only reached when the denied request never allowed a
            // readable identity response. Preserve adb's original denial,
            // rather than manufacturing a root result.
            throw commandError(arguments: ["root"], result: request)
        }
        if requestDenied {
            throw OrbitError.message("Android denied the ADB root request.")
        }
        if let lastError {
            throw lastError
        }
        let lastUID = lastStatus?.uid.map(String.init) ?? "unknown"
        throw OrbitError.message(
            "Android did not switch ADB to UID 0 within the startup deadline (last reported UID \(lastUID))."
        )
    }

    @discardableResult
    public func unroot() async throws -> ADBRootStatus {
        let request = try await executeRaw(["unroot"], maxOutputBytes: 64 * 1024)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let status = try? await rootStatus(), let uid = status.uid, uid != 0 {
                return status
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        if request.exitCode != 0 { throw commandError(arguments: ["unroot"], result: request) }
        throw OrbitError.message("Android did not disable root ADB within the startup deadline.")
    }

    public func rootStatus() async throws -> ADBRootStatus {
        let identity = try await shell(["id"], maxOutputBytes: 64 * 1024)
        // Root status needs only these two flags. Avoid transferring the whole
        // property table on every root transition poll.
        var properties: [String: String] = [:]
        if let value = try await getProperty("service.adb.root") {
            properties["service.adb.root"] = value
        }
        if let value = try await getProperty("ro.debuggable") {
            properties["ro.debuggable"] = value
        }
        let boot = try? await bootID()
        return makeRootStatus(identity: identity, properties: properties, bootID: boot)
    }

    public func observation() async throws -> RuntimeObservation {
        // Keep RuntimeObservation's legacy missing-versus-empty fallback
        // behavior while returning only the fields it actually publishes.
        // Filtering happens in the guest so a large unrelated property table
        // does not cross ADB's bounded output channel.
        let properties = try await getProperties(matching: [
            "ro.product.model",
            "ro.build.version.release",
            "ro.build.version.sdk",
            "persist.radio.imei",
            "ro.ril.oem.imei",
            "ro.hardware.egl",
            "ro.hardware.vulkan",
        ])
        let identity = try await shell(["id"], maxOutputBytes: 64 * 1024)
        let boot = try? await bootID()
        let rootUID = parseIdentity(identity).uid.map(String.init) ?? ""
        var result = RuntimeObservation()
        result.bootID = boot ?? ""
        result.model = properties["ro.product.model"] ?? ""
        result.androidVersion = properties["ro.build.version.release"] ?? ""
        result.sdkVersion = properties["ro.build.version.sdk"] ?? ""
        result.rootUID = rootUID
        result.imei = properties["persist.radio.imei"] ?? properties["ro.ril.oem.imei"] ?? ""
        result.renderer = properties["ro.hardware.egl"] ?? properties["ro.hardware.vulkan"] ?? ""
        result.screenSize = (try? await shell(["wm", "size"], maxOutputBytes: 16 * 1024))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return result
    }

    public func isBooted() async throws -> Bool {
        // A stopped boot animation is not a boot-complete fence. Some guests
        // stop bootanim while framework/package initialization is still in
        // progress, so callers must wait for the explicit Android completion
        // property before touching services that depend on late-start init.
        if try await getProperty("sys.boot_completed") == "1" {
            return true
        }
        return try await getProperty("dev.bootcomplete") == "1"
    }

    public func getProperty(_ name: String) async throws -> String? {
        try validateArgument(name, named: "property")
        let text = try await shell(["getprop", name], maxOutputBytes: 64 * 1024)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.contains("]: [") {
            return parseGetProp(text)[name]
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    public func getProperties() async throws -> [String: String] {
        parseGetProp(try await shell(["getprop"], maxOutputBytes: 512 * 1024))
    }

    /// Read a fixed, caller-selected subset of Android properties while
    /// preserving the full-list parser's distinction between absent and
    /// present-but-empty values. The list is filtered in the guest before it
    /// crosses ADB; `getprop` failures and grep errors remain command errors.
    private func getProperties(matching names: [String]) async throws -> [String: String] {
        guard !names.isEmpty else { return [:] }
        for name in names {
            try validateArgument(name, named: "property")
        }
        let alternatives = names
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        let pattern = "^\\[(\(alternatives))\\]: \\["
        // ADBClient intentionally rejects newlines in command arguments, so
        // keep the guest-side pipeline on one shell line.
        let script = [
            "property_output=\"$(getprop)\";",
            "property_status=$?;",
            "if [ \"$property_status\" -ne 0 ]; then exit \"$property_status\"; fi;",
            "printf '%s\\n' \"$property_output\" | grep -E '\(pattern)';",
            "filter_status=$?;",
            "if [ \"$filter_status\" -gt 1 ]; then exit \"$filter_status\"; fi;",
            "exit 0",
        ].joined(separator: " ")
        return parseGetProp(try await shell(["sh", "-c", script], maxOutputBytes: 64 * 1024))
    }

    public func bootID() async throws -> String {
        let value = try await shell(["cat", "/proc/sys/kernel/random/boot_id"], maxOutputBytes: 4 * 1024)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw ADBClientError.sessionNotReady }
        return value
    }

    @discardableResult
    public func install(_ apk: URL) async throws -> String {
        try await installPackage(apk, replace: true, grantPermissions: false)
    }

    @discardableResult
    public func installPackage(
        _ apk: URL,
        replace: Bool = true,
        grantPermissions: Bool = false
    ) async throws -> String {
        guard FileManager.default.fileExists(atPath: apk.path) else {
            throw ADBClientError.localFileMissing
        }
        var command = ["install", "--no-incremental"]
        if replace { command.append("-r") }
        if grantPermissions { command.append("-g") }
        command.append(apk.path)
        return try await executeText(command, maxOutputBytes: 256 * 1024)
    }

    @discardableResult
    public func uninstall(_ package: String) async throws -> String {
        try validatePackageToken(package, named: "package")
        return try await executeText(["uninstall", package], maxOutputBytes: 64 * 1024)
    }

    @discardableResult
    public func launch(package: String, activity: String? = nil) async throws -> String {
        try validatePackageToken(package, named: "package")
        if let activity {
            try validatePackageToken(activity, named: "activity")
            return try await shell(["am", "start", "-n", "\(package)/\(activity)"], maxOutputBytes: 128 * 1024)
        }
        return try await shell(["monkey", "-p", package, "1"], maxOutputBytes: 128 * 1024)
    }

    public func forceStop(package: String) async throws {
        try validatePackageToken(package, named: "package")
        _ = try await shell(["am", "force-stop", package], maxOutputBytes: 64 * 1024)
    }

    public func listPackages(prefix: String? = nil) async throws -> [String] {
        var command = ["pm", "list", "packages"]
        if let prefix {
            try validatePackageToken(prefix, named: "package prefix")
            command.append(prefix)
        }
        let text = try await shell(command, maxOutputBytes: 2 * 1_048_576)
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let value = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("package:") else { return nil }
            return String(value.dropFirst("package:".count))
        }
    }

    /// Return the single APK path reported by `pm path`, or `nil` when the
    /// package is absent. `pm path` uses exit code 1 for an ordinary missing
    /// package, so the absence case must use the raw bounded result rather
    /// than the throwing shell convenience. A successful query is deliberately
    /// strict: one `package:/...` line and no stderr. This keeps package
    /// distribution checks from treating malformed or partial output as proof
    /// of presence or absence.
    public func packagePath(
        _ package: String,
        maxOutputBytes: Int = 64 * 1024
    ) async throws -> String? {
        try validatePackageToken(package, named: "package")
        let command = shellCommand(["pm", "path", package])
        let result = try await executeRaw(command, maxOutputBytes: maxOutputBytes)
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        let stderr = String(decoding: result.stderr, as: UTF8.self)
        let trimmedStdout = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStderr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)

        switch result.exitCode {
        case 0:
            guard trimmedStderr.isEmpty else { throw ADBClientError.invalidOutput }
            let lines = stdout
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard lines.count == 1,
                  let line = lines.first,
                  line.hasPrefix("package:/"),
                  line.count > "package:/".count else {
                throw ADBClientError.invalidOutput
            }
            return String(line)

        case 1:
            guard trimmedStdout.isEmpty, trimmedStderr.isEmpty else {
                throw ADBClientError.invalidOutput
            }
            return nil

        default:
            throw commandError(arguments: command, result: result)
        }
    }

    public func screenshot() async throws -> Data {
        let result = try await execute(["exec-out", "screencap", "-p"], maxOutputBytes: 16 * 1_048_576)
        guard !result.stdout.isEmpty else { throw ADBClientError.invalidOutput }
        return result.stdout
    }

    @discardableResult
    public func logcat(lines: Int = 200) async throws -> String {
        guard (1...10_000).contains(lines) else { throw ADBClientError.invalidArgument(name: "lines") }
        return try await executeText(["logcat", "-d", "-t", String(lines)], maxOutputBytes: 2 * 1_048_576)
    }

    @discardableResult
    public func push(local: URL, to remotePath: String) async throws -> String {
        try validateRemotePath(remotePath)
        guard FileManager.default.fileExists(atPath: local.path) else {
            throw ADBClientError.localFileMissing
        }
        return try await executeText(["push", local.path, remotePath], maxOutputBytes: 256 * 1024)
    }

    @discardableResult
    public func pull(remotePath: String, to local: URL) async throws -> String {
        try validateRemotePath(remotePath)
        return try await executeText(["pull", remotePath, local.path], maxOutputBytes: 256 * 1024)
    }

    public func pathExists(_ remotePath: String) async throws -> Bool {
        try validateRemotePath(remotePath)
        let command = shellCommand(["test", "-e", remotePath])
        let result = try await executeRaw(command, maxOutputBytes: 16 * 1024)
        if result.exitCode == 0 { return true }
        if result.exitCode == 1 { return false }
        throw commandError(arguments: command, result: result)
    }

    public func readRemoteFile(_ remotePath: String, maxBytes: Int = 1_048_576) async throws -> Data {
        try validateRemotePath(remotePath)
        guard (0...16 * 1_048_576).contains(maxBytes) else {
            throw ADBClientError.invalidArgument(name: "maxBytes")
        }
        let result = try await execute(["exec-out", "cat", remotePath], maxOutputBytes: maxBytes)
        return result.stdout
    }

    public func shell(_ arguments: [String], maxOutputBytes: Int = 1_048_576) async throws -> String {
        guard !arguments.isEmpty else { throw ADBClientError.invalidArgument(name: "shell arguments") }
        return try await executeText(shellCommand(arguments), maxOutputBytes: maxOutputBytes)
    }

    /// Apply the persisted accessibility scale through this instance's
    /// private ADB endpoint and verify the Settings provider accepted it.
    /// Keeping the write and readback here prevents callers from accidentally
    /// using an unscoped global adb command or treating a successful transport
    /// exit code as proof that Android applied the value.
    @discardableResult
    public func applySystemFontScale(_ value: Double) async throws -> Double {
        guard value.isFinite, DeviceConfiguration.fontScaleRange.contains(value) else {
            throw ADBClientError.invalidArgument(name: "fontScale")
        }
        let serialized = DeviceConfiguration.serializedFontScale(value)
        // This product owns one Android profile and deliberately applies the
        // setting to user 0. The settings CLI otherwise defaults to the
        // system user, which is easy to confuse with the active user when a
        // guest later exposes multi-user state.
        _ = try await shell([
            "settings", "--user", "0", "put", "system", "font_scale", serialized
        ], maxOutputBytes: 64 * 1024)
        let rawReadback = try await shell([
            "settings", "--user", "0", "get", "system", "font_scale"
        ], maxOutputBytes: 64 * 1024)
        let observedText = rawReadback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let observed = Double(observedText),
              observed.isFinite,
              DeviceConfiguration.fontScaleRange.contains(observed),
              abs(observed - value) <= 0.001 else {
            throw ADBClientError.fontScaleReadbackMismatch(requested: value, observed: observedText)
        }
        return observed
    }

    public func keyEvent(_ keyCode: Int) async throws {
        guard (0...Int(Int32.max)).contains(keyCode) else { throw ADBClientError.invalidArgument(name: "keyCode") }
        _ = try await shell(["input", "keyevent", String(keyCode)], maxOutputBytes: 64 * 1024)
    }

    public func tap(x: Int, y: Int) async throws {
        guard x >= 0, y >= 0 else { throw ADBClientError.invalidArgument(name: "tap coordinates") }
        _ = try await shell(["input", "tap", String(x), String(y)], maxOutputBytes: 64 * 1024)
    }

    public func swipe(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMilliseconds: Int = 250) async throws {
        guard fromX >= 0, fromY >= 0, toX >= 0, toY >= 0,
              (0...600_000).contains(durationMilliseconds) else {
            throw ADBClientError.invalidArgument(name: "swipe coordinates or duration")
        }
        _ = try await shell([
            "input", "swipe", String(fromX), String(fromY), String(toX), String(toY), String(durationMilliseconds)
        ], maxOutputBytes: 64 * 1024)
    }

    public func setLocation(latitude: Double, longitude: Double, altitude: Double? = nil) async throws {
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else {
            throw ADBClientError.invalidArgument(name: "location")
        }
        var command = ["emu", "geo", "fix", String(longitude), String(latitude)]
        if let altitude {
            guard altitude.isFinite else { throw ADBClientError.invalidArgument(name: "altitude") }
            command.append(String(altitude))
        }
        _ = try await executeText(command, maxOutputBytes: 64 * 1024)
    }

    public func setBatteryLevel(_ level: Int) async throws {
        guard (0...100).contains(level) else { throw ADBClientError.invalidArgument(name: "battery level") }
        _ = try await shell(["dumpsys", "battery", "set", "level", String(level)], maxOutputBytes: 64 * 1024)
    }

    public func setBatteryStatus(_ status: Int) async throws {
        guard (1...5).contains(status) else { throw ADBClientError.invalidArgument(name: "battery status") }
        _ = try await shell(["dumpsys", "battery", "set", "status", String(status)], maxOutputBytes: 64 * 1024)
    }

    public func setCharging(_ enabled: Bool) async throws {
        _ = try await shell(["dumpsys", "battery", "set", "ac", enabled ? "1" : "0"], maxOutputBytes: 64 * 1024)
    }

    public func setNetwork(_ service: ADBNetworkService, enabled: Bool) async throws {
        _ = try await shell(["svc", service.rawValue, enabled ? "enable" : "disable"], maxOutputBytes: 64 * 1024)
    }

    public func processes(session: MemorySessionFence, limit: Int = 1_024) async throws -> [MemoryProcess] {
        guard (1...10_000).contains(limit) else { throw ADBClientError.invalidArgument(name: "process limit") }
        try await ensureSession(session)
        // This is a constant, reviewed script rather than caller-provided
        // argv. It must reach the guest shell as syntax; routing it through
        // `shellCommand` would quote the loop and turn it into a command name.
        let text = try await executeText(["shell", Self.processStatBatchCommand], maxOutputBytes: 2 * 1_048_576)
        var result: [MemoryProcess] = []
        result.reserveCapacity(min(limit, 256))
        for line in text.split(whereSeparator: \.isNewline).prefix(limit) {
            let fields = line.split(
                maxSplits: 1,
                omittingEmptySubsequences: false,
                whereSeparator: { $0 == "\t" }
            )
            guard fields.count == 2 else { continue }
            if let parsed = try? MemoryProcess.parseProcStat(String(fields[1]), session: session) {
                result.append(parsed.withMapsGeneration(latestMapsGenerations[MapKey(parsed)] ?? 0))
            }
        }
        try await ensureSession(session)
        return result
    }

    public func process(pid: Int32, session: MemorySessionFence, mapsGeneration: UInt64 = 0) async throws -> MemoryProcess {
        guard pid > 0 else { throw ADBClientError.invalidArgument(name: "pid") }
        try await ensureSession(session)
        let stat = try await shell(["cat", "/proc/\(pid)/stat"], maxOutputBytes: 64 * 1024)
        let uid = try? await processUID(pid: pid)
        let commandLine = try? await processCommandLine(pid: pid)
        return try MemoryProcess.parseProcStat(
            stat,
            session: session,
            uid: uid,
            commandLine: commandLine,
            mapsGeneration: mapsGeneration
        )
    }

    /// Reads a maps snapshot and gives all regions the same content-derived
    /// generation. The caller should attach that generation with
    /// `process.withMapsGeneration(_:)` before a fenced read.
    public func maps(for process: MemoryProcess) async throws -> [MemoryRegion] {
        try await ensureSession(process.session)
        let raw = try await mapsText(for: process)
        let generation = mapsGeneration(for: raw)
        let key = MapKey(process)
        latestMapsGenerations[key] = generation
        return try MemoryRegion.parseMaps(raw, mapsGeneration: generation)
    }

    public func refreshMaps(for process: MemoryProcess) async throws -> (process: MemoryProcess, regions: [MemoryRegion]) {
        let regions = try await maps(for: process)
        let generation = regions.first?.mapsGeneration ?? mapsGeneration(for: "")
        return (process.withMapsGeneration(generation), regions)
    }

    /// Performs one bounded, read-only `/proc/<pid>/mem` read. The command is
    /// sent through `exec-out` with numeric arguments; no host or guest shell
    /// interpolation is used. A live process stat and the boot/session fence
    /// are checked before the bytes are requested.
    public func readMemory(
        process: MemoryProcess,
        address: UInt64,
        length: Int,
        verifyMappings: Bool = true
    ) async throws -> MemoryRead {
        guard length >= 0, length <= MemoryRead.maxBytes else {
            throw ADBClientError.outputLimitExceeded
        }
        guard process.mapsGeneration != 0 else { throw ADBClientError.mappingRequired }
        try await ensureSession(process.session)

        let currentStartTime = try await processStartTime(pid: process.pid, session: process.session)
        guard currentStartTime == process.startTimeTicks else {
            throw ADBClientError.processChanged
        }

        guard let knownGeneration = latestMapsGenerations[MapKey(process)] else {
            throw ADBClientError.mappingRequired
        }
        guard knownGeneration == process.mapsGeneration else {
            throw ADBClientError.mappingChanged
        }
        if verifyMappings {
            let currentMaps = try await mapsText(for: process)
            let currentGeneration = mapsGeneration(for: currentMaps)
            latestMapsGenerations[MapKey(process)] = currentGeneration
            guard currentGeneration == process.mapsGeneration else {
                throw ADBClientError.mappingChanged
            }
            if length > 0 {
                let end = address > UInt64.max - UInt64(length) ? UInt64.max : address + UInt64(length)
                let readable = try MemoryRegion.parseMaps(currentMaps, mapsGeneration: currentGeneration).contains {
                    $0.isReadable && address >= $0.startAddress && end <= $0.endAddress
                }
                guard readable else { throw ADBClientError.unmappedAddress }
            }
        }

        let consistency: MemoryReadConsistency = verifyMappings ? .fenced : .bestEffort

        if length == 0 {
            return try MemoryRead(
                session: process.session,
                process: process,
                address: address,
                requestedBytes: 0,
                data: Data(),
                status: .complete,
                consistency: consistency
            )
        }

        let command = [
            "exec-out", "dd",
            "if=/proc/\(process.pid)/mem",
            "bs=1",
            "skip=\(address)",
            "count=\(length)"
        ]
        // Do not route this through `execute`: toybox `dd` can emit a useful
        // prefix and still exit non-zero when a page is unreadable.
        let result = try await executeRaw(command, maxOutputBytes: length + 4 * 1024)
        let bytes = result.stdout.prefix(length)
        let data = Data(bytes)

        // Recheck both identity fences after the transport returns. A PID can
        // exit and be reused, or a mapping can be replaced while `dd` is
        // running; in either case the bytes must not be reported as fenced.
        if verifyMappings {
            let afterBootID = try await bootID()
            guard let expectedBootID = process.session.bootID,
                  afterBootID == expectedBootID else {
                throw ADBClientError.sessionChanged
            }
            let afterStartTime = try await processStartTime(pid: process.pid, session: process.session)
            guard afterStartTime == process.startTimeTicks else {
                throw ADBClientError.processChanged
            }
            let afterGeneration = mapsGeneration(for: try await mapsText(for: process))
            guard afterGeneration == process.mapsGeneration else {
                throw ADBClientError.mappingChanged
            }
        }
        if data.count == length {
            return try MemoryRead(
                session: process.session,
                process: process,
                address: address,
                requestedBytes: length,
                data: data,
                status: .complete,
                consistency: consistency
            )
        }
        let readError: MemoryReadErrorCode?
        if result.exitCode != 0 {
            let stderr = String(decoding: result.stderr, as: UTF8.self).lowercased()
            readError = (stderr.contains("permission denied") || stderr.contains("operation not permitted"))
                ? .permissionDenied
                : .transport
        } else {
            readError = data.isEmpty ? .transport : .partial
        }
        return try MemoryRead(
            session: process.session,
            process: process,
            address: address,
            requestedBytes: length,
            data: data,
            status: data.isEmpty ? .failed : .partial,
            consistency: consistency,
            errorCode: readError
        )
    }

    private func executeText(_ command: [String], maxOutputBytes: Int) async throws -> String {
        let result = try await execute(command, maxOutputBytes: maxOutputBytes)
        return String(decoding: result.stdout, as: UTF8.self)
    }

    private func execute(_ command: [String], maxOutputBytes: Int) async throws -> ADBProcessResult {
        let result = try await executeRaw(command, maxOutputBytes: maxOutputBytes)
        guard result.exitCode == 0 else { throw commandError(arguments: command, result: result) }
        return result
    }

    private func executeRaw(_ command: [String], maxOutputBytes: Int) async throws -> ADBProcessResult {
        guard !serial.isEmpty, !serial.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw ADBClientError.invalidArgument(name: "serial")
        }
        guard maxOutputBytes >= 0, maxOutputBytes <= LocalADBProcessRunner.defaultOutputLimit else {
            throw ADBClientError.invalidArgument(name: "maxOutputBytes")
        }
        for argument in command {
            try validateArgument(argument, named: "command argument")
        }
        if let serverPort, !(1...65_535).contains(serverPort) {
            throw ADBClientError.invalidArgument(name: "serverPort")
        }
        var arguments: [String] = []
        if let serverPort {
            // ADB reads ANDROID_ADB_SERVER_ADDRESS independently from -P.
            // Pin private runtime clients to loopback so a user's shell
            // environment cannot redirect a MeoMeoPlayer request to another
            // host while retaining the per-instance server port.
            arguments += ["-H", "127.0.0.1", "-P", String(serverPort)]
        }
        arguments += ["-s", serial]
        arguments += command
        let result = try await runner.run(executable: adb, arguments: arguments)
        guard result.stdout.count <= maxOutputBytes, result.stderr.count <= maxOutputBytes else {
            throw ADBClientError.outputLimitExceeded
        }
        return result
    }

    private func commandError(arguments: [String], result: ADBProcessResult) -> ADBClientError {
        let stderr = String(decoding: result.stderr.prefix(8 * 1024), as: UTF8.self)
        let lower = stderr.lowercased()
        if lower.contains("permission denied") || lower.contains("operation not permitted") {
            return .permissionDenied
        }
        return .commandFailed(arguments: arguments, exitCode: result.exitCode, stderr: stderr)
    }

    private static func isADBRootDenial(_ result: ADBProcessResult) -> Bool {
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        let stderr = String(decoding: result.stderr, as: UTF8.self)
        return (stdout + "\n" + stderr)
            .split(whereSeparator: \.isNewline)
            .contains { line in
                line.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(adbRootDenialMessage) == .orderedSame
            }
    }

    private func makeRootStatus(identity: String, properties: [String: String], bootID: String?) -> ADBRootStatus {
        let parsed = parseIdentity(identity)
        return ADBRootStatus(
            uid: parsed.uid,
            gid: parsed.gid,
            groups: parsed.groups,
            isRoot: parsed.uid == 0,
            adbdIsRoot: parseBool(properties["service.adb.root"]),
            roDebuggable: parseBool(properties["ro.debuggable"]),
            bootID: bootID,
            rawIdentity: identity.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func parseIdentity(_ text: String) -> (uid: Int?, gid: Int?, groups: [Int]) {
        func number(after key: String) -> Int? {
            guard let range = text.range(of: key) else { return nil }
            let suffix = text[range.upperBound...]
            let digits = suffix.prefix { $0.isNumber }
            return Int(digits)
        }
        var groups: [Int] = []
        if let range = text.range(of: "groups=") {
            let suffix = text[range.upperBound...]
            for token in suffix.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }) {
                let digits = token.prefix { $0.isNumber }
                if let value = Int(digits) { groups.append(value) }
            }
        }
        return (number(after: "uid="), number(after: "gid="), groups)
    }

    private func parseBool(_ value: String?) -> Bool? {
        guard let value else { return nil }
        switch value.lowercased() {
        case "1", "true", "yes", "root": return true
        case "0", "false", "no", "shell": return false
        default: return nil
        }
    }

    private func parseGetProp(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let value = String(line)
            guard value.first == "[", let separator = value.range(of: "]: [") else { continue }
            let keyStart = value.index(after: value.startIndex)
            let key = String(value[keyStart..<separator.lowerBound])
            let valueStart = separator.upperBound
            var parsed = String(value[valueStart...])
            if parsed.last == "]" { parsed.removeLast() }
            result[key] = parsed
        }
        return result
    }

    private func processUID(pid: Int32) async throws -> UInt32? {
        let text = try await shell(["cat", "/proc/\(pid)/status"], maxOutputBytes: 64 * 1024)
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if fields.first == "Uid:", fields.count > 1 { return UInt32(fields[1]) }
        }
        return nil
    }

    private func processStartTime(pid: Int32, session: MemorySessionFence) async throws -> UInt64 {
        let stat = try await shell(["cat", "/proc/\(pid)/stat"], maxOutputBytes: 64 * 1024)
        return try MemoryProcess.parseProcStat(stat, session: session).startTimeTicks
    }

    private func processCommandLine(pid: Int32) async throws -> String? {
        let data = try await readRemoteFile("/proc/\(pid)/cmdline", maxBytes: 64 * 1024)
        guard !data.isEmpty else { return nil }
        let value = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\0", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func mapsText(for process: MemoryProcess) async throws -> String {
        try await shell(["cat", "/proc/\(process.pid)/maps"], maxOutputBytes: 4 * 1_048_576)
    }

    private func ensureSession(_ session: MemorySessionFence) async throws {
        guard let active = sessionFence else {
            // During restore the owner intentionally clears the client fence.
            // Reject all process/memory requests until the new epoch and boot
            // id have been acknowledged; never fall back to an old fence.
            throw ADBClientError.sessionNotReady
        }
        guard active == session else { throw ADBClientError.sessionChanged }
        guard let expectedBoot = session.bootID, !expectedBoot.isEmpty else {
            throw ADBClientError.sessionNotReady
        }
        let currentBoot = try await bootID()
        guard currentBoot == expectedBoot else { throw ADBClientError.sessionChanged }
    }

    private func shellCommand(_ arguments: [String]) -> [String] {
        ["shell", arguments.map(quoteForGuestShell).joined(separator: " ")]
    }

    /// ADB's shell transport receives one command string on older and newer
    /// Android versions. Quote every argv element explicitly so spaces,
    /// dollar signs, semicolons, globbing, and command substitutions remain
    /// data. A single quote inside the value is represented as the standard
    /// `'<escaped>'` shell sequence.
    private func quoteForGuestShell(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func mapsGeneration(for text: String) -> UInt64 {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash == 0 ? 1 : hash
    }

    private func validateArgument(_ value: String, named name: String) throws {
        guard !value.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw ADBClientError.invalidArgument(name: name)
        }
    }

    private func validatePackageToken(_ value: String, named name: String) throws {
        try validateArgument(value, named: name)
        guard !value.isEmpty,
              value.range(of: "^[A-Za-z0-9_.$:/=-]+$", options: .regularExpression) != nil else {
            throw ADBClientError.invalidArgument(name: name)
        }
    }

    private func validateRemotePath(_ value: String) throws {
        try validateArgument(value, named: "remote path")
        guard !value.isEmpty, !value.hasPrefix("-") else {
            throw ADBClientError.invalidArgument(name: "remote path")
        }
    }
}
