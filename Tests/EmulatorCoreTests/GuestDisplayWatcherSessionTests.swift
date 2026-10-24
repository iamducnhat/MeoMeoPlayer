import CryptoKit
import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

private actor DisplayWatcherADBRunner: ADBProcessRunner {
    let bootID: String
    let helperHash: String
    private var pushDelayNanoseconds: UInt64
    private(set) var calls: [[String]] = []

    init(bootID: String, helperHash: String, pushDelay: TimeInterval = 0) {
        self.bootID = bootID
        self.helperHash = helperHash
        self.pushDelayNanoseconds = UInt64(max(0, pushDelay) * 1_000_000_000)
    }

    func setPushDelay(_ delay: TimeInterval) {
        pushDelayNanoseconds = UInt64(max(0, delay) * 1_000_000_000)
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        calls.append(arguments)
        let command = arguments.last ?? ""
        if arguments.contains("push") {
            if pushDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: pushDelayNanoseconds)
            }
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
    private let ignoresTermination: Bool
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

    init(ignoresTermination: Bool = false) {
        self.ignoresTermination = ignoresTermination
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
        guard !ignoresTermination else { return }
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
    private let additionalProcesses: [DisplayWatcherProcessFixture]
    private(set) var launchCount = 0
    private(set) var executable: URL?
    private(set) var arguments: [String] = []

    init(
        process: DisplayWatcherProcessFixture = DisplayWatcherProcessFixture(),
        additionalProcesses: [DisplayWatcherProcessFixture] = []
    ) {
        self.process = process
        self.additionalProcesses = additionalProcesses
    }

    func launch(executable: URL, arguments: [String]) throws -> any GuestDisplayWatcherProcess {
        self.executable = executable
        self.arguments = arguments
        let available = [process] + additionalProcesses
        let selected = available[min(launchCount, available.count - 1)]
        launchCount += 1
        return selected
    }
}

private enum FoundationProcessOutputMilestone: Sendable {
    case initial
    case final
}

private actor FoundationProcessOutputCollector {
    private var output = Data()
    private var initialSeen = false
    private var finalSeen = false

    func append(_ chunk: Data) -> [FoundationProcessOutputMilestone] {
        output.append(chunk)
        var milestones: [FoundationProcessOutputMilestone] = []
        if !initialSeen, output.range(of: Data("initial\n".utf8)) != nil {
            initialSeen = true
            milestones.append(.initial)
        }
        if !finalSeen, output.range(of: Data("final\n".utf8)) != nil {
            finalSeen = true
            milestones.append(.final)
        }
        return milestones
    }

    func value() -> Data { output }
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

    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return condition()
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
        XCTAssertEqual(launcher.process.writtenText(), "stop\n")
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

        XCTAssertEqual(launcher.process.writtenText(), "stop\n")
        XCTAssertFalse(launcher.process.isRunning)
        let calls = await values.runner.recordedCalls()
        XCTAssertTrue(calls.contains { ($0.last ?? "").contains("rm") }, "Stop should remove the owned helper after a valid fence.")
        XCTAssertTrue(launcher.arguments.contains("heartbeat_ms=5000"))
        XCTAssertEqual(launcher.executable?.path, "/fixture/adb")
    }

    func testSupersededStartCancellationCannotStopNewWatcher() async throws {
        let values = try fixture()
        defer { try? FileManager.default.removeItem(at: values.helper) }
        let first = DisplayWatcherProcessFixture()
        let second = DisplayWatcherProcessFixture()
        let launcher = DisplayWatcherLauncherFixture(process: first, additionalProcesses: [second])
        let watcher = makeSession(launcher: launcher)

        let firstTask = Task { @MainActor in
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
                onFailure: { _ in }
            )
        }

        let firstLaunched = await waitUntil { launcher.launchCount == 1 }
        XCTAssertTrue(firstLaunched)

        await values.runner.setPushDelay(0.2)
        let secondTask = Task { @MainActor in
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
                onFailure: { _ in }
            )
        }

        // The second start has taken ownership of the request and is paused
        // in its upload. Cancelling the old continuation must therefore be
        // ignored by the request-generation guard.
        let firstStopRequested = await waitUntil { !first.writtenText().isEmpty }
        XCTAssertTrue(firstStopRequested)

        var secondPushSeen = false
        let pushDeadline = ProcessInfo.processInfo.systemUptime + 3
        while ProcessInfo.processInfo.systemUptime < pushDeadline {
            let calls = await values.runner.recordedCalls()
            let pushCount = calls.filter { $0.contains("push") }.count
            if pushCount == 2 {
                secondPushSeen = true
                break
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(secondPushSeen)
        firstTask.cancel()

        let secondLaunched = await waitUntil { launcher.launchCount == 2 }
        XCTAssertTrue(secondLaunched)
        second.emit(initialEvent(generation: 2))
        _ = try await secondTask.value
        XCTAssertTrue(second.isRunning, "A stale cancellation must not stop the replacement watcher.")
        XCTAssertEqual(second.writtenText(), "")

        do {
            _ = try await firstTask.value
        } catch {
            XCTAssertTrue(error is GuestDisplayWatcherSessionError)
        }
        await watcher.stop()

        let calls = await values.runner.recordedCalls()
        let pushedPaths = calls.compactMap { arguments -> String? in
            guard arguments.contains("push") else { return nil }
            return arguments.last
        }
        XCTAssertEqual(pushedPaths.count, 2)
        XCTAssertNotEqual(pushedPaths[0], pushedPaths[1], "Each start must own a unique remote helper path.")
    }

    func testHungChildSurfacesTeardownFailureAndRetainsExactHandle() async throws {
        let values = try fixture()
        defer { try? FileManager.default.removeItem(at: values.helper) }
        let process = DisplayWatcherProcessFixture(ignoresTermination: true)
        let launcher = DisplayWatcherLauncherFixture(process: process)
        let failure = expectation(description: "teardown failure")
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
                    if case .teardownFailed = error { failure.fulfill() }
                }
            )
        }
        process.emit(initialEvent())
        _ = try await startTask.value

        await watcher.stop()
        await fulfillment(of: [failure], timeout: 2)
        XCTAssertEqual(observed, .teardownFailed(processID: process.processID))
        XCTAssertTrue(process.isRunning)

        let callsAfterFailedStop = await values.runner.recordedCalls()
        XCTAssertFalse(callsAfterFailedStop.contains { ($0.last ?? "").contains("rm") }, "An active child must retain its helper until it is reaped.")

        // Once the exact child has exited externally, a retry may reap the
        // retained handle and perform the fenced helper cleanup.
        process.finishAsExited()
        await watcher.stop()
        let callsAfterRetry = await values.runner.recordedCalls()
        XCTAssertTrue(callsAfterRetry.contains { ($0.last ?? "").contains("rm") })
    }

    func testFoundationProcessStreamsOutputBeforeLongLivedChildExit() async throws {
        let process = try FoundationGuestDisplayWatcherProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'initial\\n'; IFS= read -r command; printf 'final\\n'"]
        )
        let collector = FoundationProcessOutputCollector()
        let initialLine = expectation(description: "initial line before child EOF")
        let finalLine = expectation(description: "final line drained before child EOF")
        let readerTask = Task {
            for await chunk in process.stdout {
                for milestone in await collector.append(chunk) {
                    switch milestone {
                    case .initial:
                        initialLine.fulfill()
                    case .final:
                        finalLine.fulfill()
                    }
                }
            }
        }

        defer {
            // Keep the exact child fenced to this test even when a bounded
            // expectation fails before the shell consumes its finish line.
            readerTask.cancel()
            process.terminate()
        }

        await fulfillment(of: [initialLine], timeout: 2)
        XCTAssertTrue(process.isRunning, "The first line must arrive while the child still owns its pipe.")
        try? process.write(Data("finish\n".utf8))
        await fulfillment(of: [finalLine], timeout: 2)

        let status = await process.waitForExit(timeout: 1)
        XCTAssertEqual(status, 0)
        let output = await collector.value()
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "initial\nfinal\n")
    }

    func testFoundationProcessDrainsFinalOutputAfterChildExit() async throws {
        let process = try FoundationGuestDisplayWatcherProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'initial\\n'; printf 'final\\n'"]
        )
        defer { process.terminate() }

        var output = Data()
        for await chunk in process.stdout {
            output.append(chunk)
        }

        let status = await process.waitForExit(timeout: 1)
        XCTAssertEqual(status, 0)
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "initial\nfinal\n")
    }
}
