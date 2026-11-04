import XCTest
@testable import OrbitApp

final class AndroidMetalDisplayLinkAdmissionTests: XCTestCase {
    func testContinuousSchedulerConfigurationIsOffByDefaultAndAcceptsExplicitOptIn() {
        XCTAssertFalse(
            AndroidMetalDisplayLinkContinuousConfiguration(environment: [:]).enabled
        )
        XCTAssertFalse(
            AndroidMetalDisplayLinkContinuousConfiguration(
                environment: [AndroidMetalDisplayLinkContinuousConfiguration.environmentKey: "0"]
            ).enabled
        )
        XCTAssertTrue(
            AndroidMetalDisplayLinkContinuousConfiguration(
                environment: [AndroidMetalDisplayLinkContinuousConfiguration.environmentKey: " yes "]
            ).enabled
        )
        XCTAssertTrue(
            AndroidMetalDisplayLinkContinuousConfiguration(
                environment: [AndroidMetalDisplayLinkContinuousConfiguration.environmentKey: "ON"]
            ).enabled
        )
        XCTAssertFalse(
            AndroidMetalDisplayLinkContinuousConfiguration(
                environment: [AndroidMetalDisplayLinkContinuousConfiguration.environmentKey: "2"]
            ).enabled
        )
    }

    func testContinuousSchedulerKeepsNormalInFlightWorkLiveButPausesWhenIdle() {
        let baseline = AndroidMetalDisplayLinkSchedulerPolicy(continuousEnabled: false)
        let continuous = AndroidMetalDisplayLinkSchedulerPolicy(continuousEnabled: true)

        let common: (AndroidMetalDisplayLinkSchedulerPolicy) -> Bool = { policy in
            policy.shouldRun(
                callbackAllowed: true,
                visible: true,
                clearInFlight: false,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: true,
                retainedRedrawArmed: false
            )
        }
        XCTAssertFalse(common(baseline))
        XCTAssertTrue(common(continuous))

        XCTAssertFalse(
            continuous.shouldRun(
                callbackAllowed: true,
                visible: true,
                clearInFlight: false,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: false,
                retainedRedrawArmed: false
            )
        )
        XCTAssertTrue(
            continuous.shouldRun(
                callbackAllowed: true,
                visible: true,
                clearInFlight: false,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: true,
                normalAdmissionInFlight: false,
                retainedRedrawArmed: false
            )
        )
    }

    func testContinuousSchedulerPreservesVisibilityAndLifecycleFences() {
        let policy = AndroidMetalDisplayLinkSchedulerPolicy(continuousEnabled: true)

        XCTAssertFalse(
            policy.shouldRun(
                callbackAllowed: false,
                visible: true,
                clearInFlight: false,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: true,
                retainedRedrawArmed: false
            )
        )
        XCTAssertFalse(
            policy.shouldRun(
                callbackAllowed: true,
                visible: false,
                clearInFlight: false,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: true,
                retainedRedrawArmed: false
            )
        )
        XCTAssertFalse(
            policy.shouldRun(
                callbackAllowed: true,
                visible: true,
                clearInFlight: true,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: true,
                retainedRedrawArmed: false
            )
        )
        XCTAssertFalse(
            policy.shouldRun(
                callbackAllowed: true,
                visible: true,
                clearInFlight: false,
                retainedRedrawInFlight: true,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: true,
                retainedRedrawArmed: false
            )
        )
    }

    func testContinuousSchedulerDoesNotTurnPausedRetryIntoBusyLoop() {
        let policy = AndroidMetalDisplayLinkSchedulerPolicy(continuousEnabled: true)

        XCTAssertFalse(
            policy.shouldRun(
                callbackAllowed: true,
                visible: true,
                clearInFlight: false,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: false,
                retainedRedrawArmed: false
            )
        )
    }

    func testContinuousSchedulerDoesNotBypassOneInFlightAdmission() {
        var admission = AndroidMetalDisplayLinkAdmission()
        admission.reset(generation: 17, visible: true)
        XCTAssertTrue(admission.offer(sequence: 70, generation: 17))
        XCTAssertEqual(admission.admit(generation: 17), 70)
        XCTAssertTrue(admission.offer(sequence: 71, generation: 17))

        let policy = AndroidMetalDisplayLinkSchedulerPolicy(continuousEnabled: true)
        XCTAssertTrue(
            policy.shouldRun(
                callbackAllowed: true,
                visible: true,
                clearInFlight: false,
                retainedRedrawInFlight: false,
                clearArmed: false,
                surfaceMode: true,
                normalAdmissionArmed: false,
                normalAdmissionInFlight: true,
                retainedRedrawArmed: false
            )
        )
        XCTAssertNil(admission.admit(generation: 17))

        XCTAssertTrue(admission.complete(sequence: 70, generation: 17, success: true))
        XCTAssertEqual(admission.admit(generation: 17), 71)
    }

    func testConfigurationRequiresExplicitOptIn120RequestAnd120CapableScreen() {
        let disabled = AndroidMetalDisplayLinkConfiguration(environment: [:])
        XCTAssertNil(
            disabled.frameRateRange(
                requestedFramesPerSecond: 120,
                screenMaximumFramesPerSecond: 120
            )
        )

        let enabled = AndroidMetalDisplayLinkConfiguration(environment: [
            AndroidMetalDisplayLinkConfiguration.environmentKey: " yes "
        ])
        XCTAssertEqual(
            enabled.frameRateRange(
                requestedFramesPerSecond: 120,
                screenMaximumFramesPerSecond: 120
            ),
            AndroidMetalDisplayLinkFrameRateRange(
                minimum: 80,
                maximum: 120,
                preferred: 120
            )
        )
        XCTAssertNil(
            enabled.frameRateRange(
                requestedFramesPerSecond: 60,
                screenMaximumFramesPerSecond: 120
            )
        )
        XCTAssertNil(
            enabled.frameRateRange(
                requestedFramesPerSecond: 120,
                screenMaximumFramesPerSecond: 60
            )
        )
    }

    func testAdmissionSerializesInFlightFramesAndKeepsNewestPendingSequence() throws {
        var admission = AndroidMetalDisplayLinkAdmission()
        admission.reset(generation: 4, visible: true)

        XCTAssertTrue(admission.offer(sequence: 10, generation: 4))
        XCTAssertEqual(admission.admit(generation: 4), 10)
        XCTAssertEqual(admission.inFlightSequence, 10)
        XCTAssertFalse(admission.offer(sequence: 10, generation: 4))
        XCTAssertTrue(admission.offer(sequence: 11, generation: 4))
        XCTAssertFalse(admission.isArmed)

        XCTAssertTrue(admission.complete(sequence: 10, generation: 4, success: true))
        XCTAssertEqual(admission.pendingSequence, 11)
        XCTAssertTrue(admission.isArmed)
        XCTAssertEqual(admission.admit(generation: 4), 11)
    }

    func testRestoreAfterPreSubmitFailureRearmsTheSameSequence() throws {
        var admission = AndroidMetalDisplayLinkAdmission()
        admission.reset(generation: 8, visible: true)
        XCTAssertTrue(admission.offer(sequence: 21, generation: 8))
        XCTAssertEqual(admission.admit(generation: 8), 21)

        XCTAssertTrue(admission.restore(sequence: 21, generation: 8))
        XCTAssertEqual(admission.pendingSequence, 21)
        XCTAssertNil(admission.inFlightSequence)
        XCTAssertTrue(admission.isArmed)
        XCTAssertEqual(admission.admit(generation: 8), 21)
    }

    func testRetryArmResumesRestoredSameSequenceAfterPause() {
        var admission = AndroidMetalDisplayLinkAdmission()
        admission.reset(generation: 14, visible: true)
        XCTAssertTrue(admission.offer(sequence: 50, generation: 14))
        XCTAssertEqual(admission.admit(generation: 14), 50)

        XCTAssertTrue(admission.restore(sequence: 50, generation: 14))
        admission.pauseCallbacks()
        XCTAssertFalse(admission.isArmed)

        // The retry arm sees the same ready sequence. The duplicate offer
        // remains rejected, then the idempotent resume restores callback
        // admission without duplicating pending work.
        XCTAssertFalse(admission.offer(sequence: 50, generation: 14))
        admission.resumeCallbacks()
        XCTAssertTrue(admission.isArmed)
        XCTAssertEqual(admission.admit(generation: 14), 50)
    }

    func testRetryResumeCannotBypassVisibilityOrGenerationFence() {
        var admission = AndroidMetalDisplayLinkAdmission()
        admission.reset(generation: 15, visible: true)
        XCTAssertTrue(admission.offer(sequence: 60, generation: 15))
        XCTAssertEqual(admission.admit(generation: 15), 60)
        XCTAssertTrue(admission.restore(sequence: 60, generation: 15))
        admission.pauseCallbacks()
        admission.setVisible(false)
        admission.resumeCallbacks()
        XCTAssertFalse(admission.isArmed)
        XCTAssertNil(admission.admit(generation: 15))

        admission.reset(generation: 16, visible: true)
        admission.resumeCallbacks()
        XCTAssertFalse(admission.isArmed)
        XCTAssertFalse(admission.offer(sequence: 60, generation: 15))
        XCTAssertTrue(admission.offer(sequence: 61, generation: 16))
        admission.pauseCallbacks()
        admission.resumeCallbacks()
        XCTAssertTrue(admission.isArmed)
        XCTAssertEqual(admission.admit(generation: 16), 61)
    }

    func testCallbackAdmissionRefreshesPendingSequenceToNewestReadyFrame() {
        var admission = AndroidMetalDisplayLinkAdmission()
        admission.reset(generation: 9, visible: true)

        XCTAssertTrue(admission.offer(sequence: 40, generation: 9))
        // A newer upload can become ready after the main-thread arm turn but
        // before Core Animation invokes the delegate callback.
        XCTAssertTrue(admission.offer(sequence: 41, generation: 9))

        XCTAssertEqual(admission.admit(generation: 9), 41)
        XCTAssertEqual(admission.lastSubmittedSequence, 41)
        XCTAssertNil(admission.pendingSequence)
    }

    func testVisibilityAndGenerationFenceRejectStaleCallbacks() {
        var admission = AndroidMetalDisplayLinkAdmission()
        admission.reset(generation: 12, visible: true)
        XCTAssertTrue(admission.offer(sequence: 30, generation: 12))

        admission.setVisible(false)
        XCTAssertFalse(admission.isArmed)
        XCTAssertNil(admission.admit(generation: 12))

        admission.setVisible(true)
        XCTAssertTrue(admission.isArmed)
        admission.reset(generation: 13, visible: true)
        XCTAssertNil(admission.admit(generation: 12))
        XCTAssertFalse(admission.offer(sequence: 31, generation: 12))
        XCTAssertTrue(admission.offer(sequence: 31, generation: 13))
        admission.invalidate()
        XCTAssertFalse(admission.visible)
        XCTAssertNil(admission.pendingSequence)
        XCTAssertNil(admission.inFlightSequence)
        XCTAssertFalse(admission.isArmed)
    }

    func testClearAdmissionConsumesOneGenerationAndCompletes() {
        var admission = AndroidMetalDisplayLinkClearAdmission()
        admission.reset(generation: 4, visible: true)

        XCTAssertTrue(admission.request(generation: 4))
        XCTAssertEqual(admission.pendingGeneration, 4)
        XCTAssertTrue(admission.isArmed)
        XCTAssertFalse(admission.request(generation: 4))

        XCTAssertTrue(admission.admit(generation: 4))
        XCTAssertNil(admission.pendingGeneration)
        XCTAssertEqual(admission.inFlightGeneration, 4)
        XCTAssertFalse(admission.isArmed)

        XCTAssertTrue(admission.complete(generation: 4, success: true))
        XCTAssertNil(admission.pendingGeneration)
        XCTAssertNil(admission.inFlightGeneration)
        XCTAssertFalse(admission.isArmed)
    }

    func testClearAdmissionRestoresSameGenerationAfterPreSubmitFailure() {
        var admission = AndroidMetalDisplayLinkClearAdmission()
        admission.reset(generation: 8, visible: true)
        XCTAssertTrue(admission.request(generation: 8))
        XCTAssertTrue(admission.admit(generation: 8))

        XCTAssertTrue(admission.restore(generation: 8))
        XCTAssertEqual(admission.pendingGeneration, 8)
        XCTAssertNil(admission.inFlightGeneration)
        XCTAssertTrue(admission.isArmed)
        XCTAssertTrue(admission.admit(generation: 8))
    }

    func testClearAdmissionRetainsHiddenRequestAndFencesVisibilityAndGeneration() {
        var admission = AndroidMetalDisplayLinkClearAdmission()
        admission.reset(generation: 11, visible: false)
        XCTAssertTrue(admission.request(generation: 11))
        XCTAssertFalse(admission.isArmed)
        XCTAssertFalse(admission.admit(generation: 11))

        admission.setVisible(true)
        XCTAssertTrue(admission.isArmed)
        XCTAssertTrue(admission.admit(generation: 11))

        admission.reset(generation: 12, visible: true)
        XCTAssertFalse(admission.complete(generation: 11, success: true))
        XCTAssertFalse(admission.request(generation: 11))
        XCTAssertNil(admission.pendingGeneration)
        XCTAssertNil(admission.inFlightGeneration)
        XCTAssertFalse(admission.isArmed)
    }

    func testClearAdmissionFailedSubmittedCommandRequiresExplicitBoundedRetry() {
        var admission = AndroidMetalDisplayLinkClearAdmission()
        admission.reset(generation: 15, visible: true)
        XCTAssertTrue(admission.request(generation: 15))
        XCTAssertTrue(admission.admit(generation: 15))

        XCTAssertTrue(admission.complete(generation: 15, success: false))
        XCTAssertNil(admission.pendingGeneration)
        XCTAssertNil(admission.inFlightGeneration)
        XCTAssertFalse(admission.isArmed)

        XCTAssertTrue(admission.request(generation: 15))
        admission.pauseCallbacks()
        XCTAssertFalse(admission.isArmed)
        admission.resumeCallbacks()
        XCTAssertTrue(admission.isArmed)
    }

    func testRetainedRedrawAdmissionPresentsStaticIOSurfaceOncePerCallback() {
        var admission = AndroidMetalDisplayLinkRetainedRedrawAdmission()
        admission.reset(generation: 21, visible: true)

        XCTAssertTrue(admission.request(generation: 21))
        XCTAssertTrue(admission.admit(generation: 21))
        XCTAssertFalse(admission.isArmed)
        XCTAssertTrue(admission.complete(generation: 21, success: true))
        XCTAssertNil(admission.pendingGeneration)
        XCTAssertNil(admission.inFlightGeneration)
    }

    func testDisplayLinkOwnsDrawableOnlyForActiveIOSurfaceMode() {
        XCTAssertFalse(
            AndroidMetalDisplayLinkDrawableOwnership.ownsDrawable(
                displayLinkInstalled: true,
                surfaceMode: false
            )
        )
        XCTAssertTrue(
            AndroidMetalDisplayLinkDrawableOwnership.ownsDrawable(
                displayLinkInstalled: true,
                surfaceMode: true
            )
        )
        XCTAssertFalse(
            AndroidMetalDisplayLinkDrawableOwnership.ownsDrawable(
                displayLinkInstalled: false,
                surfaceMode: true
            )
        )
    }

    func testClearIsRequiredForSubmittedDrawableBeforePresentationCallback() {
        XCTAssertTrue(
            AndroidMetalDisplayLinkClearAdmission.requiresClear(
                presented: false,
                submitted: true
            )
        )
        XCTAssertTrue(
            AndroidMetalDisplayLinkClearAdmission.requiresClear(
                presented: true,
                submitted: false
            )
        )
        XCTAssertFalse(
            AndroidMetalDisplayLinkClearAdmission.requiresClear(
                presented: false,
                submitted: false
            )
        )
    }

    func testModeBarrierBlocksMTKDrawUntilMainThreadRetirementAcknowledgement() {
        var barrier = AndroidMetalDisplayLinkModeBarrier()
        barrier.beginIOSurfaceTransition(
            generation: 20,
            displayLinkInstalled: false
        )
        XCTAssertTrue(
            barrier.allowsMTKDraw(
                generation: 20,
                displayLinkInstalled: false
            )
        )

        barrier.beginRawTransition(
            generation: 21,
            displayLinkInstalled: true
        )
        XCTAssertTrue(barrier.retirementPending)
        XCTAssertFalse(
            barrier.allowsMTKDraw(
                generation: 21,
                displayLinkInstalled: true
            )
        )
        XCTAssertFalse(
            barrier.allowsDisplayLinkCallback(
                generation: 21,
                displayLinkInstalled: true,
                clearPending: false
            )
        )

        XCTAssertTrue(barrier.acknowledgeRetirement(generation: 21))
        XCTAssertFalse(barrier.retirementPending)
        XCTAssertTrue(
            barrier.allowsMTKDraw(
                generation: 21,
                displayLinkInstalled: false
            )
        )
    }

    func testModeBarrierFencesQueuedCallbackAndStaleRetirementAck() {
        var barrier = AndroidMetalDisplayLinkModeBarrier()
        barrier.beginIOSurfaceTransition(
            generation: 30,
            displayLinkInstalled: true
        )
        XCTAssertTrue(barrier.retirementPending)
        XCTAssertFalse(
            barrier.allowsDisplayLinkCallback(
                generation: 30,
                displayLinkInstalled: true,
                clearPending: false
            )
        )
        XCTAssertFalse(barrier.acknowledgeRetirement(generation: 29))
        XCTAssertTrue(barrier.acknowledgeRetirement(generation: 30))
        XCTAssertTrue(
            barrier.allowsDisplayLinkCallback(
                generation: 30,
                displayLinkInstalled: true,
                clearPending: false
            )
        )

        barrier.beginRawTransition(
            generation: 31,
            displayLinkInstalled: true
        )
        XCTAssertFalse(
            barrier.allowsDisplayLinkCallback(
                generation: 30,
                displayLinkInstalled: true,
                clearPending: false
            )
        )
        XCTAssertFalse(barrier.acknowledgeRetirement(generation: 30))
    }

    func testModeBarrierAllowsLifecycleClearButBlocksMTKAndThenRetires() {
        var barrier = AndroidMetalDisplayLinkModeBarrier()
        barrier.beginLifecycleClear(
            generation: 40,
            displayLinkInstalled: true
        )
        XCTAssertFalse(
            barrier.allowsMTKDraw(
                generation: 40,
                displayLinkInstalled: true
            )
        )
        XCTAssertTrue(
            barrier.allowsDisplayLinkCallback(
                generation: 40,
                displayLinkInstalled: true,
                clearPending: true
            )
        )
        XCTAssertFalse(
            barrier.allowsDisplayLinkCallback(
                generation: 40,
                displayLinkInstalled: true,
                clearPending: false
            )
        )

        barrier.finishLifecycleClear(
            generation: 40,
            displayLinkInstalled: true
        )
        XCTAssertTrue(barrier.retirementPending)
        XCTAssertFalse(barrier.allowsMTKDraw(generation: 40, displayLinkInstalled: true))
        XCTAssertTrue(barrier.acknowledgeRetirement(generation: 40))
        XCTAssertTrue(barrier.allowsMTKDraw(generation: 40, displayLinkInstalled: false))
    }

    func testModeBarrierInvalidationFencesOldCompletionAcrossSameSizeReinstall() {
        var barrier = AndroidMetalDisplayLinkModeBarrier()
        barrier.beginIOSurfaceTransition(
            generation: 50,
            displayLinkInstalled: true
        )
        XCTAssertTrue(barrier.acknowledgeRetirement(generation: 50))
        XCTAssertTrue(
            barrier.allowsDisplayLinkCallback(
                generation: 50,
                displayLinkInstalled: true,
                clearPending: false
            )
        )

        // Replacing the link for the same drawable dimensions still advances
        // the lifecycle generation. An old submitted completion cannot mutate
        // the newly installed link's admission state.
        barrier.advanceGeneration(51)
        XCTAssertFalse(
            barrier.allowsDisplayLinkCallback(
                generation: 50,
                displayLinkInstalled: true,
                clearPending: false
            )
        )

        barrier.beginIOSurfaceTransition(
            generation: 51,
            displayLinkInstalled: true
        )
        XCTAssertFalse(
            barrier.allowsDisplayLinkCallback(
                generation: 51,
                displayLinkInstalled: true,
                clearPending: false
            )
        )
        XCTAssertTrue(barrier.acknowledgeRetirement(generation: 51))
        XCTAssertTrue(
            barrier.allowsDisplayLinkCallback(
                generation: 51,
                displayLinkInstalled: true,
                clearPending: false
            )
        )
    }
}
