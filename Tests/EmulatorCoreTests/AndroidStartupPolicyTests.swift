import XCTest
@testable import EmulatorPlatform

final class AndroidStartupPolicyTests: XCTestCase {
    @MainActor
    func testRetriesTransientProbeFailuresAndReportsReadinessDelay() async throws {
        var attempts = 0
        var progress: [TimeInterval] = []

        try await AndroidStartupPolicy.waitUntilBooted(
            configuration: .init(bootTimeout: .seconds(2), pollInterval: .milliseconds(5)),
            isBooted: {
                attempts += 1
                let current = attempts
                if current < 3 { throw ADBClientError.sessionNotReady }
                return true
            },
            sessionIsCurrent: { true },
            progress: { elapsed in
                progress.append(elapsed)
            }
        )

        XCTAssertGreaterThanOrEqual(attempts, 3)
        XCTAssertFalse(progress.isEmpty)
        XCTAssertTrue(progress.allSatisfy { $0 >= 0 })
    }

    @MainActor
    func testStaleEpochAfterAsyncProbePreventsDisplayGate() async throws {
        var current = true

        do {
            try await AndroidStartupPolicy.waitUntilBooted(
                configuration: .init(bootTimeout: .seconds(1), pollInterval: .milliseconds(5)),
                isBooted: {
                    try await Task.sleep(for: .milliseconds(20))
                    current = false
                    return true
                },
                sessionIsCurrent: { current }
            )
            XCTFail("A stale epoch must not open the display gate")
        } catch {
            XCTAssertEqual(error as? AndroidStartupPolicy.Error, .sessionChanged)
        }
    }

    @MainActor
    func testLateSuccessfulProbeAfterDeadlineDoesNotOpenDisplayGate() async throws {
        do {
            try await AndroidStartupPolicy.waitUntilBooted(
                configuration: .init(bootTimeout: .milliseconds(20), pollInterval: .milliseconds(5)),
                isBooted: {
                    try await Task.sleep(for: .milliseconds(40))
                    return true
                },
                sessionIsCurrent: { true }
            )
            XCTFail("A late successful probe must not open the display gate")
        } catch let error as AndroidStartupPolicy.Error {
            XCTAssertEqual(error, .timedOut)
        }
    }

    @MainActor
    func testCancellationStopsReadinessWait() async throws {
        let task = Task {
            try await AndroidStartupPolicy.waitUntilBooted(
                configuration: .init(bootTimeout: .seconds(5), pollInterval: .milliseconds(5)),
                isBooted: {
                    try await Task.sleep(for: .milliseconds(20))
                    return false
                },
                sessionIsCurrent: { true }
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Cancelled startup wait unexpectedly completed")
        } catch is CancellationError {
            // Expected: cancellation is terminal and never opens the bridge.
        }
    }

    @MainActor
    func testTimeoutUsesBoundedMonotonicDeadline() async throws {
        let clock = ContinuousClock()
        let started = clock.now
        do {
            try await AndroidStartupPolicy.waitUntilBooted(
                configuration: .init(bootTimeout: .milliseconds(40), pollInterval: .milliseconds(5)),
                isBooted: { false },
                sessionIsCurrent: { true }
            )
            XCTFail("Startup wait unexpectedly completed")
        } catch let error as AndroidStartupPolicy.Error {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertGreaterThan(started.duration(to: clock.now), .zero)
    }
}
