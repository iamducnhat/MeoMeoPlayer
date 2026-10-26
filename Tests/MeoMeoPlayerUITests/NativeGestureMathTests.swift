import XCTest
@testable import OrbitApp

final class NativeGestureMathTests: XCTestCase {
    func testPreciseTrackpadPreservesHorizontalVerticalFractions() {
        var accumulator = NativeScrollDeltaAccumulator()

        XCTAssertEqual(
            accumulator.consume(
                deltaX: 0.25,
                deltaY: -0.25,
                sensitivity: 2,
                inverted: false,
                precise: true
            ),
            NativeScrollDelta(x: 1, y: -1)
        )
        XCTAssertEqual(accumulator.remainderX, 0, accuracy: 0.000_001)
        XCTAssertEqual(accumulator.remainderY, 0, accuracy: 0.000_001)
    }

    func testMomentumStartsWithFreshRemainderAndFinalSampleIsDelivered() {
        var accumulator = NativeScrollDeltaAccumulator()
        accumulator.beginIfNeeded(phase: .began, momentumPhase: .none)

        XCTAssertEqual(
            accumulator.consume(
                deltaX: 0.2,
                deltaY: -0.2,
                sensitivity: 1,
                inverted: false,
                precise: true
            ),
            NativeScrollDelta(x: 0, y: 0)
        )
        XCTAssertEqual(
            accumulator.consume(
                deltaX: 0.3,
                deltaY: -0.3,
                sensitivity: 1,
                inverted: false,
                precise: true
            ),
            NativeScrollDelta(x: 1, y: -1)
        )

        // The final changed sample is processed before its phase closes.
        XCTAssertEqual(
            accumulator.consume(
                deltaX: 0.25,
                deltaY: -0.25,
                sensitivity: 1,
                inverted: false,
                precise: true
            ),
            NativeScrollDelta(x: 0, y: 0)
        )
        accumulator.finishIfNeeded(phase: .ended, momentumPhase: .none)

        // Momentum begins after the finger stream ended and must not inherit
        // the discarded 0.5-unit tail from that first stream.
        accumulator.beginIfNeeded(phase: .none, momentumPhase: .began)
        XCTAssertEqual(
            accumulator.consume(
                deltaX: 0.25,
                deltaY: -0.25,
                sensitivity: 1,
                inverted: false,
                precise: true
            ),
            NativeScrollDelta(x: 0, y: 0)
        )
        XCTAssertEqual(accumulator.remainderX, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(accumulator.remainderY, -0.5, accuracy: 0.000_001)
        accumulator.finishIfNeeded(phase: .none, momentumPhase: .cancelled)
        XCTAssertEqual(accumulator.remainderX, 0, accuracy: 0.000_001)
        XCTAssertEqual(accumulator.remainderY, 0, accuracy: 0.000_001)
    }

    func testNonPreciseMouseWheelUsesThe120UnitWireContract() {
        var accumulator = NativeScrollDeltaAccumulator()

        XCTAssertEqual(
            accumulator.consume(
                deltaX: 1,
                deltaY: -1,
                sensitivity: 1,
                inverted: false,
                precise: false
            ),
            NativeScrollDelta(x: 120, y: -120)
        )
        XCTAssertEqual(
            accumulator.consume(
                deltaX: 0.25,
                deltaY: 0,
                sensitivity: 1,
                inverted: true,
                precise: false
            ),
            NativeScrollDelta(x: -30, y: 0)
        )
    }

    func testPinchAccumulatorUsesSignedContinuousMagnificationAndExactFinish() {
        var accumulator = NativePinchRadiusAccumulator(radius: nil)
        XCTAssertEqual(accumulator.begin(configuredRadius: 0.1), 0.1, accuracy: 0.000_001)
        XCTAssertEqual(accumulator.update(signedMagnification: 0.5) ?? -1, 0.15, accuracy: 0.000_001)
        XCTAssertEqual(accumulator.update(signedMagnification: -0.2) ?? -1, 0.12, accuracy: 0.000_001)
        XCTAssertEqual(accumulator.finish() ?? -1, 0.12, accuracy: 0.000_001)
        XCTAssertNil(accumulator.update(signedMagnification: 0.1))
    }
}
