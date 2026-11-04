import XCTest
@testable import OrbitApp

final class DisplayWatcherRecoveryPolicyTests: XCTestCase {
    func testSchedulesOneRetryForRunningSessionWithRestartMarker() {
        let epoch = UUID()

        XCTAssertTrue(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                retryTaskExists: false
            )
        )
    }

    func testDoesNotRetryTwiceForSameSessionEpoch() {
        let epoch = UUID()

        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: epoch,
                retryTaskExists: false
            )
        )
    }

    func testDoesNotRetryAfterFreshRecoveryInSameSessionEpoch() {
        let epoch = UUID()

        // The presentation observer cancels the task after a fresh frame but
        // retains the consumed epoch marker. A later watcher failure must
        // remain a manual-reconnect case for this session.
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: epoch,
                retryTaskExists: false
            )
        )
    }

    func testDoesNotRetryWhenSessionIsNotRunningOrMarkerWasCleared() {
        let epoch = UUID()

        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: false,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                retryTaskExists: false
            )
        )
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: false,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                retryTaskExists: false
            )
        )
    }

    func testDoesNotDuplicatePendingRetryTask() {
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: UUID(),
                attemptedEpoch: nil,
                retryTaskExists: true
            )
        )
    }

    func testPendingCancellationDoesNotConsumeRetryBeforeSameEpochFailure() {
        let epoch = UUID()
        let resumedPendingToken = UUID()

        // The first watcher failure schedules a delayed task. Its epoch marker
        // is still nil while the task is sleeping.
        XCTAssertTrue(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                retryTaskExists: false
            )
        )
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                retryTaskExists: true
            )
        )

        // Pause cancels that task before it starts. The canceled task must not
        // consume the retry budget, so a later same-epoch failure can schedule
        // a replacement task after resume.
        XCTAssertTrue(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                retryTaskExists: false
            )
        )
        XCTAssertTrue(
            DisplayWatcherRecoveryPolicy.shouldStartAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                currentToken: resumedPendingToken,
                taskToken: resumedPendingToken
            )
        )

        // The reconnect is accepted and only then records the epoch marker.
        // A subsequent failure in this runtime epoch is no longer admitted.
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: epoch,
                retryTaskExists: false
            )
        )
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldStartAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: epoch,
                currentToken: resumedPendingToken,
                taskToken: resumedPendingToken
            )
        )
    }

    func testStartedRetryRemainsConsumedAcrossPauseAndResume() {
        let epoch = UUID()
        let taskToken = UUID()

        // Once the delayed task has passed its guards and reconnect has been
        // accepted, pausing and resuming must preserve the consumed marker.
        XCTAssertTrue(
            DisplayWatcherRecoveryPolicy.shouldStartAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                currentToken: taskToken,
                taskToken: taskToken
            )
        )
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: epoch,
                retryTaskExists: false
            )
        )
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldStartAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: epoch,
                currentToken: taskToken,
                taskToken: taskToken
            )
        )
    }

    func testStaleRetryTaskCannotOwnReplacementTask() {
        let epoch = UUID()
        let oldToken = UUID()
        let newToken = UUID()

        // A canceled task can finish after a replacement has been scheduled;
        // its token must fail the same ownership gate used before starting a
        // reconnect, so it cannot clear or start the replacement operation.
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.shouldStartAutomaticRetry(
                isRunning: true,
                needsRestart: true,
                sessionEpoch: epoch,
                attemptedEpoch: nil,
                currentToken: newToken,
                taskToken: oldToken
            )
        )
        XCTAssertFalse(
            DisplayWatcherRecoveryPolicy.ownsAutomaticRetryTask(
                currentToken: newToken,
                taskToken: oldToken
            )
        )
        XCTAssertTrue(
            DisplayWatcherRecoveryPolicy.ownsAutomaticRetryTask(
                currentToken: newToken,
                taskToken: newToken
            )
        )
    }
}
