import XCTest
@testable import OrbitApp

final class AndroidInputNotificationLifetimeTests: XCTestCase {
    func testQueuedNotificationIsRejectedAfterWindowRebind() {
        var lifetime = AndroidInputNotificationLifetime()
        let oldWindow = lifetime.begin(windowIdentifier: 101, sessionGeneration: 4)

        XCTAssertTrue(
            lifetime.accepts(
                oldWindow,
                windowIdentifier: 101,
                sessionGeneration: 4
            )
        )

        _ = lifetime.begin(windowIdentifier: 202, sessionGeneration: 4)

        XCTAssertFalse(
            lifetime.accepts(
                oldWindow,
                windowIdentifier: 101,
                sessionGeneration: 4
            )
        )
        XCTAssertFalse(
            lifetime.accepts(
                oldWindow,
                windowIdentifier: 202,
                sessionGeneration: 4
            )
        )
    }

    func testRemovalInvalidatesQueuedNotificationBeforeReplacementSession() {
        var lifetime = AndroidInputNotificationLifetime()
        let oldSession = lifetime.begin(windowIdentifier: 303, sessionGeneration: 8)

        lifetime.invalidate()
        XCTAssertFalse(
            lifetime.accepts(
                oldSession,
                windowIdentifier: 303,
                sessionGeneration: 8
            )
        )

        let replacement = lifetime.begin(windowIdentifier: 303, sessionGeneration: 9)
        XCTAssertTrue(
            lifetime.accepts(
                replacement,
                windowIdentifier: 303,
                sessionGeneration: 9
            )
        )
        XCTAssertFalse(
            lifetime.accepts(
                oldSession,
                windowIdentifier: 303,
                sessionGeneration: 9
            )
        )
    }

    func testCurrentFenceRequiresAllLifetimeInputs() {
        var lifetime = AndroidInputNotificationLifetime()
        let fence = lifetime.begin(windowIdentifier: 404, sessionGeneration: 12)

        XCTAssertFalse(
            lifetime.accepts(
                fence,
                windowIdentifier: 404,
                sessionGeneration: 13
            )
        )
        XCTAssertFalse(
            lifetime.accepts(
                fence,
                windowIdentifier: 405,
                sessionGeneration: 12
            )
        )
        XCTAssertTrue(
            lifetime.accepts(
                fence,
                windowIdentifier: 404,
                sessionGeneration: 12
            )
        )
    }

    func testQueuedResignCannotReleaseCaptureAfterFocusReturns() {
        // The notification was valid when the window lost focus. By the time
        // its MainActor task runs, a fresh capture may already be active on
        // the same window. Admission must follow the live focus state.
        XCTAssertTrue(
            AndroidInputNotificationFocusPolicy.shouldReleaseWindowResign(
                currentWindowIsKey: false,
                applicationIsActive: true
            )
        )
        XCTAssertFalse(
            AndroidInputNotificationFocusPolicy.shouldReleaseWindowResign(
                currentWindowIsKey: true,
                applicationIsActive: true
            )
        )
        XCTAssertTrue(
            AndroidInputNotificationFocusPolicy.shouldReleaseWindowResign(
                currentWindowIsKey: true,
                applicationIsActive: false
            )
        )
        XCTAssertFalse(
            AndroidInputNotificationFocusPolicy.shouldReleaseApplicationResign(
                applicationIsActive: true
            )
        )
    }
}
