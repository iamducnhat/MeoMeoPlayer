import CryptoKit
import EmulatorCore
import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedInputTopologyPromotionTests: XCTestCase {
    func testAcceptedReviewBindsTheExplicitMixedInputContractToEvidence() throws {
        let fixture = try ManagedInputTopologyFixture()
        defer { fixture.remove() }

        let evidenceURL = fixture.parent.appendingPathComponent("wheel-rotate-evidence.json")
        let evidence = fixture.evidence()
        try fixture.writeJSON(evidence, to: evidenceURL)

        let review = ManagedInputTopologyPromotion.Review(
            releaseID: fixture.candidate.releaseID,
            manifestSHA256: fixture.candidate.manifestSHA256,
            hostProvenanceSHA256: fixture.candidate.manifest.hostSourceProvenance.sha256,
            engineSHA256: fixture.candidate.engineSHA256,
            imageInventorySHA256: fixture.imageInventorySHA256,
            contract: .explicitMixedInputV1,
            evidencePath: evidenceURL.path,
            evidenceSHA256: try fixture.sha256(evidenceURL)
        )
        let receiptURL = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(
            for: fixture.candidate.root
        )
        try fixture.writeJSON(review, to: receiptURL)

        let accepted = try ManagedInputTopologyPromotion.loadAcceptedReview(
            at: receiptURL,
            for: fixture.candidate
        )

        XCTAssertEqual(accepted, review)
        XCTAssertEqual(accepted?.contract, .explicitMixedInputV1)
        XCTAssertEqual(accepted?.touchDeviceCount, 11)
        XCTAssertEqual(accepted?.touchOwner, "host_launch")
    }

    func testReceiptIfPresentResolvesThePackageStemSibling() throws {
        let fixture = try ManagedInputTopologyFixture()
        defer { fixture.remove() }

        let expected = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(
            for: fixture.candidate.root
        )
        try Data(#"{}"#.utf8).write(to: expected, options: [.atomic])

        let discovered = try ManagedInputTopologyPromotion.receiptIfPresent(
            for: fixture.candidate.root
        )

        XCTAssertEqual(discovered?.standardizedFileURL, expected.standardizedFileURL)
        XCTAssertEqual(discovered?.lastPathComponent, "MeoMeoAndroid.input-topology.json")
    }

    func testReceiptIfPresentRejectsAnAdjacentNonRegularPath() throws {
        let fixture = try ManagedInputTopologyFixture()
        defer { fixture.remove() }

        let receipt = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(
            for: fixture.candidate.root
        )
        try FileManager.default.createDirectory(at: receipt, withIntermediateDirectories: false)

        XCTAssertThrowsError(
            try ManagedInputTopologyPromotion.receiptIfPresent(for: fixture.candidate.root)
        ) { error in
            guard case ManagedInputTopologyPromotion.Error.receiptNotRegular(let path) = error else {
                return XCTFail("Expected a non-regular sibling receipt to fail closed, got \(error)")
            }
            XCTAssertEqual(path.standardizedFileURL, receipt.standardizedFileURL)
        }
    }

    func testUnknownReceiptSchemaKeepsStockCompatibilityPath() throws {
        let fixture = try ManagedInputTopologyFixture()
        defer { fixture.remove() }

        let receiptURL = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(
            for: fixture.candidate.root
        )
        try Data(#"{"schema":"meomeoplayer.managed-host-input-topology-promotion.v2"}"#.utf8)
            .write(to: receiptURL, options: [.atomic])

        XCTAssertNil(
            try ManagedInputTopologyPromotion.loadAcceptedReview(
                at: receiptURL,
                for: fixture.candidate
            )
        )
    }

    func testEvidenceIdentityMutationFailsClosed() throws {
        let fixture = try ManagedInputTopologyFixture()
        defer { fixture.remove() }

        let evidenceURL = fixture.parent.appendingPathComponent("wheel-rotate-evidence.json")
        var evidence = fixture.evidence()
        evidence = .init(
            eligible: evidence.eligible,
            releaseID: evidence.releaseID,
            manifestSHA256: String(repeating: "f", count: 64),
            engineSHA256: evidence.engineSHA256,
            imageInventorySHA256: evidence.imageInventorySHA256,
            hostGPUVerified: evidence.hostGPUVerified,
            wheelRelAxisVerified: evidence.wheelRelAxisVerified,
            touchDeviceCount: evidence.touchDeviceCount,
            tapVerified: evidence.tapVerified,
            dragVerified: evidence.dragVerified,
            keyboardVerified: evidence.keyboardVerified,
            restartVerified: evidence.restartVerified
        )
        try fixture.writeJSON(evidence, to: evidenceURL)

        let review = ManagedInputTopologyPromotion.Review(
            releaseID: fixture.candidate.releaseID,
            manifestSHA256: fixture.candidate.manifestSHA256,
            hostProvenanceSHA256: fixture.candidate.manifest.hostSourceProvenance.sha256,
            engineSHA256: fixture.candidate.engineSHA256,
            imageInventorySHA256: fixture.imageInventorySHA256,
            contract: .explicitMixedInputV1,
            evidencePath: evidenceURL.path,
            evidenceSHA256: try fixture.sha256(evidenceURL)
        )
        let receiptURL = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(
            for: fixture.candidate.root
        )
        try fixture.writeJSON(review, to: receiptURL)

        XCTAssertThrowsError(
            try ManagedInputTopologyPromotion.loadAcceptedReview(
                at: receiptURL,
                for: fixture.candidate
            )
        ) { error in
            guard case ManagedInputTopologyPromotion.Error.identityMismatch(
                let field,
                _,
                _
            ) = error else {
                return XCTFail("Expected an evidence identity mismatch, got \(error)")
            }
            XCTAssertEqual(field, "evidence.manifest_sha256")
        }
    }
}

private final class ManagedInputTopologyFixture {
    let parent: URL
    let packageRoot: URL
    let candidate: VerifiedManagedAndroidSystem
    let imageInventorySHA256: String
    private let encoder = JSONEncoder()

    init() throws {
        let fileManager = FileManager.default
        parent = fileManager.temporaryDirectory
            .appendingPathComponent("meomeoplayer-input-topology-\(UUID().uuidString)", isDirectory: true)
        packageRoot = parent.appendingPathComponent("MeoMeoAndroid.meomeosystem", isDirectory: true)
        try fileManager.createDirectory(at: packageRoot, withIntermediateDirectories: true)

        let imageFiles = [
            ManagedAndroidSystemFile(
                path: "system-images/android-36/meomeo/arm64-v8a/system.img",
                size: 64,
                sha256: String(repeating: "1", count: 64)
            ),
            ManagedAndroidSystemFile(
                path: "system-images/android-36/meomeo/arm64-v8a/vendor.img",
                size: 32,
                sha256: String(repeating: "2", count: 64)
            ),
        ]
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "gpu43-fe71",
            guestSourceProvenance: .init(
                path: "provenance/guest/managed-guest-provenance.json",
                sha256: String(repeating: "d", count: 64)
            ),
            hostSourceProvenance: .init(
                path: "provenance/host/managed-host-provenance.json",
                sha256: String(repeating: "c", count: 64)
            ),
            files: imageFiles
        )
        let imageDirectory = packageRoot
            .appendingPathComponent("system-images/android-36/meomeo/arm64-v8a", isDirectory: true)
        let sdk = SDKInstallation(
            root: packageRoot,
            emulator: packageRoot.appendingPathComponent("emulator/emulator"),
            adb: packageRoot.appendingPathComponent("platform-tools/adb")
        )
        let image = AndroidSystemImage(
            package: ManagedAndroidSystem.packageID,
            apiLevel: ManagedAndroidSystem.apiLevel,
            variant: ManagedAndroidSystem.variant,
            abi: ManagedAndroidSystem.abi,
            directory: imageDirectory
        )
        candidate = VerifiedManagedAndroidSystem(
            releaseID: manifest.releaseID,
            sdk: sdk,
            image: image,
            root: packageRoot,
            engineSHA256: String(repeating: "b", count: 64),
            manifestSHA256: String(repeating: "a", count: 64),
            manifest: manifest
        )
        imageInventorySHA256 = ManagedInputTopologyPromotion.imageInventorySHA256(for: candidate)
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    func evidence() -> ManagedInputTopologyPromotion.Evidence {
        .init(
            eligible: true,
            releaseID: candidate.releaseID,
            manifestSHA256: candidate.manifestSHA256,
            engineSHA256: candidate.engineSHA256,
            imageInventorySHA256: imageInventorySHA256,
            hostGPUVerified: true,
            wheelRelAxisVerified: true,
            touchDeviceCount: ManagedInputTopologyPromotion.touchDeviceCount,
            tapVerified: true,
            dragVerified: true,
            keyboardVerified: true,
            restartVerified: true
        )
    }

    func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try encoder.encode(value).write(to: url, options: [.atomic])
    }

    func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }
}
