import CryptoKit
import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

private actor DisplayWatcherADBRunner: ADBProcessRunner {
    let bootID: String
    let helperHash: String
    private(set) var calls: [[String]] = []

    init(bootID: String, helperHash: String) {
        self.bootID = bootID
        self.helperHash = helperHash
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        calls.append(arguments)
        let command = arguments.last ?? ""
        if arguments.first == "push" {
            return ADBProcessResult(exitCode: 0, stdout: Data("1 KB/s\n".utf8))
        }
        if command.contains("sha256sum") {
            return ADBProcessResult(exitCode: 0, stdout: Data("\(helperHash)  /data/local/tmp/helper.jar\n".utf8))
        }
        if command.contains("boot_id") {
            return ADBProcessResult(exitCode: 0, stdout: Data("\(bootID)\n".utf8))
        }
        if command.contains("rm") {
            return ADBProcessResult(exitCode: 0)
        }
        return ADBProcessResult(exitCode: 0)
    }

    func recordedCalls() -> [[String]] { calls }
}

private final class DisplayWatcherProcessFixture: GuestDisplayWatcherProcess, @unchecked Sendable {
    private let lock = NSLock()
    private let stdoutContinuation: AsyncStream<Data>.Continuation
    private let stderrContinuation: AsyncStream<Data>.Continuation
    private(set) var writes = Data()
    private var running = true

    let stdout: AsyncStream<Data>
    let stderr: AsyncStream<Data>
    let processID: Int32 = 7744

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    init() {
        var stdoutContinuation: AsyncStream<Data>.Continuation!
        stdout = AsyncStream(bufferingPolicy: .bufferingNewest(64)) {
            stdoutContinuation = $0
        }
        self.stdoutContinuation = stdoutContinuation

        var stderrContinuation: AsyncStream<Data>.Continuation!
        stderr = AsyncStream(bufferingPolicy: .bufferingNewest(64)) {
            stderrContinuation = $0
        }
        self.stderrContinuation = stderrContinuation
    }

    func write(_ data: Data) throws {
        lock.lock()
        writes.append(data)
        lock.unlock()
    }

    func closeInput() {}

    func terminate() {
        lock.lock()
        running = false
        lock.unlock()
        stdoutContinuation.finish()
        stderrContinuation.finish()
    }

    func waitForExit(timeout: TimeInterval) async -> Int32? {
        if !isRunning { return 0 }
        let nanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
        return isRunning ? nil : 0
    }

    func emit(_ line: String) {
        stdoutContinuation.yield(Data((line + "\n").utf8))
    }

    func finishAsExited() {
        lock.lock()
        running = false
        lock.unlock()
        stdoutContinuation.finish()
        stderrContinuation.finish()
    }

    func writtenText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: writes, as: UTF8.self)
    }
}

private final class DisplayWatcherLauncherFixture: GuestDisplayWatcherProcessLauncher, @unchecked Sendable {
    let process: DisplayWatcherProcessFixture
    private(set) var executable: URL?
    private(set) var arguments: [String] = []

    init(process: DisplayWatcherProcessFixture = DisplayWatcherProcessFixture()) {
        self.process = process
    }

    func launch(executable: URL, arguments: [String]) throws -> any GuestDisplayWatcherProcess {
        self.executable = executable
        self.arguments = arguments
        return process
    }
}

@MainActor
final class GuestDisplayWatcherSessionTests: XCTestCase {
    private let bootID = "watcher-boot"

    private func fixture() throws -> (
        session: RuntimeSession,
        client: ADBClient,
        runner: DisplayWatcherADBRunner,
        helper: URL,
        hash: String
    ) {
        let helper = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeoMeoDisplayWatcher-\(UUID().uuidString).jar")
        let data = Data("display-watcher-test".utf8)
        try data.write(to: helper, options: .atomic)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let runner = DisplayWatcherADBRunner(bootID: bootID, helperHash: hash)
        let session = RuntimeSession(
            deviceID: UUID(),
            processID: 4021,
            consolePort: 5594,
            grpcPort: 8554,
            adbServerPort: 5067,
            epoch: UUID()
        )
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: session.adbSerial,
            runner: runner,
            serverPort: session.adbServerPort
        )
        return (session, client, runner, helper, hash)
    }

    private func initialEvent(generation: UInt64 = 1) -> String {
        #"{"schema":"meomeoplayer.guest-display-orientation.v1","event":"initial","generation":\#(generation),"display_id":0,"rotation":0,"logical_width":1600,"logical_height":900,"guest_uptime_ms":42,"reason":null}"#
    }

    private func makeSession(
        launcher: DisplayWatcherLauncherFixture,
        timing: GuestDisplayWatcherTiming = GuestDisplayWatcherTiming(
            initialStateTimeout: 0.2,
            heartbeatTimeout: 0.2,
            watchdogPollInterval: 0.02,
            stopGracePeriod: 0.02
        )
    ) -> GuestDisplayWatcherSession {
        GuestDisplayWatcherSession(processLauncher: launcher, timing: timing)
    }

    func testMalformedNDJSONFailsClosedAndStopsOwnedProcess() async throws {
        let values = try fixture()
        defer { try? FileManager.default.removeItem(at: values.helper) }
        let launcher = DisplayWatcherLauncherFixture()
        let failure = expectation(description: "failure")
        var observed: GuestDisplayWatcherSessionError?
        let watcher = makeSession(launcher: launcher)

        let startTask = Task { @MainActor in
            try await watcher.start(
                adbURL: URL(fileURLWithPath: "/fixture/adb"),
                serial: values.session.adbSerial,
                serverPort: values.session.adbServerPort,
                client: values.client,
                helperJarURL: values.helper,
                session: values.session,
                expectedBootID: bootID,
                sessionIsCurrent: { true },
                onState: { _ in },
                onFailure: { error in
                    observed = error
                    failure.fulfill()
                }
            )
        }

        launcher.process.emit(initialEvent())
        launcher.process.emit("{\"schema\":\"wrong\"}")
        _ = try await startTask.value
        await fulfillment(of: [failure], timeout: 2)
        XCTAssertEqual(observed, .malformedOutput("The display orientation event is missing event."))
        XCTAssertFalse(launcher.process.isRunning)
        XCTAssertTrue(launcher.process.writtenText().contains("\"stop\""))
    }

    func testHeartbeatWatchdogStopsAQuietHelperAfterInitialState() async throws {
        let values = try fixture()
        defer { try? FileManager.default.removeItem(at: values.helper) }
        let launcher = DisplayWatcherLauncherFixture()
        let failure = expectation(description: "heartbeat timeout")
        var observed: GuestDisplayWatcherSessionError?
        let watcher = makeSession(launcher: launcher)

        let startTask = Task { @MainActor in
            try await watcher.start(
                adbURL: URL(fileURLWithPath: "/fixture/adb"),
                serial: values.session.adbSerial,
                serverPort: values.session.adbServerPort,
                client: values.client,
                helperJarURL: values.helper,
                session: values.session,
                expectedBootID: bootID,
                sessionIsCurrent: { true },
                onState: { _ in },
                onFailure: { error in
                    observed = error
                    failure.fulfill()
                }
            )
        }
        launcher.process.emit(initialEvent())
        _ = try await startTask.value

        await fulfillment(of: [failure], timeout: 2)
        XCTAssertEqual(observed, .heartbeatTimeout)
        XCTAssertFalse(launcher.process.isRunning)
    }

    func testUnexpectedEOFReportsFailureAndDoesNotLeaveChildRunning() async throws {
        let values = try fixture()
        defer { try? FileManager.default.removeItem(at: values.helper) }
        let launcher = DisplayWatcherLauncherFixture()
        let failure = expectation(description: "EOF failure")
        var observed: GuestDisplayWatcherSessionError?
        let watcher = makeSession(launcher: launcher)

        let startTask = Task { @MainActor in
            try await watcher.start(
                adbURL: URL(fileURLWithPath: "/fixture/adb"),
                serial: values.session.adbSerial,
                serverPort: values.session.adbServerPort,
                client: values.client,
                helperJarURL: values.helper,
                session: values.session,
                expectedBootID: bootID,
                sessionIsCurrent: { true },
                onState: { _ in },
                onFailure: { error in
                    observed = error
                    failure.fulfill()
                }
            )
        }
        launcher.process.finishAsExited()

        await fulfillment(of: [failure], timeout: 2)
        do {
            _ = try await startTask.value
            XCTFail("EOF must fail start readiness.")
        } catch { }
        XCTAssertEqual(observed, .processExited(0))
        XCTAssertFalse(launcher.process.isRunning)
    }

    func testStopUsesOwnedChildAndRemovesOnlyItsFencedJar() async throws {
        let values = try fixture()
        defer { try? FileManager.default.removeItem(at: values.helper) }
        let launcher = DisplayWatcherLauncherFixture()
        let watcher = makeSession(launcher: launcher)

        let startTask = Task { @MainActor in
            try await watcher.start(
                adbURL: URL(fileURLWithPath: "/fixture/adb"),
                serial: values.session.adbSerial,
                serverPort: values.session.adbServerPort,
                client: values.client,
                helperJarURL: values.helper,
                session: values.session,
                expectedBootID: bootID,
                sessionIsCurrent: { true },
                onState: { _ in },
                onFailure: { error in XCTFail("Explicit stop must not fail: \(error)") }
            )
        }
        launcher.process.emit(initialEvent())
        _ = try await startTask.value
        await watcher.stop()

        XCTAssertTrue(launcher.process.writtenText().contains("\"stop\""))
        XCTAssertFalse(launcher.process.isRunning)
        let calls = await values.runner.recordedCalls()
        XCTAssertTrue(calls.contains { ($0.last ?? "").contains("rm") }, "Stop should remove the owned helper after a valid fence.")
        XCTAssertTrue(launcher.arguments.contains("heartbeat_ms=5000"))
        XCTAssertEqual(launcher.executable?.path, "/fixture/adb")
    }
}
