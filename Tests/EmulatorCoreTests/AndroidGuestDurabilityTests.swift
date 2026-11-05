import Foundation
import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

final class AndroidGuestDurabilityTests: XCTestCase {
    func testDurabilityBarrierAcceptsOnlyCompleteSuccessfulBootIDConfirmation() {
        let bootID = "62c3b5cb-d2c7-4a22-9c73-5ee5c5d4e0af"
        let success = ProcessResult(
            stdout: Data("drained\n__MEOMEO_GUEST_DURABILITY_OK__=\(bootID)\n".utf8),
            status: 0
        )
        XCTAssertEqual(AndroidGuestDurabilityBarrier.verifiedBootID(from: success), bootID)

        let failedCommand = ProcessResult(
            stdout: Data("__MEOMEO_GUEST_DURABILITY_OK__=\(bootID)\n".utf8),
            status: 1
        )
        XCTAssertNil(AndroidGuestDurabilityBarrier.verifiedBootID(from: failedCommand))
        XCTAssertTrue(AndroidGuestDurabilityBarrier.failureDiagnostic(for: failedCommand).contains("status 1"))

        let missingMarker = ProcessResult(stdout: Data("boot completed\n".utf8), status: 0)
        XCTAssertNil(AndroidGuestDurabilityBarrier.verifiedBootID(from: missingMarker))

        let truncated = ProcessResult(
            stdout: Data("__MEOMEO_GUEST_DURABILITY_OK__=\(bootID)\n".utf8),
            status: 0,
            stdoutTruncated: true
        )
        XCTAssertNil(AndroidGuestDurabilityBarrier.verifiedBootID(from: truncated))
    }

    func testCloneReceiptRecordsInheritedSourceWithoutInventingGuestSession() throws {
        let sourceID = UUID()
        let sourceEpoch = UUID()
        let cloneID = UUID()
        let sourceRuntime = URL(fileURLWithPath: "/tmp/instances/source/runtime", isDirectory: true)
        var configuration = DeviceConfiguration()
        configuration.memoryMB = 2048
        let fingerprint = try AndroidGuestDurabilityReceipt.configurationFingerprint(of: configuration)
        let source = AndroidGuestDurabilityReceipt(
            deviceID: sourceID,
            sessionEpoch: sourceEpoch,
            status: .verified,
            guestBootID: "62c3b5cb-d2c7-4a22-9c73-5ee5c5d4e0af",
            avdName: "source-avd",
            runtimeDirectory: sourceRuntime,
            configurationFingerprint: fingerprint
        )

        let cloneRuntime = URL(fileURLWithPath: "/tmp/instances/clone/runtime", isDirectory: true)
        let clone = source.inheritedClone(to: cloneID, avdName: "clone-avd", runtimeDirectory: cloneRuntime)
        XCTAssertEqual(clone.deviceID, cloneID)
        XCTAssertNil(clone.sessionEpoch)
        XCTAssertEqual(clone.status, .verified)
        XCTAssertEqual(clone.inheritedFromDeviceID, sourceID)
        XCTAssertEqual(clone.inheritedFromSessionEpoch, sourceEpoch)
        XCTAssertEqual(clone.avdName, "clone-avd")
        XCTAssertEqual(clone.runtimeDirectory?.standardizedFileURL, cloneRuntime.standardizedFileURL)
        XCTAssertEqual(clone.configurationFingerprint, fingerprint)

        let decoded = try JSONDecoder().decode(AndroidGuestDurabilityReceipt.self, from: JSONEncoder().encode(clone))
        XCTAssertEqual(decoded, clone)
    }

    func testConfigurationFingerprintIsDeterministicAndRejectsNonFiniteValues() throws {
        var first = DeviceConfiguration()
        first.advanced = ["z": .string("last"), "a": .number(1)]
        var second = DeviceConfiguration()
        second.advanced = ["a": .number(1), "z": .string("last")]
        XCTAssertEqual(
            try AndroidGuestDurabilityReceipt.configurationFingerprint(of: first),
            try AndroidGuestDurabilityReceipt.configurationFingerprint(of: second)
        )

        first.fontScale = .nan
        XCTAssertThrowsError(try AndroidGuestDurabilityReceipt.configurationFingerprint(of: first))
    }
}
