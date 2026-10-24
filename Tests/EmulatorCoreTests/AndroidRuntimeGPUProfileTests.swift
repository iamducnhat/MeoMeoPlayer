import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

final class AndroidRuntimeGPUProfileTests: XCTestCase {
    func testNativeIOSurfacePreflightAllowsTypical4KDisplay() throws {
        XCTAssertNoThrow(
            try AndroidRuntimeIOSurfacePreflight.validate(
                width: 3_840,
                height: 2_160,
                nativeTransportSelected: true
            )
        )
    }

    func testNativeIOSurfacePreflightRejects8KDisplayWithReadableBudget() {
        XCTAssertThrowsError(
            try AndroidRuntimeIOSurfacePreflight.validate(
                width: 7_680,
                height: 4_320,
                nativeTransportSelected: true
            )
        ) { error in
            guard case OrbitError.message(let message) = error else {
                return XCTFail("Expected a readable OrbitError message, got \(error)")
            }
            XCTAssertTrue(message.contains("7680×4320"))
            XCTAssertTrue(message.contains("398131200 bytes"))
            XCTAssertTrue(message.contains("134217728-byte resident budget"))
        }
    }

    func testNativeIOSurfacePreflightAllowsLargestWholePixelLowerBound() throws {
        // 4,097 × 2,730 = 11,184,810 pixels, the largest whole-pixel count
        // whose three-slot RGBA arithmetic remains within 128 MiB. It leaves
        // 8 bytes unused because 128 MiB is not divisible by 12. This checks
        // only the conservative arithmetic guard; IOSurfaceGetAllocSize
        // remains authoritative for row stride and alignment.
        XCTAssertNoThrow(
            try AndroidRuntimeIOSurfacePreflight.validate(
                width: 4_097,
                height: 2_730,
                nativeTransportSelected: true
            )
        )
    }

    func testNativeIOSurfacePreflightRejectsJustOverLargestWholePixelBoundary() {
        XCTAssertThrowsError(
            try AndroidRuntimeIOSurfacePreflight.validate(
                width: 4_097,
                height: 2_731,
                nativeTransportSelected: true
            )
        ) { error in
            guard case OrbitError.message(let message) = error else {
                return XCTFail("Expected a readable OrbitError message, got \(error)")
            }
            XCTAssertTrue(message.contains("4097×2731"))
            XCTAssertTrue(message.contains("134266884 bytes"))
        }
    }

    func testNativeIOSurfacePreflightRejectsArithmeticOverflow() {
        XCTAssertThrowsError(
            try AndroidRuntimeIOSurfacePreflight.validate(
                width: Int.max,
                height: Int.max,
                nativeTransportSelected: true
            )
        ) { error in
            guard case OrbitError.message(let message) = error else {
                return XCTFail("Expected a readable OrbitError message, got \(error)")
            }
            XCTAssertTrue(message.contains("checked integer range"))
        }
    }

    func testNativeIOSurfacePreflightDoesNotChangeGenericDisplayValidation() throws {
        XCTAssertNoThrow(
            try AndroidRuntimeIOSurfacePreflight.validate(
                width: 7_680,
                height: 4_320,
                nativeTransportSelected: false
            )
        )
    }

    func testProfileFingerprintIsStableForEquivalentValues() throws {
        let first = GuestGPUProfile(mode: .high, presetID: "adreno_740")
        let second = GuestGPUProfile(mode: .high, presetID: "adreno_740")
        XCTAssertEqual(
            try AndroidRuntimeGPUProfilePolicy.fingerprint(for: first),
            try AndroidRuntimeGPUProfilePolicy.fingerprint(for: second)
        )
    }

    func testLegacyAutomaticReceiptKeepsQuickBoot() throws {
        let profile = GuestGPUProfile()
        let fingerprint = try AndroidRuntimeGPUProfilePolicy.fingerprint(for: profile)
        XCTAssertFalse(
            AndroidRuntimeGPUProfilePolicy.shouldBlockSnapshotLoad(
                appliedFingerprint: nil,
                requestedFingerprint: fingerprint,
                profile: profile
            )
        )
        XCTAssertEqual(
            AndroidRuntimeGPUProfilePolicy.snapshotArguments(
                profile: profile,
                quickBoot: true,
                snapshotLoadBlocked: false
            ),
            []
        )
    }

    func testExplicitProfileNeverLoadsOrSavesQuickBootSnapshot() {
        let profile = GuestGPUProfile(mode: .ultra, presetID: "adreno_850")
        XCTAssertTrue(
            AndroidRuntimeGPUProfilePolicy.shouldBlockSnapshotLoad(
                appliedFingerprint: nil,
                requestedFingerprint: "untrusted",
                profile: profile
            )
        )
        XCTAssertEqual(
            AndroidRuntimeGPUProfilePolicy.snapshotArguments(
                profile: profile,
                quickBoot: true,
                snapshotLoadBlocked: false
            ),
            ["-no-snapshot"]
        )
    }

    func testChangedProfileBlocksLoadingWithoutDeletingUserdata() throws {
        let automatic = GuestGPUProfile()
        let explicit = GuestGPUProfile(mode: .high, presetID: "adreno_740")
        let automaticFingerprint = try AndroidRuntimeGPUProfilePolicy.fingerprint(for: automatic)
        let explicitFingerprint = try AndroidRuntimeGPUProfilePolicy.fingerprint(for: explicit)
        XCTAssertNotEqual(automaticFingerprint, explicitFingerprint)
        XCTAssertTrue(
            AndroidRuntimeGPUProfilePolicy.shouldBlockSnapshotLoad(
                appliedFingerprint: automaticFingerprint,
                requestedFingerprint: explicitFingerprint,
                profile: explicit
            )
        )
        XCTAssertEqual(
            AndroidRuntimeGPUProfilePolicy.snapshotArguments(
                profile: automatic,
                quickBoot: true,
                snapshotLoadBlocked: true
            ),
            ["-no-snapshot-load"]
        )
    }
}
