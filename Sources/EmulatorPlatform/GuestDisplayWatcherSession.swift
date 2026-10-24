import CryptoKit
import Foundation
import EmulatorCore

/// A bounded lifecycle configuration for the guest display watcher.
///
/// The production values leave enough time for a cold `app_process` start,
/// while keeping a dead helper from holding the display pipeline forever.
public struct GuestDisplayWatcherTiming: Sendable, Equatable {
    public let initialStateTimeout: TimeInterval
    public let heartbeatTimeout: TimeInterval
    public let watchdogPollInterval: TimeInterval
    public let stopGracePeriod: TimeInterval

    public init(
        initialStateTimeout: TimeInterval = 10,
        heartbeatTimeout: TimeInterval = 15,
        watchdogPollInterval: TimeInterval = 0.25,
        stopGracePeriod: TimeInterval = 2
    ) {
        self.initialStateTimeout = initialStateTimeout
        self.heartbeatTimeout = heartbeatTimeout
        self.watchdogPollInterval = watchdogPollInterval
        self.stopGracePeriod = stopGracePeriod
    }

    public static let production = GuestDisplayWatcherTiming()
}

/// Errors that stop a watcher session. A caller should surface these as a
/// failed display observation and leave the existing frame transport alone.
public enum GuestDisplayWatcherSessionError: Error, LocalizedError, Equatable, Sendable {
    case invalidTransport
    case invalidSession
    case invalidBootID
    case sessionChanged
    case helperMissing
    case helperNotRegular
    case helperIsSymlink
    case helperTooLarge(maxBytes: Int)
    case helperReadFailed
    case remoteHashInvalid
    case remoteHashMismatch
    case launchFailed(String)
    case malformedOutput(String)
    case initialStateTimeout
    case heartbeatTimeout
    case processExited(Int32?)

    public var errorDescription: String? {
        switch self {
        case .invalidTransport:
            return "The display watcher has no valid ADB transport."
        case .invalidSession:
            return "The display watcher has no valid runtime session."
        case .invalidBootID:
            return "The display watcher has no valid Android boot identity."
        case .sessionChanged:
            return "The Android session changed while the display watcher was starting."
        case .helperMissing:
            return "The display watcher helper JAR is missing."
        case .helperNotRegular:
            return "The display watcher helper must be a regular file."
        case .helperIsSymlink:
            return "The display watcher helper must not be a symbolic link."
        case let .helperTooLarge(maxBytes):
            return "The display watcher helper exceeds the \(maxBytes)-byte safety limit."
        case .helperReadFailed:
            return "The display watcher helper could not be read safely."
        case .remoteHashInvalid:
            return "The Android display watcher helper returned an invalid remote hash."
        case .remoteHashMismatch:
            return "The Android display watcher helper hash does not match the local helper."
        case let .launchFailed(detail):
            return detail.isEmpty ? "The Android display watcher could not be started." : "The Android display watcher could not be started: \(detail)"
        case let .malformedOutput(detail):
            return detail.isEmpty ? "The Android display watcher returned invalid output." : "The Android display watcher returned invalid output: \(detail)"
        case .initialStateTimeout:
            return "The Android display watcher did not publish an initial display state."
        case .heartbeatTimeout:
            return "The Android display watcher stopped sending heartbeats."
        case let .processExited(status):
            if let status { return "The Android display watcher exited unexpectedly (\(status))." }
            return "The Android display watcher exited unexpectedly."
        }
    }
}

/// The narrow process seam used by the watcher. It deliberately exposes only
/// the owned child's pipes and identity; it cannot terminate arbitrary guest
/// or host processes.
public protocol GuestDisplayWatcherProcess: AnyObject, Sendable {
    var processID: Int32 { get }
    var isRunning: Bool { get }
    var stdout: AsyncStream<Data> { get }
    var stderr: AsyncStream<Data> { get }

    func write(_ data: Data) throws
    func closeInput()
    func terminate()
    func waitForExit(timeout: TimeInterval) async -> Int32?
}

/// Process creation is injectable so lifecycle tests do not need a live ADB
/// endpoint or a guest. Production uses `Process` with an argv array.
public protocol GuestDisplayWatcherProcessLauncher: Sendable {
    func launch(executable: URL, arguments: [String]) throws -> any GuestDisplayWatcherProcess
}

/// A host-owned, session-fenced lifetime for one guest DisplayWatcher.
///
/// The class does not modify AndroidRuntime or the display bridge. It uploads
/// one uniquely named helper, verifies its SHA-256 on both sides, launches one
/// exact `adb` child, and publishes only decoded orientation states. A new
/// session invalidates the old generation, suppressing late pipe callbacks.
@MainActor
public final class GuestDisplayWatcherSession {
    public typealias StateHandler = @MainActor @Sendable (GuestDisplayOrientationState) -> Void
    public typealias FailureHandler = @MainActor @Sendable (GuestDisplayWatcherSessionError) -> Void

    private static let maxHelperBytes = 1 * 1_048_576
    private static let maxStandardErrorBytes = 64 * 1_024

    private let processLauncher: any GuestDisplayWatcherProcessLauncher
    private let timing: GuestDisplayWatcherTiming

    private var process: (any GuestDisplayWatcherProcess)?
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var generation = UUID()
    private var decoder = GuestDisplayOrientationDecoder()
    private var lineBuffer = Data()
    private var remoteJarPath: String?
    private var adbClient: ADBClient?
    private var expectedBootID: String?
    private var sessionFence: (@Sendable () async -> Bool)?
    private var initialStateWaiter: CheckedContinuation<GuestDisplayOrientationState, Error>?
    private var stateHandler: StateHandler?
    private var failureHandler: FailureHandler?
    private var hasReceivedState = false
    private var lastHeartbeatUptime: TimeInterval?
    private var startedUptime: TimeInterval?
    private var failureDelivered = false
    private var standardError = Data()
    private var lifecycleSequence: UInt64 = 0

    public private(set) var state: GuestDisplayOrientationState?

    public init(
        processLauncher: any GuestDisplayWatcherProcessLauncher = FoundationGuestDisplayWatcherProcessLauncher(),
        timing: GuestDisplayWatcherTiming = .production
    ) {
        self.processLauncher = processLauncher
        self.timing = timing
    }

    deinit {
        stdoutTask?.cancel()
        stderrTask?.cancel()
        watchdogTask?.cancel()
        process?.closeInput()
        if let process, process.isRunning {
            process.terminate()
        }
    }

    /// Starts one watcher for the supplied runtime session. Validation errors
    /// are thrown before a child is published; failures after launch are sent
    /// through `onFailure` and stop the owned child.
    public func start(
        adbURL: URL,
        serial: String,
        serverPort: Int,
        client: ADBClient,
        helperJarURL: URL,
        session: RuntimeSession,
        expectedBootID: String,
        sessionIsCurrent: @escaping @Sendable () async -> Bool,
        onState: @escaping StateHandler,
        onFailure: @escaping FailureHandler
    ) async throws -> GuestDisplayOrientationState {
        await stop()
        let operationGeneration = UUID()
        generation = operationGeneration
        try await validateTransport(
            adbURL: adbURL,
            serial: serial,
            serverPort: serverPort,
            client: client,
            session: session
        )
        guard expectedBootID.isEmpty == false else { throw GuestDisplayWatcherSessionError.invalidBootID }

        let localHash = try Self.sha256OfHelper(at: helperJarURL)
        let remotePath = Self.remotePath(for: session.epoch)
        var uploaded = false

        do {
            try await validateFence(
                client: client,
                expectedBootID: expectedBootID,
                sessionIsCurrent: sessionIsCurrent
            )
            try requireCurrentGeneration(operationGeneration)

            uploaded = true
            _ = try await client.push(local: helperJarURL, to: remotePath)
            let remoteHash = try await readRemoteHash(client: client, remotePath: remotePath)
            guard remoteHash == localHash else {
                throw GuestDisplayWatcherSessionError.remoteHashMismatch
            }
            try requireCurrentGeneration(operationGeneration)

            try await validateFence(
                client: client,
                expectedBootID: expectedBootID,
                sessionIsCurrent: sessionIsCurrent
            )
            try requireCurrentGeneration(operationGeneration)

            let arguments = Self.adbArguments(
                serial: serial,
                serverPort: serverPort,
                remotePath: remotePath
            )
            let launched: any GuestDisplayWatcherProcess
            do {
                launched = try processLauncher.launch(executable: adbURL, arguments: arguments)
            } catch {
                throw GuestDisplayWatcherSessionError.launchFailed(String(describing: error))
            }
            try requireCurrentGeneration(operationGeneration)

            process = launched
            remoteJarPath = remotePath
            adbClient = client
            self.expectedBootID = expectedBootID
            self.sessionFence = sessionIsCurrent
            stateHandler = onState
            failureHandler = onFailure
            decoder = GuestDisplayOrientationDecoder()
            lineBuffer.removeAll(keepingCapacity: true)
            standardError.removeAll(keepingCapacity: true)
            state = nil
            hasReceivedState = false
            lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
            startedUptime = lastHeartbeatUptime
            failureDelivered = false
            let watcherGeneration = operationGeneration

            do {
                try await validateFence(
                    client: client,
                    expectedBootID: expectedBootID,
                    sessionIsCurrent: sessionIsCurrent
                )
                try requireCurrentGeneration(operationGeneration)
            } catch {
                await terminateExactProcess(launched)
                if generation == operationGeneration {
                    process = nil
                    remoteJarPath = nil
                    adbClient = nil
                    self.expectedBootID = nil
                    self.sessionFence = nil
                }
                throw error
            }

            let initialState = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    initialStateWaiter = continuation
                    installReaders(for: launched, generation: watcherGeneration)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    await self?.stop()
                }
            }
            return initialState
        } catch {
            if generation == operationGeneration, let ownedProcess = process {
                await terminateExactProcess(ownedProcess)
                process = nil
                remoteJarPath = nil
                adbClient = nil
                self.expectedBootID = nil
                self.sessionFence = nil
            }
            if uploaded {
                await cleanupRemoteJarIfSafe(
                    client: client,
                    remotePath: remotePath,
                    expectedBootID: expectedBootID,
                    sessionIsCurrent: sessionIsCurrent
                )
            }
            throw error
        }
    }

    /// Stops only the exact host child owned by this session. The guest JAR is
    /// removed only after the caller's instance/boot fence still matches.
    public func stop() async {
        await stop(cancelReadiness: true)
    }

    private func stop(cancelReadiness: Bool) async {
        lifecycleSequence &+= 1
        if cancelReadiness, let waiter = initialStateWaiter {
            initialStateWaiter = nil
            waiter.resume(throwing: GuestDisplayWatcherSessionError.sessionChanged)
        }
        generation = UUID()
        stdoutTask?.cancel()
        stderrTask?.cancel()
        watchdogTask?.cancel()
        stdoutTask = nil
        stderrTask = nil
        watchdogTask = nil

        let ownedProcess = process
        let ownedJar = remoteJarPath
        let client = adbClient
        let bootID = expectedBootID
        let fence = sessionFence

        process = nil
        remoteJarPath = nil
        adbClient = nil
        expectedBootID = nil
        sessionFence = nil
        stateHandler = nil
        failureHandler = nil
        state = nil
        hasReceivedState = false
        lastHeartbeatUptime = nil
        startedUptime = nil
        standardError.removeAll(keepingCapacity: true)

        if let ownedProcess {
            await terminateExactProcess(ownedProcess)
        }
        if let ownedJar, let client, let bootID, let fence {
            await cleanupRemoteJarIfSafe(
                client: client,
                remotePath: ownedJar,
                expectedBootID: bootID,
                sessionIsCurrent: fence
            )
        }
    }

    private func installReaders(
        for process: any GuestDisplayWatcherProcess,
        generation: UUID
    ) {
        let stdout = process.stdout
        stdoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await chunk in stdout {
                guard self.generation == generation else { return }
                await self.consumeStdout(chunk, generation: generation)
            }
            guard self.generation == generation else { return }
            await self.fail(.processExited(process.isRunning ? nil : 0), generation: generation)
        }

        let stderr = process.stderr
        stderrTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await chunk in stderr {
                guard self.generation == generation else { return }
                self.appendStandardError(chunk)
            }
        }

        watchdogTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.watchdog(generation: generation)
        }
    }

    private func consumeStdout(_ chunk: Data, generation: UUID) async {
        lineBuffer.append(chunk)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let lineData = lineBuffer.prefix(upTo: newline)
            lineBuffer.removeSubrange(...newline)
            guard lineData.count <= GuestDisplayOrientationDecoder.maxLineBytes else {
                await fail(.malformedOutput("line exceeds \(GuestDisplayOrientationDecoder.maxLineBytes) bytes"), generation: generation)
                return
            }
            let line = String(decoding: lineData, as: UTF8.self)
            do {
                let event = try decoder.decode(line: line)
                switch event {
                case .state(let value):
                    hasReceivedState = true
                    state = value
                    stateHandler?(value)
                    if let waiter = initialStateWaiter {
                        initialStateWaiter = nil
                        waiter.resume(returning: value)
                    }
                case .heartbeat:
                    lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
                }
            } catch {
                await fail(.malformedOutput(error.localizedDescription), generation: generation)
                return
            }
        }

        if lineBuffer.count > GuestDisplayOrientationDecoder.maxLineBytes {
            await fail(.malformedOutput("line exceeds \(GuestDisplayOrientationDecoder.maxLineBytes) bytes"), generation: generation)
        }
    }

    private func watchdog(generation: UUID) async {
        let poll = max(0.01, timing.watchdogPollInterval)
        while !Task.isCancelled, self.generation == generation {
            let now = ProcessInfo.processInfo.systemUptime
            if !hasReceivedState,
               let startedUptime,
               now - startedUptime >= timing.initialStateTimeout {
                await fail(.initialStateTimeout, generation: generation)
                return
            }
            if let lastHeartbeatUptime,
               now - lastHeartbeatUptime >= timing.heartbeatTimeout {
                await fail(.heartbeatTimeout, generation: generation)
                return
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    private func fail(_ error: GuestDisplayWatcherSessionError, generation: UUID) async {
        guard self.generation == generation, !failureDelivered else { return }
        failureDelivered = true
        let callback = failureHandler
        let sequenceBeforeStop = lifecycleSequence
        await stop(cancelReadiness: false)
        guard lifecycleSequence == sequenceBeforeStop + 1 else { return }
        if let waiter = initialStateWaiter {
            initialStateWaiter = nil
            waiter.resume(throwing: error)
        }
        callback?(error)
    }

    private func appendStandardError(_ data: Data) {
        guard !data.isEmpty else { return }
        standardError.append(data)
        if standardError.count > Self.maxStandardErrorBytes {
            standardError.removeFirst(standardError.count - Self.maxStandardErrorBytes)
        }
    }

    private func terminateExactProcess(_ process: any GuestDisplayWatcherProcess) async {
        guard process.isRunning else { return }
        do { try process.write(Data("{\"event\":\"stop\"}\n".utf8)) } catch { }
        process.closeInput()
        _ = await process.waitForExit(timeout: timing.stopGracePeriod)
        if process.isRunning {
            process.terminate()
            _ = await process.waitForExit(timeout: timing.stopGracePeriod)
        }
    }

    private func validateTransport(
        adbURL: URL,
        serial: String,
        serverPort: Int,
        client: ADBClient,
        session: RuntimeSession
    ) async throws {
        guard !adbURL.path.isEmpty, !serial.isEmpty,
              (1...65_535).contains(serverPort),
              serial == session.adbSerial,
              serverPort == session.adbServerPort,
              serial == serial.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw GuestDisplayWatcherSessionError.invalidTransport
        }
        guard client.adb.standardizedFileURL == adbURL.standardizedFileURL,
              client.serial == serial,
              client.serverPort == serverPort else {
            throw GuestDisplayWatcherSessionError.invalidTransport
        }
        let zeroUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        guard session.deviceID != zeroUUID, session.epoch != zeroUUID, session.processID > 0 else {
            throw GuestDisplayWatcherSessionError.invalidSession
        }
    }

    private func requireCurrentGeneration(_ expected: UUID) throws {
        guard generation == expected else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
    }

    private func validateFence(
        client: ADBClient,
        expectedBootID: String,
        sessionIsCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        guard await sessionIsCurrent() else { throw GuestDisplayWatcherSessionError.sessionChanged }
        let bootID = try await client.bootID()
        guard bootID == expectedBootID else { throw GuestDisplayWatcherSessionError.sessionChanged }
        guard await sessionIsCurrent() else { throw GuestDisplayWatcherSessionError.sessionChanged }
    }

    private func readRemoteHash(client: ADBClient, remotePath: String) async throws -> String {
        let output = try await client.shell(["sha256sum", remotePath], maxOutputBytes: 4 * 1_024)
        guard let token = output.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).first,
              token.count == 64,
              token.allSatisfy({ $0.isHexDigit }) else {
            throw GuestDisplayWatcherSessionError.remoteHashInvalid
        }
        return token.lowercased()
    }

    private func cleanupRemoteJarIfSafe(
        client: ADBClient,
        remotePath: String,
        expectedBootID: String,
        sessionIsCurrent: @escaping @Sendable () async -> Bool
    ) async {
        guard await sessionIsCurrent(),
              (try? await client.bootID()) == expectedBootID,
              await sessionIsCurrent() else { return }
        _ = try? await client.shell(["rm", "-f", remotePath], maxOutputBytes: 4 * 1_024)
    }

    private static func remotePath(for epoch: UUID) -> String {
        "/data/local/tmp/meomeoplayer-display-watcher-\(epoch.uuidString.lowercased()).jar"
    }

    private static func adbArguments(serial: String, serverPort: Int, remotePath: String) -> [String] {
        var arguments: [String] = []
        arguments += ["-H", "127.0.0.1", "-P", String(serverPort)]
        arguments += ["-s", serial, "shell", "CLASSPATH=\(remotePath)", "app_process", "/", "dev.meomeoplayer.displaywatcher.Main", "heartbeat_ms=5000"]
        return arguments
    }

    private static func sha256OfHelper(at url: URL) throws -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { throw GuestDisplayWatcherSessionError.helperMissing }
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        } catch {
            throw GuestDisplayWatcherSessionError.helperReadFailed
        }
        if values.isSymbolicLink == true { throw GuestDisplayWatcherSessionError.helperIsSymlink }
        guard values.isRegularFile == true else { throw GuestDisplayWatcherSessionError.helperNotRegular }
        guard let size = values.fileSize else { throw GuestDisplayWatcherSessionError.helperReadFailed }
        guard size <= maxHelperBytes else { throw GuestDisplayWatcherSessionError.helperTooLarge(maxBytes: maxHelperBytes) }

        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var digest = SHA256()
            while true {
                let chunk = try handle.read(upToCount: 64 * 1_024) ?? Data()
                if chunk.isEmpty { break }
                digest.update(data: chunk)
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            throw GuestDisplayWatcherSessionError.helperReadFailed
        }
    }
}

/// Foundation process adapter used outside tests. The stdout/stderr readers
/// are bounded by their AsyncStream buffers, while the session bounds each
/// NDJSON line and retains only a small stderr tail.
public final class FoundationGuestDisplayWatcherProcessLauncher: GuestDisplayWatcherProcessLauncher, @unchecked Sendable {
    public init() {}

    public func launch(executable: URL, arguments: [String]) throws -> any GuestDisplayWatcherProcess {
        try FoundationGuestDisplayWatcherProcess(executable: executable, arguments: arguments)
    }
}

private final class FoundationGuestDisplayWatcherProcess: GuestDisplayWatcherProcess, @unchecked Sendable {
    private let process: Process
    private let input: Pipe
    private let inputLock = NSLock()
    private var inputClosed = false
    private let stdoutContinuation: AsyncStream<Data>.Continuation
    private let stderrContinuation: AsyncStream<Data>.Continuation

    let stdout: AsyncStream<Data>
    let stderr: AsyncStream<Data>

    var processID: Int32 { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    init(executable: URL, arguments: [String]) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let input = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        self.process = process
        self.input = input
        let stdoutPair = Self.makeStream()
        let stderrPair = Self.makeStream()
        self.stdout = stdoutPair.stream
        self.stdoutContinuation = stdoutPair.continuation
        self.stderr = stderrPair.stream
        self.stderrContinuation = stderrPair.continuation

        process.standardInput = input
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [weak self] _ in
            self?.stdoutContinuation.finish()
            self?.stderrContinuation.finish()
        }
        do {
            try process.run()
        } catch {
            stdoutContinuation.finish()
            stderrContinuation.finish()
            throw error
        }
        Self.readPipe(stdoutPipe.fileHandleForReading, into: stdoutContinuation)
        Self.readPipe(stderrPipe.fileHandleForReading, into: stderrContinuation)
    }

    func write(_ data: Data) throws {
        inputLock.lock()
        defer { inputLock.unlock() }
        guard !inputClosed else { return }
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func closeInput() {
        inputLock.lock()
        guard !inputClosed else {
            inputLock.unlock()
            return
        }
        inputClosed = true
        inputLock.unlock()
        try? input.fileHandleForWriting.close()
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    func waitForExit(timeout: TimeInterval) async -> Int32? {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return process.terminationStatus
    }

    private static func makeStream() -> (stream: AsyncStream<Data>, continuation: AsyncStream<Data>.Continuation) {
        var continuation: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(64)) { value in
            continuation = value
        }
        return (stream, continuation)
    }

    private static func readPipe(
        _ handle: FileHandle,
        into continuation: AsyncStream<Data>.Continuation
    ) {
        Task.detached(priority: .utility) {
            while true {
                guard let data = try? handle.read(upToCount: 64 * 1_024), !data.isEmpty else { break }
                switch continuation.yield(data) {
                case .enqueued:
                    continue
                case .dropped, .terminated:
                    // A dropped chunk can split an NDJSON line and must never
                    // be silently ignored. Closing the stream makes the
                    // session fail closed instead of decoding a partial event.
                    continuation.finish()
                    return
                @unknown default:
                    continuation.finish()
                    return
                }
            }
            continuation.finish()
        }
    }
}
