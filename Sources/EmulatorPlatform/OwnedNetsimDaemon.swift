import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The one `netsimd` process that belongs to an AndroidRuntime launch.
///
/// `netsimd` is launched by QEMU and can survive QEMU's exit.  A process name
/// is not an ownership boundary, so this type binds the daemon to the exact
/// private namespace, `netsim.ini`, UID, executable path, PID, and process
/// start signature that were observed for the launch.  Every signal and file
/// removal revalidates that complete fence.
public struct OwnedNetsimDaemon: Equatable, Sendable {
    public struct ProcessIdentity: Equatable, Sendable {
        public let pid: Int32
        public let uid: Int32
        public let startSignature: String
        public let executableURL: URL

        public init(pid: Int32, uid: Int32, startSignature: String, executableURL: URL) {
            self.pid = pid
            self.uid = uid
            self.startSignature = startSignature
            self.executableURL = executableURL.standardizedFileURL
        }
    }

    /// Cleanup evidence intentionally contains no daemon exit status.  The
    /// daemon is not a child of the Swift host process, and a status from a
    /// later PID would be misleading. `forced` means this exact PID passed a
    /// second ownership check and received SIGKILL.
    public struct CleanupReport: Equatable, Sendable {
        public let pid: Int32
        public let grpcPort: Int
        public let iniURL: URL
        public let processGone: Bool
        public let iniRemoved: Bool
        public let forced: Bool
        public let signalAttempted: Bool
        public let error: String?

        public init(
            pid: Int32,
            grpcPort: Int,
            iniURL: URL,
            processGone: Bool,
            iniRemoved: Bool,
            forced: Bool,
            signalAttempted: Bool,
            error: String?
        ) {
            self.pid = pid
            self.grpcPort = grpcPort
            self.iniURL = iniURL.standardizedFileURL
            self.processGone = processGone
            self.iniRemoved = iniRemoved
            self.forced = forced
            self.signalAttempted = signalAttempted
            self.error = error
        }

        /// A stable report shape for native lifecycle JSON. It deliberately
        /// omits a daemon exit code because no child wait status exists here.
        public var dictionary: [String: Any] {
            var result: [String: Any] = [
                "pid": Int(pid),
                "grpc_port": grpcPort,
                "ini_path": iniURL.path,
                "process_gone": processGone,
                "ini_removed": iniRemoved,
                "forced": forced,
                "signal_attempted": signalAttempted,
            ]
            if let error {
                result["error"] = error
            }
            return result
        }
    }

    public enum CaptureError: Error, LocalizedError, Sendable, Equatable {
        case invalidNamespace(URL, String)
        case invalidIni(URL, String)
        case invalidProcess(Int32, String)
        case processInspection(String)

        public var errorDescription: String? {
            switch self {
            case .invalidNamespace(let url, let reason):
                return "Refusing netsimd ownership for namespace \(url.path): \(reason)"
            case .invalidIni(let url, let reason):
                return "Refusing netsimd ownership for ini \(url.path): \(reason)"
            case .invalidProcess(let pid, let reason):
                return "Refusing netsimd ownership for pid \(pid): \(reason)"
            case .processInspection(let reason):
                return "Could not verify netsimd process ownership: \(reason)"
            }
        }
    }

    public let namespaceURL: URL
    public let iniURL: URL
    public let pid: Int32
    public let grpcPort: Int
    public let process: ProcessIdentity

    private let iniIdentity: FileIdentity

    private static let processInspectionTimeout: TimeInterval = 3
    private static let processOutputLimit = 64 * 1024

    private struct NetsimIni: Equatable, Sendable {
        let pid: Int32
        let grpcPort: Int
    }

    private struct FileIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    private enum ProcessObservation: Sendable {
        case owned(ProcessIdentity)
        case gone
        case mismatch(String)
    }

    private init(
        namespaceURL: URL,
        iniURL: URL,
        ini: NetsimIni,
        process: ProcessIdentity,
        iniIdentity: FileIdentity
    ) {
        self.namespaceURL = namespaceURL.standardizedFileURL
        self.iniURL = iniURL.standardizedFileURL
        self.pid = ini.pid
        self.grpcPort = ini.grpcPort
        self.process = process
        self.iniIdentity = iniIdentity
    }

    /// Capture the daemon described by one fresh private validation
    /// namespace. A missing `netsim.ini` means that this launch has not
    /// started netsim yet and returns nil. Any present-but-invalid artifact is
    /// an explicit refusal rather than a hint to scan global processes.
    public static func capture(
        namespaceURL: URL,
        expectedExecutableURL: URL?,
        timeout: TimeInterval = 3
    ) async throws -> OwnedNetsimDaemon? {
        let namespace = namespaceURL.standardizedFileURL
        try validateNamespace(namespace)

        let iniURL = namespace.appendingPathComponent("netsim.ini", isDirectory: false)
            .standardizedFileURL
        guard iniURL.deletingLastPathComponent().path == namespace.path else {
            throw CaptureError.invalidIni(iniURL, "the path is outside the private namespace")
        }
        guard pathExists(iniURL) else { return nil }

        let ini = try readIni(at: iniURL, namespace: namespace)
        let identity = try fileIdentity(at: iniURL, namespace: namespace)
        guard let snapshot = try await inspectProcess(pid: ini.pid, timeout: timeout) else {
            throw CaptureError.invalidProcess(ini.pid, "the recorded PID is no longer running")
        }
        guard snapshot.uid == currentUserID else {
            throw CaptureError.invalidProcess(ini.pid, "the recorded process UID does not belong to this user")
        }
        guard snapshot.executableURL.lastPathComponent == "netsimd" else {
            throw CaptureError.invalidProcess(
                ini.pid,
                "the recorded process is \(snapshot.executableURL.path), not netsimd"
            )
        }
        guard isOwnedExecutable(snapshot.executableURL) else {
            throw CaptureError.invalidProcess(
                ini.pid,
                "the netsimd executable is missing, non-executable, or a symbolic link"
            )
        }
        if let expectedExecutableURL {
            let expected = expectedExecutableURL.standardizedFileURL
            guard expected.path == snapshot.executableURL.path else {
                throw CaptureError.invalidProcess(
                    ini.pid,
                    "the executable path does not match the selected Android package"
                )
            }
            guard isOwnedExecutable(expected) else {
                throw CaptureError.invalidProcess(
                    ini.pid,
                    "the selected netsimd executable is missing, non-executable, or a symbolic link"
                )
            }
        }

        return OwnedNetsimDaemon(
            namespaceURL: namespace,
            iniURL: iniURL,
            ini: ini,
            process: snapshot,
            iniIdentity: identity
        )
    }

    /// Send SIGTERM only after revalidating the exact recorded process. If it
    /// remains alive after the bounded grace interval, send SIGKILL only after
    /// another complete ownership check. No process-group or name-based
    /// operation is used.
    public func cleanup(
        terminationGrace: TimeInterval = 2,
        forcedTerminationGrace: TimeInterval = 2
    ) async -> CleanupReport {
        var processGone = false
        var iniRemoved = false
        var forced = false
        var signalAttempted = false
        var error: String?

        let initial = await observeProcess()
        switch initial {
        case .gone:
            processGone = true
        case .mismatch(let reason):
            error = reason
        case .owned:
            if let iniError = currentIniError() {
                error = iniError
            } else {
                let term = sendSignal(SIGTERM)
                switch term {
                case .sent:
                    signalAttempted = true
                case .gone:
                    processGone = true
                case .failed(let reason):
                    error = reason
                }
            }

            if !processGone && error == nil {
                switch await waitForProcessGone(timeout: max(0, terminationGrace)) {
                case .gone:
                    processGone = true
                case .mismatch(let reason):
                    error = reason
                case .owned:
                    // SIGKILL is optional, but when used it has its own
                    // revalidation fence. This is the only path that sets
                    // `forced` to true.
                    if let iniError = currentIniError() {
                        error = iniError
                    } else {
                        switch sendSignal(SIGKILL) {
                        case .sent:
                            signalAttempted = true
                            forced = true
                        case .gone:
                            processGone = true
                        case .failed(let reason):
                            error = reason
                        }
                    }
                    if !processGone && error == nil {
                        switch await waitForProcessGone(timeout: max(0, forcedTerminationGrace)) {
                        case .gone:
                            processGone = true
                        case .mismatch(let reason):
                            error = reason
                        case .owned:
                            error = "owned netsimd PID \(pid) did not exit within the bounded cleanup window"
                        }
                    }
                }
            }
        }

        if processGone {
            do {
                iniRemoved = try removeIniIfStillOwned()
            } catch let cleanupError {
                error = error ?? cleanupError.localizedDescription
            }
        }

        return CleanupReport(
            pid: pid,
            grpcPort: grpcPort,
            iniURL: iniURL,
            processGone: processGone,
            iniRemoved: iniRemoved,
            forced: forced,
            signalAttempted: signalAttempted,
            error: error
        )
    }

    private func currentIniError() -> String? {
        guard Self.pathExists(iniURL) else {
            return "owned netsim.ini disappeared before the exact PID could be signalled"
        }
        do {
            try Self.validateNamespace(namespaceURL)
            let current = try Self.readIni(at: iniURL, namespace: namespaceURL)
            guard current.pid == pid, current.grpcPort == grpcPort else {
                return "netsim.ini PID or gRPC port changed before the exact PID could be signalled"
            }
            guard try Self.fileIdentity(at: iniURL, namespace: namespaceURL) == iniIdentity else {
                return "netsim.ini was replaced before the exact PID could be signalled"
            }
            return nil
        } catch {
            return "netsim.ini ownership revalidation failed: \(error.localizedDescription)"
        }
    }

    private func observeProcess() async -> ProcessObservation {
        do {
            guard let snapshot = try await Self.inspectProcess(
                pid: process.pid,
                timeout: Self.processInspectionTimeout
            ) else {
                return .gone
            }
            guard snapshot == process else {
                return .mismatch("netsimd PID \(pid) changed UID, executable, or start signature; refusing to signal it")
            }
            return .owned(snapshot)
        } catch {
            return .mismatch("netsimd ownership revalidation failed: \(error.localizedDescription)")
        }
    }

    private func waitForProcessGone(timeout: TimeInterval) async -> ProcessObservation {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let observation = await observeProcess()
            switch observation {
            case .gone, .mismatch:
                return observation
            case .owned:
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { return .owned(process) }
                await Self.sleepIgnoringCancellation(
                    nanoseconds: UInt64(max(1, min(remaining, 0.05) * 1_000_000_000))
                )
            }
        }
    }

    private enum SignalResult {
        case sent
        case gone
        case failed(String)
    }

    private func sendSignal(_ signal: Int32) -> SignalResult {
#if canImport(Darwin)
        let result = Darwin.kill(pid, signal)
#else
        let result = kill(pid, signal)
#endif
        guard result == 0 else {
            if errno == ESRCH { return .gone }
            return .failed("could not send signal \(signal) to owned netsimd PID \(pid) (errno \(errno))")
        }
        return .sent
    }

    private func removeIniIfStillOwned() throws -> Bool {
        guard Self.pathExists(iniURL) else { return true }
        try Self.validateNamespace(namespaceURL)
        let current = try Self.readIni(at: iniURL, namespace: namespaceURL)
        guard current.pid == pid, current.grpcPort == grpcPort else {
            throw CaptureError.invalidIni(iniURL, "the PID or gRPC port changed during cleanup")
        }
        guard try Self.fileIdentity(at: iniURL, namespace: namespaceURL) == iniIdentity else {
            throw CaptureError.invalidIni(iniURL, "the file was replaced during cleanup")
        }
        try FileManager.default.removeItem(at: iniURL)
        return !Self.pathExists(iniURL)
    }

    private static func validateNamespace(_ namespace: URL) throws {
        guard itemKind(namespace) == .directory else {
            throw CaptureError.invalidNamespace(namespace, "it is missing, not a directory, or a symbolic link")
        }
        guard namespace.lastPathComponent.hasPrefix("netsim-") else {
            throw CaptureError.invalidNamespace(namespace, "the namespace name is not launch-owned")
        }
        let mode = try fileMode(at: namespace)
        guard mode == 0o700 else {
            throw CaptureError.invalidNamespace(namespace, "directory mode must be 0700")
        }
        guard try fileOwner(at: namespace) == currentUserID else {
            throw CaptureError.invalidNamespace(namespace, "directory owner does not match the current user")
        }
        let namespaceRoot = namespace.deletingLastPathComponent().standardizedFileURL
        guard namespaceRoot.lastPathComponent == "privatevalidationwork",
              itemKind(namespaceRoot) == .directory,
              try fileMode(at: namespaceRoot) == 0o700,
              try fileOwner(at: namespaceRoot) == currentUserID else {
            throw CaptureError.invalidNamespace(namespace, "the privatevalidationwork parent is not an owned 0700 directory")
        }
    }

    private static func readIni(at url: URL, namespace: URL) throws -> NetsimIni {
        guard itemKind(url) == .regular else {
            throw CaptureError.invalidIni(url, "it is missing, not a regular file, or a symbolic link")
        }
        guard url.deletingLastPathComponent().standardizedFileURL.path == namespace.path else {
            throw CaptureError.invalidIni(url, "it is outside the private namespace")
        }
        guard try fileOwner(at: url) == currentUserID else {
            throw CaptureError.invalidIni(url, "file owner does not match the current user")
        }

        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count <= 16 * 1024,
              let text = String(data: data, encoding: .utf8) else {
            throw CaptureError.invalidIni(url, "contents are not a bounded UTF-8 file")
        }

        var values: [String: Int] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard key == "pid" || key == "grpc.port" else { continue }
            guard let integer = Int(value), integer > 0, values[key] == nil else {
                throw CaptureError.invalidIni(url, "duplicate or invalid \(key) value")
            }
            values[key] = integer
        }
        guard let pidValue = values["pid"], pidValue <= Int(Int32.max),
              let grpcPort = values["grpc.port"], grpcPort <= 65_535 else {
            throw CaptureError.invalidIni(url, "required pid and grpc.port values are missing or invalid")
        }
        return NetsimIni(pid: Int32(pidValue), grpcPort: grpcPort)
    }

    private static func inspectProcess(pid: Int32, timeout: TimeInterval) async throws -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["-p", String(pid), "-o", "pid=,uid=,lstart=,stat=,args="],
                timeout: timeout,
                outputLimit: processOutputLimit
            )
        } catch ProcessRunnerError.timedOut {
            throw CaptureError.processInspection("bounded ps inspection timed out")
        } catch {
            throw CaptureError.processInspection("bounded ps inspection failed")
        }
        guard result.status == 0 else { return nil }
        guard !result.stdout.isEmpty,
              result.stderr.isEmpty,
              !result.stdoutTruncated,
              !result.stderrTruncated else {
            throw CaptureError.processInspection("ps output was incomplete")
        }
        let lines = result.stdoutText.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count == 1 else {
            throw CaptureError.processInspection("ps returned an ambiguous process record")
        }
        let fields = lines[0].split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count >= 9,
              let parsedPID = Int32(fields[0]),
              let uid = Int32(fields[1]),
              parsedPID == pid else {
            throw CaptureError.processInspection("ps returned an unreadable process record")
        }
        // A terminated child can remain as a zombie until its parent reaps
        // it. It no longer represents a running daemon, so treat that state
        // as gone and avoid escalating a normal SIGTERM to SIGKILL.
        guard !fields[7].hasPrefix("Z") else { return nil }
        let startSignature = fields[2...6].joined(separator: " ")
        let arguments = fields.dropFirst(8).joined(separator: " ")
        guard let executable = arguments.split(whereSeparator: \.isWhitespace).first,
              !executable.isEmpty else {
            throw CaptureError.processInspection("ps returned no executable path")
        }
        let fallbackURL = URL(fileURLWithPath: String(executable)).standardizedFileURL
        return ProcessIdentity(
            pid: parsedPID,
            uid: uid,
            startSignature: startSignature,
            executableURL: actualExecutableURL(pid: parsedPID, fallback: fallbackURL)
        )
    }

    private static func actualExecutableURL(pid: Int32, fallback: URL) -> URL {
#if canImport(Darwin)
        var buffer = [UInt8](repeating: 0, count: 4 * 1024)
        let length = buffer.withUnsafeMutableBytes { bytes in
            proc_pidpath(pid, bytes.baseAddress, UInt32(bytes.count))
        }
        if length > 0 {
            let data = Data(buffer.prefix(Int(length)))
            if let path = String(data: data, encoding: .utf8), !path.isEmpty {
                return URL(fileURLWithPath: path).standardizedFileURL
            }
        }
#endif
        return fallback
    }

    private static func fileIdentity(at url: URL, namespace: URL) throws -> FileIdentity {
        guard url.deletingLastPathComponent().standardizedFileURL.path == namespace.path else {
            throw CaptureError.invalidIni(url, "file path is outside the private namespace")
        }
        guard itemKind(url) == .regular else {
            throw CaptureError.invalidIni(url, "file was replaced by a non-regular item")
        }
#if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw CaptureError.invalidIni(url, "could not inspect file identity")
        }
        return FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
#else
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return FileIdentity(device: device, inode: inode)
#endif
    }

    private static func isOwnedExecutable(_ url: URL) -> Bool {
        guard itemKind(url) == .regular,
              let owner = try? fileOwner(at: url),
              owner == currentUserID else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    private enum ItemKind: Equatable {
        case directory
        case regular
    }

    private static func itemKind(_ url: URL) -> ItemKind? {
#if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let mode = info.st_mode & S_IFMT
        if mode == S_IFDIR { return .directory }
        if mode == S_IFREG { return .regular }
        return nil
#else
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return nil }
        if type == .typeDirectory { return .directory }
        if type == .typeRegular { return .regular }
        return nil
#endif
    }

    private static func pathExists(_ url: URL) -> Bool {
#if canImport(Darwin)
        var info = stat()
        return lstat(url.path, &info) == 0
#else
        return (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
#endif
    }

    private static func fileMode(at url: URL) throws -> UInt16 {
#if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CaptureError.invalidNamespace(url, "could not inspect directory mode") }
        return UInt16(info.st_mode) & 0o777
#else
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return UInt16((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
#endif
    }

    private static func fileOwner(at url: URL) throws -> Int32 {
#if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CaptureError.invalidIni(url, "could not inspect file owner") }
        return Int32(info.st_uid)
#else
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return Int32((attributes[.ownerAccountID] as? NSNumber)?.intValue ?? -1)
#endif
    }

    private static var currentUserID: Int32 {
#if canImport(Darwin)
        Int32(Darwin.getuid())
#else
        0
#endif
    }

    private static func sleepIgnoringCancellation(nanoseconds: UInt64) async {
        _ = await Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: nanoseconds)
        }.value
    }
}
