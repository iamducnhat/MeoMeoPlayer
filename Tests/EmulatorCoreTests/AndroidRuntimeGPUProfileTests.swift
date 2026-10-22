import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

final class AndroidRuntimeGPUProfileTests: XCTestCase {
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
