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
    case teardownFailed(processID: Int32)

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
        case let .teardownFailed(processID):
            return "The Android display watcher could not be reaped (process \(processID) is still running)."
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
    /// A start request is allocated before its first suspension. This keeps
    /// an older start from resuming after a newer start has superseded it.
    private var activeStartRequest: UUID?
    /// A child that ignored both bounded shutdown waits remains retained. A
    /// later stop may retry the exact handle; a new watcher is refused while
    /// ownership is unresolved.
    private var unreapedProcess: (any GuestDisplayWatcherProcess)?
    private var unreapedRemoteJarPath: String?
    private var unreapedADBClient: ADBClient?
    private var unreapedExpectedBootID: String?
    private var unreapedSessionFence: (@Sendable () async -> Bool)?
    private var teardownInProgress = false
    private var teardownWaiters: [CheckedContinuation<Void, Never>] = []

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
        unreapedProcess?.closeInput()
        if let process = unreapedProcess, process.isRunning {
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
        let startRequest = UUID()
        activeStartRequest = startRequest
        _ = await stop(cancelReadiness: true, invalidateStartRequest: false)
        try requireCurrentStartRequest(startRequest)
        guard unreapedProcess == nil else {
            activeStartRequest = nil
            throw GuestDisplayWatcherSessionError.teardownFailed(
                processID: unreapedProcess?.processID ?? -1
            )
        }
        let operationGeneration = UUID()
        generation = operationGeneration
        try await validateTransport(
            adbURL: adbURL,
            serial: serial,
            serverPort: serverPort,
            client: client,
            session: session
        )
        try requireCurrentStartRequest(startRequest)
        guard expectedBootID.isEmpty == false else { throw GuestDisplayWatcherSessionError.invalidBootID }

        let localHash = try Self.sha256OfHelper(at: helperJarURL)
        let remotePath = Self.remotePath(for: session.epoch, startNonce: UUID())
        var uploaded = false

        do {
            try await validateFence(
                client: client,
                expectedBootID: expectedBootID,
                sessionIsCurrent: sessionIsCurrent
            )
            try requireCurrentStartRequest(startRequest)
            try requireCurrentGeneration(operationGeneration)

            uploaded = true
            _ = try await client.push(local: helperJarURL, to: remotePath)
            try requireCurrentStartRequest(startRequest)
            let remoteHash = try await readRemoteHash(client: client, remotePath: remotePath)
            try requireCurrentStartRequest(startRequest)
            guard remoteHash == localHash else {
                throw GuestDisplayWatcherSessionError.remoteHashMismatch
            }
            try requireCurrentGeneration(operationGeneration)

            try await validateFence(
                client: client,
                expectedBootID: expectedBootID,
                sessionIsCurrent: sessionIsCurrent
            )
            try requireCurrentStartRequest(startRequest)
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
            try requireCurrentStartRequest(startRequest)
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
                try requireCurrentStartRequest(startRequest)
                try requireCurrentGeneration(operationGeneration)
            } catch {
                let terminated = await terminateExactProcess(launched)
                if terminated, generation == operationGeneration {
                    process = nil
                    remoteJarPath = nil
                    adbClient = nil
                    self.expectedBootID = nil
                    self.sessionFence = nil
                } else if !terminated {
                    retainUnreapedProcess(
                        launched,
                        remoteJarPath: remoteJarPath,
                        client: client,
                        expectedBootID: expectedBootID,
                        sessionFence: sessionIsCurrent
                    )
                }
                if !terminated {
                    throw GuestDisplayWatcherSessionError.teardownFailed(processID: launched.processID)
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
                    guard let self,
                          self.activeStartRequest == startRequest,
                          self.generation == operationGeneration else { return }
                    self.activeStartRequest = nil
                    await self.stop(cancelReadiness: true, invalidateStartRequest: false)
                }
            }
            try requireCurrentStartRequest(startRequest)
            return initialState
        } catch {
            let isCurrentRequest = activeStartRequest == startRequest
            if generation == operationGeneration, let ownedProcess = process {
                let terminated = await terminateExactProcess(ownedProcess)
                if terminated {
                    process = nil
                    remoteJarPath = nil
                    adbClient = nil
                    self.expectedBootID = nil
                    self.sessionFence = nil
                } else {
                    retainUnreapedProcess(
                        ownedProcess,
                        remoteJarPath: remoteJarPath,
                        client: adbClient,
                        expectedBootID: self.expectedBootID,
                        sessionFence: self.sessionFence
                    )
                }
            }
            if uploaded, unreapedProcess == nil {
                await cleanupRemoteJarIfSafe(
                    client: client,
                    remotePath: remotePath,
                    expectedBootID: expectedBootID,
                    sessionIsCurrent: sessionIsCurrent
                )
            }
            if isCurrentRequest { activeStartRequest = nil }
            if unreapedProcess != nil {
                throw GuestDisplayWatcherSessionError.teardownFailed(
                    processID: unreapedProcess?.processID ?? -1
                )
            }
            throw error
        }
    }

    /// Stops only the exact host child owned by this session. The guest JAR is
    /// removed only after the caller's instance/boot fence still matches.
    public func stop() async {
        activeStartRequest = nil
        let callback = failureHandler
        let processID = process?.processID ?? unreapedProcess?.processID
        let terminated = await stop(cancelReadiness: true, invalidateStartRequest: false)
        if !terminated, let processID {
            callback?(.teardownFailed(processID: processID))
        }
    }

    @discardableResult
    private func stop(cancelReadiness: Bool, invalidateStartRequest: Bool) async -> Bool {
        if invalidateStartRequest { activeStartRequest = nil }
        await waitForTeardownIfNeeded()
        teardownInProgress = true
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

        let ownedProcess = process ?? unreapedProcess
        let ownedJar = remoteJarPath ?? unreapedRemoteJarPath
        let client = adbClient ?? unreapedADBClient
        let bootID = expectedBootID ?? unreapedExpectedBootID
        let fence = sessionFence ?? unreapedSessionFence

        self.process = nil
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

        var terminated = true
        if let ownedProcess {
            terminated = await terminateExactProcess(ownedProcess)
            if terminated {
                clearUnreapedProcess()
            } else {
                retainUnreapedProcess(
                    ownedProcess,
                    remoteJarPath: ownedJar,
                    client: client,
                    expectedBootID: bootID,
                    sessionFence: fence
                )
            }
        }
        if terminated, let ownedJar, let client, let bootID, let fence {
            await cleanupRemoteJarIfSafe(
                client: client,
                remotePath: ownedJar,
                expectedBootID: bootID,
                sessionIsCurrent: fence
            )
        }
        finishTeardown()
        return terminated
    }

    private func waitForTeardownIfNeeded() async {
        guard teardownInProgress else { return }
        await withCheckedContinuation { continuation in
            teardownWaiters.append(continuation)
        }
    }

    private func finishTeardown() {
        teardownInProgress = false
        let waiters = teardownWaiters
        teardownWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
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
        let processID = process?.processID ?? unreapedProcess?.processID
        let terminated = await stop(cancelReadiness: false, invalidateStartRequest: false)
        guard lifecycleSequence == sequenceBeforeStop + 1 else { return }
        let deliveredError: GuestDisplayWatcherSessionError
        if terminated {
            deliveredError = error
        } else if let processID {
            deliveredError = .teardownFailed(processID: processID)
        } else {
            deliveredError = error
        }
        if let waiter = initialStateWaiter {
            initialStateWaiter = nil
            waiter.resume(throwing: deliveredError)
        }
        callback?(deliveredError)
    }

    private func appendStandardError(_ data: Data) {
        guard !data.isEmpty else { return }
        standardError.append(data)
        if standardError.count > Self.maxStandardErrorBytes {
            standardError.removeFirst(standardError.count - Self.maxStandardErrorBytes)
        }
    }

    private func terminateExactProcess(_ process: any GuestDisplayWatcherProcess) async -> Bool {
        guard process.isRunning else { return true }
        do { try process.write(Data("stop\n".utf8)) } catch { }
        process.closeInput()
        _ = await waitForExitIgnoringCancellation(process, timeout: timing.stopGracePeriod)
        if process.isRunning {
            process.terminate()
            _ = await waitForExitIgnoringCancellation(process, timeout: timing.stopGracePeriod)
        }
        return !process.isRunning
    }

    private func waitForExitIgnoringCancellation(
        _ process: any GuestDisplayWatcherProcess,
        timeout: TimeInterval
    ) async -> Int32? {
        await Task.detached(priority: .utility) {
            await process.waitForExit(timeout: timeout)
        }.value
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

    private func requireCurrentStartRequest(_ expected: UUID) throws {
        guard activeStartRequest == expected else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
    }

    private func retainUnreapedProcess(
        _ process: any GuestDisplayWatcherProcess,
        remoteJarPath: String?,
        client: ADBClient?,
        expectedBootID: String?,
        sessionFence: (@Sendable () async -> Bool)?
    ) {
        // The retained handle becomes the sole owner. This also prevents a
        // later stop or deinit from attempting to signal the same child twice
        // when a launch-validation failure is being unwound.
        self.process = nil
        self.remoteJarPath = nil
        adbClient = nil
        self.expectedBootID = nil
        self.sessionFence = nil
        unreapedProcess = process
        unreapedRemoteJarPath = remoteJarPath
        unreapedADBClient = client
        unreapedExpectedBootID = expectedBootID
        unreapedSessionFence = sessionFence
    }

    private func clearUnreapedProcess() {
        unreapedProcess = nil
        unreapedRemoteJarPath = nil
        unreapedADBClient = nil
        unreapedExpectedBootID = nil
        unreapedSessionFence = nil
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

    private static func remotePath(for epoch: UUID, startNonce: UUID) -> String {
        "/data/local/tmp/meomeoplayer-display-watcher-\(epoch.uuidString.lowercased())-\(startNonce.uuidString.lowercased()).jar"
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
            await Self.sleepIgnoringCancellation(nanoseconds: 20_000_000)
        }
        return process.terminationStatus
    }

    private static func sleepIgnoringCancellation(nanoseconds: UInt64) async {
        _ = await Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: nanoseconds)
        }.value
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
        // `FileHandle.read(upToCount:)` is allowed to wait for the requested
        // amount of data.  On a long-lived adb shell pipe that means a small
        // flushed NDJSON record can remain invisible until the helper exits,
        // which defeats the initial-state and heartbeat deadlines.  The
        // readability handler wakes for the bytes that are actually available
        // and `availableData` returns immediately for that readable portion.
        handle.readabilityHandler = { readableHandle in
            let data = readableHandle.availableData
            guard !data.isEmpty else {
                readableHandle.readabilityHandler = nil
                continuation.finish()
                return
            }

            switch continuation.yield(data) {
            case .enqueued:
                break
            case .dropped, .terminated:
                // A dropped chunk can split an NDJSON line and must never be
                // silently ignored. Closing the stream makes the session
                // fail closed instead of decoding a partial event.
                readableHandle.readabilityHandler = nil
                continuation.finish()
            @unknown default:
                readableHandle.readabilityHandler = nil
                continuation.finish()
            }
        }
    }
}
