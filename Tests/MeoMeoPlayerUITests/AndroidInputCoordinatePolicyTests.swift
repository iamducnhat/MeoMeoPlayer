import XCTest
@testable import OrbitApp
@testable import EmulatorCore

final class AndroidInputCoordinatePolicyTests: XCTestCase {
    func testLegacyGrpcPathAllowsRawFrameCoordinatesWithoutOrientationTransform() {
        XCTAssertTrue(
            AndroidCoordinateInputPolicy.allows(
                requiresGuestDisplayOrientation: false,
                hasCurrentTransform: false,
                hasOverrideTransform: false
            )
        )
    }

    func testManagedNativePathRemainsFailClosedUntilTransformIsAvailable() {
        XCTAssertFalse(
            AndroidCoordinateInputPolicy.allows(
                requiresGuestDisplayOrientation: true,
                hasCurrentTransform: false,
                hasOverrideTransform: false
            )
        )
    }

    func testCurrentOrExplicitOldTransformAllowsInputDuringPresentationChange() {
        XCTAssertTrue(
            AndroidCoordinateInputPolicy.allows(
                requiresGuestDisplayOrientation: true,
                hasCurrentTransform: true,
                hasOverrideTransform: false
            )
        )
        XCTAssertTrue(
            AndroidCoordinateInputPolicy.allows(
                requiresGuestDisplayOrientation: true,
                hasCurrentTransform: false,
                hasOverrideTransform: true
            )
        )
    }

    func testGuestDisplayAcceptsFirstMouseWithBoundedDiagnostics() {
        XCTAssertTrue(AndroidInputInteractionPolicy.acceptsFirstMouse)
        XCTAssertEqual(AndroidInputInteractionPolicy.mouseDownDiagnosticBudget, 8)
    }

    func testRelativePointerDownIsSelectedOnlyForActiveCapture() throws {
        let hostPoint = try ControlPoint(x: 0.91, y: 0.17)

        XCTAssertEqual(
            AndroidPointerDownPolicy.event(
                button: .right,
                relativeCaptureActive: true,
                absolutePoint: hostPoint
            ),
            .relativePointerDown(button: .right)
        )
        XCTAssertFalse(
            AndroidPointerDownPolicy.allowsAbsoluteFallback(relativeCaptureActive: true)
        )
        XCTAssertEqual(
            AndroidPointerDownPolicy.event(
                button: .right,
                relativeCaptureActive: false,
                absolutePoint: hostPoint
            ),
            .pointerDown(button: .right, at: hostPoint)
        )
        XCTAssertTrue(
            AndroidPointerDownPolicy.allowsAbsoluteFallback(relativeCaptureActive: false)
        )
        XCTAssertNil(
            AndroidPointerDownPolicy.event(
                button: .right,
                relativeCaptureActive: false,
                absolutePoint: nil
            )
        )
    }

    func testCaptureReleaseFenceTracksButtonSequencesAndFreshNormalDowns() {
        var ledger = AndroidRelativePointerButtonLedger()

        ledger.recordDown(button: .left, captureEpoch: 7)
        XCTAssertTrue(
            ledger.consumeRelease(
                button: .left,
                captureActive: false,
                currentCaptureEpoch: 7
            )
        )

        ledger.recordDown(button: .right, captureEpoch: 7)
        XCTAssertFalse(
            ledger.consumeRelease(
                button: .right,
                captureActive: true,
                currentCaptureEpoch: 7
            )
        )

        // Focus loss can release capture before a physical up arrives. A
        // fresh uncaptured down must clear that button's old epoch so its
        // ordinary up remains an ordinary release.
        ledger.recordDown(button: .left, captureEpoch: 8)
        ledger.recordDown(button: .left, captureEpoch: nil)
        XCTAssertFalse(
            ledger.consumeRelease(
                button: .left,
                captureActive: false,
                currentCaptureEpoch: nil
            )
        )

        ledger.recordDown(button: .right, captureEpoch: 9)
        ledger.reset()
        XCTAssertFalse(
            ledger.consumeRelease(
                button: .right,
                captureActive: false,
                currentCaptureEpoch: nil
            )
        )
    }
}
