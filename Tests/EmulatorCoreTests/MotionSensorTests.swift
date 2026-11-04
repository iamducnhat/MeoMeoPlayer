import Foundation
import XCTest
@testable import EmulatorCore

final class MotionSensorTests: XCTestCase {
    func testAccelerationAndGyroscopeExposeExplicitUnits() throws {
        let acceleration = try MotionSensorReading(sensor: .acceleration, x: 0, y: 0, z: 9.80665)
        let gyroscope = try MotionSensorReading(sensor: .gyroscope, x: 0.1, y: -0.2, z: 0.3)

        XCTAssertEqual(acceleration.unit, .metersPerSecondSquared)
        XCTAssertEqual(gyroscope.unit, .radiansPerSecond)
        XCTAssertEqual(acceleration.vector.components, [0, 0, 9.80665])
    }

    func testVectorRejectsNonFiniteAndSensorBoundViolations() throws {
        XCTAssertThrowsError(try MotionSensorVector(x: .nan, y: 0, z: 0)) { error in
            guard case .nonFiniteVector(let component, let value) = error as? MotionSensorError else {
                return XCTFail("Expected a non-finite component failure, got \(error)")
            }
            XCTAssertEqual(component, "x")
            XCTAssertTrue(value.isNaN)
        }
        XCTAssertThrowsError(
            try MotionSensorReading(
                sensor: .gyroscope,
                x: MotionSensorLimits.maximumGyroscopeRadiansPerSecond + 0.001,
                y: 0,
                z: 0
            )
        ) { error in
            guard case .componentOutOfRange(let sensor, let component, _, let maximum) = error as? MotionSensorError else {
                return XCTFail("Expected a gyroscope component bound failure, got \(error)")
            }
            XCTAssertEqual(sensor, .gyroscope)
            XCTAssertEqual(component, "x")
            XCTAssertEqual(maximum, MotionSensorLimits.maximumGyroscopeRadiansPerSecond)
        }
    }

    func testRateAndPulseDurationAreBounded() throws {
        XCTAssertNoThrow(try MotionSensorRate(hz: MotionSensorLimits.minimumRateHz))
        XCTAssertNoThrow(try MotionSensorRate(hz: MotionSensorLimits.maximumRateHz))
        XCTAssertThrowsError(try MotionSensorRate(hz: 0))
        XCTAssertThrowsError(try MotionSensorRate(hz: .infinity))
        XCTAssertThrowsError(
            try MotionSensorShakePulse(
                amplitude: try MotionSensorVector(x: 1, y: 0, z: 0),
                durationMilliseconds: MotionSensorLimits.maximumPulseDurationMilliseconds + 1
            )
        )
        XCTAssertThrowsError(
            try MotionSensorShakePulse(
                amplitude: try MotionSensorVector(x: 1, y: 0, z: 0),
                rateHz: MotionSensorLimits.maximumRateHz + 1
            )
        )
    }

    func testReadingAndResponseRoundTripWithUnitsDerivedFromSensor() throws {
        let reading = try MotionSensorReading(sensor: .acceleration, x: 1.25, y: -2.5, z: 9.75)
        let response = MotionSensorBridgeResponse(
            requestID: "sensor-1",
            operation: .get,
            sensor: .acceleration,
            status: .ok,
            reading: reading,
            message: "getSensor returned the emulator service value"
        )
        let encoded = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(MotionSensorBridgeResponse.self, from: encoded)

        XCTAssertEqual(decoded, response)
        XCTAssertEqual(decoded.unit, .metersPerSecondSquared)
        XCTAssertEqual(decoded.reading?.unit, .metersPerSecondSquared)
        XCTAssertTrue(decoded.succeeded)
    }

    func testServiceFailureResponseRemainsExplicit() {
        let response = MotionSensorBridgeResponse(
            requestID: "sensor-2",
            operation: .get,
            sensor: .gyroscope,
            status: .error,
            rpcCode: "DISABLED",
            message: "getSensor returned DISABLED for gyroscope"
        )

        XCTAssertFalse(response.succeeded)
        XCTAssertEqual(response.rpcCode, "DISABLED")
        XCTAssertEqual(response.status, .error)
    }
}
