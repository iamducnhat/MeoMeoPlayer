import XCTest
@testable import OrbitApp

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
}
