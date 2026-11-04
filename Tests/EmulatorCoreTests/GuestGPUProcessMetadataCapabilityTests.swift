import CryptoKit
import Foundation
import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

enum GuestGPUProcessMetadataTestFixture {
    static func install(
        in root: URL,
        omitProcessMetadataPatch: Bool = false,
        sourceRecordedPath: String = "/srv/out/meomeoplayer-source.sha256",
        artifactRecordedPath: String = "/srv/out/meomeoplayer-artifacts.sha256"
    ) throws {
        let image = root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath, isDirectory: true)
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)

        let receipt: [String: Any] = [
            "schema": GuestGPUProcessMetadataCapability.expectedSchema,
            "status": "applied",
            "patch": [
                "path": "/srv/source/new0010-gfxstream-process-metadata.patch",
                "sha256": GuestGPUProcessMetadataCapability.expectedPatchSHA256,
            ],
            "source_project": GuestGPUProcessMetadataCapability.expectedSourceProject,
            "source_revision": GuestGPUProcessMetadataCapability.expectedSourceRevision,
            "expected_source_revision": GuestGPUProcessMetadataCapability.expectedSourceRevision,
            "source_revision_match": true,
            "changed_files": [[
                "path": GuestGPUProcessMetadataCapability.expectedSourceProjectFile,
                "before_sha256": GuestGPUProcessMetadataCapability.expectedSourceBeforeSHA256,
                "after_sha256": GuestGPUProcessMetadataCapability.expectedSourceAfterSHA256,
            ]],
            "metadata": [
                "key": "process_name",
                "source": "gfxstream::guest::getProcessName()",
                "max_utf8_bytes": 255,
                "rejects": ["empty", "NUL", "invalid UTF-8", "overlong UTF-8", "surrogates"],
                "packet_order": "after_rcSetPuid_before_first_GL_string_query",
                "puid_zero_remains_failure_sentinel": true,
                "vulkan_device_name_override": false,
            ],
            "verification": [
                "source_sha256": GuestGPUProcessMetadataCapability.expectedSourceAfterSHA256,
                "structural_checks": "passed",
                "runtime_verified": false,
            ],
        ]
        let receiptData = try jsonData(receipt)
        let receiptURL = root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedReceiptPath)
        try FileManager.default.createDirectory(
            at: receiptURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try receiptData.write(to: receiptURL, options: [.atomic])
        let receiptSHA = digest(receiptData)

        let unrelatedSourceDigest = String(repeating: "a", count: 64)
        let sourceText = """
        overlay \(unrelatedSourceDigest)  /srv/source/GuestOS/device/meomeo/meomeo_arm64
        gfxstream-process-metadata-patch \(GuestGPUProcessMetadataCapability.expectedPatchSHA256)  /srv/source/GuestOS/patches/new0010-gfxstream-process-metadata.patch
        gfxstream-process-metadata-patch-script \(GuestGPUProcessMetadataCapability.expectedPatchScriptSHA256)  /srv/source/GuestOS/patches/apply-gfxstream-process-metadata-patch.py
        gfxstream-process-metadata-report \(receiptSHA)  /srv/source/.meomeoplayer-gfxstream-process-metadata-patch.json
        gfxstream-process-metadata-report-export \(receiptSHA)  /srv/out/\(GuestGPUProcessMetadataCapability.expectedReceiptBasename)
        """
        let sourceData = Data(sourceText.utf8)
        let sourceURL = root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedSourceInventoryPath)
        try sourceData.write(to: sourceURL, options: [.atomic])
        let sourceSHA = digest(sourceData)

        let artifactData = Data("\(receiptSHA)  /srv/out/\(GuestGPUProcessMetadataTestFixture.receiptBasename)\n".utf8)
        let artifactURL = root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedArtifactInventoryPath)
        try artifactData.write(to: artifactURL, options: [.atomic])
        let artifactSHA = digest(artifactData)

        var guest: [String: Any] = [
            "schema": ManagedAndroidSystem.guestProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "product_id": ManagedAndroidSystem.productID,
            "variant": ManagedAndroidSystem.variant,
            "abi": ManagedAndroidSystem.abi,
            "api_level": ManagedAndroidSystem.apiLevel,
            "source_tag": "android-16.0.0_r4",
            "source_hashes_path": GuestGPUProcessMetadataCapability.expectedSourceInventoryPath,
            "source_hashes_sha256": sourceSHA,
            "artifact_hashes_path": GuestGPUProcessMetadataCapability.expectedArtifactInventoryPath,
            "artifact_hashes_sha256": artifactSHA,
            "gfxstream_process_metadata_patch": [
                "receipt_path": GuestGPUProcessMetadataCapability.expectedReceiptPath,
                "receipt_sha256": receiptSHA,
                "source_hashes": [
                    "gfxstream-process-metadata-patch": GuestGPUProcessMetadataCapability.expectedPatchSHA256,
                    "gfxstream-process-metadata-patch-script": GuestGPUProcessMetadataCapability.expectedPatchScriptSHA256,
                    "gfxstream-process-metadata-report": receiptSHA,
                    "gfxstream-process-metadata-report-export": receiptSHA,
                ],
            ],
            "input_bindings": [
                "source_hashes": [
                    "effective_path": GuestGPUProcessMetadataCapability.expectedSourceInventoryPath,
                    "recorded_path": sourceRecordedPath,
                    "sha256": sourceSHA,
                ],
                "artifact_hashes": [
                    "effective_path": GuestGPUProcessMetadataCapability.expectedArtifactInventoryPath,
                    "recorded_path": artifactRecordedPath,
                    "sha256": artifactSHA,
                ],
                "gfxstream_process_metadata_report_export": [
                    "effective_path": GuestGPUProcessMetadataCapability.expectedReceiptPath,
                    "recorded_path": "/srv/out/\(GuestGPUProcessMetadataCapability.expectedReceiptBasename)",
                    "sha256": receiptSHA,
                ],
            ],
        ]
        if omitProcessMetadataPatch {
            guest.removeValue(forKey: "gfxstream_process_metadata_patch")
        }
        let guestData = try jsonData(guest)
        let guestPath = "provenance/guest/managed-guest-provenance.json"
        let guestURL = root.appendingPathComponent(guestPath)
        try guestData.write(to: guestURL, options: [.atomic])

        let manifest: [String: Any] = [
            "schema": ManagedAndroidSystemManifest.currentSchema,
            "release_id": "gpu0043-test",
            "display_name": ManagedAndroidSystem.displayName,
            "package_id": ManagedAndroidSystem.packageID,
            "product": ManagedAndroidSystem.product,
            "product_id": ManagedAndroidSystem.productID,
            "variant": ManagedAndroidSystem.variant,
            "abi": ManagedAndroidSystem.abi,
            "api_level": ManagedAndroidSystem.apiLevel,
            "guest_source_provenance": [
                "path": guestPath,
                "sha256": digest(guestData),
            ],
            "host_source_provenance": [
                "path": guestPath,
                "sha256": digest(guestData),
            ],
            "files": [
                inventoryEntry(path: guestPath, data: guestData),
                inventoryEntry(path: GuestGPUProcessMetadataCapability.expectedSourceInventoryPath, data: sourceData),
                inventoryEntry(path: GuestGPUProcessMetadataCapability.expectedArtifactInventoryPath, data: artifactData),
                inventoryEntry(path: GuestGPUProcessMetadataCapability.expectedReceiptPath, data: receiptData),
            ],
        ]
        try jsonData(manifest).write(to: root.appendingPathComponent(ManagedAndroidSystem.manifestFilename), options: [.atomic])
    }

    private static let receiptBasename = GuestGPUProcessMetadataCapability.expectedReceiptBasename

    private static func inventoryEntry(path: String, data: Data) -> [String: Any] {
        [
            "path": path,
            "kind": "regular",
            "size": data.count,
            "sha256": digest(data),
        ]
    }

    private static func jsonData(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

final class GuestGPUProcessMetadataCapabilityTests: XCTestCase {
    func testAcceptsExactBuildCapabilityWithoutClaimingRuntimeVerification() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(in: root)

        let evidence = try GuestGPUProcessMetadataCapability.validate(
            packageRoot: root,
            imageDirectory: root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath)
        )

        XCTAssertEqual(evidence.sourceRevision, GuestGPUProcessMetadataCapability.expectedSourceRevision)
        XCTAssertEqual(evidence.receiptPath, GuestGPUProcessMetadataCapability.expectedReceiptPath)
        XCTAssertFalse(evidence.runtimeVerified)
    }

    func testAcceptsHost062MetadataFixtureWithFullInventories() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/Fixtures/GPU0043GuestMetadataHost062", isDirectory: true)
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        for relativePath in [
            "system.json",
            "provenance/guest/managed-guest-provenance.json",
            "provenance/guest/aosp-source.sha256",
            "provenance/guest/aosp-artifacts.sha256",
            "provenance/guest/meomeoplayer-gfxstream-process-metadata-patch.json",
        ] {
            let source = fixture.appendingPathComponent(relativePath)
            let destination = root.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let imageDirectory = root.appendingPathComponent(
            GuestGPUProcessMetadataCapability.expectedImagePath,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: true)

        let evidence = try GuestGPUProcessMetadataCapability.validate(
            packageRoot: root,
            imageDirectory: imageDirectory
        )

        XCTAssertEqual(
            evidence.receiptSHA256,
            "2fc42c816623f4fbd8b50456c38b3cf6ba93c3973d356b52c4bcf22dc845fbfd"
        )
        XCTAssertFalse(evidence.runtimeVerified)
    }

    func testRejectsMissingProcessMetadataProvenance() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(in: root, omitProcessMetadataPatch: true)

        XCTAssertThrowsError(
            try GuestGPUProcessMetadataCapability.validate(
                packageRoot: root,
                imageDirectory: root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath)
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("needs a newer MeoMeo Android system"), error.localizedDescription)
        }
    }

    func testRejectsTamperedReceiptEvenWhenPackageInventoryIsPresent() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(in: root)
        let receipt = root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedReceiptPath)
        var data = try JSONSerialization.jsonObject(with: Data(contentsOf: receipt), options: []) as! [String: Any]
        var metadata = data["metadata"] as! [String: Any]
        metadata["vulkan_device_name_override"] = true
        data["metadata"] = metadata
        try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys]).write(to: receipt, options: [.atomic])

        XCTAssertThrowsError(
            try GuestGPUProcessMetadataCapability.validate(
                packageRoot: root,
                imageDirectory: root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath)
            )
        )
    }

    func testTargetedCapabilityRequiresManagedImageBinding() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(in: root)
        XCTAssertThrowsError(
            try GuestGPUProcessMetadataCapability.validate(packageRoot: root, imageDirectory: nil)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("selected Android system could not be verified"), error.localizedDescription)
        }
    }

    func testRejectsWrongProducerBasenameForRenamedInventoryBinding() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(
            in: root,
            sourceRecordedPath: "/srv/out/aosp-source.sha256"
        )
        XCTAssertThrowsError(
            try GuestGPUProcessMetadataCapability.validate(
                packageRoot: root,
                imageDirectory: root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath)
            )
        )
    }

    func testRejectsTraversalInRenamedProducerBinding() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(
            in: root,
            artifactRecordedPath: "/srv/out/../meomeoplayer-artifacts.sha256"
        )
        XCTAssertThrowsError(
            try GuestGPUProcessMetadataCapability.validate(
                packageRoot: root,
                imageDirectory: root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath)
            )
        )
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
