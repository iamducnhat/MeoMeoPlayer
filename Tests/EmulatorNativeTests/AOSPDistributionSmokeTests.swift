import XCTest
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Bounded guest-event-log gate shared by the opt-in native smoke tests.
///
/// The runtime owns an isolated ADB endpoint and each caller installs its
/// session fence before capturing these events.  We keep the complete bounded
/// `am_anr` output in the external report, then compare the end snapshot with
/// the boot snapshot by line occurrence.  That preserves repeated events and
/// avoids reporting an event that was already present at the start of this
/// fresh, non-quick-boot test session as a runtime regression.
enum GuestANRLogGate {
    static let command = ["logcat", "-b", "events", "-d", "-s", "am_anr"]
    static let maximumOutputBytes = 256 * 1024
    static let targetPackages: Set<String> = [
        "com.android.systemui",
        "com.android.launcher3",
        "com.google.android.apps.nexuslauncher",
        "com.android.phone",
        "dev.meomeoplayer.home",
        "dev.meomeoplayer.browser",
        "dev.meomeoplayer.root",
    ]

    struct Snapshot: Equatable {
        let raw: String

        var targetANRLines: [String] {
            GuestANRLogGate.targetANRLines(in: raw)
        }

        var dictionary: [String: Any] {
            [
                "command": GuestANRLogGate.command,
                "maximum_output_bytes": GuestANRLogGate.maximumOutputBytes,
                "raw_event_log": raw,
                "raw_event_log_bytes": raw.utf8.count,
                "target_anr_lines": targetANRLines,
                "target_anr_count": targetANRLines.count,
            ]
        }
    }

    struct Evaluation: Equatable {
        let begin: Snapshot
        let end: Snapshot
        let bootTargetANRLines: [String]
        let runtimeTargetANRLines: [String]

        var passed: Bool {
            bootTargetANRLines.isEmpty && runtimeTargetANRLines.isEmpty
        }

        var failureSummary: String {
            let boot = bootTargetANRLines.count
            let runtime = runtimeTargetANRLines.count
            return "Guest am_anr gate observed \(boot) target boot ANR(s) and \(runtime) target runtime ANR(s)."
        }

        var dictionary: [String: Any] {
            [
                "command": GuestANRLogGate.command,
                "maximum_output_bytes": GuestANRLogGate.maximumOutputBytes,
                "target_packages": GuestANRLogGate.targetPackages.sorted(),
                "begin": begin.dictionary,
                "end": end.dictionary,
                "boot_target_anr_lines": bootTargetANRLines,
                "runtime_target_anr_lines": runtimeTargetANRLines,
                "passed": passed,
            ]
        }
    }

    static func capture(client: ADBClient) async throws -> Snapshot {
        Snapshot(raw: try await client.shell(command, maxOutputBytes: maximumOutputBytes))
    }

    static func evaluate(begin: Snapshot, end: Snapshot) -> Evaluation {
        Evaluation(
            begin: begin,
            end: end,
            bootTargetANRLines: begin.targetANRLines,
            runtimeTargetANRLines: newTargetANRLines(begin: begin.raw, end: end.raw)
        )
    }

    static func targetANRLines(in raw: String) -> [String] {
        raw.split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { isTargetANRLine($0) }
    }

    static func newTargetANRLines(begin: String, end: String) -> [String] {
        var baselineCounts = [String: Int]()
        for line in begin.split(whereSeparator: \.isNewline).map(String.init) {
            baselineCounts[line, default: 0] += 1
        }
        var result = [String]()
        for line in end.split(whereSeparator: \.isNewline).map(String.init) where isTargetANRLine(line) {
            if let count = baselineCounts[line], count > 0 {
                baselineCounts[line] = count - 1
            } else {
                result.append(line)
            }
        }
        return result
    }

    static func isTargetANRLine(_ line: String) -> Bool {
        let lowercased = line.lowercased()
        guard lowercased.contains("am_anr") else { return false }
        guard let open = line.firstIndex(of: "["),
              let close = line[open...].firstIndex(of: "]") else { return false }
        let fields = line[line.index(after: open)..<close]
            .split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count >= 3 else { return false }
        let package = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
        return targetPackages.contains(package)
    }
}

/// Bounded, read-only evidence collection for a failed native guest session.
///
/// The smoke owns a private ADB server and a disposable runtime directory.
/// Capture the guest evidence before that directory is reset, but keep the
/// evidence outside the directory so cleanup cannot erase the only useful
/// ANR trace.  The command list is fixed, every transport has a terminating
/// timeout, and the aggregate artifact budget is finite.  In particular, do
/// not capture guest environment variables, `/data/system`, or an unbounded
/// process dump: those can contain credentials or unrelated user data.
enum NativeGuestFailureDiagnostics {
    static let commandTimeout: TimeInterval = 3
    static let wallBudget: TimeInterval = 20
    // Failure capture may include several ANR traces, all logcat buffers,
    // SurfaceFlinger, and three bounded process memory reports. The transport
    // and wall budgets remain unchanged; this is only the finite artifact
    // budget.
    static let maximumTotalBytes = 8 * 1_048_576
    static let maximumTraceFiles = 3
    // A combined watchdog dump includes system_server before SurfaceFlinger.
    // Retain enough of that bounded file to include the renderer-side stack;
    // the aggregate 8 MiB budget below still caps the entire collection.
    static let maximumTraceBytes = 1_048_576
    static let hostSampleDurationSeconds: TimeInterval = 3
    static let hostSampleIntervalMilliseconds = 1
    static let hostSampleTimeout: TimeInterval = 4
    static let hostSampleMaximumBytes = 1 * 1_048_576
    static let hostSampleSeparator = Data("\n--- stderr ---\n".utf8)
    static let hostSampleSeparatorBytes = hostSampleSeparator.count
    // ProcessRunner applies its output limit to each stream. Keep each stream
    // below half the combined artifact budget so stdout + stderr plus the
    // separator cannot exceed the bounded host sample cap before
    // appendRecord applies its final cap.
    static let hostSampleStreamMaximumBytes =
        (hostSampleMaximumBytes - hostSampleSeparatorBytes) / 2
    static let hostSampleExecutable = URL(fileURLWithPath: "/usr/bin/sample")

    static let rootCommand = ["root"]
    static let allLogcatCommand = [
        "logcat", "-b", "all", "-d", "-v", "threadtime", "-t", "600",
    ]
    static let pressureCommand = [
        "cat", "/proc/pressure/cpu", "/proc/pressure/io", "/proc/pressure/memory",
    ]
    static let meminfoTargets = ["com.android.phone", "system_server", "surfaceflinger"]
    static let surfaceFlingerCommand = ["dumpsys", "SurfaceFlinger"]

    static func hostSampleArguments(for processID: Int32) -> [String]? {
        guard processID > 0 else { return nil }
        return [
            String(processID),
            String(Int(hostSampleDurationSeconds)),
            String(hostSampleIntervalMilliseconds),
            "-mayDie",
        ]
    }

    static func canStartHostSample(now: TimeInterval, deadline: TimeInterval) -> Bool {
        guard now.isFinite, deadline.isFinite, deadline >= now else { return false }
        return deadline - now >= hostSampleTimeout
    }

    private static func isSafeTraceBasename(_ name: String) -> Bool {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              name.count <= 128 else {
            return false
        }
        return name.unicodeScalars.allSatisfy { scalar in
            scalar.value < 128
                && (scalar.value == 45 || scalar.value == 46 || scalar.value == 95
                    || (48...57).contains(scalar.value)
                    || (65...90).contains(scalar.value)
                    || (97...122).contains(scalar.value))
        }
    }

    static func safeTraceRemotePath(for basename: String) -> String? {
        guard isSafeTraceBasename(basename) else { return nil }
        return "/data/anr/\(basename)"
    }

    static func traceReadCommand(
        for basename: String,
        maximumBytes: Int
    ) -> (remotePath: String, command: [String])? {
        guard maximumBytes > 0,
              let remotePath = safeTraceRemotePath(for: basename) else {
            return nil
        }
        return (
            remotePath: remotePath,
            command: ["head", "-c", String(maximumBytes), remotePath]
        )
    }

    static func safeTraceFileNames(in listing: String) -> [String] {
        var seen = Set<String>()
        var names = [String]()
        for rawLine in listing.split(whereSeparator: \.isNewline) {
            let name = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSafeTraceBasename(name),
                  seen.insert(name).inserted else {
                continue
            }
            names.append(name)
            if names.count == maximumTraceFiles { break }
        }
        return names
    }

    private static func writePrivateFile(_ data: Data, to url: URL) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: url.path) else {
            throw NSError(
                domain: "NativeGuestFailureDiagnostics",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Diagnostic artifact already exists: \(url.path)"]
            )
        }
        guard manager.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw NSError(
                domain: "NativeGuestFailureDiagnostics",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not create diagnostic artifact: \(url.path)"]
            )
        }
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o777 == 0o600 else {
            try? manager.removeItem(at: url)
            throw NSError(
                domain: "NativeGuestFailureDiagnostics",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Diagnostic artifact was not created with private 0600 permissions."]
            )
        }
    }

    @MainActor
    static func capture(
        system: VerifiedManagedAndroidSystem,
        runtime: AndroidRuntime,
        session: RuntimeSession?,
        instance: DeviceInstance,
        runtimeBase: URL,
        reportURL: URL,
        adbRootWasAttempted: Bool,
        directoryPrefix: String = "aosp-guest-failure"
    ) async -> [String: Any] {
        let diagnosticsDirectory = reportURL.deletingLastPathComponent()
            .appendingPathComponent("\(directoryPrefix)-\(instance.id.uuidString)", isDirectory: true)
        var result: [String: Any] = [
            "schema": "meomeoplayer.native-guest-failure-diagnostics.v1",
            "status": "starting",
            "directory": diagnosticsDirectory.path,
            "wall_budget_seconds": wallBudget,
            "command_timeout_seconds": commandTimeout,
            "maximum_total_bytes": maximumTotalBytes,
            "maximum_trace_files": maximumTraceFiles,
            "maximum_trace_bytes": maximumTraceBytes,
            "artifacts": [],
            "errors": [],
        ]
        var records = [[String: Any]]()
        var errors = [String]()
        var totalBytes = 0
        let manager = FileManager.default

        let activeSession: RuntimeSession?
        if let session,
           session.deviceID == instance.id,
           runtime.activeSessions[instance.id] == session,
           runtime.isRunning(session: session) {
            activeSession = session
            result["guest_status"] = "available"
        } else {
            // Keep going for the host log tail even if QEMU already exited.
            // Guest ADB evidence is marked skipped below rather than making
            // the failure path lose the last host-side startup evidence.
            activeSession = nil
            result["guest_status"] = "skipped"
            result["guest_reason"] = "The owned guest session was no longer active before guest diagnostics started."
        }
        do {
            try manager.createDirectory(at: diagnosticsDirectory, withIntermediateDirectories: true)
        } catch {
            result["status"] = "failed"
            result["errors"] = ["Could not create the external diagnostics directory: \(error.localizedDescription)"]
            return result
        }

        let client = activeSession.map { session in
            ADBClient(
                adb: system.adbURL,
                serial: session.adbSerial,
                runner: ProcessRunnerADBAdapter(
                    timeout: commandTimeout,
                    outputLimit: maximumTotalBytes
                ),
                serverPort: session.adbServerPort
            )
        }
        let deadline = ProcessInfo.processInfo.systemUptime + wallBudget

        func appendRecord(
            label: String,
            command: [String]?,
            source: String,
            remotePath: String?,
            data: Data?,
            maximumBytes: Int,
            truncatedHint: Bool = false,
            metadata: [String: Any] = [:],
            error: String? = nil
        ) {
            var record: [String: Any] = [
                "label": label,
                "source": source,
                "maximum_bytes": maximumBytes,
            ]
            for (key, value) in metadata {
                record[key] = value
            }
            if let command { record["command"] = command }
            if let remotePath { record["remote_path"] = remotePath }
            if let error {
                record["status"] = "failed"
                record["error"] = error
                errors.append("\(label): \(error)")
                records.append(record)
                return
            }
            guard let data else {
                record["status"] = "skipped"
                record["reason"] = "No diagnostic bytes were available."
                records.append(record)
                return
            }
            let remaining = maximumTotalBytes - totalBytes
            guard remaining > 0 else {
                record["status"] = "skipped"
                record["reason"] = "The aggregate diagnostic byte budget was exhausted."
                records.append(record)
                return
            }
            let limit = min(maximumBytes, remaining)
            let bounded = Data(data.prefix(limit))
            let suffix = label.hasSuffix(".log") || label.hasSuffix(".txt") ? "" : ".txt"
            let destination = diagnosticsDirectory.appendingPathComponent(
                "\(label)\(suffix)",
                isDirectory: false
            )
            do {
                try writePrivateFile(bounded, to: destination)
                totalBytes += bounded.count
                record["status"] = "captured"
                record["path"] = destination.path
                record["bytes"] = bounded.count
                record["truncated"] = truncatedHint || bounded.count < data.count
            } catch {
                record["status"] = "failed"
                record["error"] = error.localizedDescription
                errors.append("\(label): \(error.localizedDescription)")
            }
            records.append(record)
        }

        // This function is called only after the acceptance test has already
        // failed. If startup has not already requested root, make exactly one
        // request now on the owned, fenced session so a userdebug guest can
        // expose /data/anr. If startup already requested root, only read the
        // current status here; never issue a second root transition. A
        // production-image denial is recorded and does not change the original
        // gate result; the remaining non-root diagnostics still run where
        // Android permits them.
        if let client {
            do {
                let rootStatus: ADBRootStatus
                if adbRootWasAttempted {
                    rootStatus = try await client.rootStatus()
                } else {
                    rootStatus = try await client.root()
                }
                var rootRecord: [String: Any] = [
                    "attempted": true,
                    "command": rootCommand,
                    "request_issued": !adbRootWasAttempted,
                    "request_phase": adbRootWasAttempted ? "startup" : "failure_diagnostics",
                    "status": rootStatus.isRoot ? "succeeded" : "not-root",
                    "is_root": rootStatus.isRoot,
                ]
                rootRecord["uid"] = rootStatus.uid.map { $0 as Any } ?? NSNull()
                rootRecord["adbd_is_root"] = rootStatus.adbdIsRoot.map { $0 as Any } ?? NSNull()
                rootRecord["ro_debuggable"] = rootStatus.roDebuggable.map { $0 as Any } ?? NSNull()
                result["adb_root"] = rootRecord
            } catch {
                let message = error.localizedDescription
                result["adb_root"] = [
                    "attempted": true,
                    "command": rootCommand,
                    "request_issued": !adbRootWasAttempted,
                    "request_phase": adbRootWasAttempted ? "startup" : "failure_diagnostics",
                    "status": "failed",
                    "error": message,
                ]
                errors.append("adb-root: \(message)")
            }
        } else {
            result["adb_root"] = [
                "attempted": false,
                "command": rootCommand,
                "request_issued": false,
                "status": "skipped",
                "reason": "The owned guest session was unavailable before the failure-only root attempt.",
            ]
        }

        // Capture one direct host stack sample while the exact owned QEMU
        // session is still alive. This is failure-only evidence: it never
        // changes a lifecycle claim and never scans unrelated PIDs. The
        // identity checks deliberately mirror the runtime's session fence.
        var hostSample: [String: Any] = [
            "status": "skipped",
            "executable": Self.hostSampleExecutable.path,
            "duration_seconds": Self.hostSampleDurationSeconds,
            "sampling_interval_milliseconds": Self.hostSampleIntervalMilliseconds,
            "timeout_seconds": Self.hostSampleTimeout,
            "maximum_bytes": Self.hostSampleMaximumBytes,
            "stream_maximum_bytes": Self.hostSampleStreamMaximumBytes,
            "ownership_verified": false,
        ]
        if let activeSession,
           activeSession.deviceID == instance.id,
           runtime.activeSessions[instance.id] == activeSession,
           runtime.isRunning(session: activeSession),
           let sampleArguments = Self.hostSampleArguments(for: activeSession.processID),
           Self.canStartHostSample(
               now: ProcessInfo.processInfo.systemUptime,
               deadline: deadline
           ) {
            let sampleCommand = [Self.hostSampleExecutable.path] + sampleArguments
            hostSample["process_id"] = Int(activeSession.processID)
            hostSample["command"] = sampleCommand
            hostSample["ownership_verified"] = true
            do {
                let sample = try await ProcessRunner.run(
                    executable: Self.hostSampleExecutable,
                    arguments: sampleArguments,
                    timeout: Self.hostSampleTimeout,
                    outputLimit: Self.hostSampleStreamMaximumBytes
                )
                var data = Data()
                data.reserveCapacity(sample.stdout.count + Self.hostSampleSeparatorBytes + sample.stderr.count)
                data.append(sample.stdout)
                data.append(Self.hostSampleSeparator)
                data.append(sample.stderr)
                appendRecord(
                    label: "host-qemu-stack-\(activeSession.processID)",
                    command: sampleCommand,
                    source: "host",
                    remotePath: nil,
                    data: data,
                    maximumBytes: Self.hostSampleMaximumBytes,
                    truncatedHint: sample.stdoutTruncated || sample.stderrTruncated,
                    metadata: [
                        "process_id": Int(activeSession.processID),
                        "ownership_verified": true,
                        "process_exit_status": Int(sample.status),
                        "stdout_truncated": sample.stdoutTruncated,
                        "stderr_truncated": sample.stderrTruncated,
                    ]
                )
                hostSample["status"] = sample.succeeded ? "captured" : "failed"
                hostSample["process_exit_status"] = Int(sample.status)
                hostSample["stdout_truncated"] = sample.stdoutTruncated
                hostSample["stderr_truncated"] = sample.stderrTruncated
                if !sample.succeeded {
                    errors.append("host-qemu-stack exited with status \(sample.status)")
                }
            } catch {
                let message = error.localizedDescription
                hostSample["status"] = "failed"
                hostSample["error"] = message
                errors.append("host-qemu-stack: \(message)")
                records.append([
                    "label": "host-qemu-stack-\(activeSession.processID)",
                    "source": "host",
                    "command": sampleCommand,
                    "maximum_bytes": Self.hostSampleMaximumBytes,
                    "process_id": Int(activeSession.processID),
                    "ownership_verified": true,
                    "status": "failed",
                    "error": message,
                ])
            }
        } else if let activeSession {
            hostSample["process_id"] = Int(activeSession.processID)
            hostSample["reason"] = "The exact owned session was no longer running or its PID was invalid."
        } else {
            hostSample["reason"] = "No owned runtime session was available for a host sample."
        }
        result["host_qemu_sample"] = hostSample

        func captureCommand(
            _ label: String,
            _ command: [String],
            maximumBytes: Int
        ) async -> String? {
            guard let client else {
                appendRecord(
                    label: label,
                    command: command,
                    source: "guest",
                    remotePath: nil,
                    data: nil,
                    maximumBytes: maximumBytes
                )
                return nil
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                appendRecord(
                    label: label,
                    command: command,
                    source: "guest",
                    remotePath: nil,
                    data: nil,
                    maximumBytes: maximumBytes,
                    error: "The bounded diagnostics wall budget expired before this command."
                )
                return nil
            }
            do {
                let output = try await client.shell(command, maxOutputBytes: maximumBytes)
                appendRecord(
                    label: label,
                    command: command,
                    source: "guest",
                    remotePath: nil,
                    data: Data(output.utf8),
                    maximumBytes: maximumBytes
                )
                return output
            } catch {
                appendRecord(
                    label: label,
                    command: command,
                    source: "guest",
                    remotePath: nil,
                    data: nil,
                    maximumBytes: maximumBytes,
                    error: error.localizedDescription
                )
                return nil
            }
        }

        // Capture the ANR directory first: the trace files are the most
        // specific evidence and must get the first claim on the finite budget.
        let traceListing = await captureCommand(
            "anr-directory",
            ["ls", "-1t", "/data/anr"],
            maximumBytes: 32 * 1024
        )
        if let client, let traceListing {
            for (index, name) in safeTraceFileNames(in: traceListing).enumerated() {
                guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                let label = "anr-trace-\(index)-\(name)"
                let remaining = maximumTotalBytes - totalBytes
                guard remaining > 0 else { break }
                let limit = min(maximumTraceBytes, remaining)
                guard let traceCommand = traceReadCommand(for: name, maximumBytes: limit) else {
                    continue
                }
                let remotePath = traceCommand.remotePath
                let boundedCommand = traceCommand.command
                do {
                    // `head` keeps a large trace bounded before it crosses the
                    // ADB output collector, while the allowlisted basename
                    // prevents an arbitrary remote path from being formed.
                    let output = try await client.shell(
                        boundedCommand,
                        maxOutputBytes: limit
                    )
                    appendRecord(
                        label: label,
                        command: boundedCommand,
                        source: "guest",
                        remotePath: remotePath,
                        data: Data(output.utf8),
                        maximumBytes: limit,
                        truncatedHint: output.utf8.count >= limit
                    )
                } catch {
                    appendRecord(
                        label: label,
                        command: boundedCommand,
                        source: "guest",
                        remotePath: remotePath,
                        data: nil,
                        maximumBytes: limit,
                        error: error.localizedDescription
                    )
                }
            }
        }

        _ = await captureCommand(
            "anr-events",
            ["logcat", "-b", "events", "-d", "-t", "500", "-s", "am_anr:I", "*:S"],
            maximumBytes: 128 * 1024
        )
        _ = await captureCommand(
            "guest-logcat",
            allLogcatCommand,
            maximumBytes: 1 * 1_048_576
        )
        _ = await captureCommand(
            "activity-processes",
            ["dumpsys", "activity", "processes"],
            maximumBytes: 192 * 1024
        )
        _ = await captureCommand(
            "activity-services",
            ["dumpsys", "activity", "services"],
            maximumBytes: 192 * 1024
        )
        _ = await captureCommand(
            "window-windows",
            ["dumpsys", "window", "windows"],
            maximumBytes: 128 * 1024
        )
        _ = await captureCommand(
            "system-anr-dropbox",
            ["dumpsys", "dropbox", "--print", "system_app_anr"],
            maximumBytes: 96 * 1024
        )
        _ = await captureCommand(
            "phone-meminfo",
            ["dumpsys", "meminfo", meminfoTargets[0]],
            maximumBytes: 192 * 1024
        )
        _ = await captureCommand(
            "system-server-meminfo",
            ["dumpsys", "meminfo", meminfoTargets[1]],
            maximumBytes: 192 * 1024
        )
        _ = await captureCommand(
            "surfaceflinger-meminfo",
            ["dumpsys", "meminfo", meminfoTargets[2]],
            maximumBytes: 192 * 1024
        )
        _ = await captureCommand(
            "pressure",
            pressureCommand,
            maximumBytes: 32 * 1024
        )
        _ = await captureCommand(
            "surfaceflinger",
            surfaceFlingerCommand,
            maximumBytes: 1 * 1_048_576
        )

        // The host emulator log is also lost by runtime.reset(). Read only a
        // bounded tail and keep it outside the disposable runtime tree.
        let runtimeLogURL = runtime.dataDirectory(for: instance)
            .appendingPathComponent("runtime/emulator.log", isDirectory: false)
            .standardizedFileURL
        let runtimeRoot = runtimeBase.standardizedFileURL
        let runtimePrefix = runtimeRoot.path.hasSuffix("/") ? runtimeRoot.path : runtimeRoot.path + "/"
        if runtimeLogURL.path.hasPrefix(runtimePrefix),
           let attributes = try? manager.attributesOfItem(atPath: runtimeLogURL.path),
           attributes[.type] as? FileAttributeType == .typeRegular,
           ProcessInfo.processInfo.systemUptime < deadline {
            do {
                let handle = try FileHandle(forReadingFrom: runtimeLogURL)
                defer { try? handle.close() }
                let fileSize = try handle.seekToEnd()
                let remaining = maximumTotalBytes - totalBytes
                let limit = min(96 * 1024, max(0, remaining))
                if limit > 0 {
                    let offset = fileSize > UInt64(limit) ? fileSize - UInt64(limit) : 0
                    try handle.seek(toOffset: offset)
                    let data = try handle.read(upToCount: limit) ?? Data()
                    appendRecord(
                        label: "host-emulator-log",
                        command: nil,
                        source: "host",
                        remotePath: nil,
                        data: data,
                        maximumBytes: limit,
                        truncatedHint: fileSize > UInt64(limit)
                    )
                }
            } catch {
                appendRecord(
                    label: "host-emulator-log",
                    command: nil,
                    source: "host",
                    remotePath: nil,
                    data: nil,
                    maximumBytes: 96 * 1024,
                    error: error.localizedDescription
                )
            }
        } else {
            appendRecord(
                label: "host-emulator-log",
                command: nil,
                source: "host",
                remotePath: nil,
                data: nil,
                maximumBytes: 96 * 1024,
                error: "The owned runtime emulator log was unavailable or outside the runtime directory."
            )
        }

        result["status"] = records.contains { ($0["status"] as? String) == "captured" }
            ? (errors.isEmpty ? "captured" : "partial")
            : "failed"
        result["bytes"] = totalBytes
        result["artifacts"] = records
        result["errors"] = errors
        return result
    }
}

private enum AOSPSmokeDiagnosticMode {
    static let bootOnlyEnvironmentKey = "MEOMEO_AOSP_SMOKE_BOOT_ONLY"
    static let bootTargetFPSEnvironmentKey = "MEOMEO_AOSP_SMOKE_BOOT_TARGET_FPS"
    static let supportedBootTargetFPS: Set<Int> = [30, 60, 90, 120, 240]

    /// Boot-only is deliberately opt-in: every value other than the exact
    /// documented `1` keeps the existing full smoke path.
    static func bootOnly(environment: [String: String]) -> Bool {
        environment[bootOnlyEnvironmentKey] == "1"
    }

    static func isSupportedBootTargetFPS(_ rawValue: String) -> Bool {
        guard let value = Int(rawValue) else { return false }
        return supportedBootTargetFPS.contains(value)
    }
}

private enum AOSPStartupDiagnostics {
    static let startupLogMaximumBytes = 128 * 1024

    /// Keep the transport output below ADBClient's hard byte guard while
    /// retaining the requested 2,000-line startup window. The logcat status
    /// is returned after tailing so a failed guest command is not hidden by a
    /// successful tail process.
    static func startupLogCommand(tempPath: String) -> [String] {
        let script = "tmp='\(tempPath)'; logcat -b main -b system -d -t 2000 > \"$tmp\"; logcat_status=$?; tail -c \(startupLogMaximumBytes) \"$tmp\"; tail_status=$?; rm -f \"$tmp\"; cleanup_status=$?; if [ \"$logcat_status\" -ne 0 ]; then exit \"$logcat_status\"; fi; if [ \"$tail_status\" -ne 0 ]; then exit \"$tail_status\"; fi; exit \"$cleanup_status\""
        return ["/system/bin/sh", "-c", script]
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: url.path) else {
            throw NSError(
                domain: "AOSPStartupDiagnostics",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Startup diagnostic artifact already exists: \(url.path)"]
            )
        }
        guard manager.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw NSError(
                domain: "AOSPStartupDiagnostics",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not create startup diagnostic artifact: \(url.path)"]
            )
        }
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o777 == 0o600 else {
            try? manager.removeItem(at: url)
            throw NSError(
                domain: "AOSPStartupDiagnostics",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Startup diagnostic artifact was not created with private 0600 permissions."]
            )
        }
    }
}

/// Opt-in acceptance of a Google-free distribution in fresh, disposable storage.
/// Never installs a system or attaches to an existing device/ADB server.
final class AOSPDistributionSmokeTests: XCTestCase {
    private struct QuickSettingsScrollableViewport: Equatable {
        let resourceID: String
        let className: String
        let bounds: [Int]
        let axis: String

        var dictionary: [String: Any] {
            [
                "resource_id": resourceID,
                "class": className,
                "axis": axis,
                "bounds": bounds,
            ]
        }

        static func axis(resourceID: String, className: String) -> String {
            let lowerResourceID = resourceID.lowercased()
            let lowerClassName = className.lowercased()
            if lowerResourceID.hasSuffix("/expanded_qs_scroll_view")
                || lowerResourceID == "expanded_qs_scroll_view" {
                return "vertical"
            }
            if lowerResourceID.contains("qs_pager")
                || lowerClassName.contains("horizontalscrollview") {
                return "horizontal"
            }
            if lowerClassName == "android.widget.scrollview"
                || lowerClassName.hasSuffix(".scrollview") {
                return "vertical"
            }
            return "unknown"
        }

        var isExplicitOuterQuickSettingsScrollView: Bool {
            let lowerResourceID = resourceID.lowercased()
            let lowerClassName = className.lowercased()
            let isScrollViewClass = lowerClassName == "android.widget.scrollview"
                || lowerClassName.hasSuffix(".scrollview")
            return axis == "vertical"
                && isScrollViewClass
                && (lowerResourceID.hasSuffix("/expanded_qs_scroll_view")
                    || lowerResourceID == "expanded_qs_scroll_view")
        }
    }

    private struct QuickSettingsScrollGesture: Equatable {
        let target: QuickSettingsScrollableViewport
        let lane: String
        let x: Int
        let fromY: Int
        let toY: Int

        var dictionary: [String: Any] {
            [
                "selected_target": target.dictionary,
                "axis": target.axis,
                "lane": lane,
                "from": [x, fromY],
                "to": [x, toY],
            ]
        }
    }

    private struct QuickSettingsRawTile {
        let resourceID: String
        let packageName: String
        let visibleToUser: Bool
        let enabled: Bool
        let clickable: Bool
        let bounds: [Int]?
        let semanticLabels: [String]
        let logicalButtonBounds: [[Int]]
        let labelContentBounds: [[Int]]
        let scrollableViewportBounds: [[Int]]
        let scrollableViewports: [QuickSettingsScrollableViewport]
        let hasInvalidScrollableViewport: Bool
    }

    private struct QuickSettingsTileObservation {
        let resourceID: String
        let packageName: String
        let semanticLabels: [String]
        let rawBounds: [Int]
        let scrollableViewportBounds: [[Int]]
        let displayClippedBounds: [Int]
        let clippedBounds: [Int]
        let contentBounds: [[Int]]
        let contentSource: String
        let fullyVisibleContentBounds: [[Int]]

        var dictionary: [String: Any] {
            [
                "resource_id": resourceID,
                "package": packageName,
                "semantic_labels": semanticLabels,
                "raw_bounds": rawBounds,
                "scrollable_viewports": scrollableViewportBounds,
                "display_clipped_bounds": displayClippedBounds,
                "clipped_bounds": clippedBounds,
                "content_bounds": contentBounds,
                "content_source": contentSource,
                "fully_visible_content_bounds": fullyVisibleContentBounds,
                "width": clippedBounds[2] - clippedBounds[0],
                "height": clippedBounds[3] - clippedBounds[1],
            ]
        }
    }

    private struct QuickSettingsHierarchyObservation {
        let parsed: Bool
        let systemUIPackageVisible: Bool
        let qsFrameAnchorVisible: Bool
        let quickSettingsContainerAnchorVisible: Bool
        let densityValid: Bool
        let candidateCount: Int
        let candidateClippingDiagnostics: [[String: Any]]
        let tile: QuickSettingsTileObservation?
        let densityDPI: Int
        let densityOverride: Int?
        let displayWidth: Int
        let displayHeight: Int
        let displaySource: String
        let minimumTilePixels: Int
        let hierarchyBytes: Int
        let reason: String?
        let scrollableRevealTarget: QuickSettingsScrollableViewport?
        let scrollableRevealHorizontalViewportBounds: [[Int]]

        var accepted: Bool {
            tile != nil
                && parsed
                && systemUIPackageVisible
                && qsFrameAnchorVisible
                && quickSettingsContainerAnchorVisible
                && densityValid
        }

        var dictionary: [String: Any] {
            [
                "source": "UiAutomator XML hierarchy",
                "parsed": parsed,
                "systemui_package_visible": systemUIPackageVisible,
                "qs_frame_anchor_visible": qsFrameAnchorVisible,
                "quick_settings_container_anchor_visible": quickSettingsContainerAnchorVisible,
                "density_valid": densityValid,
                "candidate_count": candidateCount,
                "candidate_clipping": candidateClippingDiagnostics,
                "actionable_tile": tile?.dictionary ?? NSNull(),
                "density_dpi": densityDPI,
                "density_override": densityOverride.map { $0 as Any } ?? NSNull(),
                "physical_display": [
                    "width": displayWidth,
                    "height": displayHeight,
                    "source": displaySource,
                ],
                "minimum_tile_pixels": minimumTilePixels,
                "hierarchy_bytes": hierarchyBytes,
                "scrollable_reveal_target": scrollableRevealTarget.map { $0.dictionary as Any } ?? NSNull(),
                "scrollable_reveal_horizontal_viewports": scrollableRevealHorizontalViewportBounds,
                "accepted": accepted,
                "reason": reason ?? NSNull(),
            ]
        }

        var failureSummary: String {
            reason ?? "no visible enabled actionable Quick Settings tile met the size contract"
        }

        var scrollableViewportBounds: [[Int]] {
            for diagnostic in candidateClippingDiagnostics {
                if let bounds = diagnostic["scrollable_viewports"] as? [[Int]], !bounds.isEmpty {
                    return bounds
                }
            }
            return []
        }

        /// Select only a validated vertical Quick Settings container.  The
        /// last scrollable ancestor may be `qs_pager`, whose XML class can
        /// still be reported as a generic ScrollView even though its gesture
        /// axis is horizontal.
        var hasValidatedVerticalScrollTarget: Bool {
            scrollableRevealTarget != nil
        }

        /// A failed observation may be recoverable by a real guest scroll only
        /// when every actionable candidate is clipped by an observed
        /// scrollable ancestor and still exposes semantic content. Missing
        /// anchors, malformed viewports, absent content, and display clipping
        /// are separate failures and must remain failures without retrying a
        /// gesture.
        var canAttemptScrollableReveal: Bool {
            guard parsed,
                  densityValid,
                  systemUIPackageVisible,
                  qsFrameAnchorVisible,
                  quickSettingsContainerAnchorVisible,
                  hasValidatedVerticalScrollTarget,
                  let target = scrollableRevealTarget,
                  target.bounds.count == 4,
                  target.bounds[3] > target.bounds[1],
                  target.bounds[3] - target.bounds[1] > 32,
                  !candidateClippingDiagnostics.isEmpty else {
                return false
            }
            return candidateClippingDiagnostics.allSatisfy { diagnostic in
                guard let rawBounds = diagnostic["raw_bounds"] as? [Int],
                      rawBounds.count == 4,
                      rawBounds[2] > rawBounds[0],
                      rawBounds[3] > rawBounds[1],
                      let displayClippedBounds = diagnostic["display_clipped_bounds"] as? [Int],
                      displayClippedBounds == rawBounds,
                      let viewports = diagnostic["scrollable_viewports"] as? [[Int]],
                      !viewports.isEmpty,
                      (diagnostic["invalid_scrollable_viewport"] as? Bool) != true,
                      let contentSource = diagnostic["content_source"] as? String,
                      contentSource != "none" else {
                    return false
                }
                // A reveal is justified only when the tile itself is clipped
                // by an observed scrollable ancestor. Content clipped by the
                // physical display or by another non-scrollable ancestor is
                // not recoverable with a guest swipe and must remain a gate
                // failure without retrying a gesture.
                let tileFullyVisible = diagnostic["tile_fully_visible_within_scrollable_viewports"] as? Bool ?? false
                return !tileFullyVisible
            }
        }
    }

    private final class QuickSettingsHierarchyParser: NSObject, XMLParserDelegate {
        private struct Frame {
            let packageName: String
            let visibleToUser: Bool
            let enabled: Bool
            let clickable: Bool
            let resourceID: String
            let className: String
            let bounds: [Int]?
            let underVisibleQSFrame: Bool
            let underVisibleQuickSettingsContainer: Bool
            let semanticButtonNode: Bool
            var hasSemanticButtonDescendant: Bool
            var semanticLabels: Set<String>
            var logicalButtonBounds: [[Int]]
            var labelContentBounds: [[Int]]
            let scrollableViewportBounds: [[Int]]
            let scrollableViewportBoundsIncludingSelf: [[Int]]
            let scrollableViewports: [QuickSettingsScrollableViewport]
            let scrollableViewportsIncludingSelf: [QuickSettingsScrollableViewport]
            let hasInvalidScrollableViewport: Bool
            let hasInvalidScrollableViewportIncludingSelf: Bool
        }

        private var stack = [Frame]()
        private(set) var systemUIPackageVisible = false
        private(set) var visibleQSFrameAnchorBounds = [[Int]]()
        private(set) var visibleQuickSettingsContainerAnchorBounds = [[Int]]()
        private(set) var rawTiles = [QuickSettingsRawTile]()

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard elementName == "node" else { return }
            let parent = stack.last
            let packageName = attributeDict["package"] ?? parent?.packageName ?? ""
            let visibleToUser = (parent?.visibleToUser ?? true)
                && attributeDict["visible-to-user"]?.lowercased() != "false"
            let enabled = (parent?.enabled ?? true)
                && attributeDict["enabled"]?.lowercased() != "false"
            let resourceID = attributeDict["resource-id"] ?? ""
            let className = attributeDict["class"] ?? ""
            let bounds = Self.parseBounds(attributeDict["bounds"])
            let lowerResourceID = resourceID.lowercased()
            let isSystemUIPackage = packageName == "com.android.systemui"
            let isVisibleSystemUI = visibleToUser && enabled && isSystemUIPackage
            let isQSFrameAnchor = isVisibleSystemUI && lowerResourceID.hasSuffix("/qs_frame")
            let isQuickSettingsContainerAnchor = isVisibleSystemUI
                && lowerResourceID.hasSuffix("/quick_settings_container")
            let inheritedScrollableViewportBounds = parent?.scrollableViewportBoundsIncludingSelf ?? []
            let inheritedScrollableViewports = parent?.scrollableViewportsIncludingSelf ?? []
            let inheritedInvalidScrollableViewport = parent?.hasInvalidScrollableViewportIncludingSelf ?? false
            let isObservableScrollableViewport = visibleToUser
                && enabled
                && attributeDict["scrollable"]?.lowercased() == "true"
            let scrollableViewportBoundsIncludingSelf: [[Int]]
            let scrollableViewportsIncludingSelf: [QuickSettingsScrollableViewport]
            let hasInvalidScrollableViewportIncludingSelf: Bool
            if isObservableScrollableViewport {
                if let bounds, Self.isPositiveBounds(bounds) {
                    scrollableViewportBoundsIncludingSelf = inheritedScrollableViewportBounds + [bounds]
                    scrollableViewportsIncludingSelf = inheritedScrollableViewports + [
                        QuickSettingsScrollableViewport(
                            resourceID: resourceID,
                            className: className,
                            bounds: bounds,
                            axis: QuickSettingsScrollableViewport.axis(
                                resourceID: resourceID,
                                className: className
                            )
                        )
                    ]
                    hasInvalidScrollableViewportIncludingSelf = inheritedInvalidScrollableViewport
                } else {
                    // A visible scrollable ancestor without a usable viewport
                    // cannot be clipped conservatively. Keep the candidate
                    // fail-closed instead of allowing an off-screen tile to
                    // satisfy the minimum-size contract.
                    scrollableViewportBoundsIncludingSelf = inheritedScrollableViewportBounds
                    scrollableViewportsIncludingSelf = inheritedScrollableViewports
                    hasInvalidScrollableViewportIncludingSelf = true
                }
            } else {
                scrollableViewportBoundsIncludingSelf = inheritedScrollableViewportBounds
                scrollableViewportsIncludingSelf = inheritedScrollableViewports
                hasInvalidScrollableViewportIncludingSelf = inheritedInvalidScrollableViewport
            }
            let semanticLabels = Self.semanticLabels(
                resourceID: resourceID,
                text: attributeDict["text"] ?? "",
                contentDescription: attributeDict["content-desc"] ?? ""
            )
            let text = attributeDict["text"] ?? ""
            let contentDescription = attributeDict["content-desc"] ?? ""
            let logicalButtonNode = Self.isLogicalButtonNode(
                resourceID: resourceID,
                className: className
            )
            let labelContentNode = Self.isLabelContentNode(
                className: className,
                text: text,
                contentDescription: contentDescription
            )
            var logicalButtonBounds = [[Int]]()
            if logicalButtonNode, let bounds {
                logicalButtonBounds = [bounds]
            }
            var labelContentBounds = [[Int]]()
            if labelContentNode, let bounds {
                labelContentBounds = [bounds]
            }
            if visibleToUser, isSystemUIPackage {
                systemUIPackageVisible = true
            }
            if isQSFrameAnchor, let bounds {
                visibleQSFrameAnchorBounds.append(bounds)
            }
            if isQuickSettingsContainerAnchor, let bounds {
                visibleQuickSettingsContainerAnchorBounds.append(bounds)
            }
            stack.append(
                Frame(
                    packageName: packageName,
                    visibleToUser: visibleToUser,
                    enabled: enabled,
                    clickable: attributeDict["clickable"]?.lowercased() == "true",
                    resourceID: resourceID,
                    className: className,
                    bounds: bounds,
                    underVisibleQSFrame: (parent?.underVisibleQSFrame ?? false) || isQSFrameAnchor,
                    underVisibleQuickSettingsContainer: (parent?.underVisibleQuickSettingsContainer ?? false)
                        || isQuickSettingsContainerAnchor,
                    semanticButtonNode: Self.isSemanticButtonClass(className),
                    hasSemanticButtonDescendant: false,
                    semanticLabels: semanticLabels,
                    logicalButtonBounds: logicalButtonBounds,
                    labelContentBounds: labelContentBounds,
                    scrollableViewportBounds: inheritedScrollableViewportBounds,
                    scrollableViewportBoundsIncludingSelf: scrollableViewportBoundsIncludingSelf,
                    scrollableViewports: inheritedScrollableViewports,
                    scrollableViewportsIncludingSelf: scrollableViewportsIncludingSelf,
                    hasInvalidScrollableViewport: inheritedInvalidScrollableViewport,
                    hasInvalidScrollableViewportIncludingSelf: hasInvalidScrollableViewportIncludingSelf
                )
            )
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard elementName == "node", let frame = stack.popLast() else { return }
            let resourceTile = frame.resourceID.lowercased().contains("qs_tile")
            let semanticButtonTile = !frame.semanticLabels.isEmpty
                && (frame.semanticButtonNode || frame.hasSemanticButtonDescendant)
            let isActionableTile = frame.visibleToUser
                && frame.enabled
                && frame.clickable
                && frame.packageName == "com.android.systemui"
                && frame.underVisibleQSFrame
                && frame.underVisibleQuickSettingsContainer
                && (resourceTile || semanticButtonTile)
            if isActionableTile {
                rawTiles.append(
                    QuickSettingsRawTile(
                        resourceID: frame.resourceID,
                        packageName: frame.packageName,
                        visibleToUser: frame.visibleToUser,
                        enabled: frame.enabled,
                        clickable: frame.clickable,
                        bounds: frame.bounds,
                        semanticLabels: frame.semanticLabels.sorted(),
                        logicalButtonBounds: frame.logicalButtonBounds,
                        labelContentBounds: frame.labelContentBounds,
                        scrollableViewportBounds: frame.scrollableViewportBounds,
                        scrollableViewports: frame.scrollableViewports,
                        hasInvalidScrollableViewport: frame.hasInvalidScrollableViewport
                    )
                )
            }
            // Semantic labels may identify a clickable parent tile, but they
            // must stop at the nearest actionable tile and never cross a
            // package boundary. A full-panel clickable ancestor with a
            // non-actionable text label therefore cannot become a tile.
            if !stack.isEmpty,
               stack[stack.count - 1].packageName == frame.packageName,
               !isActionableTile {
                stack[stack.count - 1].semanticLabels.formUnion(frame.semanticLabels)
                stack[stack.count - 1].hasSemanticButtonDescendant =
                    stack[stack.count - 1].hasSemanticButtonDescendant
                    || frame.semanticButtonNode
                    || frame.hasSemanticButtonDescendant
                stack[stack.count - 1].logicalButtonBounds.append(contentsOf: frame.logicalButtonBounds)
                stack[stack.count - 1].labelContentBounds.append(contentsOf: frame.labelContentBounds)
            }
        }

        private static func semanticLabels(
            resourceID: String,
            text: String,
            contentDescription: String
        ) -> Set<String> {
            let lowerResourceID = resourceID.lowercased()
            let lowerText = text.lowercased()
            let lowerContentDescription = contentDescription.lowercased()
            var labels = Set<String>()
            if lowerResourceID.contains("qs_tile") {
                labels.insert("resource-id:qs_tile")
            }
            // These are deliberately the small set of default English AOSP
            // tile labels seen in the native QA fixtures. Resource-id
            // semantics remain the preferred path, so this is not a broad
            // localized-text guess.
            for label in ["Internet", "Bluetooth", "Modes"] {
                if lowerText.contains(label.lowercased()) || lowerContentDescription.contains(label.lowercased()) {
                    labels.insert("label:\(label)")
                }
            }
            return labels
        }

        private static func isSemanticButtonClass(_ className: String) -> Bool {
            let lowerClassName = className.lowercased()
            return lowerClassName.hasSuffix("button") || lowerClassName.contains(".button")
        }

        private static func isLogicalButtonNode(resourceID: String, className: String) -> Bool {
            isSemanticButtonClass(className)
                || resourceID.lowercased().contains("qs_tile_toggle_target")
        }

        private static func isLabelContentNode(
            className: String,
            text: String,
            contentDescription: String
        ) -> Bool {
            guard !isSemanticButtonClass(className) else { return false }
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !contentDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        private static func isPositiveBounds(_ bounds: [Int]) -> Bool {
            bounds.count == 4
                && bounds[2] > bounds[0]
                && bounds[3] > bounds[1]
        }

        private static func parseBounds(_ raw: String?) -> [Int]? {
            guard let raw else { return nil }
            let normalized = raw
                .replacingOccurrences(of: "[", with: " ")
                .replacingOccurrences(of: "]", with: " ")
                .replacingOccurrences(of: ",", with: " ")
            let values = normalized
                .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
                .compactMap { Int($0) }
            guard values.count == 4 else { return nil }
            return values
        }
    }

    private static func clippedBounds(
        _ raw: [Int],
        displayWidth: Int,
        displayHeight: Int
    ) -> [Int]? {
        guard raw.count == 4, displayWidth > 0, displayHeight > 0 else { return nil }
        let left = max(0, min(raw[0], displayWidth))
        let top = max(0, min(raw[1], displayHeight))
        let right = max(0, min(raw[2], displayWidth))
        let bottom = max(0, min(raw[3], displayHeight))
        guard right > left, bottom > top else { return nil }
        return [left, top, right, bottom]
    }

    private static func intersectingBounds(_ lhs: [Int], _ rhs: [Int]) -> [Int]? {
        guard lhs.count == 4, rhs.count == 4 else { return nil }
        let left = max(lhs[0], rhs[0])
        let top = max(lhs[1], rhs[1])
        let right = min(lhs[2], rhs[2])
        let bottom = min(lhs[3], rhs[3])
        guard right > left, bottom > top else { return nil }
        return [left, top, right, bottom]
    }

    private static func clippedBounds(
        _ displayClipped: [Int],
        scrollableViewports: [[Int]]
    ) -> [Int]? {
        var clipped = displayClipped
        for viewport in scrollableViewports {
            guard let next = intersectingBounds(clipped, viewport) else { return nil }
            clipped = next
        }
        return clipped
    }

    private static func selectedContentBounds(
        for raw: QuickSettingsRawTile
    ) -> (source: String, bounds: [[Int]])? {
        if !raw.labelContentBounds.isEmpty {
            return ("label_content", raw.labelContentBounds)
        }
        if !raw.logicalButtonBounds.isEmpty {
            return ("logical_button", raw.logicalButtonBounds)
        }
        return nil
    }

    private static func fullyVisibleContentBounds(
        _ contentBounds: [[Int]],
        displayWidth: Int,
        displayHeight: Int,
        scrollableViewports: [[Int]]
    ) -> [[Int]] {
        guard !contentBounds.isEmpty, displayWidth > 0, displayHeight > 0 else { return [] }
        let fullyVisible = contentBounds.allSatisfy { content in
            guard isPositiveBounds(content),
                  clippedBounds(content, displayWidth: displayWidth, displayHeight: displayHeight) == content else {
                return false
            }
            for viewport in scrollableViewports {
                guard isPositiveBounds(viewport),
                      intersectingBounds(content, viewport) == content else {
                    return false
                }
            }
            return true
        }
        return fullyVisible ? contentBounds : []
    }

    private static func isPositiveBounds(_ bounds: [Int]) -> Bool {
        bounds.count == 4 && bounds[2] > bounds[0] && bounds[3] > bounds[1]
    }

    private static func validatedVerticalScrollTarget(
        for raw: QuickSettingsRawTile
    ) -> (target: QuickSettingsScrollableViewport, horizontalViewportBounds: [[Int]])? {
        // Require the reviewed expanded QS resource and a real ScrollView
        // class. Generic vertical ancestors are not safe gesture targets.
        let target = raw.scrollableViewports.first(where: \.isExplicitOuterQuickSettingsScrollView)
        guard let target else { return nil }
        let horizontalViewportBounds = raw.scrollableViewports
            .filter { $0.axis == "horizontal" }
            .map { $0.bounds }
        return (target: target, horizontalViewportBounds: horizontalViewportBounds)
    }

    private static func quickSettingsScrollGesture(
        target: QuickSettingsScrollableViewport,
        horizontalViewportBounds: [[Int]]
    ) -> QuickSettingsScrollGesture? {
        guard target.axis == "vertical", isPositiveBounds(target.bounds) else { return nil }
        let left = target.bounds[0]
        let top = target.bounds[1]
        let right = target.bounds[2]
        let bottom = target.bounds[3]
        let height = bottom - top
        guard height > 32 else { return nil }

        // Keep the swipe in a real gutter when the outer vertical viewport is
        // wider than the inner horizontal pager. If the pager fills the width,
        // refuse the ambiguous gesture rather than guessing a screen coordinate.
        let horizontalIntersections = horizontalViewportBounds.compactMap {
            intersectingBounds(target.bounds, $0)
        }
        let x: Int
        let lane: String
        if let innerLeft = horizontalIntersections.map({ $0[0] }).min(), innerLeft > left {
            x = left + (innerLeft - left) / 2
            lane = "outer_gutter_leading"
        } else if let innerRight = horizontalIntersections.map({ $0[2] }).max(), innerRight < right {
            x = innerRight + (right - innerRight) / 2
            lane = "outer_gutter_trailing"
        } else {
            return nil
        }

        // Derive the endpoints from the observed target bounds. A proportional
        // inset keeps both endpoints inside the selected viewport at any
        // display size without relying on the V21 capture's pixel coordinates.
        let margin = max(1, height / 20)
        let fromY = bottom - margin
        let toY = top + margin
        guard fromY > toY else { return nil }
        return QuickSettingsScrollGesture(
            target: target,
            lane: lane,
            x: x,
            fromY: fromY,
            toY: toY
        )
    }

    private static func parseQuickSettingsHierarchy(
        _ hierarchy: String,
        density: (effective: Int, override: Int?),
        displaySize: (width: Int, height: Int),
        displaySource: String
    ) -> QuickSettingsHierarchyObservation {
        let densityValid = density.effective > 0
        let minimumTilePixels = densityValid
            ? Int(ceil(48.0 * Double(density.effective) / 160.0))
            : 0
        let parser = QuickSettingsHierarchyParser()
        let xmlParser = XMLParser(data: Data(hierarchy.utf8))
        xmlParser.delegate = parser
        let parsed = xmlParser.parse()
        let parseError = xmlParser.parserError?.localizedDescription
        let qsFrameAnchorVisible = parser.visibleQSFrameAnchorBounds.contains {
            clippedBounds($0, displayWidth: displaySize.width, displayHeight: displaySize.height) != nil
        }
        let quickSettingsContainerAnchorVisible = parser.visibleQuickSettingsContainerAnchorBounds.contains {
            clippedBounds($0, displayWidth: displaySize.width, displayHeight: displaySize.height) != nil
        }
        let candidateClippingDiagnostics = parser.rawTiles.map { raw -> [String: Any] in
            let displayClipped = raw.bounds.flatMap {
                clippedBounds($0, displayWidth: displaySize.width, displayHeight: displaySize.height)
            }
            let viewportClipped = displayClipped.flatMap { displayBounds in
                raw.hasInvalidScrollableViewport
                    ? nil
                    : clippedBounds(displayBounds, scrollableViewports: raw.scrollableViewportBounds)
            }
            let meetsMinimum = viewportClipped.map {
                $0[2] - $0[0] >= minimumTilePixels
                    && $0[3] - $0[1] >= minimumTilePixels
            } ?? false
            let selectedContent = Self.selectedContentBounds(for: raw)
            let contentBounds = selectedContent?.bounds ?? []
            let fullyVisibleContent = Self.fullyVisibleContentBounds(
                contentBounds,
                displayWidth: displaySize.width,
                displayHeight: displaySize.height,
                scrollableViewports: raw.scrollableViewportBounds
            )
            let tileFullyVisibleWithinScrollViewports = displayClipped != nil
                && displayClipped == viewportClipped
            return [
                "resource_id": raw.resourceID,
                "package": raw.packageName,
                "semantic_labels": raw.semanticLabels,
                "raw_bounds": raw.bounds ?? NSNull(),
                "logical_button_bounds": raw.logicalButtonBounds,
                "label_content_bounds": raw.labelContentBounds,
                "scrollable_viewports": raw.scrollableViewportBounds,
                "scrollable_viewport_details": raw.scrollableViewports.map { $0.dictionary },
                "invalid_scrollable_viewport": raw.hasInvalidScrollableViewport,
                "display_clipped_bounds": displayClipped ?? NSNull(),
                "clipped_bounds": viewportClipped ?? NSNull(),
                "meets_minimum_tile_size": meetsMinimum,
                "content_source": selectedContent?.source ?? "none",
                "content_bounds": contentBounds,
                "fully_visible_content_bounds": fullyVisibleContent,
                "full_content_visible": !contentBounds.isEmpty
                    && fullyVisibleContent.count == contentBounds.count,
                "tile_fully_visible_within_scrollable_viewports": tileFullyVisibleWithinScrollViewports,
            ]
        }
        let scrollableRevealSelection = parser.rawTiles
            .compactMap { Self.validatedVerticalScrollTarget(for: $0) }
            .first
        let validTiles = parsed && densityValid && qsFrameAnchorVisible && quickSettingsContainerAnchorVisible
            ? parser.rawTiles.compactMap { raw -> QuickSettingsTileObservation? in
                guard raw.visibleToUser, raw.enabled, raw.clickable,
                      let rawBounds = raw.bounds,
                      !raw.hasInvalidScrollableViewport,
                      let displayClipped = clippedBounds(
                        rawBounds,
                        displayWidth: displaySize.width,
                        displayHeight: displaySize.height
                      ),
                      let clipped = clippedBounds(
                        displayClipped,
                        scrollableViewports: raw.scrollableViewportBounds
                      ),
                      clipped[2] - clipped[0] >= minimumTilePixels,
                      clipped[3] - clipped[1] >= minimumTilePixels,
                      let selectedContent = Self.selectedContentBounds(for: raw) else {
                    return nil
                }
                // A tile may be larger than the scrollable pager while its
                // label remains inside it. Treat that as an incomplete tile;
                // the runtime can scroll and capture a new hierarchy before
                // accepting the newly visible tile.
                guard displayClipped == clipped else { return nil }
                let fullyVisibleContent = Self.fullyVisibleContentBounds(
                    selectedContent.bounds,
                    displayWidth: displaySize.width,
                    displayHeight: displaySize.height,
                    scrollableViewports: raw.scrollableViewportBounds
                )
                guard fullyVisibleContent.count == selectedContent.bounds.count else { return nil }
                return QuickSettingsTileObservation(
                    resourceID: raw.resourceID,
                    packageName: raw.packageName,
                    semanticLabels: raw.semanticLabels,
                    rawBounds: rawBounds,
                    scrollableViewportBounds: raw.scrollableViewportBounds,
                    displayClippedBounds: displayClipped,
                    clippedBounds: clipped,
                    contentBounds: selectedContent.bounds,
                    contentSource: selectedContent.source,
                    fullyVisibleContentBounds: fullyVisibleContent
                )
            }
            : []
        let reason: String?
        if !densityValid {
            reason = "effective guest density must be positive; observed \(density.effective)"
        } else if !parsed {
            reason = "invalid UiAutomator XML: \(parseError ?? "parser rejected hierarchy")"
        } else if !parser.systemUIPackageVisible {
            reason = "hierarchy has no visible com.android.systemui package"
        } else if !qsFrameAnchorVisible {
            reason = "hierarchy has no visible positive com.android.systemui:id/qs_frame anchor"
        } else if !quickSettingsContainerAnchorVisible {
            reason = "hierarchy has no visible positive com.android.systemui:id/quick_settings_container anchor"
        } else if validTiles.isEmpty {
            let hasScrollableViewport = parser.rawTiles.contains {
                !$0.scrollableViewportBounds.isEmpty || $0.hasInvalidScrollableViewport
            }
            reason = hasScrollableViewport
                ? "hierarchy has no visible enabled clickable QS tile and full logical content visible within its ancestor viewport with bounds at least \(minimumTilePixels)px after display and scrollable viewport clipping"
                : "hierarchy has no visible enabled clickable QS tile and full logical content visible within its ancestor viewport with clipped bounds at least \(minimumTilePixels)px"
        } else {
            reason = nil
        }
        return QuickSettingsHierarchyObservation(
            parsed: parsed,
            systemUIPackageVisible: parser.systemUIPackageVisible,
            qsFrameAnchorVisible: qsFrameAnchorVisible,
            quickSettingsContainerAnchorVisible: quickSettingsContainerAnchorVisible,
            densityValid: densityValid,
            candidateCount: parser.rawTiles.count,
            candidateClippingDiagnostics: candidateClippingDiagnostics,
            tile: validTiles.first,
            densityDPI: density.effective,
            densityOverride: density.override,
            displayWidth: displaySize.width,
            displayHeight: displaySize.height,
            displaySource: displaySource,
            minimumTilePixels: minimumTilePixels,
            hierarchyBytes: hierarchy.utf8.count,
            reason: reason,
            scrollableRevealTarget: scrollableRevealSelection?.target,
            scrollableRevealHorizontalViewportBounds:
                scrollableRevealSelection?.horizontalViewportBounds ?? []
        )
    }

    private static func readGuestFixture(_ name: String) throws -> String {
        let testsDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureURL = testsDirectory
            .appendingPathComponent("GuestOS", isDirectory: true)
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent(name)
        return try String(contentsOf: fixtureURL, encoding: .utf8)
    }

    private static func quickSettingsBoundsSignature(
        _ observation: QuickSettingsHierarchyObservation
    ) -> Set<String> {
        observation.candidateClippingDiagnostics.compactMap { diagnostic in
            guard let resourceID = diagnostic["resource_id"] as? String else { return nil }
            return [
                resourceID,
                String(describing: diagnostic["raw_bounds"] ?? NSNull()),
                String(describing: diagnostic["clipped_bounds"] ?? NSNull()),
            ].joined(separator: "|")
        }.reduce(into: Set<String>()) { signatures, signature in
            signatures.insert(signature)
        }
    }

    private static func quickSettingsBoundsChanged(
        before: QuickSettingsHierarchyObservation,
        after: QuickSettingsHierarchyObservation
    ) -> Bool {
        quickSettingsBoundsSignature(before) != quickSettingsBoundsSignature(after)
    }

    func testQuickSettingsHierarchyRejectsActualV18FontScaledTileWhoseLabelTouchesFooter() throws {
        let hierarchy = try Self.readGuestFixture(
            "systemui-quick-settings-v18-dpi640-font200-clipped.xml"
        )
        let observation = Self.parseQuickSettingsHierarchy(
            hierarchy,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "actual-v18-native-run"
        )

        XCTAssertFalse(observation.accepted, observation.failureSummary)
        XCTAssertEqual(observation.candidateCount, 1)
        XCTAssertNil(observation.tile)
        XCTAssertTrue(observation.failureSummary.contains("full logical content"))
        XCTAssertEqual(
            observation.candidateClippingDiagnostics.first?["content_source"] as? String,
            "label_content"
        )
        XCTAssertEqual(
            observation.candidateClippingDiagnostics.first?["full_content_visible"] as? Bool,
            true
        )
        XCTAssertEqual(
            observation.candidateClippingDiagnostics.first?["fully_visible_content_bounds"] as? [[Int]],
            [[344, 464, 1504, 585], [344, 585, 1504, 660]]
        )
        XCTAssertEqual(
            observation.candidateClippingDiagnostics.first?["tile_fully_visible_within_scrollable_viewports"] as? Bool,
            false
        )
        XCTAssertTrue(observation.canAttemptScrollableReveal)
    }

    func testQuickSettingsRevealSelectsVerticalOuterScrollViewAndGutterGesture() throws {
        let hierarchy = try Self.readGuestFixture(
            "systemui-quick-settings-v18-dpi640-font200-clipped.xml"
        )
        let observation = Self.parseQuickSettingsHierarchy(
            hierarchy,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "nested-scroll-fixture"
        )

        XCTAssertTrue(observation.canAttemptScrollableReveal)
        XCTAssertEqual(
            observation.scrollableRevealTarget?.resourceID,
            "com.android.systemui:id/expanded_qs_scroll_view"
        )
        XCTAssertEqual(observation.scrollableRevealTarget?.axis, "vertical")
        XCTAssertEqual(
            observation.scrollableRevealHorizontalViewportBounds,
            [[64, 464, 1536, 660]]
        )

        let target = try XCTUnwrap(observation.scrollableRevealTarget)
        let gesture = try XCTUnwrap(
            Self.quickSettingsScrollGesture(
                target: target,
                horizontalViewportBounds: observation.scrollableRevealHorizontalViewportBounds
            )
        )
        XCTAssertEqual(gesture.lane, "outer_gutter_leading")
        XCTAssertEqual(gesture.x, 32)
        XCTAssertEqual(gesture.fromY, 634)
        XCTAssertEqual(gesture.toY, 154)
        XCTAssertEqual(gesture.target.axis, "vertical")
    }

    func testQuickSettingsRevealRejectsViewportAtOrBelowPriorHeightFloor() {
        let target = QuickSettingsScrollableViewport(
            resourceID: "com.android.systemui:id/expanded_qs_scroll_view",
            className: "android.widget.ScrollView",
            bounds: [0, 128, 1600, 160],
            axis: "vertical"
        )

        XCTAssertNil(
            Self.quickSettingsScrollGesture(
                target: target,
                horizontalViewportBounds: [[64, 128, 1536, 160]]
            )
        )
    }

    func testQuickSettingsRevealRejectsAmbiguousFullWidthPagerGesture() {
        let target = QuickSettingsScrollableViewport(
            resourceID: "com.android.systemui:id/expanded_qs_scroll_view",
            className: "android.widget.ScrollView",
            bounds: [0, 128, 1600, 660],
            axis: "vertical"
        )

        XCTAssertNil(
            Self.quickSettingsScrollGesture(
                target: target,
                horizontalViewportBounds: [[0, 464, 1600, 660]]
            )
        )
    }

    func testQuickSettingsRevealRejectsUnrelatedVerticalScrollViewTarget() {
        let raw = QuickSettingsRawTile(
            resourceID: "com.android.systemui:id/qs_tile_internet",
            packageName: "com.android.systemui",
            visibleToUser: true,
            enabled: true,
            clickable: true,
            bounds: [0, 0, 480, 480],
            semanticLabels: ["Internet"],
            logicalButtonBounds: [[0, 0, 480, 480]],
            labelContentBounds: [[0, 0, 480, 480]],
            scrollableViewportBounds: [[0, 128, 1600, 660]],
            scrollableViewports: [
                QuickSettingsScrollableViewport(
                    resourceID: "com.android.systemui:id/other_vertical_container",
                    className: "android.widget.ScrollView",
                    bounds: [0, 128, 1600, 660],
                    axis: "vertical"
                )
            ],
            hasInvalidScrollableViewport: false
        )

        XCTAssertNil(Self.validatedVerticalScrollTarget(for: raw))
    }

    func testQuickSettingsRevealRejectsHierarchyWithOnlyHorizontalPagerScroller() {
        let hierarchy = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,128][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,128][1600,900]">
                <node resource-id="com.android.systemui:id/qs_pager" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[64,464][1536,660]">
                  <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.view.View" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" bounds="[64,464][1536,752]">
                    <node class="android.widget.TextView" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="Internet" bounds="[344,464][752,585]" />
                  </node>
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """

        let observation = Self.parseQuickSettingsHierarchy(
            hierarchy,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "horizontal-only-fixture"
        )

        XCTAssertFalse(observation.accepted)
        XCTAssertNil(observation.tile)
        XCTAssertFalse(observation.canAttemptScrollableReveal)
        XCTAssertNil(observation.scrollableRevealTarget)
        XCTAssertEqual(observation.scrollableRevealHorizontalViewportBounds, [])
        XCTAssertEqual(
            observation.candidateClippingDiagnostics.first?["scrollable_viewports"] as? [[Int]],
            [[64, 464, 1536, 660]]
        )
        let details = observation.candidateClippingDiagnostics.first?["scrollable_viewport_details"] as? [[String: Any]]
        XCTAssertEqual(details?.count, 1)
        XCTAssertEqual(details?.first?["resource_id"] as? String, "com.android.systemui:id/qs_pager")
        XCTAssertEqual(details?.first?["class"] as? String, "android.widget.ScrollView")
        XCTAssertEqual(details?.first?["axis"] as? String, "horizontal")
        XCTAssertEqual(details?.first?["bounds"] as? [Int], [64, 464, 1536, 660])
    }

    func testQuickSettingsHierarchyAcceptsPartiallyScrollableListWithOneFullyVisibleTile() {
        let hierarchy = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,128][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,128][1600,900]">
                <node resource-id="com.android.systemui:id/expanded_qs_scroll_view" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[0,128][1600,660]">
                  <node resource-id="com.android.systemui:id/qs_pager" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[64,464][1536,660]">
                    <node resource-id="com.android.systemui:id/qs_tile_large" class="android.view.View" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" bounds="[64,464][784,752]">
                      <node class="android.widget.TextView" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="Internet" bounds="[344,464][752,585]" />
                      <node class="android.widget.TextView" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="AndroidWifi" bounds="[344,585][752,660]" />
                    </node>
                    <node resource-id="com.android.systemui:id/qs_tile_large" class="android.view.View" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" bounds="[816,464][1536,656]">
                      <node class="android.widget.TextView" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="Bluetooth" bounds="[1096,543][1504,609]" />
                    </node>
                  </node>
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """

        let observation = Self.parseQuickSettingsHierarchy(
            hierarchy,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )

        XCTAssertTrue(observation.accepted, observation.failureSummary)
        XCTAssertEqual(observation.candidateCount, 2)
        XCTAssertEqual(observation.tile?.contentSource, "label_content")
        XCTAssertEqual(observation.tile?.rawBounds, [816, 464, 1536, 656])
        XCTAssertEqual(
            observation.tile?.fullyVisibleContentBounds,
            observation.tile?.contentBounds
        )
        XCTAssertTrue(
            observation.candidateClippingDiagnostics.contains {
                ($0["tile_fully_visible_within_scrollable_viewports"] as? Bool) == false
            }
        )
        XCTAssertTrue(
            observation.candidateClippingDiagnostics.contains {
                ($0["tile_fully_visible_within_scrollable_viewports"] as? Bool) == true
            }
        )
    }

    func testQuickSettingsHierarchyRejectsBlankComposeContainer() {
        let blank = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="androidx.compose.ui.platform.ComposeView" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]" />
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            blank,
            density: (effective: 320, override: 320),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertFalse(observation.accepted)
        XCTAssertEqual(observation.candidateCount, 0)
    }

    func testQuickSettingsHierarchyAcceptsEnabledParentTileAndClipsBounds() {
        let good = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
                <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
                  <node resource-id="" class="android.view.View" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" bounds="[-8,64][160,220]">
                    <node resource-id="" class="android.widget.Button" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="Internet" bounds="[24,100][128,150]" />
                  </node>
                </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            good,
            density: (effective: 320, override: 320),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertTrue(observation.accepted, observation.failureSummary)
        XCTAssertEqual(observation.densityDPI, 320)
        XCTAssertEqual(observation.tile?.clippedBounds, [0, 64, 160, 220])
        XCTAssertEqual(observation.tile?.displayClippedBounds, [0, 64, 160, 220])
        XCTAssertEqual(observation.tile?.scrollableViewportBounds, [])
        XCTAssertTrue(observation.tile?.semanticLabels.contains("label:Internet") == true)
        XCTAssertFalse(observation.canAttemptScrollableReveal)
    }

    func testQuickSettingsHierarchyRejectsTileClippedByScrollableViewportAtHighDensity() {
        let clipped = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
                <node resource-id="com.android.systemui:id/expanded_qs_scroll_view" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[0,144][1600,660]">
                  <node resource-id="com.android.systemui:id/qs_pager" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[64,528][1536,660]">
                    <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.widget.Button" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" text="Internet" bounds="[64,528][1536,756]" />
                  </node>
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            clipped,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertFalse(observation.accepted)
        XCTAssertEqual(observation.candidateCount, 1)
        XCTAssertNil(observation.tile)
        XCTAssertTrue(observation.failureSummary.contains("scrollable viewport clipping"))
        XCTAssertTrue(observation.canAttemptScrollableReveal)
    }

    func testQuickSettingsHierarchyDoesNotRevealWhenTileHasPhysicalAndScrollableClipping() {
        let mixed = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
                <node resource-id="com.android.systemui:id/expanded_qs_scroll_view" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[0,144][1600,660]">
                  <node resource-id="com.android.systemui:id/qs_pager" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[64,528][1536,660]">
                    <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.view.View" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" bounds="[-24,528][1536,756]">
                      <node class="android.widget.TextView" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="Internet" bounds="[64,528][1504,600]" />
                    </node>
                  </node>
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            mixed,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )

        XCTAssertFalse(observation.accepted)
        XCTAssertEqual(observation.candidateCount, 1)
        XCTAssertFalse(observation.canAttemptScrollableReveal)
        XCTAssertEqual(
            observation.candidateClippingDiagnostics.first?["display_clipped_bounds"] as? [Int],
            [0, 528, 1536, 756]
        )
        XCTAssertEqual(
            observation.candidateClippingDiagnostics.first?["tile_fully_visible_within_scrollable_viewports"] as? Bool,
            false
        )
    }

    func testQuickSettingsHierarchyDoesNotRevealWhenTileIsOutsidePhysicalDisplay() {
        let outsideDisplay = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
                <node resource-id="com.android.systemui:id/expanded_qs_scroll_view" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[0,144][1600,660]">
                  <node resource-id="com.android.systemui:id/qs_pager" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[64,528][1536,660]">
                    <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.view.View" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" bounds="[1700,528][1900,756]">
                      <node class="android.widget.TextView" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="Internet" bounds="[1700,528][1850,600]" />
                    </node>
                  </node>
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            outsideDisplay,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )

        XCTAssertFalse(observation.accepted)
        XCTAssertEqual(observation.candidateCount, 1)
        XCTAssertFalse(observation.canAttemptScrollableReveal)
        XCTAssertNotNil(observation.candidateClippingDiagnostics.first?["display_clipped_bounds"] as? NSNull)
    }

    func testQuickSettingsHierarchyAcceptsTileWhenNestedScrollableViewportLeavesMinimumSize() {
        let fitting = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
                <node resource-id="com.android.systemui:id/expanded_qs_scroll_view" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[0,144][1600,760]">
                  <node resource-id="com.android.systemui:id/qs_pager" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[64,528][1536,760]">
                    <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.widget.Button" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" text="Internet" bounds="[64,528][1536,756]" />
                  </node>
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            fitting,
            density: (effective: 640, override: 640),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertTrue(observation.accepted, observation.failureSummary)
        XCTAssertEqual(observation.tile?.scrollableViewportBounds, [[0, 144, 1600, 760], [64, 528, 1536, 760]])
        XCTAssertEqual(observation.tile?.displayClippedBounds, [64, 528, 1536, 756])
        XCTAssertEqual(observation.tile?.clippedBounds, [64, 528, 1536, 756])
        XCTAssertEqual(observation.minimumTilePixels, 192)
    }

    func testQuickSettingsHierarchyRejectsDisjointScrollableViewport() {
        let disjoint = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
                <node resource-id="com.android.systemui:id/expanded_qs_scroll_view" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[0,144][1600,660]">
                  <node resource-id="com.android.systemui:id/qs_pager" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true" bounds="[64,700][1536,900]">
                    <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.widget.Button" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" text="Internet" bounds="[64,700][1536,900]" />
                  </node>
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            disjoint,
            density: (effective: 320, override: 320),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertFalse(observation.accepted)
        XCTAssertNil(observation.tile)
        XCTAssertTrue(observation.failureSummary.contains("scrollable viewport clipping"))
    }

    func testQuickSettingsHierarchyRejectsObservableScrollableViewportWithoutBounds() {
        let missingViewportBounds = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,144][1600,900]">
                <node resource-id="com.android.systemui:id/expanded_qs_scroll_view" class="android.widget.ScrollView" package="com.android.systemui" scrollable="true" enabled="true" visible-to-user="true">
                  <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.widget.Button" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" text="Internet" bounds="[64,528][1536,756]" />
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            missingViewportBounds,
            density: (effective: 320, override: 320),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertFalse(observation.accepted)
        XCTAssertNil(observation.tile)
        XCTAssertTrue(observation.failureSummary.contains("scrollable viewport clipping"))
    }

    func testQuickSettingsHierarchyRejectsNonPositiveDensity() {
        let hierarchy = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
                <node resource-id="com.android.systemui:id/qs_tile_internet" class="android.widget.Button" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" text="Internet" bounds="[0,64][160,220]" />
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            hierarchy,
            density: (effective: 0, override: 0),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertFalse(observation.accepted)
        XCTAssertFalse(observation.densityValid)
        XCTAssertEqual(observation.minimumTilePixels, 0)
        XCTAssertTrue(observation.failureSummary.contains("positive"))
    }

    func testQuickSettingsHierarchyRejectsFullPanelClickableAncestor() {
        let hierarchy = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/legacy_window_root" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/qs_frame" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
              <node resource-id="com.android.systemui:id/quick_settings_container" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
                <node resource-id="com.android.systemui:id/quick_settings_panel" class="android.widget.FrameLayout" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" bounds="[0,64][1600,900]">
                  <node resource-id="" class="android.widget.TextView" package="com.android.systemui" clickable="false" enabled="true" visible-to-user="true" text="Internet" bounds="[32,100][128,150]" />
                </node>
              </node>
            </node>
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            hierarchy,
            density: (effective: 320, override: 320),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertFalse(observation.accepted)
        XCTAssertEqual(observation.candidateCount, 0)
        XCTAssertTrue(observation.qsFrameAnchorVisible)
        XCTAssertTrue(observation.quickSettingsContainerAnchorVisible)
    }

    func testQuickSettingsHierarchyRejectsInternetOutsideQuickSettingsAnchors() {
        let hierarchy = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hierarchy rotation="0">
          <node resource-id="com.android.systemui:id/notification_panel" class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" visible-to-user="true" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/notification_internet" class="android.widget.Button" package="com.android.systemui" clickable="true" enabled="true" visible-to-user="true" text="Internet" bounds="[0,64][160,220]" />
          </node>
        </hierarchy>
        """
        let observation = Self.parseQuickSettingsHierarchy(
            hierarchy,
            density: (effective: 320, override: 320),
            displaySize: (width: 1600, height: 900),
            displaySource: "fixture"
        )
        XCTAssertFalse(observation.accepted)
        XCTAssertEqual(observation.candidateCount, 0)
        XCTAssertFalse(observation.qsFrameAnchorVisible)
        XCTAssertFalse(observation.quickSettingsContainerAnchorVisible)
    }

    func testGuestANRLogGateFiltersTargetsAndSubtractsBootSnapshot() {
        let boot = """
        --------- beginning of events
        10-30 11:11:33.979   711  1480 I am_anr  : [0,1136,com.android.phone,952647245,Broadcast of Intent]
        10-30 11:11:33.980   711  1480 I am_anr  : [0,1400,com.example.app,952647245,unrelated]
        """
        let runtime = boot + "\n" + """
        10-30 11:11:34.103   711  1480 I am_anr  : [0,995,com.android.systemui,818462221,executing service]
        """

        let evaluation = GuestANRLogGate.evaluate(
            begin: GuestANRLogGate.Snapshot(raw: boot),
            end: GuestANRLogGate.Snapshot(raw: runtime)
        )

        XCTAssertEqual(evaluation.bootTargetANRLines.count, 1)
        XCTAssertTrue(evaluation.bootTargetANRLines.first?.contains("com.android.phone") == true)
        XCTAssertEqual(evaluation.runtimeTargetANRLines.count, 1)
        XCTAssertTrue(evaluation.runtimeTargetANRLines.first?.contains("com.android.systemui") == true)
        XCTAssertFalse(evaluation.runtimeTargetANRLines.contains { $0.contains("com.android.phone") })
        XCTAssertFalse(evaluation.passed)
        let unrelatedLine = "10-30 11:11:33.980   711  1480 I am_anr  : [0,1400,com.example.app,952647245,unrelated]"
        XCTAssertFalse(GuestANRLogGate.isTargetANRLine(unrelatedLine))
    }

    func testGuestANRLogGateIncludesCustomCorePackagesAndSubtractsRepeatedOccurrences() {
        let phoneLine = "10-30 11:11:33.979   711  1480 I am_anr  : [0,1136,com.android.phone,952647245,Broadcast of Intent]"
        let quickstepLine = "10-30 11:11:33.981   711  1480 I am_anr  : [0,1136,com.android.launcher3,952647245,draw]"
        let homeLine = "10-30 11:11:33.982   711  1480 I am_anr  : [0,1136,dev.meomeoplayer.home,952647245,main]"
        let browserLine = "10-30 11:11:33.983   711  1480 I am_anr  : [0,1136,dev.meomeoplayer.browser,952647245,main]"
        let rootLine = "10-30 11:11:33.984   711  1480 I am_anr  : [0,1136,dev.meomeoplayer.root,952647245,main]"
        let systemUILine = "10-30 11:11:33.985   711  1480 I am_anr  : [0,995,com.android.systemui,818462221,executing service]"
        let unrelatedLine = "10-30 11:11:33.986   711  1480 I am_anr  : [0,1400,com.example.app,952647245,unrelated]"
        let boot = [phoneLine, quickstepLine, homeLine, homeLine, unrelatedLine].joined(separator: "\n")
        let runtime = [boot, homeLine, browserLine, rootLine, systemUILine, unrelatedLine].joined(separator: "\n")

        let evaluation = GuestANRLogGate.evaluate(
            begin: GuestANRLogGate.Snapshot(raw: boot),
            end: GuestANRLogGate.Snapshot(raw: runtime)
        )

        XCTAssertTrue(GuestANRLogGate.targetPackages.contains("dev.meomeoplayer.home"))
        XCTAssertTrue(GuestANRLogGate.targetPackages.contains("dev.meomeoplayer.browser"))
        XCTAssertTrue(GuestANRLogGate.targetPackages.contains("dev.meomeoplayer.root"))
        XCTAssertEqual(evaluation.bootTargetANRLines.count, 4)
        XCTAssertEqual(evaluation.runtimeTargetANRLines, [homeLine, browserLine, rootLine, systemUILine])
        XCTAssertEqual(evaluation.runtimeTargetANRLines.filter { $0 == homeLine }.count, 1)
        XCTAssertFalse(evaluation.runtimeTargetANRLines.contains { $0.contains("com.example.app") })
        XCTAssertFalse(evaluation.passed)
    }

    func testNativeGuestFailureDiagnosticsAllowsOnlyBoundedTraceBasenames() {
        let listing = """
        traces.txt
        anr_com.android.phone_2026-10-30-12-00-00-000
        anr_systemui_01
        ../credentials
        /data/system/secrets
        name with spaces
        anr_systemui_01
        """

        let names = NativeGuestFailureDiagnostics.safeTraceFileNames(in: listing)
        XCTAssertEqual(
            names,
            [
                "traces.txt",
                "anr_com.android.phone_2026-10-30-12-00-00-000",
                "anr_systemui_01",
            ]
        )
        XCTAssertLessThanOrEqual(names.count, NativeGuestFailureDiagnostics.maximumTraceFiles)
        XCTAssertFalse(names.contains { $0.contains("/") || $0.contains(" ") })
    }

    func testNativeGuestFailureDiagnosticsBindsRootAndBoundedCausalEvidenceCommands() {
        XCTAssertEqual(NativeGuestFailureDiagnostics.rootCommand, ["root"])
        XCTAssertEqual(
            NativeGuestFailureDiagnostics.safeTraceRemotePath(for: "anr_phone_01"),
            "/data/anr/anr_phone_01"
        )
        XCTAssertEqual(
            NativeGuestFailureDiagnostics.traceReadCommand(for: "anr_phone_01", maximumBytes: 4096)?.command,
            ["head", "-c", "4096", "/data/anr/anr_phone_01"]
        )
        XCTAssertNil(NativeGuestFailureDiagnostics.safeTraceRemotePath(for: "/data/system/secrets"))
        XCTAssertNil(NativeGuestFailureDiagnostics.safeTraceRemotePath(for: "trace with spaces"))
        XCTAssertNil(NativeGuestFailureDiagnostics.safeTraceRemotePath(for: "trace;id"))
        XCTAssertNil(NativeGuestFailureDiagnostics.traceReadCommand(for: "trace", maximumBytes: 0))

        XCTAssertEqual(
            NativeGuestFailureDiagnostics.meminfoTargets,
            ["com.android.phone", "system_server", "surfaceflinger"]
        )
        XCTAssertEqual(
            NativeGuestFailureDiagnostics.pressureCommand,
            ["cat", "/proc/pressure/cpu", "/proc/pressure/io", "/proc/pressure/memory"]
        )
        XCTAssertEqual(
            NativeGuestFailureDiagnostics.surfaceFlingerCommand,
            ["dumpsys", "SurfaceFlinger"]
        )
        XCTAssertEqual(
            Array(NativeGuestFailureDiagnostics.allLogcatCommand.prefix(4)),
            ["logcat", "-b", "all", "-d"]
        )
        XCTAssertGreaterThan(NativeGuestFailureDiagnostics.maximumTotalBytes, 2 * 1_048_576)
    }

    func testNativeGuestFailureDiagnosticsBindsOwnedHostSampleAndOutputCaps() {
        XCTAssertNil(NativeGuestFailureDiagnostics.hostSampleArguments(for: 0))
        XCTAssertNil(NativeGuestFailureDiagnostics.hostSampleArguments(for: -1))
        XCTAssertEqual(
            NativeGuestFailureDiagnostics.hostSampleArguments(for: 7738),
            ["7738", "3", "1", "-mayDie"]
        )
        XCTAssertEqual(NativeGuestFailureDiagnostics.hostSampleExecutable.path, "/usr/bin/sample")
        XCTAssertEqual(NativeGuestFailureDiagnostics.hostSampleDurationSeconds, 3)
        XCTAssertEqual(NativeGuestFailureDiagnostics.hostSampleIntervalMilliseconds, 1)
        XCTAssertEqual(NativeGuestFailureDiagnostics.hostSampleSeparatorBytes, 16)
        XCTAssertLessThanOrEqual(
            NativeGuestFailureDiagnostics.hostSampleMaximumBytes,
            NativeGuestFailureDiagnostics.maximumTotalBytes
        )
        XCTAssertEqual(
            NativeGuestFailureDiagnostics.hostSampleStreamMaximumBytes * 2
                + NativeGuestFailureDiagnostics.hostSampleSeparatorBytes,
            NativeGuestFailureDiagnostics.hostSampleMaximumBytes
        )
        XCTAssertLessThanOrEqual(
            NativeGuestFailureDiagnostics.hostSampleStreamMaximumBytes,
            512 * 1024
        )
        XCTAssertFalse(
            NativeGuestFailureDiagnostics.canStartHostSample(now: 10, deadline: 13.99)
        )
        XCTAssertTrue(
            NativeGuestFailureDiagnostics.canStartHostSample(now: 10, deadline: 14)
        )
        XCTAssertFalse(
            NativeGuestFailureDiagnostics.canStartHostSample(now: 15, deadline: 14)
        )
    }

    func testAOSPSmokeBootOnlyRequiresExplicitOneOptIn() {
        XCTAssertFalse(AOSPSmokeDiagnosticMode.bootOnly(environment: [:]))
        XCTAssertFalse(AOSPSmokeDiagnosticMode.bootOnly(environment: [
            AOSPSmokeDiagnosticMode.bootOnlyEnvironmentKey: "0"
        ]))
        XCTAssertFalse(AOSPSmokeDiagnosticMode.bootOnly(environment: [
            AOSPSmokeDiagnosticMode.bootOnlyEnvironmentKey: "true"
        ]))
        XCTAssertTrue(AOSPSmokeDiagnosticMode.bootOnly(environment: [
            AOSPSmokeDiagnosticMode.bootOnlyEnvironmentKey: "1"
        ]))
        for value in ["30", "60", "90", "120", "240"] {
            XCTAssertTrue(AOSPSmokeDiagnosticMode.isSupportedBootTargetFPS(value))
        }
        for value in ["0", "24", "59", "121", "241", "60.0"] {
            XCTAssertFalse(AOSPSmokeDiagnosticMode.isSupportedBootTargetFPS(value))
        }
    }

    @MainActor
    func testAOSPDistributionBootRootDisplayAndSystemSurfaces() async throws {
        let environment = ProcessInfo.processInfo.environment
        let bootOnly = AOSPSmokeDiagnosticMode.bootOnly(environment: environment)
        guard let packagePath = environment["MEOMEO_AOSP_SMOKE_PACKAGE"], !packagePath.isEmpty else {
            throw XCTSkip("Set MEOMEO_AOSP_SMOKE_PACKAGE to the Google-free release package.")
        }
        guard packagePath.hasPrefix("/"),
              let reportPath = environment["MEOMEO_AOSP_SMOKE_REPORT"], reportPath.hasPrefix("/") else {
            throw SmokeFailure("Package and report paths must be absolute.")
        }
        let reportURL = URL(fileURLWithPath: reportPath)
        guard let healthSeconds = Int(environment["MEOMEO_AOSP_SMOKE_HEALTH_SECONDS"] ?? "60"),
              (60...900).contains(healthSeconds), healthSeconds.isMultiple(of: 5) else {
            throw SmokeFailure("Health duration must be 60–900 seconds in five-second intervals.")
        }
        guard !FileManager.default.fileExists(atPath: reportPath) else {
            throw SmokeFailure("Refusing to overwrite an existing acceptance report.")
        }
        let bootTargetFPS: Int
        if let rawBootTargetFPS = environment[AOSPSmokeDiagnosticMode.bootTargetFPSEnvironmentKey] {
            guard bootOnly else {
                throw SmokeFailure(
                    "\(AOSPSmokeDiagnosticMode.bootTargetFPSEnvironmentKey) is allowed only with "
                    + "\(AOSPSmokeDiagnosticMode.bootOnlyEnvironmentKey)=1."
                )
            }
            guard AOSPSmokeDiagnosticMode.isSupportedBootTargetFPS(rawBootTargetFPS),
                  let parsedBootTargetFPS = Int(rawBootTargetFPS) else {
                throw SmokeFailure(
                    "\(AOSPSmokeDiagnosticMode.bootTargetFPSEnvironmentKey) must be one of 30, 60, 90, 120, or 240."
                )
            }
            bootTargetFPS = parsedBootTargetFPS
        } else {
            bootTargetFPS = 60
        }
        let diagnosticAPKPath = environment["MEOMEO_AOSP_DIAGNOSTIC_QUICKSTEP_APK"]
        let diagnosticAPKSHA = environment["MEOMEO_AOSP_DIAGNOSTIC_QUICKSTEP_SHA256"]
        var diagnosticAPK: URL?
        if diagnosticAPKPath != nil || diagnosticAPKSHA != nil {
            guard let path = diagnosticAPKPath, path.hasPrefix("/"),
                  let expected = diagnosticAPKSHA,
                  expected.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw SmokeFailure("A component diagnostic requires an absolute APK path and its exact SHA-256.")
            }
            let url = URL(fileURLWithPath: path)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw SmokeFailure("The component diagnostic APK must be a regular file.")
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard try BoundedFileSHA256.hexDigest(from: handle) == expected else {
                throw SmokeFailure("The component diagnostic APK does not match its expected SHA-256.")
            }
            diagnosticAPK = url
        }
        let diagnosticMode = bootOnly
            ? "boot-only"
            : (diagnosticAPK == nil ? "full" : "component-update")
        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let system = try ManagedAndroidSystem.load(from: URL(fileURLWithPath: packagePath))
        let guestRecord = system.packageRoot.appendingPathComponent(system.manifest.guestSourceProvenance.path)
        let provenance = try JSONSerialization.jsonObject(with: Data(contentsOf: guestRecord)) as? [String: Any]
        guard provenance?["google_bundle_status"] as? String == "EXCLUDED_FROM_BUILD" else {
            throw SmokeFailure("This smoke accepts only an explicitly Google-free distribution.")
        }
        var configuration = DeviceConfiguration()
        configuration.cpuCount = 4
        configuration.memoryMB = 4096
        configuration.imagePackage = ManagedAndroidSystem.packageID
        configuration.graphics = "host"
        configuration.quickBoot = false
        configuration.audioEnabled = false
        configuration.rootEnabled = true
        configuration.maxFPS = bootTargetFPS
        // An explicit smaller diagnostic disk changes the requested profile,
        // never the runtime's free-space policy. Release acceptance defaults
        // to the existing 16 GiB profile and records both values below.
        if let rawDisk = environment["MEOMEO_AOSP_SMOKE_DISK_GB"] {
            guard let diskGB = Int(rawDisk), (8...64).contains(diskGB) else {
                throw SmokeFailure("MEOMEO_AOSP_SMOKE_DISK_GB must be an integer from 8 through 64.")
            }
            configuration.diskGB = diskGB
        }
        let instance = DeviceInstance(id: UUID(), name: "MeoMeo AOSP Release QA", configuration: configuration, identity: .generated(preset: .pixel5))
        let runtimeBase = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-aosp-release-\(instance.id.uuidString)")
        guard !FileManager.default.fileExists(atPath: runtimeBase.path) else {
            throw SmokeFailure("Disposable runtime already exists.")
        }
        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let startupStartUptime = ProcessInfo.processInfo.systemUptime
        let startupLogTempPath = "/data/local/tmp/meomeoplayer-startup-\(instance.id.uuidString)"
        let startupLogCommand = AOSPStartupDiagnostics.startupLogCommand(tempPath: startupLogTempPath)
        let bridge = DisplayBridge()
        // Keep each UI-action frame paired with its CGImage during visual QA.
        // The token is released before the sustained GPU/health measurement.
        let imageDemand = bridge.frameStore.retainFullRateImageDemand()
        defer { imageDemand.release() }
        var ownedSession: RuntimeSession?
        var failure: Error?
        var clientForCleanup: ADBClient?
        var originalRotation: (accelerometer: Int, user: Int)?
        var originalDisplayRotation: (value: Int, source: String)?
        var originalDensity: (effective: Int, override: Int?)?
        var originalFontScale: Double?
        var captures = [[String: Any]]()
        var guestANRBegin: GuestANRLogGate.Snapshot?
        var guestANRGateComplete = false
        var adbRootAttempted = false
        var startupTimings: [String: Any] = [:]
        var startupLogData: Data?
        var startupLogCaptureError: String?
        var startupLogPersisted = false
        var report: [String: Any] = [
            "schema": "meomeoplayer.aosp-distribution-smoke.v1",
            "status": "starting", "release_id": system.releaseID,
            "manifest_sha256": system.manifestSHA256,
            "instance_id": instance.id.uuidString, "runtime_base": runtimeBase.path,
            "graphics_requested": "host", "software_fallback_allowed": false,
            "existing_install_modified": false,
            "disk_gb_requested": configuration.diskGB,
            "disk_gb_effective": configuration.diskGB,
            "disk_profile": environment["MEOMEO_AOSP_SMOKE_DISK_GB"] == nil ? "default-release" : "explicit-diagnostic",
            "diagnostic_mode": diagnosticMode,
            "boot_target_fps": bootTargetFPS,
            "diagnostic_component_update": diagnosticAPK != nil,
            "startup_timings_seconds": startupTimings,
            "full_image_validated": false,
        ]
        func writeReport() throws {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: reportURL, options: .atomic)
        }

        func markStartupTiming(_ name: String) {
            startupTimings[name] = max(0, ProcessInfo.processInfo.systemUptime - startupStartUptime)
            report["startup_timings_seconds"] = startupTimings
        }

        func captureStartupLog(client: ADBClient) async {
            do {
                let output = try await client.shell(
                    startupLogCommand,
                    maxOutputBytes: AOSPStartupDiagnostics.startupLogMaximumBytes
                )
                startupLogData = Data(output.utf8.prefix(AOSPStartupDiagnostics.startupLogMaximumBytes))
                startupLogCaptureError = nil
            } catch {
                startupLogCaptureError = error.localizedDescription
            }
        }

        func persistStartupLog() {
            guard !startupLogPersisted else { return }
            startupLogPersisted = true
            let artifactURL = reportURL.deletingLastPathComponent()
                .appendingPathComponent("aosp-startup-log-\(instance.id.uuidString).txt", isDirectory: false)
            if let startupLogData {
                let bounded = Data(startupLogData.prefix(AOSPStartupDiagnostics.startupLogMaximumBytes))
                do {
                    try AOSPStartupDiagnostics.writePrivateFile(bounded, to: artifactURL)
                    report["startup_log"] = [
                        "status": "captured",
                        "command": startupLogCommand,
                        "maximum_output_bytes": AOSPStartupDiagnostics.startupLogMaximumBytes,
                        "path": artifactURL.path,
                        "bytes": bounded.count,
                        "truncated": startupLogData.count >= AOSPStartupDiagnostics.startupLogMaximumBytes,
                    ]
                } catch {
                    report["startup_log"] = [
                        "status": "persist-failed",
                        "command": startupLogCommand,
                        "maximum_output_bytes": AOSPStartupDiagnostics.startupLogMaximumBytes,
                        "error": error.localizedDescription,
                    ]
                }
            } else {
                report["startup_log"] = [
                    "status": "capture-failed",
                    "command": startupLogCommand,
                    "maximum_output_bytes": AOSPStartupDiagnostics.startupLogMaximumBytes,
                    "error": startupLogCaptureError ?? "No owned guest ADB session was available.",
                ]
            }
        }

        func readShaderPropertyBack(client: ADBClient) async {
            let keys = [
                "service.sf.prime_shader_cache",
                "debug.sf.prime_shader_cache",
                "debug.renderengine.backend",
                "debug.hwui.renderer",
            ]
            var values: [String: Any] = [:]
            for key in keys {
                do {
                    values[key] = try await client.getProperty(key).map { $0 as Any } ?? NSNull()
                } catch {
                    values[key] = ["error": error.localizedDescription]
                }
            }
            report["shader_property_readback"] = [
                "keys": keys,
                "values": values,
            ]
        }

        func waitForFreshFrame(
            after sequence: UInt64,
            timeout: TimeInterval = 30,
            expectedSize: (width: Int, height: Int)? = nil
        ) async throws -> UInt64 {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                guard let runningSession = ownedSession,
                      runtime.isRunning(session: runningSession),
                      bridge.usesSharedMemory,
                      bridge.frameSequence > sequence,
                      let image = bridge.image,
                      image.width > 0,
                      image.height > 0,
                      expectedSize.map({ image.width == $0.width && image.height == $0.height }) ?? true else {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                return bridge.frameSequence
            }
            throw SmokeFailure("No fresh shared-memory guest frame arrived after sequence \(sequence).")
        }

        func capture(
            _ name: String,
            after sequence: UInt64,
            expectedSize: (width: Int, height: Int)? = nil
        ) async throws -> UInt64 {
            // UI-phase full-rate demand pairs raw sequences with images.
            // Static scenes need not emit another frame after this function
            // begins, so fence against the pre-action sequence supplied by
            // the caller rather than demanding an unrelated later repaint.
            _ = try await waitForFreshFrame(after: sequence, expectedSize: expectedSize)
            // Let the observed activity/SystemUI transition finish before
            // saving its rendered state or sending the next navigation key.
            try await Task.sleep(for: .seconds(3))
            guard let image = bridge.image, bridge.usesSharedMemory else {
                throw SmokeFailure("The shared-memory display was lost before the \(name) screenshot.")
            }
            if let expectedSize {
                guard image.width == expectedSize.width, image.height == expectedSize.height else {
                    throw SmokeFailure(
                        "Unexpected guest frame geometry for \(name): \(image.width)x\(image.height); "
                        + "expected \(expectedSize.width)x\(expectedSize.height)."
                    )
                }
            } else {
                let expectedSizes = [
                    (configuration.displayWidth, configuration.displayHeight),
                    (configuration.displayHeight, configuration.displayWidth),
                ]
                guard expectedSizes.contains(where: { image.width == $0.0 && image.height == $0.1 }) else {
                    throw SmokeFailure("Unexpected guest frame geometry for \(name): \(image.width)x\(image.height).")
                }
            }
            let capturedSequence = bridge.frameSequence
            guard capturedSequence > sequence else {
                throw SmokeFailure("The \(name) screenshot became stale before it was saved.")
            }
            let url = reportURL.deletingLastPathComponent().appendingPathComponent("aosp-\(name).png")
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw SmokeFailure("Cannot create guest screenshot for \(name).")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw SmokeFailure("Cannot save guest screenshot for \(name).")
            }
            captures.append([
                "name": name,
                "path": url.path,
                "frame_sequence": Int(capturedSequence),
                "width": image.width,
                "height": image.height,
            ])
            report["captures"] = captures
            try writeReport()
            return capturedSequence
        }

        func setting(_ key: String, client: ADBClient) async throws -> String {
            try await client.shell(["settings", "--user", "0", "get", "system", key], maxOutputBytes: 64 * 1024)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func parseLeadingInteger(_ text: String) -> Int? {
            let digits = text.drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            return digits.isEmpty ? nil : Int(digits)
        }

        func densityState(_ output: String) -> (effective: Int, override: Int?)? {
            var physical: Int?
            var override: Int?
            for line in output.split(separator: "\n") {
                let lower = line.lowercased()
                if lower.contains("physical density") {
                    physical = parseLeadingInteger(String(line.split(separator: ":", maxSplits: 1).last ?? ""))
                } else if lower.contains("override density") {
                    override = parseLeadingInteger(String(line.split(separator: ":", maxSplits: 1).last ?? ""))
                }
            }
            guard let effective = override ?? physical else { return nil }
            return (effective, override)
        }

        func resumedActivity(_ output: String) -> String? {
            output.split(separator: "\n")
                .map(String.init)
                .first(where: { $0.lowercased().contains("resumedactivity") })
        }

        func waitForResumedPackage(_ package: String, client: ADBClient, timeout: TimeInterval = 20) async throws -> String {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var last = ""
            while ProcessInfo.processInfo.systemUptime < deadline {
                last = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                if let resumed = resumedActivity(last), resumed.contains(package) {
                    return resumed
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw SmokeFailure("Package \(package) did not become the resumed activity. Last state: \(String(last.prefix(512)))")
        }

        func waitForBrowserToLeave(_ package: String, client: ADBClient, timeout: TimeInterval = 15) async throws -> String {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var last = ""
            while ProcessInfo.processInfo.systemUptime < deadline {
                last = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                if let resumed = resumedActivity(last), !resumed.contains(package) {
                    return resumed
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw SmokeFailure("The browser remained resumed after the control-bridge Back action.")
        }

        func leaveBrowserViaControlBridge(_ package: String, client: ADBClient) async throws -> String {
            // The first Back may only consume the WebView history entry that
            // was created by the ACTION_VIEW URL. Keep the navigation itself
            // on RuntimeBridge and allow a small bounded number of Back
            // events before requiring the activity to leave the foreground.
            for _ in 0..<3 {
                let activities = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                if let resumed = resumedActivity(activities), !resumed.contains(package) {
                    return resumed
                }
                guard bridge.systemKey("GoBack") else { throw SmokeFailure("RuntimeBridge rejected a browser Back control event.") }
                try await Task.sleep(for: .milliseconds(350))
            }
            return try await waitForBrowserToLeave(package, client: client)
        }

        func visibleWindow(_ name: String, in output: String) -> Bool {
            let lowerName = name.lowercased()
            let hiddenMarkers = ["mviewvisibility=8", "visibility=gone", "shown=false", "hidden=true"]
            return output.split(separator: "\n").contains { line in
                let lower = line.lowercased()
                guard lower.contains(lowerName) else { return false }
                return !hiddenMarkers.contains(where: lower.contains)
            }
        }

        func displayDimensions(_ output: String) -> (width: Int, height: Int)? {
            guard let expression = try? NSRegularExpression(pattern: #"(\d+)\s*x\s*(\d+)"#) else {
                return nil
            }
            let range = NSRange(location: 0, length: output.utf16.count)
            guard let match = expression.firstMatch(in: output, options: [], range: range),
                  match.numberOfRanges == 3,
                  let widthRange = Range(match.range(at: 1), in: output),
                  let heightRange = Range(match.range(at: 2), in: output),
                  let width = Int(output[widthRange]),
                  let height = Int(output[heightRange]),
                  width > 0,
                  height > 0 else {
                return nil
            }
            return (width, height)
        }

        // The normal ADBClient intentionally uses the runtime's 30-second
        // transport timeout. A Quick Settings acceptance probe can issue
        // several commands (status, window, density, display, dump, read,
        // cleanup), so using that client here would make a nominal 15-second
        // wait take minutes. Each probe command gets a fresh adapter with a
        // timeout capped by the remaining probe deadline. ProcessRunner's
        // timeout path terminates and drains the underlying Process; this is
        // an actual process bound rather than cancellation of a task wrapper.
        func boundedProbeClient(
            base: ADBClient,
            deadline: TimeInterval,
            maxOutputBytes: Int,
            operation: String
        ) async throws -> ADBClient {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0.05 else {
                throw SmokeFailure("Quick Settings probe budget exhausted before \(operation).")
            }
            let commandTimeout = min(5.0, remaining)
            let adb = await base.adb
            let serial = await base.serial
            let serverPort = await base.serverPort
            return ADBClient(
                adb: adb,
                serial: serial,
                runner: ProcessRunnerADBAdapter(
                    timeout: commandTimeout,
                    outputLimit: max(1, maxOutputBytes)
                ),
                serverPort: serverPort
            )
        }

        func boundedProbeShell(
            _ base: ADBClient,
            _ arguments: [String],
            maxOutputBytes: Int,
            deadline: TimeInterval,
            operation: String
        ) async throws -> String {
            let probe = try await boundedProbeClient(
                base: base,
                deadline: deadline,
                maxOutputBytes: maxOutputBytes,
                operation: operation
            )
            return try await probe.shell(arguments, maxOutputBytes: maxOutputBytes)
        }

        func boundedProbeReadRemoteFile(
            _ base: ADBClient,
            _ remotePath: String,
            maxBytes: Int,
            deadline: TimeInterval
        ) async throws -> Data {
            let probe = try await boundedProbeClient(
                base: base,
                deadline: deadline,
                maxOutputBytes: maxBytes,
                operation: "reading the UiAutomator hierarchy"
            )
            return try await probe.readRemoteFile(remotePath, maxBytes: maxBytes)
        }

        func currentPhysicalDisplaySize(
            client: ADBClient,
            probeDeadline: TimeInterval
        ) async throws -> (
            width: Int,
            height: Int,
            source: String
        ) {
            let output = try await boundedProbeShell(
                client,
                ["wm", "size"],
                maxOutputBytes: 64 * 1024,
                deadline: probeDeadline,
                operation: "reading physical display size"
            )
            for line in output.split(separator: "\n").map(String.init)
                where line.lowercased().contains("physical size") {
                if let dimensions = displayDimensions(line) {
                    return (dimensions.width, dimensions.height, "wm size physical")
                }
            }
            if let image = bridge.image, image.width > 0, image.height > 0 {
                return (image.width, image.height, "current shared-memory frame")
            }
            return (configuration.displayWidth, configuration.displayHeight, "configured display fallback")
        }

        func fetchQuickSettingsHierarchy(client: ADBClient, probeDeadline: TimeInterval) async throws -> String {
            guard let session = ownedSession else {
                throw SmokeFailure("Cannot dump Quick Settings hierarchy without the owned runtime session.")
            }
            let remotePath = "/data/local/tmp/meomeoplayer-quick-settings-\(session.epoch.uuidString)-\(UUID().uuidString).xml"
            func cleanup() async {
                _ = try? await boundedProbeShell(
                    client,
                    ["rm", "-f", remotePath],
                    maxOutputBytes: 16 * 1024,
                    deadline: probeDeadline,
                    operation: "cleaning up the UiAutomator hierarchy"
                )
            }
            do {
                _ = try await boundedProbeShell(
                    client,
                    ["uiautomator", "dump", remotePath],
                    maxOutputBytes: 64 * 1024,
                    deadline: probeDeadline,
                    operation: "dumping the UiAutomator hierarchy"
                )
                let data = try await boundedProbeReadRemoteFile(
                    client,
                    remotePath,
                    maxBytes: 512 * 1024,
                    deadline: probeDeadline
                )
                guard !data.isEmpty else {
                    throw SmokeFailure("UiAutomator returned an empty Quick Settings hierarchy.")
                }
                guard let hierarchy = String(data: data, encoding: .utf8), !hierarchy.isEmpty else {
                    throw SmokeFailure("UiAutomator returned a non-UTF-8 Quick Settings hierarchy.")
                }
                await cleanup()
                return hierarchy
            } catch {
                await cleanup()
                throw error
            }
        }

        func saveFailureImage(_ name: String) -> String? {
            guard let image = bridge.image else { return nil }
            let url = reportURL.deletingLastPathComponent().appendingPathComponent("aosp-\(name)-failure.png")
            guard let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return url.path
        }

        func waitForSystemSurface(_ kind: String, client: ADBClient, timeout: TimeInterval = 15) async throws -> [String: Any] {
            let quickSettingsProbeBudget = min(timeout, 15.0)
            let quickSettingsDiagnosticBudget: TimeInterval = 5.0
            let isQuickSettings = kind == "quick-settings"
            let deadline = ProcessInfo.processInfo.systemUptime
                + (isQuickSettings ? quickSettingsProbeBudget : timeout)
            var lastStatus = ""
            var lastWindows = ""
            var lastQuickSettingsObservation: QuickSettingsHierarchyObservation?
            var lastQuickSettingsHierarchyPath: String?
            var lastQuickSettingsProbeError: String?
            var scrollableRevealAttempted = false
            var scrollableRevealBeforeObservation: QuickSettingsHierarchyObservation?
            var scrollableRevealBeforeHierarchyPath: String?
            var scrollableRevealBeforeImagePath: String?
            var scrollableRevealAfterHierarchyPath: String?
            var scrollableRevealAfterImagePath: String?
            var scrollableRevealViewportBounds: [[Int]] = []
            var scrollableRevealTarget: QuickSettingsScrollableViewport?
            var scrollableRevealGesture: QuickSettingsScrollGesture?
            var scrollableRevealBaselineSequence: UInt64?
            var scrollableRevealFreshFrameObserved = false
            var scrollableRevealBoundsChanged = false
            var scrollableRevealSwipeError: String?
            var scrollableRevealSelectionError: String?
            var nextQuickSettingsProbe = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime < deadline {
                do {
                    if isQuickSettings {
                        lastStatus = try await boundedProbeShell(
                            client,
                            ["dumpsys", "statusbar"],
                            maxOutputBytes: 1_048_576,
                            deadline: deadline,
                            operation: "reading statusbar state"
                        )
                        lastWindows = try await boundedProbeShell(
                            client,
                            ["dumpsys", "window", "windows"],
                            maxOutputBytes: 262_144,
                            deadline: deadline,
                            operation: "reading window state"
                        )
                    } else {
                        lastStatus = try await client.shell(["dumpsys", "statusbar"], maxOutputBytes: 1_048_576)
                        lastWindows = try await client.shell(["dumpsys", "window", "windows"], maxOutputBytes: 262_144)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if isQuickSettings {
                        lastQuickSettingsProbeError = String(error.localizedDescription.prefix(512))
                        break
                    }
                    throw error
                }
                let status = lastStatus.lowercased()
                let shadeVisible = visibleWindow("NotificationShade", in: lastWindows)
                switch kind {
                case "quick-settings":
                    let statusAccepted = status.contains("mqsexpanded=true")
                        || status.contains("isqsexpanded=true")
                        || status.contains("qsexpandedfraction=1.0")
                        || shadeVisible
                    // NotificationShade/blur alone is not evidence that the
                    // Compose Quick Settings content mounted. Probe the
                    // current hierarchy only after the existing SystemUI
                    // readiness markers appear, and throttle the expensive
                    // dump to keep this gate bounded.
                    if statusAccepted,
                       ProcessInfo.processInfo.systemUptime >= nextQuickSettingsProbe {
                        nextQuickSettingsProbe = ProcessInfo.processInfo.systemUptime + 0.5
                        do {
                            let densityOutput = try await boundedProbeShell(
                                client,
                                ["wm", "density"],
                                maxOutputBytes: 64 * 1024,
                                deadline: deadline,
                                operation: "reading guest density"
                            )
                            guard let density = densityState(densityOutput) else {
                                throw SmokeFailure("Could not read current guest density for the Quick Settings hierarchy gate.")
                            }
                            let display = try await currentPhysicalDisplaySize(client: client, probeDeadline: deadline)
                            // Keep the full hierarchy: compressed UiAutomator
                            // output omits non-actionable qs_frame ancestors
                            // that the acceptance contract explicitly requires.
                            let hierarchy = try await fetchQuickSettingsHierarchy(client: client, probeDeadline: deadline)
                            let hierarchyURL = reportURL.deletingLastPathComponent()
                                .appendingPathComponent("aosp-quick-settings-\(UUID().uuidString).xml")
                            try Data(hierarchy.utf8).write(to: hierarchyURL, options: [.atomic])
                            lastQuickSettingsHierarchyPath = hierarchyURL.path
                            let observation = Self.parseQuickSettingsHierarchy(
                                hierarchy,
                                density: density,
                                displaySize: (width: display.width, height: display.height),
                                displaySource: display.source
                            )
                            lastQuickSettingsObservation = observation
                            lastQuickSettingsProbeError = nil
                            if scrollableRevealAttempted {
                                scrollableRevealAfterHierarchyPath = hierarchyURL.path
                                if let before = scrollableRevealBeforeObservation {
                                    scrollableRevealBoundsChanged = Self.quickSettingsBoundsChanged(
                                        before: before,
                                        after: observation
                                    )
                                }
                                if let baseline = scrollableRevealBaselineSequence,
                                   bridge.frameSequence > baseline {
                                    scrollableRevealFreshFrameObserved = true
                                    if scrollableRevealAfterImagePath == nil {
                                        scrollableRevealAfterImagePath = saveFailureImage(
                                            "quick-settings-after-reveal"
                                        )
                                    }
                                }
                            }
                            if observation.accepted,
                               (!scrollableRevealAttempted
                                || (scrollableRevealBoundsChanged
                                    && scrollableRevealFreshFrameObserved
                                    && scrollableRevealAfterImagePath != nil)) {
                                var result: [String: Any] = [
                                    "kind": kind,
                                    "notification_shade_visible": shadeVisible,
                                    "status_marker_observed": statusAccepted,
                                    "quick_settings_probe_budget_seconds": quickSettingsProbeBudget,
                                    "quick_settings_command_timeout_seconds": 5.0,
                                    "quick_settings_diagnostic_budget_seconds": quickSettingsDiagnosticBudget,
                                    "quick_settings_worst_case_seconds": quickSettingsProbeBudget + quickSettingsDiagnosticBudget,
                                    "quick_settings_ui_hierarchy": observation.dictionary,
                                    "quick_settings_hierarchy_path": hierarchyURL.path,
                                ]
                                if scrollableRevealAttempted {
                                    result["scrollable_reveal"] = [
                                        "attempted": true,
                                        "gesture": "guest ADB input swipe",
                                        "viewport_bounds": scrollableRevealViewportBounds,
                                        "selected_target_resource_id": scrollableRevealTarget.map { $0.resourceID as Any } ?? NSNull(),
                                        "selected_target_axis": scrollableRevealTarget.map { $0.axis as Any } ?? NSNull(),
                                        "selected_target": scrollableRevealTarget.map { $0.dictionary as Any } ?? NSNull(),
                                        "gesture_coordinates": scrollableRevealGesture.map { $0.dictionary as Any } ?? NSNull(),
                                        "before_hierarchy_path": scrollableRevealBeforeHierarchyPath.map { $0 as Any } ?? NSNull(),
                                        "before_image": scrollableRevealBeforeImagePath.map { $0 as Any } ?? NSNull(),
                                        "after_hierarchy_path": scrollableRevealAfterHierarchyPath.map { $0 as Any } ?? NSNull(),
                                        "after_image": scrollableRevealAfterImagePath.map { $0 as Any } ?? NSNull(),
                                        "bounds_changed": scrollableRevealBoundsChanged,
                                        "fresh_frame_observed": scrollableRevealFreshFrameObserved,
                                        "swipe_error": scrollableRevealSwipeError.map { $0 as Any } ?? NSNull(),
                                    ]
                                }
                                return result
                            }
                            if !scrollableRevealAttempted,
                               observation.canAttemptScrollableReveal,
                               let target = observation.scrollableRevealTarget {
                                scrollableRevealViewportBounds = observation.scrollableViewportBounds
                                scrollableRevealTarget = target
                                guard let gesture = Self.quickSettingsScrollGesture(
                                    target: target,
                                    horizontalViewportBounds: observation.scrollableRevealHorizontalViewportBounds
                                ) else {
                                    scrollableRevealSelectionError =
                                        "Refused Quick Settings reveal because no unambiguous outer vertical gutter was observed."
                                    nextQuickSettingsProbe = deadline
                                    continue
                                }
                                scrollableRevealAttempted = true
                                scrollableRevealBeforeObservation = observation
                                scrollableRevealBeforeHierarchyPath = hierarchyURL.path
                                scrollableRevealBeforeImagePath = saveFailureImage(
                                    "quick-settings-before-reveal"
                                )
                                scrollableRevealGesture = gesture
                                scrollableRevealBaselineSequence = bridge.frameSequence

                                // Coordinates come from the observed guest
                                // scroll viewport. This is a bounded guest
                                // ADB input gesture, not host-trackpad or
                                // host-wheel emulation.
                                do {
                                    try await client.swipe(
                                        fromX: gesture.x,
                                        fromY: gesture.fromY,
                                        toX: gesture.x,
                                        toY: gesture.toY,
                                        durationMilliseconds: 400
                                    )
                                    try await Task.sleep(for: .milliseconds(750))
                                    nextQuickSettingsProbe = ProcessInfo.processInfo.systemUptime
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch {
                                    scrollableRevealSwipeError = String(error.localizedDescription.prefix(512))
                                    nextQuickSettingsProbe = deadline
                                }
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            lastQuickSettingsProbeError = String(error.localizedDescription.prefix(512))
                        }
                    }
                case "notifications":
                    let accepted = status.contains("ispanelexpanded()=true")
                        || status.contains("mexpandedfraction=1.0")
                        || status.contains("shadeexpanded=true")
                        || status.contains("mexpandedvisible=true")
                        || shadeVisible
                    if accepted {
                        return [
                            "kind": kind,
                            "notification_shade_visible": shadeVisible,
                            "status_marker_observed": accepted,
                        ]
                    }
                default:
                    throw SmokeFailure("Unknown SystemUI surface \(kind).")
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining > 0 {
                    let nanoseconds = UInt64(min(0.2, remaining) * 1_000_000_000)
                    if nanoseconds > 0 {
                        try await Task.sleep(nanoseconds: nanoseconds)
                    }
                }
            }
            if kind == "quick-settings" {
                var diagnostic: [String: Any] = [
                    "last_status": String(lastStatus.prefix(2048)),
                    "last_windows": String(lastWindows.prefix(2048)),
                    "hierarchy_observation": lastQuickSettingsObservation?.dictionary ?? NSNull(),
                    "hierarchy_path": lastQuickSettingsHierarchyPath ?? NSNull(),
                    "hierarchy_probe_error": lastQuickSettingsProbeError ?? NSNull(),
                    "frame_sequence": Int(bridge.frameSequence),
                    "quick_settings_probe_budget_seconds": quickSettingsProbeBudget,
                    "quick_settings_command_timeout_seconds": 5.0,
                    "quick_settings_diagnostic_budget_seconds": quickSettingsDiagnosticBudget,
                    "quick_settings_worst_case_seconds": quickSettingsProbeBudget + quickSettingsDiagnosticBudget,
                ]
                if let image = bridge.image {
                    diagnostic["frame_size"] = ["width": image.width, "height": image.height]
                }
                // Diagnostics get a separate five-second wall budget, so a
                // probe that consumed its acceptance budget still produces a
                // bounded service snapshot. It remains bounded by the same
                // terminating ProcessRunner adapter rather than a raw
                // 30-second ADBClient call.
                let diagnosticDeadline = ProcessInfo.processInfo.systemUptime + quickSettingsDiagnosticBudget
                if let serviceOutput = try? await boundedProbeShell(
                    client,
                    ["dumpsys", "activity", "services"],
                    maxOutputBytes: 64 * 1024,
                    deadline: diagnosticDeadline,
                    operation: "collecting Quick Settings failure diagnostics"
                ) {
                    diagnostic["activity_services"] = String(serviceOutput.prefix(4096))
                }
                if let imagePath = saveFailureImage("quick-settings") {
                    diagnostic["actual_image"] = imagePath
                }
                if scrollableRevealAttempted {
                    diagnostic["scrollable_reveal"] = [
                        "attempted": true,
                        "gesture": "guest ADB input swipe",
                        "viewport_bounds": scrollableRevealViewportBounds,
                        "selected_target_resource_id": scrollableRevealTarget.map { $0.resourceID as Any } ?? NSNull(),
                        "selected_target_axis": scrollableRevealTarget.map { $0.axis as Any } ?? NSNull(),
                        "selected_target": scrollableRevealTarget.map { $0.dictionary as Any } ?? NSNull(),
                        "gesture_coordinates": scrollableRevealGesture.map { $0.dictionary as Any } ?? NSNull(),
                        "before_hierarchy_path": scrollableRevealBeforeHierarchyPath.map { $0 as Any } ?? NSNull(),
                        "before_image": scrollableRevealBeforeImagePath.map { $0 as Any } ?? NSNull(),
                        "after_hierarchy_path": scrollableRevealAfterHierarchyPath.map { $0 as Any } ?? NSNull(),
                        "after_image": scrollableRevealAfterImagePath.map { $0 as Any } ?? NSNull(),
                        "bounds_changed": scrollableRevealBoundsChanged,
                        "fresh_frame_observed": scrollableRevealFreshFrameObserved,
                        "swipe_error": scrollableRevealSwipeError.map { $0 as Any } ?? NSNull(),
                    ]
                }
                if let selectionError = scrollableRevealSelectionError {
                    diagnostic["scrollable_reveal_selection_failure"] = [
                        "selected_target_resource_id": scrollableRevealTarget.map { $0.resourceID as Any } ?? NSNull(),
                        "selected_target_axis": scrollableRevealTarget.map { $0.axis as Any } ?? NSNull(),
                        "selected_target": scrollableRevealTarget.map { $0.dictionary as Any } ?? NSNull(),
                        "viewport_bounds": scrollableRevealViewportBounds,
                        "gesture_sent": false,
                        "error": selectionError,
                    ]
                }
                report["quick_settings_gate_failure"] = diagnostic
                try? writeReport()
                let observation = lastQuickSettingsObservation.map { $0.failureSummary } ?? "no hierarchy observation"
                throw SmokeFailure(
                    "SystemUI exposed NotificationShade, but Quick Settings content was not accepted: \(observation). "
                    + "Last status: \(String(lastStatus.prefix(512))); windows: \(String(lastWindows.prefix(512)))"
                )
            }
            throw SmokeFailure("SystemUI did not expose the \(kind) surface. Last status: \(String(lastStatus.prefix(512))); windows: \(String(lastWindows.prefix(512)))")
        }

        func regexCapture(_ pattern: String, in text: String) -> String? {
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            let range = NSRange(location: 0, length: text.utf16.count)
            guard let match = expression.firstMatch(in: text, options: [], range: range),
                  match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[captureRange])
        }

        func normalizedRotation(_ token: String) -> Int? {
            guard let value = Int(token) else { return nil }
            switch value {
            case 0, 1, 2, 3: return value
            case 90: return 1
            case 180: return 2
            case 270: return 3
            default: return nil
            }
        }

        /// Parse the rotation reported by Android's display/WMS dumps. The
        /// exact spelling differs between AOSP releases: current builds use
        /// both `mRotation=ROTATION_90` and `DisplayInfo ... rotation 1`.
        /// Settings `user_rotation` is deliberately not accepted here; it is
        /// only a requested value and is not evidence that WMS applied it.
        func displayRotation(_ output: String) -> (value: Int, source: String)? {
            let explicitPatterns: [(pattern: String, source: String)] = [
                (#"\bmRotation\s*=\s*ROTATION_(0|90|180|270)\b"#, "mRotation"),
                (#"\bmCurrentRotation\s*=\s*ROTATION_(0|90|180|270)\b"#, "mCurrentRotation"),
                (#"\brotation\s*=\s*ROTATION_(0|90|180|270)\b"#, "rotation-symbol"),
                (#"\bmRotation\s*=\s*(0|1|2|3)\b"#, "mRotation"),
                (#"\bmCurrentRotation\s*=\s*(0|1|2|3)\b"#, "mCurrentRotation"),
                (#"\brotation\s*=\s*(0|1|2|3)\b"#, "rotation"),
            ]
            for entry in explicitPatterns {
                if let token = regexCapture(entry.pattern, in: output),
                   let value = normalizedRotation(token) {
                    return (value, entry.source)
                }
            }

            // DisplayInfo is the stable AOSP representation when the service
            // prints the enum as `rotation 1` without an equals sign. Keep
            // this fallback line-scoped so unrelated text cannot masquerade
            // as the active display orientation.
            for line in output.split(separator: "\n") {
                let lower = line.lowercased()
                guard lower.contains("displayinfo") || lower.contains("display content") else { continue }
                if let token = regexCapture(#"\brotation\s+([0-3])\b"#, in: String(line)),
                   let value = normalizedRotation(token) {
                    return (value, "DisplayInfo.rotation")
                }
            }
            return nil
        }

        func readDisplayRotation(client: ADBClient) async throws -> (value: Int, source: String)? {
            if let windowOutput = try? await client.shell(["dumpsys", "window", "displays"], maxOutputBytes: 1_048_576),
               let observed = displayRotation(windowOutput) {
                return (observed.value, "window.\(observed.source)")
            }
            let displayOutput = try await client.shell(["dumpsys", "display"], maxOutputBytes: 1_048_576)
            guard let observed = displayRotation(displayOutput) else { return nil }
            return (observed.value, "display.\(observed.source)")
        }

        func waitForInitialDisplayRotation(client: ADBClient, timeout: TimeInterval = 20) async throws -> (value: Int, source: String) {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                if let observed = try await readDisplayRotation(client: client) {
                    return observed
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw SmokeFailure("Android did not expose an actual WMS/display rotation.")
        }

        func waitForDisplayRotation(
            _ expected: Int,
            client: ADBClient,
            timeout: TimeInterval = 20
        ) async throws -> (value: Int, source: String) {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var lastObserved: (value: Int, source: String)?
            while ProcessInfo.processInfo.systemUptime < deadline {
                if let observed = try await readDisplayRotation(client: client) {
                    lastObserved = observed
                    if observed.value == expected { return observed }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            let last = lastObserved.map { "\($0.value) via \($0.source)" } ?? "unavailable"
            throw SmokeFailure("WMS/display rotation did not become \(expected); last observation: \(last).")
        }

        func applyRotation(
            _ rotation: Int,
            client: ADBClient
        ) async throws -> (baseline: UInt64, settings: Int, display: Int, displaySource: String) {
            guard (0...3).contains(rotation) else { throw SmokeFailure("Invalid test rotation \(rotation).") }

            // Establish the freshness fence before either setting is mutated.
            // The caller consumes this fence exactly once with capture(...).
            let baseline = bridge.frameSequence
            var observedSetting: Int?
            var observedDisplay: (value: Int, source: String)?
            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var attempt = 0
            while ProcessInfo.processInfo.systemUptime < deadline {
                // Re-issue the bounded request if WMS has not committed it
                // after a few polls; a settings readback alone is not enough.
                if attempt == 0 || attempt.isMultiple(of: 10) {
                    _ = try await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", "0"])
                    _ = try await client.shell(["settings", "--user", "0", "put", "system", "user_rotation", String(rotation)])
                }
                observedSetting = Int(try await setting("user_rotation", client: client))
                observedDisplay = try await readDisplayRotation(client: client)
                if observedSetting == rotation, observedDisplay?.value == rotation {
                    return (
                        baseline: baseline,
                        settings: rotation,
                        display: rotation,
                        displaySource: observedDisplay?.source ?? "unknown"
                    )
                }
                attempt += 1
                try await Task.sleep(for: .milliseconds(200))
            }
            let display = observedDisplay.map { "\($0.value) via \($0.source)" } ?? "unavailable"
            throw SmokeFailure(
                "Android did not apply rotation \(rotation): user_rotation=\(observedSetting.map(String.init) ?? "unavailable"), "
                + "actual WMS/display=\(display)."
            )
        }

        func applyDensity(
            _ requested: Int?,
            expected: (effective: Int, override: Int?),
            label: String,
            client: ADBClient
        ) async throws -> (
            baseline: UInt64,
            observed: (effective: Int, override: Int?),
            changed: Bool
        ) {
            let baseline = bridge.frameSequence
            let before = densityState(
                try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
            )
            guard let before else {
                throw SmokeFailure("Could not read guest density before the \(label) density change.")
            }
            if before.effective == expected.effective, before.override == expected.override {
                return (baseline: baseline, observed: before, changed: false)
            }

            if let requested {
                guard requested == expected.effective, expected.override == requested else {
                    throw SmokeFailure("The \(label) density expectation is inconsistent with its requested override.")
                }
                _ = try await client.shell(["wm", "density", String(requested)])
            } else if expected.override != nil {
                _ = try await client.shell(["wm", "density", String(expected.effective)])
            } else {
                _ = try await client.shell(["wm", "density", "reset"])
            }

            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var observed: (effective: Int, override: Int?)?
            while ProcessInfo.processInfo.systemUptime < deadline {
                observed = densityState(
                    try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
                )
                if let observed,
                   observed.effective == expected.effective,
                   observed.override == expected.override {
                    return (baseline: baseline, observed: observed, changed: true)
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            let observedText = observed.map { "\($0.effective)/\($0.override.map(String.init) ?? "none")" } ?? "unavailable"
            let expectedText = "\(expected.effective)/\(expected.override.map(String.init) ?? "none")"
            throw SmokeFailure(
                "Guest density did not read back \(label) as \(expectedText); observed \(observedText)."
            )
        }

        func applyFontScaleAndWait(
            _ requested: Double,
            label: String,
            client: ADBClient
        ) async throws -> (baseline: UInt64, observed: Double, changed: Bool) {
            let baseline = bridge.frameSequence
            let beforeText = try await setting("font_scale", client: client)
            guard let before = Double(beforeText), before.isFinite else {
                throw SmokeFailure("Could not read guest font scale before the \(label) font change.")
            }
            if abs(before - requested) <= 0.001 {
                return (baseline: baseline, observed: before, changed: false)
            }
            let observed = try await client.applySystemFontScale(requested)
            _ = try await waitForFreshFrame(after: baseline)
            guard abs(observed - requested) <= 0.001 else {
                throw SmokeFailure("Guest font scale readback differed for \(label).")
            }
            return (baseline: baseline, observed: observed, changed: true)
        }

        func waitForRecentsSurface(
            client: ADBClient,
            timeout: TimeInterval = 15
        ) async throws -> [String: Any] {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var lastActivities = ""
            var lastWindows = ""
            let markers = ["recentsactivity", "recentsview", "recentsanimation", "overviewpanel", "quickstep"]
            let hiddenMarkers = ["mviewvisibility=8", "visibility=gone", "shown=false", "hidden=true"]
            while ProcessInfo.processInfo.systemUptime < deadline {
                lastActivities = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                lastWindows = try await client.shell(["dumpsys", "window", "windows"], maxOutputBytes: 262_144)
                let markerLine = lastWindows.split(separator: "\n").map(String.init).first { line in
                    let lower = line.lowercased()
                    return markers.contains(where: lower.contains)
                        && !hiddenMarkers.contains(where: lower.contains)
                }
                // A hidden Recents window remains in dumpsys after dismissal.
                // Its name alone does not establish a foreground overview.
                if let markerLine,
                   let resumed = resumedActivity(lastActivities),
                   resumed.lowercased().contains("recentsactivity") {
                    return [
                        "marker": markerLine,
                        "resumed_activity": resumed,
                    ]
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            // Retain the failing configuration before the caller restores it.
            // This is a separate bounded diagnostic budget, never another
            // AppSwitch attempt or an extension of acceptance polling.
            let diagnosticDeadline = ProcessInfo.processInfo.systemUptime + 15
            var diagnostic: [String: Any] = [
                "acceptance_timeout_seconds": timeout,
                "diagnostic_budget_seconds": 15,
                "acceptance_retried": false,
            ]
            let probes: [(String, [String], Int)] = [
                ("quickstep", ["dumpsys", "activity", "service", "com.android.launcher3/com.android.quickstep.TouchInteractionService"], 262_144),
                ("logcat", ["logcat", "-d", "-v", "threadtime", "-t", "1500"], 524_288),
            ]
            for (name, command, limit) in probes {
                do {
                    let output = try await boundedProbeShell(
                        client, command, maxOutputBytes: limit,
                        deadline: diagnosticDeadline,
                        operation: "collecting Recents failure \(name)"
                    )
                    let file = reportURL.deletingLastPathComponent()
                        .appendingPathComponent("recents-failure-\(name)-\(UUID().uuidString).txt")
                    try Data(output.utf8).write(to: file, options: [.atomic])
                    diagnostic[name] = file.path
                } catch {
                    diagnostic["\(name)_error"] = error.localizedDescription
                }
            }
            for (name, output) in [("activities", lastActivities), ("windows", lastWindows)] {
                let file = reportURL.deletingLastPathComponent()
                    .appendingPathComponent("recents-failure-\(name)-\(UUID().uuidString).txt")
                try Data(output.utf8).write(to: file, options: [.atomic])
                diagnostic[name] = file.path
            }
            diagnostic["actual_image"] = saveFailureImage("recents").map { $0 as Any } ?? NSNull()
            report["recents_gate_failure"] = diagnostic
            try? writeReport()
            throw SmokeFailure(
                "Android did not expose a visible Recents/Overview surface. Last activity: \(String(lastActivities.prefix(512))); "
                + "windows: \(String(lastWindows.prefix(512)))"
            )
        }

        func captureAdaptiveSurfaceSet(
            _ label: String,
            client: ADBClient
        ) async throws -> (lastFrame: UInt64, observation: [String: Any]) {
            // Establish a real activity transition before sending Home. This
            // keeps Home a RuntimeBridge input acceptance check rather than a
            // screenshot of an already-static launcher.
            _ = try await client.shell(["am", "start", "-W", "-a", "android.settings.SETTINGS"])
            _ = try await waitForResumedPackage("com.android.settings", client: client)
            let homeBaseline = bridge.frameSequence
            guard bridge.systemKey("GoHome") else {
                throw SmokeFailure("RuntimeBridge rejected the Home control event for \(label).")
            }
            let homeResumed = try await waitForResumedPackage("dev.meomeoplayer.home", client: client)
            var lastFrame = try await capture("\(label)-home", after: homeBaseline)

            let quickBaseline = bridge.frameSequence
            _ = try await client.shell(["cmd", "statusbar", "expand-settings"])
            try await Task.sleep(for: .seconds(2))
            let quickState = try await waitForSystemSurface("quick-settings", client: client)
            report["adaptive_accessibility_current_surface"] = [
                "label": label,
                "quick_settings": quickState,
            ]
            try writeReport()
            lastFrame = try await capture("\(label)-quick-settings", after: quickBaseline)

            _ = try await client.shell(["cmd", "statusbar", "collapse"])
            try await Task.sleep(for: .milliseconds(300))
            let browserPackage = "dev.meomeoplayer.browser"
            let browserBaseline = bridge.frameSequence
            _ = try await client.shell([
                "am", "start", "-W", "-a", "android.intent.action.VIEW", "-n", "\(browserPackage)/.MainActivity",
                "-d", "https://example.com",
            ])
            _ = try await waitForResumedPackage(browserPackage, client: client)
            // Match the ordinary browser-to-Recents path: a resumed activity
            // and one frame do not establish a settled configuration change.
            // Capture the actual browser after the same transition settle
            // before sending the single AppSwitch event. The Recents
            // foreground/window assertions below remain unchanged.
            _ = try await capture("\(label)-browser-ready", after: browserBaseline)
            let recentsBaseline = bridge.frameSequence
            guard bridge.systemKey("AppSwitch") else {
                throw SmokeFailure("RuntimeBridge rejected the Recents control event for \(label).")
            }
            let recentsState = try await waitForRecentsSurface(client: client)
            lastFrame = try await capture("\(label)-recents", after: recentsBaseline)
            guard bridge.systemKey("GoHome") else {
                throw SmokeFailure("RuntimeBridge rejected the Recents Home dismissal event for \(label).")
            }
            _ = try await waitForResumedPackage("dev.meomeoplayer.home", client: client)

            return (
                lastFrame: lastFrame,
                observation: [
                    "home_resumed_activity": homeResumed,
                    "quick_settings": quickState,
                    "recents": recentsState,
                ]
            )
        }

        try writeReport()
        do {
            let engine = AndroidRuntimeEngineIdentity(enginePath: system.engineURL, engineSHA256: system.engineSHA256)
            try await runtime.prepare(instance: instance, sdk: system.sdk, image: system.image, engineIdentity: engine, distribution: system.runtimeDistributionIdentity)
            let session = try await runtime.start(instance: instance, sdk: system.sdk, image: system.image, engineIdentity: engine, distribution: system.runtimeDistributionIdentity)
            markStartupTiming("runtime_started")
            ownedSession = session
            report["session"] = ["epoch": session.epoch.uuidString, "pid": session.processID, "adb_server_port": session.adbServerPort, "serial": session.adbSerial]
            report["session_metadata"] = runtimeBase
                .appendingPathComponent("instances/\(instance.id.uuidString)/runtime/session.json").path
            try writeReport()
            let client = ADBClient(adb: system.adbURL, serial: session.adbSerial, serverPort: session.adbServerPort)
            clientForCleanup = client
            try await bridge.start(grpcPort: session.grpcPort, tokenFile: nil, discoveryDirectory: runtime.discoveryDirectory(session: session), preferMMap: true)
            let deadline = ProcessInfo.processInfo.systemUptime + 600
            while (try? await client.isBooted()) != true {
                guard runtime.isRunning(session: session), ProcessInfo.processInfo.systemUptime < deadline else {
                    throw SmokeFailure("Fresh AOSP boot failed or timed out.")
                }
                try await Task.sleep(for: .seconds(1))
            }
            let bootID = try await client.bootID()
            await client.setSessionFence(.init(instanceID: instance.id, sessionEpoch: session.epoch, bootID: bootID, configRevision: 1))
            markStartupTiming("boot_fence")
            func assertSession() async throws {
                guard runtime.activeSessions[instance.id]?.epoch == session.epoch,
                      runtime.isRunning(session: session), try await client.bootID() == bootID else {
                    throw SmokeFailure("Release acceptance lost its owned session/boot fence.")
                }
            }
            try await assertSession()
            let anrBegin = try await GuestANRLogGate.capture(client: client)
            guestANRBegin = anrBegin
            report["guest_anr_gate"] = [
                "state": "begin_captured",
                "target_packages": GuestANRLogGate.targetPackages.sorted(),
                "begin": anrBegin.dictionary,
            ]
            try writeReport()
            guard anrBegin.targetANRLines.isEmpty else {
                throw SmokeFailure(
                    "Guest am_anr boot gate observed \(anrBegin.targetANRLines.count) target ANR(s)."
                )
            }
            adbRootAttempted = true
            _ = try await client.root()
            _ = try await client.waitForManagedRootReady(timeout: 30)
            let broker = try await client.configureManagedRoot(enabled: true)
            _ = try broker.validated()
            let suUID = try await client.shell(["/system/bin/su", "-c", "id -u"], maxOutputBytes: 4096).trimmingCharacters(in: .whitespacesAndNewlines)
            guard broker.enabled, suUID == "0" else { throw SmokeFailure("Root broker did not execute as UID 0.") }
            report["root_uid"] = suUID
            markStartupTiming("root")
            let packages = try await client.shell(["pm", "list", "packages"], maxOutputBytes: 262144)
            let installed = Set(packages.split(separator: "\n").map(String.init))
            for googlePackage in ["com.android.vending", "com.google.android.gms", "com.google.android.gsf"] {
                guard !installed.contains("package:\(googlePackage)") else { throw SmokeFailure("Google package present in Google-free release: \(googlePackage)") }
            }
            report["google_core_packages_absent"] = true
            let surface = try await client.shell(["dumpsys", "SurfaceFlinger"], maxOutputBytes: 1048576)
            let gles = surface.split(separator: "\n").first { $0.contains("GLES:") }.map(String.init) ?? ""
            guard gles.contains("Metal"), !gles.lowercased().contains("swiftshader"), !gles.lowercased().contains("llvmpipe") else {
                throw SmokeFailure("Host Metal renderer was not observed: \(gles)")
            }
            report["gles_renderer"] = gles
            markStartupTiming("renderer")
            await readShaderPropertyBack(client: client)
            try writeReport()
            if let diagnosticAPK {
                // PackageManager enforces the installed system app's signer.
                // This disposable update is explicitly excluded from full
                // image acceptance even when every following probe passes.
                report["diagnostic_quickstep_sha256"] = diagnosticAPKSHA
                report["diagnostic_component_install"] = try await client.install(diagnosticAPK)
                report["diagnostic_quickstep_package"] = try await client.shell(
                    ["dumpsys", "package", "com.android.launcher3"], maxOutputBytes: 262_144
                )
                try writeReport()
            }
            let frameDeadline = ProcessInfo.processInfo.systemUptime + 120
            while bridge.image == nil || !bridge.usesSharedMemory {
                guard runtime.isRunning(session: session), ProcessInfo.processInfo.systemUptime < frameDeadline else { throw SmokeFailure("No live MMAP guest frame.") }
                try await Task.sleep(for: .milliseconds(200))
            }
            markStartupTiming("first_frame")
            await captureStartupLog(client: client)
            var lastFrameSequence = bridge.frameSequence
            if bootOnly {
                report["boot_only_frame_sequence"] = Int(lastFrameSequence)
                try writeReport()
            }

            if !bootOnly {
            // Start from a different real activity. Sending Home while the
            // launcher is already static need not produce a new frame.
            _ = try await client.shell(["am", "start", "-W", "-a", "android.settings.SETTINGS"])
            _ = try await waitForResumedPackage("com.android.settings", client: client)

            // Exercise Home and system surfaces through the same authenticated
            // RuntimeBridge control path used by the macOS player. ADB remains
            // the observation/fencing channel; it is not used as a shortcut
            // for the navigation input acceptance gate.
            guard bridge.systemKey("GoHome") else { throw SmokeFailure("RuntimeBridge rejected the Home control event.") }
            report["home_resumed_activity"] = try await waitForResumedPackage("dev.meomeoplayer.home", client: client)
            lastFrameSequence = try await capture("home", after: lastFrameSequence)
            let quickBaseline = bridge.frameSequence
            _ = try await client.shell(["cmd", "statusbar", "expand-settings"])
            try await Task.sleep(for: .seconds(2))
            let quickState = try await waitForSystemSurface("quick-settings", client: client)
            report["quick_settings_surface"] = quickState
            try writeReport()
            lastFrameSequence = try await capture("quick-settings", after: quickBaseline)

            _ = try await client.shell(["cmd", "statusbar", "collapse"])
            try await Task.sleep(for: .milliseconds(300))
            let notificationBaseline = bridge.frameSequence
            _ = try await client.shell(["cmd", "statusbar", "expand-notifications"])
            let notificationState = try await waitForSystemSurface("notifications", client: client)
            report["notification_surface"] = notificationState
            lastFrameSequence = try await capture("notifications", after: notificationBaseline)

            _ = try await client.shell(["cmd", "statusbar", "collapse"])
            try await Task.sleep(for: .milliseconds(300))
            let browserPackage = "dev.meomeoplayer.browser"
            let browserBaseline = bridge.frameSequence
            _ = try await client.shell([
                "am", "start", "-W", "-a", "android.intent.action.VIEW", "-n", "\(browserPackage)/.MainActivity",
                "-d", "https://example.com",
            ])
            let browserResumed = try await waitForResumedPackage(browserPackage, client: client)
            report["browser_resumed_activity"] = browserResumed
            lastFrameSequence = try await capture("browser", after: browserBaseline)

            let homeAfterBrowser = try await leaveBrowserViaControlBridge(browserPackage, client: client)
            report["browser_back_resumed_activity"] = homeAfterBrowser
            lastFrameSequence = try await capture("browser-back-home", after: lastFrameSequence)

            // Reopen the product browser before opening Recents so the
            // screenshot proves that the app survives a real activity switch.
            let reopenBaseline = bridge.frameSequence
            _ = try await client.shell([
                "am", "start", "-W", "-a", "android.intent.action.VIEW", "-n", "\(browserPackage)/.MainActivity",
                "-d", "https://example.com",
            ])
            _ = try await waitForResumedPackage(browserPackage, client: client)
            lastFrameSequence = try await capture("browser-reopened", after: reopenBaseline)
            let recentsBaseline = bridge.frameSequence
            guard bridge.systemKey("AppSwitch") else { throw SmokeFailure("RuntimeBridge rejected the Recents control event.") }
            report["recents_surface"] = try await waitForRecentsSurface(client: client)
            lastFrameSequence = try await capture("recents", after: recentsBaseline)
            report["navigation_control_bridge"] = ["home": true, "browser_back": true, "app_switch": true]
            guard bridge.systemKey("GoBack") else { throw SmokeFailure("RuntimeBridge rejected the Recents dismissal event.") }
            _ = try await waitForResumedPackage(browserPackage, client: client)
            lastFrameSequence = try await capture("browser-after-recents", after: lastFrameSequence)

            // Rotate the guest and restore the exact settings that were
            // present at boot. The screenshot gate waits for a post-command
            // frame rather than trusting the settings write alone. The
            // display/WMS dump is the semantic rotation oracle; a settings
            // readback by itself is only a request acknowledgement.
            let originalAccelerometer = Int(try await setting("accelerometer_rotation", client: client)) ?? 1
            let originalUserRotation = Int(try await setting("user_rotation", client: client)) ?? 0
            let originalDisplay = try await waitForInitialDisplayRotation(client: client)
            originalDisplayRotation = originalDisplay
            guard let originalImage = bridge.image,
                  originalImage.width > 0,
                  originalImage.height > 0 else {
                throw SmokeFailure("No current guest frame was available before the rotation probe.")
            }
            let originalFrameSize = (width: originalImage.width, height: originalImage.height)
            originalRotation = (originalAccelerometer, originalUserRotation)
            let rotatedTo = (originalDisplay.value + 1) % 4
            let rotated = try await applyRotation(rotatedTo, client: client)
            var rotationReport: [String: Any] = [
                "original_display_rotation": originalDisplay.value,
                "original_display_rotation_source": originalDisplay.source,
                "original_user_rotation": originalUserRotation,
                "changed_user_rotation": rotated.settings,
                "changed_display_rotation": rotated.display,
                "changed_display_rotation_source": rotated.displaySource,
            ]
            // Managed MMAP carries the physical, natural-orientation buffer.
            // The player applies its separately validated WMS presentation
            // transform; rotating Android does not swap this raw buffer's
            // dimensions. Require the actual WMS quarter-turn and a fresh
            // physical buffer, without mislabelling it a host-window capture.
            let changedFrameSize = originalFrameSize
            rotationReport["capture_space"] = "physical-natural-orientation-mmap"
            rotationReport["raw_width"] = originalFrameSize.width
            rotationReport["raw_height"] = originalFrameSize.height
            let changedFrameSequence = try await capture(
                "rotate-\(rotatedTo)",
                after: rotated.baseline,
                expectedSize: changedFrameSize
            )
            rotationReport["changed_frame_sequence"] = Int(changedFrameSequence)

            let restored = try await applyRotation(originalUserRotation, client: client)
            _ = try await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", String(originalAccelerometer)])
            let restoredSetting = Int(try await setting("user_rotation", client: client)) ?? -1
            let restoredAccelerometer = Int(try await setting("accelerometer_rotation", client: client)) ?? -1
            guard restoredSetting == originalUserRotation,
                  restoredAccelerometer == originalAccelerometer else {
                throw SmokeFailure("Guest rotation did not restore the original WMS rotation settings.")
            }
            let restoredDisplay = try await waitForDisplayRotation(originalDisplay.value, client: client)
            rotationReport["restored_user_rotation"] = restoredSetting
            rotationReport["restored_accelerometer_rotation"] = restoredAccelerometer
            rotationReport["restored_display_rotation"] = restoredDisplay.value
            rotationReport["restored_display_rotation_source"] = restoredDisplay.source
            report["rotation"] = rotationReport
            let restoredFrameSequence = try await capture(
                "rotation-restored",
                after: restored.baseline,
                expectedSize: originalFrameSize
            )
            rotationReport["restored_frame_sequence"] = Int(restoredFrameSequence)
            report["rotation"] = rotationReport
            lastFrameSequence = restoredFrameSequence
            originalRotation = nil
            originalDisplayRotation = nil

            // Exercise a modest density change and a user-facing font-scale
            // change, each followed by a fresh frame and an exact restoration.
            let initialDensityOutput = try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
            guard let density = densityState(initialDensityOutput) else { throw SmokeFailure("Could not read the guest density.") }
            originalDensity = density
            let targetDensity = density.effective <= 600
                ? min(640, density.effective + 40)
                : max(72, density.effective - 40)
            guard targetDensity != density.effective else { throw SmokeFailure("Guest density has no safe modest test value.") }
            let densityBaseline = bridge.frameSequence
            _ = try await client.shell(["wm", "density", String(targetDensity)])
            var changedDensity: (effective: Int, override: Int?)?
            let densityDeadline = ProcessInfo.processInfo.systemUptime + 20
            while ProcessInfo.processInfo.systemUptime < densityDeadline {
                changedDensity = densityState(try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024))
                if changedDensity?.effective == targetDensity { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard changedDensity?.effective == targetDensity else { throw SmokeFailure("Guest density did not read back the requested modest value.") }
            lastFrameSequence = try await capture("density-\(targetDensity)", after: densityBaseline)
            let densityRestoreBaseline = bridge.frameSequence
            if density.override != nil {
                _ = try await client.shell(["wm", "density", String(density.effective)])
            } else {
                _ = try await client.shell(["wm", "density", "reset"])
            }
            let densityRestoreDeadline = ProcessInfo.processInfo.systemUptime + 20
            var restoredDensity = densityState(try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024))
            while ProcessInfo.processInfo.systemUptime < densityRestoreDeadline,
                  restoredDensity?.effective != density.effective {
                try await Task.sleep(for: .milliseconds(200))
                restoredDensity = densityState(try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024))
            }
            guard restoredDensity?.effective == density.effective else { throw SmokeFailure("Guest density did not restore.") }
            lastFrameSequence = try await capture("density-restored", after: densityRestoreBaseline)
            let changedDensityValue = changedDensity?.effective ?? -1
            let restoredDensityValue = restoredDensity?.effective ?? -1
            var densityReport: [String: Any] = [
                "original_effective": density.effective,
                "changed_effective": changedDensityValue,
                "restored_effective": restoredDensityValue,
            ]
            if let originalOverride = density.override { densityReport["original_override"] = originalOverride }
            report["density"] = densityReport
            originalDensity = nil

            let fontScaleText = try await setting("font_scale", client: client)
            let fontScale = Double(fontScaleText) ?? DeviceConfiguration.defaultFontScale
            guard DeviceConfiguration.fontScaleRange.contains(fontScale) else { throw SmokeFailure("Guest font scale is outside the supported range.") }
            originalFontScale = fontScale
            let targetFontScale = fontScale <= 1.85 ? min(2.0, fontScale + 0.15) : max(0.85, fontScale - 0.15)
            let fontBaseline = bridge.frameSequence
            let appliedFontScale = try await client.applySystemFontScale(targetFontScale)
            lastFrameSequence = try await capture("font-scale-\(DeviceConfiguration.fontScaleLabel(appliedFontScale))", after: fontBaseline)
            let fontRestoreBaseline = bridge.frameSequence
            let restoredFontScale = try await client.applySystemFontScale(fontScale)
            guard abs(restoredFontScale - fontScale) <= 0.001 else { throw SmokeFailure("Guest font scale did not restore.") }
            lastFrameSequence = try await capture("font-scale-restored", after: fontRestoreBaseline)
            report["font_scale"] = [
                "original": fontScale,
                "changed": appliedFontScale,
                "restored": restoredFontScale,
            ]
            originalFontScale = nil

            // Exercise the accessibility boundary that exposed the original
            // high-DPI layout failures. Each case changes only the requested
            // density/font value, waits for readback and a fresh shared-memory
            // frame, then exercises Home, Quick Settings, and Recents through
            // the real control path before restoring the exact boot state.
            // This is intentionally a bounded matrix, not a claim about every
            // device size or every possible Android scale combination.
            let adaptiveDensityOutput = try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
            guard let adaptiveDensity = densityState(adaptiveDensityOutput) else {
                throw SmokeFailure("Could not read the guest density before adaptive accessibility QA.")
            }
            originalDensity = adaptiveDensity
            let adaptiveFontText = try await setting("font_scale", client: client)
            guard let adaptiveFont = Double(adaptiveFontText),
                  adaptiveFont.isFinite,
                  DeviceConfiguration.fontScaleRange.contains(adaptiveFont) else {
                throw SmokeFailure("Could not read a supported guest font scale before adaptive accessibility QA.")
            }
            originalFontScale = adaptiveFont

            func runAccessibilityCase(
                _ label: String,
                densityTarget: Int?,
                fontTarget: Double?
            ) async throws -> [String: Any] {
                var densityMutationStarted = false
                var fontMutationStarted = false
                var appliedDensity: (effective: Int, override: Int?)?
                var appliedFont: Double?
                var restoredDensity: (effective: Int, override: Int?)?
                var restoredFont: Double?
                var surfaceObservation: [String: Any]?
                var primaryError: Error?
                if densityTarget == nil {
                    restoredDensity = adaptiveDensity
                }
                if fontTarget == nil {
                    restoredFont = adaptiveFont
                }

                do {
                    if let densityTarget {
                        densityMutationStarted = true
                        let applied = try await applyDensity(
                            densityTarget,
                            expected: (effective: densityTarget, override: densityTarget),
                            label: label,
                            client: client
                        )
                        appliedDensity = applied.observed
                        if applied.changed {
                            _ = try await waitForFreshFrame(after: applied.baseline)
                        }
                    }
                    if let fontTarget {
                        fontMutationStarted = true
                        let applied = try await applyFontScaleAndWait(
                            fontTarget,
                            label: label,
                            client: client
                        )
                        appliedFont = applied.observed
                    }
                    let surfaces = try await captureAdaptiveSurfaceSet(label, client: client)
                    lastFrameSequence = surfaces.lastFrame
                    surfaceObservation = surfaces.observation
                } catch {
                    primaryError = error
                }

                var restorationErrors = [String]()
                if fontMutationStarted {
                    do {
                        guard let adaptiveFont = originalFontScale else {
                            throw SmokeFailure("Missing original font scale while restoring \(label).")
                        }
                        let restored = try await applyFontScaleAndWait(
                            adaptiveFont,
                            label: "\(label)-font-restore",
                            client: client
                        )
                        restoredFont = restored.observed
                    } catch {
                        restorationErrors.append("font: \(error.localizedDescription)")
                    }
                }
                if densityMutationStarted {
                    do {
                        guard let adaptiveDensity = originalDensity else {
                            throw SmokeFailure("Missing original density while restoring \(label).")
                        }
                        let restored = try await applyDensity(
                            nil,
                            expected: adaptiveDensity,
                            label: "\(label)-density-restore",
                            client: client
                        )
                        restoredDensity = restored.observed
                        if restored.changed {
                            _ = try await waitForFreshFrame(after: restored.baseline)
                        }
                    } catch {
                        restorationErrors.append("density: \(error.localizedDescription)")
                    }
                }

                if let primaryError {
                    let restoreDescription = restorationErrors.isEmpty
                        ? ""
                        : " Restoration also failed: \(restorationErrors.joined(separator: "; "))"
                    throw SmokeFailure(
                        "Adaptive accessibility case \(label) failed: \(primaryError.localizedDescription).\(restoreDescription)"
                    )
                }
                guard restorationErrors.isEmpty else {
                    throw SmokeFailure(
                        "Adaptive accessibility case \(label) did not restore exactly: \(restorationErrors.joined(separator: "; "))"
                    )
                }
                guard let surfaceObservation else {
                    throw SmokeFailure("Adaptive accessibility case \(label) produced no surface observation.")
                }
                guard let restoredDensity,
                      restoredDensity.effective == adaptiveDensity.effective,
                      restoredDensity.override == adaptiveDensity.override,
                      let restoredFont,
                      abs(restoredFont - adaptiveFont) <= 0.001 else {
                    throw SmokeFailure("Adaptive accessibility case \(label) did not record an exact density/font restoration.")
                }
                var record: [String: Any] = [
                    "label": label,
                    "target_density": densityTarget.map { $0 as Any } ?? NSNull(),
                    "target_font_scale": fontTarget.map { $0 as Any } ?? NSNull(),
                    "original_density": adaptiveDensity.effective,
                    "original_font_scale": adaptiveFont,
                    "restored_density": [
                        "effective": restoredDensity.effective,
                        "override": restoredDensity.override.map { $0 as Any } ?? NSNull(),
                    ],
                    "restored_font_scale": restoredFont,
                    "surface_observation": surfaceObservation,
                ]
                if let appliedDensity {
                    record["applied_density"] = [
                        "effective": appliedDensity.effective,
                        "override": appliedDensity.override.map { $0 as Any } ?? NSNull(),
                    ]
                }
                if let appliedFont {
                    record["applied_font_scale"] = appliedFont
                }
                return record
            }

            let adaptiveCases: [(label: String, density: Int?, font: Double?)] = [
                ("dpi-120", 120, nil),
                // 1600×900 at 320 DPI selects the phone-landscape h400dp
                // resources; this exposed the unresolved V5 RRO reference.
                ("dpi-320", 320, nil),
                ("dpi-640", 640, nil),
                ("font-200-base-density", nil, 2.0),
                ("dpi-640-font-200", 640, 2.0),
            ]
            var adaptiveRecords = [[String: Any]]()
            for testCase in adaptiveCases {
                let record = try await runAccessibilityCase(
                    testCase.label,
                    densityTarget: testCase.density,
                    fontTarget: testCase.font
                )
                adaptiveRecords.append(record)
                report["adaptive_accessibility"] = adaptiveRecords
                try writeReport()
            }
            report["adaptive_accessibility"] = adaptiveRecords
            report["adaptive_accessibility_original_density"] = [
                "effective": adaptiveDensity.effective,
                "override": adaptiveDensity.override.map { $0 as Any } ?? NSNull(),
            ]
            report["adaptive_accessibility_original_font_scale"] = adaptiveFont
            originalDensity = nil
            originalFontScale = nil
            }

            imageDemand.release()
            report["phase"] = "health"
            report["health_seconds_requested"] = healthSeconds
            try writeReport()
            var samples = 0
            for _ in 0..<(healthSeconds / 5) {
                try await assertSession()
                _ = try await client.shell(["dumpsys", "SurfaceFlinger", "--latency"], maxOutputBytes: 16384)
                samples += 1
                try await Task.sleep(for: .seconds(5))
            }
            report["last_frame_sequence"] = Int(lastFrameSequence)
            report["health_samples"] = samples
            report["boot_id"] = bootID
            guard let anrBegin = guestANRBegin else {
                throw SmokeFailure("Guest am_anr gate had no boot snapshot.")
            }
            let anrEnd = try await GuestANRLogGate.capture(client: client)
            let anrEvaluation = GuestANRLogGate.evaluate(begin: anrBegin, end: anrEnd)
            report["guest_anr_gate"] = anrEvaluation.dictionary
            guestANRGateComplete = true
            try writeReport()
            guard anrEvaluation.passed else {
                throw SmokeFailure(anrEvaluation.failureSummary)
            }
            report["status"] = diagnosticMode == "full" ? "passed" : "diagnostic-passed"
            report["full_image_validated"] = diagnosticMode == "full"
            report["phase"] = "complete"
        } catch {
            failure = error
            report["status"] = "failed"
            report["error"] = error.localizedDescription
            // The runtime directory is disposable, but restore any guest
            // setting that was changed before a probe failed so a retained
            // diagnostic session is still left in its original state.
            if let client = clientForCleanup {
                if let rotation = originalRotation {
                    _ = try? await client.shell(["settings", "--user", "0", "put", "system", "user_rotation", String(rotation.user)])
                    _ = try? await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", String(rotation.accelerometer)])
                    if let originalDisplayRotation {
                        _ = try? await waitForDisplayRotation(originalDisplayRotation.value, client: client)
                    }
                }
                // Restore font before density: Android may relayout both
                // values through the same configuration transaction. The
                // helpers verify provider/readback state and wait for a fresh
                // shared-memory frame instead of treating a successful shell
                // exit as sufficient cleanup evidence.
                if let fontScale = originalFontScale {
                    _ = try? await applyFontScaleAndWait(
                        fontScale,
                        label: "failure-font-restore",
                        client: client
                    )
                }
                if let density = originalDensity {
                    if let restored = try? await applyDensity(
                        nil,
                        expected: density,
                        label: "failure-density-restore",
                        client: client
                    ), restored.changed {
                        _ = try? await waitForFreshFrame(after: restored.baseline)
                    }
                }
            }
        }
        if !guestANRGateComplete,
           let anrBegin = guestANRBegin,
           let client = clientForCleanup {
            do {
                let anrEnd = try await GuestANRLogGate.capture(client: client)
                let anrEvaluation = GuestANRLogGate.evaluate(begin: anrBegin, end: anrEnd)
                report["guest_anr_gate"] = anrEvaluation.dictionary
                guestANRGateComplete = true
                if !anrEvaluation.passed, failure == nil {
                    failure = SmokeFailure(anrEvaluation.failureSummary)
                }
            } catch {
                report["guest_anr_gate_error"] = error.localizedDescription
                if failure == nil { failure = error }
            }
            try? writeReport()
        }
        if startupLogData == nil,
           let client = clientForCleanup {
            await captureStartupLog(client: client)
        }
        persistStartupLog()
        try? writeReport()
        if failure != nil {
            // Capture guest ANR traces, bounded logcat, selected activity/window
            // state, and the host emulator-log tail while the owned session is
            // still alive. runtime.reset() below removes the disposable tree.
            report["failure_diagnostics"] = await NativeGuestFailureDiagnostics.capture(
                system: system,
                runtime: runtime,
                session: ownedSession,
                instance: instance,
                runtimeBase: runtimeBase,
                reportURL: reportURL,
                adbRootWasAttempted: adbRootAttempted
            )
            try? writeReport()
        }
        await bridge.stopAndDrain()
        if let session = ownedSession {
            do {
                try await runtime.stop(session: session, sdk: system.sdk)
                report["exit_status"] = runtime.lastProcessExitStatuses[instance.id].map(Int.init) ?? -1
                guard runtime.lastProcessExitStatuses[instance.id] == 0 else { throw SmokeFailure("Owned release guest exited abnormally.") }
                try runtime.reset(instance: instance)
                try FileManager.default.removeItem(at: runtimeBase)
                report["owned_runtime_removed"] = true
            } catch {
                report["cleanup_error"] = error.localizedDescription
                report["status"] = "failed"
                if failure == nil { failure = error }
            }
        } else if !runtime.discoverLingeringSessions().contains(where: { $0.deviceID == instance.id }) {
            do {
                try runtime.reset(instance: instance)
                if FileManager.default.fileExists(atPath: runtimeBase.path) {
                    try FileManager.default.removeItem(at: runtimeBase)
                }
                report["owned_runtime_removed"] = true
            } catch {
                report["cleanup_error"] = error.localizedDescription
                report["status"] = "failed"
                if failure == nil { failure = error }
            }
        }
        try writeReport()
        if let failure { XCTFail("AOSP release smoke failed: \(failure.localizedDescription). Report: \(reportURL.path)") }
    }

    private struct SmokeFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
