import XCTest
@testable import EmulatorCore

final class RelativeMousePolicyTests: XCTestCase {
    private func geometry(
        width: Double = 1_600,
        height: Double = 900,
        scale: Double = 1,
        orientation: RelativeMouseOrientation = .portrait
    ) throws -> RelativeMouseGeometry {
        try RelativeMouseGeometry(
            width: width,
            height: height,
            backingScale: scale,
            orientation: orientation
        )
    }

    func testRelativeDeltaUsesBackingShortEdgeAndPreservesPlannerContract() throws {
        let policy = try RelativeMousePolicy(sensitivity: 1)
        let landscape = try geometry()
        let portrait = try geometry(width: 900, height: 1_600)

        let landscapeVector = try XCTUnwrap(
            policy.vector(
                for: try RelativeMouseDelta(x: 90, y: 0),
                geometry: landscape
            )
        )
        let portraitVector = try XCTUnwrap(
            policy.vector(
                for: try RelativeMouseDelta(x: 90, y: 0),
                geometry: portrait
            )
        )

        // Both 90-pixel movements are one tenth of their display's short
        // edge, so ControlPlanner receives the same normalized aim delta.
        XCTAssertEqual(landscapeVector.x, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(landscapeVector.y, 0, accuracy: 0.000_001)
        XCTAssertEqual(portraitVector.x, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(portraitVector.y, 0, accuracy: 0.000_001)
    }

    func testBackingScaleAndOrientationAreAppliedBeforeNormalization() throws {
        let policy = try RelativeMousePolicy(sensitivity: 1)
        let rotated = try geometry(
            width: 1_000,
            height: 500,
            scale: 2,
            orientation: .landscapeLeft
        )

        // AppKit +y is converted to content +y-down by the host coordinator;
        // this sample is already in that pure-policy coordinate convention.
        let vector = try XCTUnwrap(
            policy.vector(
                for: try RelativeMouseDelta(x: 0, y: 50),
                geometry: rotated
            )
        )

        // 50 points * 2 backing pixels, rotated to +x, over a 1,000 pixel
        // short edge gives 0.1 in the planner's normalized units.
        XCTAssertEqual(vector.x, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(vector.y, 0, accuracy: 0.000_001)
    }

    func testPortraitDeltaPreservesTheUpperLeftPositiveYContract() throws {
        let policy = try RelativeMousePolicy(sensitivity: 1)
        let vector = try XCTUnwrap(
            policy.vector(
                for: try RelativeMouseDelta(x: 0, y: 90),
                geometry: geometry()
            )
        )

        // The AppKit helper forwards NSEvent.deltaY directly, matching GLFW's
        // Cocoa virtual cursor and the guest's top-left positive-y contract.
        XCTAssertEqual(vector.x, 0, accuracy: 0.000_001)
        XCTAssertEqual(vector.y, 0.1, accuracy: 0.000_001)
    }

    func testDeadzoneIsRadialAndLargeSamplesAreBounded() throws {
        let geometry = try geometry(width: 1_000, height: 500)
        let policy = try RelativeMousePolicy(sensitivity: 8, deadzone: 0.1)

        XCTAssertNil(
            policy.vector(
                for: try RelativeMouseDelta(x: 40, y: 0),
                geometry: geometry
            )
        )

        let vector = try XCTUnwrap(
            policy.vector(
                for: try RelativeMouseDelta(x: 50, y: 50),
                geometry: geometry
            )
        )
        XCTAssertEqual(vector.x, vector.y, accuracy: 0.000_001)
        XCTAssertGreaterThan(vector.x, 0)
        XCTAssertLessThanOrEqual(abs(vector.x), 1)
        XCTAssertLessThanOrEqual(abs(vector.y), 1)

        let huge = try XCTUnwrap(
            policy.vector(
                for: try RelativeMouseDelta(x: 10_000, y: -10_000),
                geometry: geometry
            )
        )
        XCTAssertEqual(huge.x, 1, accuracy: 0.000_001)
        XCTAssertEqual(huge.y, -1, accuracy: 0.000_001)
    }

    func testCaptureRequiresExplicitOptInFocusAndRelativeMode() throws {
        let geometry = try geometry()
        let relative = try RelativeMousePolicy()
        let absolute = try RelativeMousePolicy(mode: .absolute)
        var state = RelativeMouseState()

        XCTAssertEqual(
            state.begin(
                geometry: geometry,
                policy: relative,
                userOptIn: false,
                focused: true
            ),
            .ignored(.userOptInRequired)
        )
        XCTAssertFalse(state.isCaptured)

        XCTAssertEqual(
            state.begin(
                geometry: geometry,
                policy: relative,
                userOptIn: true,
                focused: false
            ),
            .ignored(.notFocused)
        )
        XCTAssertFalse(state.isCaptured)

        XCTAssertEqual(
            state.begin(
                geometry: geometry,
                policy: absolute,
                userOptIn: true,
                focused: true
            ),
            .ignored(.unsupportedMode)
        )
        XCTAssertFalse(state.isCaptured)
        XCTAssertNil(
            absolute.vector(
                for: try RelativeMouseDelta(x: 90, y: 0),
                geometry: geometry
            )
        )
    }

    func testDeltaEpochAndReleaseLifecycleAreFailClosed() throws {
        let geometry = try geometry()
        let policy = try RelativeMousePolicy()
        var state = RelativeMouseState()

        guard case .began(let epoch) = state.begin(
            geometry: geometry,
            policy: policy,
            userOptIn: true,
            focused: true
        ) else {
            return XCTFail("relative capture did not begin")
        }
        XCTAssertGreaterThan(epoch, 0)

        guard case .delta(let deltaEpoch, let vector) = state.receive(
            try RelativeMouseDelta(x: 90, y: 0),
            policy: policy,
            expectedEpoch: epoch
        ) else {
            return XCTFail("active relative capture did not emit a typed delta")
        }
        XCTAssertEqual(deltaEpoch, epoch)
        XCTAssertEqual(vector.x, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(state.accumulatedDelta.x, 90, accuracy: 0.000_001)

        XCTAssertEqual(
            state.receive(
                try RelativeMouseDelta(x: 90, y: 0),
                policy: policy,
                expectedEpoch: epoch &+ 1
            ),
            .ignored(.staleEpoch)
        )

        XCTAssertEqual(
            state.release(reason: .focusLost),
            .released(reason: .focusLost, epoch: epoch)
        )
        XCTAssertFalse(state.isCaptured)
        XCTAssertEqual(state.accumulatedDelta, .zero)
        XCTAssertEqual(
            state.receive(try RelativeMouseDelta(x: 90, y: 0), policy: policy),
            .ignored(.notCaptured)
        )
    }

    func testOrientationAndResetInvalidateTheCurrentCapture() throws {
        let portrait = try geometry(orientation: .portrait)
        let landscape = try geometry(orientation: .landscapeLeft)
        let policy = try RelativeMousePolicy()
        var state = RelativeMouseState()

        guard case .began(let epoch) = state.begin(
            geometry: portrait,
            policy: policy,
            userOptIn: true,
            focused: true
        ) else {
            return XCTFail("relative capture did not begin")
        }

        XCTAssertEqual(
            state.updateGeometry(landscape),
            .released(reason: .orientationChanged, epoch: epoch)
        )
        XCTAssertFalse(state.isCaptured)
        XCTAssertEqual(state.geometry, landscape)

        guard case .began(let nextEpoch) = state.begin(
            geometry: landscape,
            policy: policy,
            userOptIn: true,
            focused: true
        ) else {
            return XCTFail("capture did not restart after orientation release")
        }
        XCTAssertNotEqual(nextEpoch, epoch)

        XCTAssertEqual(
            state.reset(reason: .editorActivated),
            .released(reason: .editorActivated, epoch: nextEpoch)
        )
        XCTAssertNil(state.geometry)
        XCTAssertFalse(state.isCaptured)
        XCTAssertEqual(
            state.reset(reason: .stopped),
            .ignored(.notCaptured)
        )
    }
}
