import XCTest
import Foundation
import EmulatorPlatform

final class ProcessRunnerTests: XCTestCase {
    func testDirectArgumentsRemainLiteral() async throws {
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["$(never-execute) ; 'literal'"])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdoutText, "$(never-execute) ; 'literal'\n")
    }
    func testDetachedDescendantCannotKeepCaptureOpenAfterParentExit() async throws {
        let start = Date()
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 10 & printf parent-finished"], timeout: 3)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdoutText, "parent-finished")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
    func testTimeoutTerminatesAndDrainsTheOwnedChild() async throws {
        do {
            _ = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], timeout: 0.1)
            XCTFail("Expected timeout")
        } catch ProcessRunnerError.timedOut { }
    }

    func testLargeOutputIsDrainedAndReportsCaptureTruncation() async throws {
        let outputLimit = 128 * 1024
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "dd if=/dev/zero bs=1024 count=256 2>/dev/null"],
            timeout: 3,
            outputLimit: outputLimit
        )

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout.count, outputLimit)
        XCTAssertTrue(result.stdoutTruncated, "A bounded capture must expose that the complete stream was not retained")
        XCTAssertFalse(result.stderrTruncated)
    }

    func testLargeOutputTimeoutReturnsWithinBoundedTime() async throws {
        let startedAt = Date()
        do {
            _ = try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "while :; do dd if=/dev/zero bs=1024 count=256 2>/dev/null; done"],
                timeout: 0.2,
                outputLimit: 128 * 1024
            )
            XCTFail("Expected the unbounded producer to time out")
        } catch ProcessRunnerError.timedOut {
            XCTAssertLessThan(
                Date().timeIntervalSince(startedAt),
                3,
                "Timeout cleanup must not wait for an unbounded pipe or descendant output"
            )
        }
    }

    func testLiveOutputSnapshotIsAvailableBeforeExitAndFinalResultIsPreserved() async throws {
        let running = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf live-out; printf live-err >&2; sleep 2"],
            outputLimit: 1024
        )

        var snapshot = running.outputSnapshot()
        for _ in 0..<40 {
            snapshot = running.outputSnapshot()
            if snapshot.stdoutText == "live-out" && snapshot.stderrText == "live-err" {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(snapshot.stdoutText, "live-out")
        XCTAssertEqual(snapshot.stderrText, "live-err")
        XCTAssertEqual(snapshot.status, -1, "The child should still be alive when its live output is observed")

        let final = await running.terminateAndDrain(grace: 1)
        XCTAssertEqual(final.stdoutText, "live-out")
        XCTAssertEqual(final.stderrText, "live-err")
        XCTAssertNotEqual(final.status, -1)
    }

    func testGracefulWaitDoesNotSendTerminateBeforeTheChildExits() async throws {
        let fixture = try makeShutdownFixture()

        let initialWait = await fixture.process.waitForExit(timeout: 0.15)
        XCTAssertNil(initialWait)
        XCTAssertTrue(fixture.process.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.termMarker.path))

        try Data("graceful".utf8).write(to: fixture.gracefulMarker)
        let result = await fixture.process.waitForExit(timeout: 2)

        XCTAssertEqual(result?.status, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.exitMarker.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.termMarker.path),
            "The host must not send SIGTERM while the emulator's graceful shutdown is still within its wait window."
        )
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    func testGracefulWaitFallsBackToTerminateAfterTimeout() async throws {
        let fixture = try makeShutdownFixture()
        let startedAt = Date()

        let result = await fixture.process.terminateAfterGracefulRequest(
            gracefulTimeout: 0.2,
            terminateGrace: 0.8
        )

        XCTAssertGreaterThanOrEqual(
            Date().timeIntervalSince(startedAt),
            0.15,
            "The fallback signal must not race the bounded graceful-shutdown interval."
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.termMarker.path))
        XCTAssertEqual(result.status, 99, "The test child should exit through its SIGTERM trap.")
        let termination = try XCTUnwrap(fixture.process.terminationObservation)
        XCTAssertEqual(termination.status, result.status)
        XCTAssertEqual(termination.mode, .sigtermEscalated)
        XCTAssertEqual(termination.reason, .exit)
        XCTAssertTrue(termination.waitedForExit)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    func testUnexpectedExitProducesAnObservedTerminationRecord() async throws {
        let process = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exit 11"]
        )
        let result = await process.result()

        XCTAssertEqual(result.status, 11)
        let termination = try XCTUnwrap(process.terminationObservation)
        XCTAssertEqual(termination.status, 11)
        XCTAssertEqual(termination.mode, .observedUnexpectedExit)
        XCTAssertEqual(termination.reason, .exit)
        XCTAssertTrue(termination.waitedForExit)
    }

    func testGracefulStopRecordsSigkillWhenChildIgnoresSigterm() async throws {
        let process = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; while :; do :; done"]
        )

        let result = await process.terminateAfterGracefulRequest(
            gracefulTimeout: 0.05,
            terminateGrace: 0.05
        )

        XCTAssertNotEqual(result.status, -1)
        let termination = try XCTUnwrap(process.terminationObservation)
        XCTAssertEqual(termination.status, result.status)
        XCTAssertEqual(termination.mode, .sigkillEscalated)
        XCTAssertEqual(termination.reason, .uncaughtSignal)
        XCTAssertTrue(termination.waitedForExit)
    }

    func testCancelledGracefulStopKeepsItsBoundedWaitAndCleansUp() async throws {
        let fixture = try makeShutdownFixture()
        let startedAt = Date()
        let stop = Task {
            await fixture.process.terminateAfterGracefulRequest(
                gracefulTimeout: 0.35,
                terminateGrace: 0.5
            )
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        stop.cancel()
        let result = await stop.value

        XCTAssertGreaterThanOrEqual(
            Date().timeIntervalSince(startedAt),
            0.25,
            "Cancellation must not skip the graceful interval or turn polling into a busy loop."
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.termMarker.path))
        XCTAssertEqual(result.status, 99)
        XCTAssertFalse(fixture.process.isRunning)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    private struct ShutdownFixture {
        let process: RunningProcess
        let gracefulMarker: URL
        let termMarker: URL
        let exitMarker: URL
        let directory: URL
    }

    private func makeShutdownFixture() throws -> ShutdownFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-process-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let gracefulMarker = directory.appendingPathComponent("graceful")
        let termMarker = directory.appendingPathComponent("term")
        let exitMarker = directory.appendingPathComponent("exit")
        let script = #"""
        trap 'printf term > "$TERM_MARKER"; exit 99' TERM
        while [ ! -e "$GRACEFUL_MARKER" ]; do
            /bin/sleep 0.01
        done
        printf graceful > "$EXIT_MARKER"
        exit 0
        """#
        let process = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            environment: [
                "GRACEFUL_MARKER": gracefulMarker.path,
                "TERM_MARKER": termMarker.path,
                "EXIT_MARKER": exitMarker.path
            ],
            outputLimit: 1024
        )
        return ShutdownFixture(
            process: process,
            gracefulMarker: gracefulMarker,
            termMarker: termMarker,
            exitMarker: exitMarker,
            directory: directory
        )
    }
}
