import XCTest
@testable import OrbitApp

final class StartupFailureTests: XCTestCase {
    func testDiskSpaceFailureUsesExactValuesFromOwnedEmulatorLog() {
        let message = AppModel.startupFailureMessage(
            fallback: "The Android process exited before it finished starting.",
            logTail: """
            INFO | Checking system compatibility
            FATAL | Not enough space to create userdata partition. Available: 15439.41 MB at /tmp/device.avd, need 19660.80 MB.
            """
        )

        XCTAssertEqual(
            message,
            "Not enough disk space to start Android: 15439.41 MB is available and 19660.80 MB is needed for userdata. Free at least 4221.39 MB, then try again. Your Android data is intact. Open Runtime Log for details."
        )
    }

    func testUnknownFailureKeepsFallbackAndIgnoresUnrelatedBoundedLogTail() {
        let message = AppModel.startupFailureMessage(
            fallback: "The Android process exited before it finished starting.",
            logTail: String(repeating: "unrelated diagnostic output\n", count: 2_500)
        )

        XCTAssertEqual(message, "The Android process exited before it finished starting.")
    }

    func testUnrelatedStartupFailureDoesNotReuseAStaleDiskSpaceLog() {
        let message = AppModel.startupFailureMessage(
            fallback: "The managed Android artifact could not be verified.",
            logTail: "FATAL | Not enough space to create userdata partition. Available: 15439.41 MB, need 19660.80 MB."
        )

        XCTAssertEqual(message, "The managed Android artifact could not be verified.")
    }
}
