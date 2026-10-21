import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The result of one direct child-process invocation.
public struct ProcessResult: Sendable, Equatable {
    public let stdout: Data
    public let stderr: Data
    public let status: Int32
    /// Whether the corresponding stream exceeded the capture limit. A
    /// truncated stream is unsuitable for complete identity or ownership
    /// decisions; callers that need a complete record must fail closed.
    public let stdoutTruncated: Bool
    public let stderrTruncated: Bool

    public init(
        stdout: Data = Data(),
        stderr: Data = Data(),
        status: Int32,
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false
    ) {
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
    }

    public var stdoutText: String {
        String(decoding: stdout, as: UTF8.self)
    }

    public var stderrText: String {
        String(decoding: stderr, as: UTF8.self)
    }

    /// A convenient text view for callers that only need the process output.
    /// Standard output is preferred; stderr is returned when stdout is empty.
    public var text: String {
        stdout.isEmpty ? stderrText : stdoutText
    }

    public var succeeded: Bool { status == 0 }
}

public enum ProcessRunnerError: LocalizedError, Sendable, Equatable {
    case invalidExecutable(URL)
    case invalidTimeout(TimeInterval)
    case launchFailed(String)
    case timedOut(executable: URL, timeout: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .invalidExecutable(let url):
            return "Executable is not present or is not executable: \(url.path)"
        case .invalidTimeout(let timeout):
            return "Process timeout must be greater than zero (got \(timeout))."
        case .launchFailed(let message):
            return "Could not launch process: \(message)"
        case .timedOut(let executable, let timeout):
            return "Process timed out after \(timeout)s: \(executable.path)"
        }
    }
}

/// A running process whose pipes are drained even when the process is
/// terminated.  It is intentionally a small internal primitive used by the
/// runtime as well as by `ProcessRunner.run`.
public final class RunningProcess: @unchecked Sendable {
    private let process: Process
    private let stdoutFile: FileHandle
    private let stderrFile: FileHandle
    private let stdoutReader: Task<Data, Never>
    private let stderrReader: Task<Data, Never>
    private let stdoutCapture: BoundedPipeCapture
    private let stderrCapture: BoundedPipeCapture
    private let lock = NSLock()
    private var exitStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    public var processID: Int32 { process.processIdentifier }
    public var isRunning: Bool { process.isRunning }

    init(process: Process, stdout: Pipe, stderr: Pipe, outputLimit: Int) {
        self.process = process
        self.stdoutFile = stdout.fileHandleForReading
        self.stderrFile = stderr.fileHandleForReading
        let stdoutCapture = BoundedPipeCapture(file: stdout.fileHandleForReading, limit: outputLimit)
        let stderrCapture = BoundedPipeCapture(file: stderr.fileHandleForReading, limit: outputLimit)
        self.stdoutCapture = stdoutCapture; self.stderrCapture = stderrCapture
        self.stdoutReader = Task.detached(priority: .utility) {
            stdoutCapture.read()
        }
        self.stderrReader = Task.detached(priority: .utility) {
            stderrCapture.read()
        }
    }

    func start() throws {
        process.terminationHandler = { [weak self] process in
            self?.didTerminate(status: process.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            stdoutCapture.finish(); stderrCapture.finish()
            stdoutReader.cancel()
            stderrReader.cancel()
            try? stdoutFile.close()
            try? stderrFile.close()
            throw error
        }
    }

    /// Wait for process termination and for both output pipes to reach EOF.
    public func result() async -> ProcessResult {
        let status = await waitForExit()
        let stdout = await stdoutReader.value
        let stderr = await stderrReader.value
        return ProcessResult(
            stdout: stdout,
            stderr: stderr,
            status: status,
            stdoutTruncated: stdoutCapture.isTruncated,
            stderrTruncated: stderrCapture.isTruncated
        )
    }

    /// Return the output captured so far without waiting for the process to
    /// exit.  The returned data is bounded by the `outputLimit` supplied to
    /// `ProcessRunner.launch`, and represents a point-in-time copy of each
    /// stream.  While the child is still running, `status` is `-1`; once the
    /// termination handler has observed the child exit, it contains the real
    /// process status.  A caller that needs the complete final output must
    /// still await `result()`, which waits for the readers to finish draining.
    public func outputSnapshot() -> ProcessResult {
        let status = lock.withLock { exitStatus ?? -1 }
        return ProcessResult(
            stdout: stdoutCapture.snapshot(),
            stderr: stderrCapture.snapshot(),
            status: status,
            stdoutTruncated: stdoutCapture.isTruncated,
            stderrTruncated: stderrCapture.isTruncated
        )
    }

    /// Request a graceful termination.  The caller may then await `result()`.
    public func requestTerminate() {
        guard process.isRunning else { return }
        process.terminate()
    }

    /// Wait for a child that has already received an application-level
    /// shutdown request.  This deliberately does not send a signal when the
    /// timeout expires; callers can decide whether a SIGTERM is appropriate
    /// for that process.  The sleep runs in a detached task so cancellation
    /// of the caller cannot turn the bounded wait into a busy loop.
    @discardableResult
    public func waitForExit(timeout: TimeInterval) async -> ProcessResult? {
        guard timeout.isFinite, timeout >= 0 else { return nil }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            await Self.sleepIgnoringCancellation(
                nanoseconds: UInt64(max(1, min(remaining, 0.05) * 1_000_000_000))
            )
        }
        return await result()
    }

    /// Terminate the process and wait for its pipes to drain.  A stubborn
    /// child is force-killed after the grace interval so cancellation cannot
    /// leave a reader blocked forever.
    @discardableResult
    public func terminateAndDrain(grace: TimeInterval = 2.0) async -> ProcessResult {
        requestTerminate()

        _ = await waitForExit(timeout: max(0, grace))

        if process.isRunning {
            forceKill()
        }
        return await result()
    }

    /// Let a process perform its own orderly shutdown before escalating to a
    /// host signal.  This is used by the Android emulator after `adb emu
    /// kill`: QEMU can flush guest state and emulator service/callback state
    /// during the first bounded interval, so sending SIGTERM immediately would
    /// race that cleanup.  If the caller task is cancelled, both grace intervals still
    /// run to completion; cancellation must not skip the shutdown protocol or
    /// make the polling loop spin.
    @discardableResult
    public func terminateAfterGracefulRequest(
        gracefulTimeout: TimeInterval,
        terminateGrace: TimeInterval = 2.0
    ) async -> ProcessResult {
        if await waitForExit(timeout: max(0, gracefulTimeout)) == nil {
            requestTerminate()
            _ = await waitForExit(timeout: max(0, terminateGrace))
        }

        if process.isRunning {
            forceKill()
        }
        return await result()
    }

    private static func sleepIgnoringCancellation(nanoseconds: UInt64) async {
        _ = await Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: nanoseconds)
        }.value
    }

    private func forceKill() {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
#if canImport(Darwin)
        _ = Darwin.kill(pid, SIGKILL)
#else
        _ = kill(pid, SIGKILL)
#endif
    }

    private func didTerminate(status: Int32) {
        lock.lock()
        guard exitStatus == nil else {
            lock.unlock()
            return
        }
        exitStatus = status
        let continuations = waiters
        waiters.removeAll(keepingCapacity: false)
        lock.unlock()
        stdoutCapture.finish(); stderrCapture.finish()

        for continuation in continuations {
            continuation.resume(returning: status)
        }
    }

    private func waitForExit() async -> Int32 {
        return await withCheckedContinuation { continuation in
            lock.lock()
            if let exitStatus {
                lock.unlock()
                continuation.resume(returning: exitStatus)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

}

/// Detached SDK helpers can inherit a process's pipe. Parent termination must
/// still complete even when such a helper keeps the write end open forever.
private final class BoundedPipeCapture: @unchecked Sendable {
    private let file: FileHandle
    private let limit: Int
    private let lock = NSLock()
    /// The reader appends complete chunks while holding `lock`; snapshots
    /// take one bounded copy under the same lock.  Keeping the storage here
    /// instead of in `read()` makes live output available without changing
    /// the existing EOF/drain behavior or copying once per byte.
    private var captured = Data()
    private var truncated = false
    private var finishedAt: TimeInterval?
    init(file: FileHandle, limit: Int) { self.file = file; self.limit = max(0, limit) }
    func finish() { lock.withLock { if finishedAt == nil { finishedAt = ProcessInfo.processInfo.systemUptime } } }
    func snapshot() -> Data { lock.withLock { Data(captured) } }
    var isTruncated: Bool { lock.withLock { truncated } }
    func read() -> Data {
        let fd = file.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        defer { try? file.close() }
        while true {
            var item = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let ready = poll(&item, 1, 50)
            if ready < 0 && errno != EINTR { break }
            if ready > 0 {
                let count = buffer.withUnsafeMutableBytes { bytes in Darwin.read(fd, bytes.baseAddress, bytes.count) }
                if count == 0 { break }
                if count > 0 {
                    lock.withLock {
                        let available = max(0, limit - captured.count)
                        let retained = min(count, available)
                        if retained > 0 { captured.append(contentsOf: buffer.prefix(retained)) }
                        if retained < count { truncated = true }
                    }
                }
                if count < 0 && errno != EINTR && errno != EAGAIN { break }
            }
            if let end = lock.withLock({ finishedAt }), ProcessInfo.processInfo.systemUptime - end > 0.3 { break }
        }
        return snapshot()
    }
}

public enum ProcessRunner {
    private enum RaceResult: Sendable {
        case process(ProcessResult)
        case timeout
    }

    /// Run an executable directly, without invoking a shell.
    ///
    /// The child process's stdout and stderr are drained concurrently and
    /// retained up to a bounded limit.  Cancellation and timeout terminate
    /// the child before returning, then wait for both pipes to close.
    public static func run(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String] = [:],
        timeout: TimeInterval = 30,
        outputLimit: Int = 1_048_576
    ) async throws -> ProcessResult {
        guard timeout > 0, timeout.isFinite else {
            throw ProcessRunnerError.invalidTimeout(timeout)
        }

        let running = try launch(
            executable: executable,
            arguments: arguments,
            environment: environment,
            outputLimit: outputLimit
        )

        do {
            return try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: RaceResult.self) { group in
                    group.addTask {
                        .process(await running.result())
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        return .timeout
                    }

                    guard let first = try await group.next() else {
                        throw CancellationError()
                    }
                    group.cancelAll()

                    switch first {
                    case .process(let result):
                        return result
                    case .timeout:
                        _ = await running.terminateAndDrain()
                        throw ProcessRunnerError.timedOut(executable: executable, timeout: timeout)
                    }
                }
            } onCancel: {
                running.requestTerminate()
            }
        } catch {
            // The cancellation handler only requests termination.  This
            // awaited cleanup ensures the method never returns with a reader
            // still holding a pipe or with the process alive.
            _ = await running.terminateAndDrain()
            throw error
        }
    }

    /// Launch a direct child for a caller that needs it to live beyond one
    /// command invocation, such as the Android emulator runtime.
    public static func launch(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String] = [:],
        outputLimit: Int = 1_048_576
    ) throws -> RunningProcess {
        let path = executable.standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw ProcessRunnerError.invalidExecutable(executable)
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let running = RunningProcess(process: process, stdout: stdout, stderr: stderr, outputLimit: outputLimit)
        do {
            try running.start()
            return running
        } catch {
            throw ProcessRunnerError.launchFailed(error.localizedDescription)
        }
    }
}
