import EmulatorCore
@testable import EmulatorPlatform
import XCTest

final class AndroidRuntimeSerialTests: XCTestCase {
    func testEmptyProfileSerialLeavesDefaultEmulatorPolicyInPlace() throws {
        XCTAssertEqual(
            try AndroidRuntimeSerialNumberPolicy.launchArguments(for: ""),
            []
        )
    }

    func testValidProfileSerialUsesPinnedAndroidSerialOption() throws {
        let serial = "MEOMEO-01._,A"

        XCTAssertEqual(
            try AndroidRuntimeSerialNumberPolicy.launchArguments(for: serial),
            ["-android-serialno", serial]
        )
    }

    func testMalformedASCIIAndNonASCIISerialsFailClosed() {
        for serial in [
            "MEOMEO 01",
            "MEOMEO/01",
            "MEOMEO:01",
            "MEOMEO\u{00E9}01",
            "MEOMEO\u{0000}01"
        ] {
            XCTAssertThrowsError(
                try AndroidRuntimeSerialNumberPolicy.launchArguments(for: serial),
                "Unexpectedly accepted malformed Android serial: \(serial.debugDescription)"
            ) { error in
                guard case OrbitError.message(let message) = error else {
                    return XCTFail("Expected OrbitError.message, got \(error)")
                }
                XCTAssertTrue(message.contains("7-bit ASCII"))
            }
        }
    }

    func testGuestSerialArgumentRemainsSeparateFromADBTransportSerial() throws {
        let session = RuntimeSession(
            deviceID: UUID(),
            processID: 42,
            consolePort: 5554,
            grpcPort: 8554,
            adbServerPort: 5041
        )
        let guestSerial = "MEOMEO-INSTANCE-01"

        XCTAssertEqual(session.adbSerial, "emulator-5554")
        XCTAssertEqual(
            try AndroidRuntimeSerialNumberPolicy.launchArguments(for: guestSerial),
            ["-android-serialno", guestSerial]
        )
        XCTAssertNotEqual(session.adbSerial, guestSerial)
    }
}
