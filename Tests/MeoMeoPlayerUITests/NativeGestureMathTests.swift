import XCTest
@testable import OrbitApp

final class NativeGestureMathTests: XCTestCase {
    func testScrollAccumulatorPreservesFractionalDeltasAndAppliesSensitivityOnce() {
        var accumulator = NativeScrollDeltaAccumulator()
        XCTAssertEqual(
            accumulator.consume(deltaX: 0.25, deltaY: -0.25, sensitivity: 2, inverted: false),
            NativeScrollDelta(x: 0, y: 0)
        )
        XCTAssertEqual(
            accumulator.consume(deltaX: 0.25, deltaY: -0.25, sensitivity: 2, inverted: false),
            NativeScrollDelta(x: 1, y: -1)
        )
        XCTAssertEqual(accumulator.remainderX, 0, accuracy: 0.000_001)
        XCTAssertEqual(accumulator.remainderY, 0, accuracy: 0.000_001)

        accumulator.reset()
        XCTAssertEqual(
            accumulator.consume(deltaX: 1, deltaY: 0, sensitivity: 1, inverted: true),
            NativeScrollDelta(x: -1, y: 0)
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
