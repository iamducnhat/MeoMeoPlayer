import CryptoKit
import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedCurrentHostPromotionTests: XCTestCase {
    func testCurrentReviewWithoutRuntimeIsNeverEligible() throws {
        let fixture = try CurrentPromotionFixture()
        defer { fixture.remove() }

        let review = try ManagedHostPromotion.reviewCurrent(candidate: fixture.snapshot)

        XCTAssertEqual(review.schema, ManagedHostPromotion.currentSchema)
        XCTAssertEqual(review.candidateManifestSHA256, fixture.snapshot.manifestSHA256)
        XCTAssertEqual(review.hostProvenanceSHA256, fixture.hostSHA256)
        XCTAssertEqual(review.backendSHA256, fixture.backendSHA256)
        XCTAssertNil(review.runtime)
        XCTAssertFalse(review.eligible)
    }

    func testCurrentReviewRejectsBackendReceiptTamper() throws {
        let fixture = try CurrentPromotionFixture()
        defer { fixture.remove() }

        var receipt = try fixture.object(at: fixture.receiptPath)
        receipt["backend_sha256"] = String(repeating: "f", count: 64)
        try fixture.writeJSON(receipt, at: fixture.receiptPath)

        XCTAssertThrowsError(try ManagedHostPromotion.reviewCurrent(candidate: fixture.snapshot)) { error in
            XCTAssertTrue(String(describing: error).contains("receipt"))
        }
    }

    func testCurrentReviewRejectsDeltaAngleMutation() throws {
        let fixture = try CurrentPromotionFixture()
        defer { fixture.remove() }

        var delta = try fixture.object(at: fixture.deltaPath)
        delta["angle_unchanged"] = false
        try fixture.writeJSON(delta, at: fixture.deltaPath)

        XCTAssertThrowsError(try ManagedHostPromotion.reviewCurrent(candidate: fixture.snapshot))
    }

    func testCurrentReviewRejectsManifestHostProvenanceBindingTamper() throws {
        let fixture = try CurrentPromotionFixture()
        defer { fixture.remove() }

        let tamperedManifest = ManagedAndroidSystemManifest(
            releaseID: fixture.snapshot.manifest.releaseID,
            guestSourceProvenance: fixture.snapshot.manifest.guestSourceProvenance,
            hostSourceProvenance: .init(
                path: fixture.snapshot.manifest.hostSourceProvenance.path,
                sha256: String(repeating: "f", count: 64)
            ),
            files: fixture.snapshot.manifest.files
        )
        let tampered = ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: fixture.snapshot.root,
            manifest: tamperedManifest,
            manifestSHA256: fixture.snapshot.manifestSHA256,
            inventory: fixture.snapshot.inventory
        )

        XCTAssertThrowsError(try ManagedHostPromotion.reviewCurrent(candidate: tampered))
    }

    func testCurrentLoaderReturnsNilForLegacyReceiptSchema() throws {
        let fixture = try CurrentPromotionFixture()
        defer { fixture.remove() }

        let receipt = fixture.parent.appendingPathComponent("legacy-receipt.json")
        try Data(#"{"schema":"meomeoplayer.managed-host-promotion.v1"}"#.utf8)
            .write(to: receipt, options: [.atomic])

        let loaded = try ManagedHostPromotion.loadAcceptedCurrentReviewIfApplicable(
            at: receipt,
            for: fixture.snapshot
        )
        XCTAssertNil(loaded)
    }

    func testCurrentReviewRejectsInvalidRuntimeProof() throws {
        let fixture = try CurrentPromotionFixture()
        defer { fixture.remove() }

        let proof = fixture.parent.appendingPathComponent("invalid-proof.json")
        try Data(#"{ "schema": "wrong" }"#.utf8).write(to: proof, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.reviewCurrent(
                candidate: fixture.snapshot,
                runtimeProof: proof
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("schema"))
        }
    }

    func testCurrentReceiptIsCreateOnlyIncludingDanglingSymlink() throws {
        let fixture = try CurrentPromotionFixture(includeRuntimeFixture: true)
        defer { fixture.remove() }

        let receipt = fixture.parent.appendingPathComponent("current-receipt.json")
        let review = try ManagedHostPromotion.reviewCurrent(
            candidate: fixture.snapshot,
            runtimeProof: fixture.proofURL
        )
        try FileManager.default.createSymbolicLink(
            atPath: receipt.path,
            withDestinationPath: fixture.parent.appendingPathComponent("does-not-exist").path
        )
        XCTAssertThrowsError(
            try ManagedHostPromotion.writeCurrentPromotionReceipt(review, to: receipt)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.path, isDirectory: nil) == false)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: receipt.path),
            fixture.parent.appendingPathComponent("does-not-exist").path
        )
    }

    func testAcceptedCurrentReviewAllowsIdenticalPackageRelocation() throws {
        let fixture = try CurrentPromotionFixture(includeRuntimeFixture: true)
        defer { fixture.remove() }

        let review = try ManagedHostPromotion.reviewCurrent(
            candidate: fixture.snapshot,
            runtimeProof: fixture.proofURL
        )
        XCTAssertTrue(review.eligible)

        let receipt = fixture.parent.appendingPathComponent("accepted-current.json")
        try ManagedHostPromotion.writeCurrentPromotionReceipt(review, to: receipt)

        let copyRoot = fixture.parent.appendingPathComponent("relocated-package")
        try FileManager.default.copyItem(at: fixture.snapshot.root, to: copyRoot)
        let relocated = ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: copyRoot,
            manifest: fixture.snapshot.manifest,
            manifestSHA256: fixture.snapshot.manifestSHA256,
            inventory: fixture.snapshot.inventory
        )

        let loaded = try ManagedHostPromotion.loadAcceptedCurrentReviewIfApplicable(
            at: receipt,
            for: relocated
        )
        XCTAssertEqual(loaded, review)
        XCTAssertEqual(loaded?.runtime?.proofPath, fixture.proofURL.standardizedFileURL.path)
    }

    func testAcceptedCurrentReviewRejectsMismatchedRelocatedPackage() throws {
        let fixture = try CurrentPromotionFixture(includeRuntimeFixture: true)
        defer { fixture.remove() }

        let review = try ManagedHostPromotion.reviewCurrent(
            candidate: fixture.snapshot,
            runtimeProof: fixture.proofURL
        )
        let receipt = fixture.parent.appendingPathComponent("accepted-current.json")
        try ManagedHostPromotion.writeCurrentPromotionReceipt(review, to: receipt)

        let copyRoot = fixture.parent.appendingPathComponent("mismatched-package")
        try FileManager.default.copyItem(at: fixture.snapshot.root, to: copyRoot)
        let backendURL = copyRoot.appendingPathComponent(CurrentPromotionFixture.backendPath)
        try Data("tampered-backend".utf8).write(to: backendURL, options: [.atomic])
        let mismatched = ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: copyRoot,
            manifest: fixture.snapshot.manifest,
            manifestSHA256: fixture.snapshot.manifestSHA256,
            inventory: fixture.snapshot.inventory
        )

        XCTAssertThrowsError(
            try ManagedHostPromotion.loadAcceptedCurrentReviewIfApplicable(
                at: receipt,
                for: mismatched
            )
        )
    }

    func testActualGPU0041PackageReviewsWithoutRuntimeWhenAvailable() throws {
        let package = URL(fileURLWithPath: "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/meomeo-gpu0041-4f8a-composed-v3-20261024.meomeosystem")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: package.path))

        let snapshot = try ManagedHostPromotion.PackageSnapshot.load(from: package)
        let review = try ManagedHostPromotion.reviewCurrent(candidate: snapshot)

        XCTAssertFalse(review.eligible)
        XCTAssertNil(review.runtime)
        XCTAssertEqual(review.schema, ManagedHostPromotion.currentSchema)
    }
}

private final class CurrentPromotionFixture {
    static let backendPath = "emulator/lib64/libgfxstream_backend.dylib"
    private static let receiptRelativePath = "provenance/host/new0041-gpu-model-candidate-receipt.json"
    private static let deltaRelativePath = "provenance/host/new0041-gpu-model-candidate-delta.json"
    private static let hostRelativePath = "provenance/host/managed-host-provenance.json"
    private static let historicalDeltaRelativePath = "provenance/host/iosurface-transport-delta-provenance.json"
    private static let guestRelativePath = "provenance/guest/managed-guest-provenance.json"
    private static let engineRelativePath = "emulator/emulator"
    private static let adbRelativePath = "platform-tools/adb"
    private static let imagePrefix = "system-images/android-36/meomeo/arm64-v8a/"
    private static let imagePaths = [
        imagePrefix + "kernel-ranchu",
        imagePrefix + "ramdisk.img",
        imagePrefix + "system.img",
        imagePrefix + "vendor.img",
        imagePrefix + "userdata.img",
    ]

    let parent: URL
    let snapshot: ManagedHostPromotion.PackageSnapshot
    let hostSHA256: String
    let backendSHA256: String
    let receiptPath: String
    let deltaPath: String
    let proofURL: URL

    init(includeRuntimeFixture: Bool = false) throws {
        parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("current-promotion-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let root = parent.appendingPathComponent("package", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        receiptPath = Self.receiptRelativePath
        deltaPath = Self.deltaRelativePath

        let backendData = Data("fixture-backend-0041".utf8)
        backendSHA256 = Self.digest(backendData)
        try Self.write(backendData, relativePath: Self.backendPath, root: root)

        let donorGLSHA = String(repeating: "1", count: 64)
        let donorGLESSHA = String(repeating: "2", count: 64)
        let sourceBackendSHA = String(repeating: "3", count: 64)
        let receipt: [String: Any] = [
            "schema": "meomeoplayer.gpu-model-linked-candidate.v1",
            "status": "strict_link_signed_guest_unverified",
            "backend": "/external/backend/libgfxstream_backend.dylib",
            "backend_sha256": backendSHA256,
            "backend_bytes": backendData.count,
            "asg_provider": "gfxstream::host::AddressSpaceGraphicsContext",
            "rtld_now_all_exports": true,
            "runtime_verified": false,
            "exports": ["export_one", "export_two"],
            "donor_GL_server": [
                "path": "/external/donor/libgfxstream-gl-server.a",
                "sha256": donorGLSHA,
            ],
            "donor_GLES_V2": [
                "path": "/external/donor/libGLES_V2_translator_static.a",
                "sha256": donorGLESSHA,
            ],
        ]
        let receiptData = try Self.jsonData(receipt)
        try Self.write(receiptData, relativePath: Self.receiptRelativePath, root: root)
        let receiptSHA = Self.digest(receiptData)

        let delta: [String: Any] = [
            "schema": "meomeoplayer.gpu-model-candidate-delta.v1",
            "backend_sha256": backendSHA256,
            "source_backend_sha256": sourceBackendSHA,
            "changes": ["renderer identity bridge"],
            "retained_GL_server": [
                "path": "/external/donor/libgfxstream-gl-server.a",
                "sha256": donorGLSHA,
            ],
            "retained_GLES_V2": [
                "path": "/external/donor/libGLES_V2_translator_static.a",
                "sha256": donorGLESSHA,
            ],
            "angle_unchanged": true,
            "release_qualified": false,
            "runtime_verified": false,
        ]
        let deltaData = try Self.jsonData(delta)
        try Self.write(deltaData, relativePath: Self.deltaRelativePath, root: root)
        let deltaSHA = Self.digest(deltaData)

        let historicalDelta: [String: Any] = [
            "schema": "meomeoplayer.iosurface-transport-host-delta-provenance.v1",
        ]
        try Self.write(
            try Self.jsonData(historicalDelta),
            relativePath: Self.historicalDeltaRelativePath,
            root: root
        )

        let host: [String: Any] = [
            "schema": "meomeoplayer.managed-android-host-provenance.v1",
            "product": "MeoMeoPlayer",
            "derived_iosurface_transport_layer": [
                "schema": "meomeoplayer.managed-android-host-iosurface-reference.v1",
                "base_backend_path": Self.backendPath,
                "derived_backend_path": Self.backendPath,
                "base_backend_sha256": String(repeating: "4", count: 64),
                "derived_backend_sha256": String(repeating: "5", count: 64),
                "base_engine_lineage_preserved": true,
                "base_guest_preserved": true,
                "host_gpu_required": true,
                "zero_copy_candidate": true,
                "production_rollout_accepted": false,
                "delta_provenance_path": Self.historicalDeltaRelativePath,
            ],
            "derived_gpu_model_0041_layer": [
                "schema": "meomeoplayer.gpu-model-candidate-reference.v1",
                "backend_sha256": backendSHA256,
                "receipt_path": Self.receiptRelativePath,
                "receipt_sha256": receiptSHA,
                "delta_path": Self.deltaRelativePath,
                "delta_sha256": deltaSHA,
                "runtime_verified": false,
                "production_rollout_accepted": false,
            ],
            "current_backend_revision": [
                "status": "guest_unverified",
                "receipt_path": Self.receiptRelativePath,
                "sha256": backendSHA256,
                "bytes": backendData.count,
                "required_backend_exports": 2,
            ],
        ]
        let hostData = try Self.jsonData(host)
        try Self.write(hostData, relativePath: Self.hostRelativePath, root: root)
        hostSHA256 = Self.digest(hostData)

        let guestData = Data(#"{"schema":"fixture-guest"}"#.utf8)
        try Self.write(guestData, relativePath: Self.guestRelativePath, root: root)

        if includeRuntimeFixture {
            try Self.write(Data("fixture-engine".utf8), relativePath: Self.engineRelativePath, root: root)
            try Self.write(Data("fixture-adb".utf8), relativePath: Self.adbRelativePath, root: root)
            for imagePath in Self.imagePaths {
                try Self.write(Data(imagePath.utf8), relativePath: imagePath, root: root)
            }
        }

        let inventory = try Self.inventory(root: root)
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "fixture-current-0041",
            guestSourceProvenance: .init(path: Self.guestRelativePath, sha256: Self.digest(guestData)),
            hostSourceProvenance: .init(path: Self.hostRelativePath, sha256: hostSHA256),
            files: inventory
        )
        let manifestData = try JSONEncoder().encode(manifest)
        snapshot = ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: root,
            manifest: manifest,
            manifestSHA256: Self.digest(manifestData),
            inventory: Dictionary(uniqueKeysWithValues: inventory.map { ($0.path, $0) })
        )

        if includeRuntimeFixture {
            proofURL = parent.appendingPathComponent("lifecycle-proof.json")
            try Self.writeProof(to: proofURL, packageRoot: root, snapshot: snapshot)
        } else {
            proofURL = parent.appendingPathComponent("unused-proof.json")
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }

    func object(at relativePath: String) throws -> [String: Any] {
        let data = try Data(contentsOf: snapshot.root.appendingPathComponent(relativePath))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func writeJSON(_ value: [String: Any], at relativePath: String) throws {
        try Self.write(try Self.jsonData(value), relativePath: relativePath, root: snapshot.root)
    }

    private static func inventory(root: URL) throws -> [ManagedAndroidSystemFile] {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey]
        )!
        var files: [ManagedAndroidSystemFile] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            let canonicalURL = url.resolvingSymlinksInPath().standardizedFileURL
            let path = String(canonicalURL.path.dropFirst(canonicalRoot.path.count + 1))
            let data = try Data(contentsOf: url)
            files.append(.init(path: path, size: UInt64(data.count), sha256: digest(data)))
        }
        return files.sorted { $0.path < $1.path }
    }

    private static func write(_ data: Data, relativePath: String, root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: [.atomic])
    }

    private static func jsonData(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func imageInventorySHA256(_ snapshot: ManagedHostPromotion.PackageSnapshot) -> String {
        let records = snapshot.inventory.values
            .filter { $0.path.hasPrefix(imagePrefix) }
            .sorted { $0.path < $1.path }
            .map {
                [$0.path, $0.kind.rawValue, String($0.size), $0.sha256.lowercased(), $0.target ?? ""]
                    .joined(separator: "\u{1f}")
            }
            .joined(separator: "\n")
        return digest(Data(records.utf8))
    }

    private static func writeProof(
        to url: URL,
        packageRoot: URL,
        snapshot: ManagedHostPromotion.PackageSnapshot
    ) throws {
        let rootPath = packageRoot.standardizedFileURL.path
        let engineSHA = try XCTUnwrap(snapshot.inventory[engineRelativePath]?.sha256)
        let adbSHA = try XCTUnwrap(snapshot.inventory[adbRelativePath]?.sha256)
        let imageSHA = imageInventorySHA256(snapshot)
        let canonical: [String: Any] = [
            "root": rootPath,
            "manifest_sha256": snapshot.manifestSHA256,
            "engine_sha256": engineSHA,
            "adb_sha256": adbSHA,
            "image_sha256": imageSHA,
            "inventory_count": snapshot.inventory.count,
        ]
        let frameArrival: [String: Any] = [
            "published_frame_count": 5,
            "sequence_start": 10,
            "sequence_end": 15,
            "sequence_delta": 5,
            "sequence_gap_count": 0,
            "interval_sample_count": 4,
            "first_arrival_uptime": 10.0,
            "last_arrival_uptime": 20.0,
        ]
        let proof: [String: Any] = [
            "schema": "meomeoplayer.managed-android-long-lifecycle.v1",
            "status": "passed",
            "stage": "complete",
            "package_path": rootPath,
            "managed_system": [
                "engine_path": URL(fileURLWithPath: rootPath).appendingPathComponent(engineRelativePath).path,
                "image_path": URL(fileURLWithPath: rootPath).appendingPathComponent("system-images/android-36/meomeo/arm64-v8a").path,
                "adb_path": URL(fileURLWithPath: rootPath).appendingPathComponent(adbRelativePath).path,
                "release_id": snapshot.manifest.releaseID,
                "manifest_sha256": snapshot.manifestSHA256,
                "engine_sha256": engineSHA,
            ],
            "canonical_before": canonical,
            "canonical_after": canonical,
            "claims": [
                "managed_package_verified": true,
                "canonical_package_unchanged": true,
                "boot_fence_verified": true,
                "root_uid_zero": true,
                "display_iosurface_verified": true,
                "frame_sequence_progressed": true,
                "angle_metal_hardware_verified": true,
                "no_software_renderer_observed": true,
                "runtime_exit_status_zero": true,
                "netsim_process_gone": true,
                "netsim_ini_removed": true,
            ],
            "root": ["is_root": true, "adb_uid": 0],
            "configuration": [
                "graphics": "host",
                "display_width": 160,
                "display_height": 90,
            ],
            "display": [
                "transport": "iosurface",
                "uses_iosurface": true,
                "width": 160,
                "height": 90,
                "frame_sequence": 15,
                "fps": 60,
                "last_frame_arrival_uptime": 20.0,
            ],
            "graphics_declaration": [
                "backend": "angle-metal",
                "environment": [
                    "ANGLE_DEFAULT_PLATFORM": "metal",
                    "ANDROID_EGL_ON_EGL": "1",
                ],
            ],
            "renderer_proof": [
                "hardware_evidence": true,
                "angle_evidence": true,
                "metal_evidence": true,
            ],
            "duration_requested_seconds": 900,
            "elapsed_seconds": 900,
            "workload": [
                "requested_duration_seconds": 900,
                "duration_seconds": 900,
                "transport": "native DisplayBridge IOSurface",
                "online_games": false,
                "contexts": [["name": "home"], ["name": "settings"]],
                "frame_arrival": frameArrival,
                "pixel_probe": ["sample_count": 5, "nonzero_sample_count": 5],
            ],
            "progress": [
                "elapsed_seconds": 900,
                "requested_duration_seconds": 900,
                "online_games": false,
                "frame_arrival": frameArrival,
            ],
            "cleanup": [
                "runtime_stopped": true,
                "runtime_reset": true,
                "runtime_removed": true,
                "runtime_log_preserved": true,
                "runtime_exit_status": 0,
                "netsim_cleanup": [
                    "observed": true,
                    "process_gone": true,
                    "ini_removed": true,
                    "forced": false,
                    "ini_path": "/tmp/netsim.ini",
                ],
            ],
            "diagnostics_after_stop": [
                "new_engine_reports": [],
                "new_runtime_artifacts": [],
            ],
        ]
        try jsonData(proof).write(to: url, options: [.atomic])
    }
}
