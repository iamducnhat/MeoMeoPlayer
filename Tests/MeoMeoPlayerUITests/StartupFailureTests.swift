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
            "Not enough space to start Android. Available: 15439.41 MB; required: 19660.80 MB. Free at least 4221.39 MB, then try again. Open Runtime Log for details."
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

    func testHomeStartupDecisionPreservesOnlySafeInstalledVariants() {
        let newer = AppModel.guestHomeStartupDecision(
            for: .installedPackageIsNewer(
                installedVersionCode: 2026102506,
                installedVersionName: "0.9.25",
                bundledVersionCode: 2026102505,
                bundledVersionName: "0.9.24"
            )
        )
        XCTAssertEqual(
            newer,
            .keptNewerInstalled(versionCode: 2026102506, versionName: "0.9.25")
        )
        XCTAssertEqual(
            newer?.progressMessage,
            "Kept the newer installed Android home."
        )
        XCTAssertEqual(
            newer?.logMessage,
            "Managed Android Home: kept newer installed Home 0.9.25 (version 2026102506); bundled Home was not installed."
        )

        let sameVersion = AppModel.guestHomeStartupDecision(
            for: .sameVersionDifferentDigest(versionCode: 2026102505, versionName: "0.9.24")
        )
        XCTAssertEqual(
            sameVersion,
            .keptSameVersionInstalled(versionCode: 2026102505, versionName: "0.9.24")
        )
        XCTAssertEqual(
            sameVersion?.progressMessage,
            "Kept the installed Android home version."
        )

        XCTAssertNil(
            AppModel.guestHomeStartupDecision(
                for: .packageVerificationFailed("sha256sum did not match")
            )
        )
        XCTAssertNil(
            AppModel.guestHomeStartupDecision(
                for: .sessionFenceMissing
            )
        )
    }
}
