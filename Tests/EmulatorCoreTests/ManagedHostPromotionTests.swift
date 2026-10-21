import CryptoKit
import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedHostPromotionTests: XCTestCase {
    func testReviewsTheOrdered0016To0018To0019CompositionChain() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let review = try ManagedHostPromotion.review(
            base: fixture.base,
            iosurfaceCandidate: fixture.iosurfaceCandidate,
            angleCandidate: fixture.angleCandidate,
            composedCandidate: fixture.composedCandidate
        )

        XCTAssertFalse(review.eligible, "Package lineage without a passed runtime proof must not be eligible")
        XCTAssertNil(review.runtime)
        XCTAssertEqual(
            review.edgeReviews.map(\.name),
            ["new0016_to_new0018r1", "new0018r1_to_new0019", "new0019_to_guest_composed"]
        )
        XCTAssertEqual(
            Set(review.edgeReviews[0].changedPaths),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "provenance/host/managed-host-provenance.json",
                "provenance/host/new0018r1-iosurface-candidate-receipt.json",
                "provenance/host/new0018r1-iosurface-candidate-delta.json",
                "system.json",
            ]
        )
        XCTAssertTrue(review.edgeReviews[1].changedPaths.contains("emulator/lib64/gles_angle/libGLESv2.dylib"))
        XCTAssertTrue(review.edgeReviews[2].changedPaths.allSatisfy {
            $0 == "system.json" || $0.hasPrefix("system-images/") || $0.hasPrefix("provenance/guest/")
        })
    }

    func testReviewsTheOrdered0019To0020EdgeBeforeGuestComposition() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let review = try ManagedHostPromotion.review(
            base: fixture.base,
            iosurfaceCandidate: fixture.iosurfaceCandidate,
            angleCandidate: fixture.angleCandidate,
            composedCandidate: fixture.composed0020Candidate,
            angle0020Candidate: fixture.angle0020Candidate
        )

        XCTAssertFalse(review.eligible, "Lineage without a passed runtime proof must remain ineligible")
        XCTAssertEqual(review.angle0020CandidateManifestSHA256, fixture.angle0020Candidate.manifestSHA256)
        XCTAssertEqual(
            review.edgeReviews.map(\.name),
            [
                "new0016_to_new0018r1",
                "new0018r1_to_new0019",
                "new0019_to_new0020",
                "new0020_to_guest_composed",
            ]
        )
    }

    func testRejects0020WhenParentLayerBindingIsMissing() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let deltaURL = fixture.angle0020Root.appendingPathComponent(
            "provenance/host/new0020-angle-candidate-delta.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaURL)) as? [String: Any]
        )
        delta.removeValue(forKey: "parent_angle_layer")
        try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
            .write(to: deltaURL, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.review(
                base: fixture.base,
                iosurfaceCandidate: fixture.iosurfaceCandidate,
                angleCandidate: fixture.angleCandidate,
                composedCandidate: fixture.composed0020Candidate,
                angle0020Candidate: try fixture.currentAngle0020Snapshot()
            )
        ) { error in
            guard case ManagedHostPromotion.Error.invalidDelta(let edge, let reason) = error else {
                return XCTFail("Expected 0020 parent binding rejection, got \(error)")
            }
            XCTAssertEqual(edge, "new0019_to_new0020")
            XCTAssertTrue(reason.contains("parent_angle_layer"))
        }
    }

    func testRejectsDeltaThatClaimsAnUnreviewedHostPath() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let deltaURL = fixture.angleRoot.appendingPathComponent(
            "provenance/host/new0019-angle-candidate-delta.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaURL)) as? [String: Any]
        )
        var changedPaths = try XCTUnwrap(delta["changed_paths"] as? [String])
        changedPaths.append("emulator/emulator")
        delta["changed_paths"] = changedPaths
        try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
            .write(to: deltaURL, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.review(
                base: fixture.base,
                iosurfaceCandidate: fixture.iosurfaceCandidate,
                angleCandidate: try fixture.currentAngleSnapshot(),
                composedCandidate: fixture.composedCandidate
            )
        ) { error in
            guard case ManagedHostPromotion.Error.changedPathsMismatch(let edge, _, _) = error else {
                return XCTFail("Expected changed-path rejection, got \(error)")
            }
            XCTAssertEqual(edge, "new0018r1_to_new0019")
        }
    }

    func testRejectsSkippedIntermediateHostCandidate() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        XCTAssertThrowsError(
            try ManagedHostPromotion.review(
                base: fixture.base,
                iosurfaceCandidate: fixture.angleCandidate,
                angleCandidate: fixture.composedCandidate,
                composedCandidate: fixture.composedCandidate
            )
        ) { error in
            guard case ManagedHostPromotion.Error.changedPathsMismatch(let edge, _, _) = error else {
                return XCTFail("Expected ordered-lineage rejection, got \(error)")
            }
            XCTAssertEqual(edge, "new0016_to_new0018r1")
        }
    }

    func testDoesNotWritePromotionReceiptWithoutPassedRuntimeProof() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }
        let review = try ManagedHostPromotion.review(
            base: fixture.base,
            iosurfaceCandidate: fixture.iosurfaceCandidate,
            angleCandidate: fixture.angleCandidate,
            composedCandidate: fixture.composedCandidate
        )
        let output = fixture.parent.appendingPathComponent("promotion.json")

        XCTAssertThrowsError(try ManagedHostPromotion.writePromotionReceipt(review, to: output)) { error in
            guard case ManagedHostPromotion.Error.runtimeProof = error else {
                return XCTFail("Expected runtime-proof gate, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testRejectsInterruptedNativeLifecycleReportBeforePixelChecks() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }
        let proof = fixture.parent.appendingPathComponent("native-lifecycle.json")
        let report: [String: Any] = [
            "schema": "meomeoplayer.managed-android-long-lifecycle.v1",
            "status": "starting",
            "stage": "home_settings_workload",
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            .write(to: proof, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.review(
                base: fixture.base,
                iosurfaceCandidate: fixture.iosurfaceCandidate,
                angleCandidate: fixture.angleCandidate,
                composedCandidate: fixture.composedCandidate,
                runtimeProof: proof
            )
        ) { error in
            guard case ManagedHostPromotion.Error.runtimeProof(let reason) = error else {
                return XCTFail("Expected interrupted-proof rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("final passed/complete"))
        }
    }

    func testAcceptsSyntheticPassedNativeLifecycleProof() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let proof = try fixture.writeNativeLifecycleProof()
        let review = try ManagedHostPromotion.review(
            base: fixture.base,
            iosurfaceCandidate: fixture.iosurfaceCandidate,
            angleCandidate: fixture.angleCandidate,
            composedCandidate: fixture.composedCandidate,
            runtimeProof: proof
        )

        XCTAssertTrue(review.eligible)
        XCTAssertEqual(review.runtime?.requestedSeconds, 900)
        XCTAssertEqual(review.runtime?.workloadSeconds, 900)
        XCTAssertEqual(review.runtime?.displayTransport, "iosurface")
    }

    func testLoadsExternalAcceptanceReceiptOnlyAfterRevalidatingNativeProof() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let proof = try fixture.writeNativeLifecycleProof()
        let review = try ManagedHostPromotion.review(
            base: fixture.base,
            iosurfaceCandidate: fixture.iosurfaceCandidate,
            angleCandidate: fixture.angleCandidate,
            composedCandidate: fixture.composedCandidate,
            runtimeProof: proof
        )
        let receipt = fixture.parent.appendingPathComponent("accepted-promotion.json")
        try ManagedHostPromotion.writePromotionReceipt(review, to: receipt)

        let loaded = try ManagedHostPromotion.loadAcceptedReview(
            at: receipt,
            for: fixture.composedCandidate
        )
        XCTAssertEqual(loaded, review)
    }

    func testRejectsAcceptanceReceiptWhenItsProofChangesAfterReview() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let proof = try fixture.writeNativeLifecycleProof()
        let review = try ManagedHostPromotion.review(
            base: fixture.base,
            iosurfaceCandidate: fixture.iosurfaceCandidate,
            angleCandidate: fixture.angleCandidate,
            composedCandidate: fixture.composedCandidate,
            runtimeProof: proof
        )
        let receipt = fixture.parent.appendingPathComponent("accepted-promotion.json")
        try ManagedHostPromotion.writePromotionReceipt(review, to: receipt)

        var changed = fixture.nativeLifecycleProofObject()
        changed["elapsed_seconds"] = 901.0
        try JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys])
            .write(to: proof, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.loadAcceptedReview(
                at: receipt,
                for: fixture.composedCandidate
            )
        ) { error in
            guard case ManagedHostPromotion.Error.runtimeProof(let reason) = error else {
                return XCTFail("Expected changed-proof rejection, got (error)")
            }
            XCTAssertTrue(reason.contains("no longer matches"))
        }
    }

    func testRejectsAcceptanceReceiptInsideManagedPackage() throws {
        let fixture = try ManagedHostPromotionFixture()
        defer { fixture.remove() }

        let proof = try fixture.writeNativeLifecycleProof()
        let review = try ManagedHostPromotion.review(
            base: fixture.base,
            iosurfaceCandidate: fixture.iosurfaceCandidate,
            angleCandidate: fixture.angleCandidate,
            composedCandidate: fixture.composedCandidate,
            runtimeProof: proof
        )
        let receipt = fixture.composedRoot.appendingPathComponent("accepted-promotion.json")
        try ManagedHostPromotion.writePromotionReceipt(review, to: fixture.parent.appendingPathComponent("external-receipt.json"))
        try ManagedHostPromotion.writePromotionReceipt(review, to: receipt)

        XCTAssertThrowsError(
            try ManagedHostPromotion.loadAcceptedReview(
                at: receipt,
                for: fixture.composedCandidate
            )
        ) { error in
            guard case ManagedHostPromotion.Error.runtimeProof(let reason) = error else {
                return XCTFail("Expected package-contained receipt rejection, got (error)")
            }
            XCTAssertTrue(reason.contains("outside the managed package"))
        }
    }

    func testRejectsAcceptanceCriticalNativeProofMutations() throws {
        let mutations: [(String, (inout [String: Any]) -> Void, String)] = [
            ("short-duration", { proof in
                proof["duration_requested_seconds"] = 899
            }, "requested runtime is shorter"),
            ("wrong-manifest", { proof in
                var managed = proof["managed_system"] as! [String: Any]
                managed["manifest_sha256"] = String(repeating: "f", count: 64)
                proof["managed_system"] = managed
            }, "managed_system.manifest_sha256"),
            ("wrong-path", { proof in
                proof["package_path"] = "/tmp/another-managed-package"
            }, "package_path"),
            ("missing-pixel", { proof in
                var workload = proof["workload"] as! [String: Any]
                workload.removeValue(forKey: "pixel_probe")
                proof["workload"] = workload
            }, "workload.pixel_probe"),
            ("unclean-netsim", { proof in
                var cleanup = proof["cleanup"] as! [String: Any]
                var netsim = cleanup["netsim_cleanup"] as! [String: Any]
                netsim["process_gone"] = false
                cleanup["netsim_cleanup"] = netsim
                proof["cleanup"] = cleanup
            }, "netsim_cleanup"),
            ("software-renderer", { proof in
                var renderer = proof["renderer_proof"] as! [String: Any]
                renderer["software_markers"] = ["swiftshader"]
                proof["renderer_proof"] = renderer
            }, "software renderer marker"),
        ]

        for (name, mutate, expectedFragment) in mutations {
            let fixture = try ManagedHostPromotionFixture()
            defer { fixture.remove() }
            var report = fixture.nativeLifecycleProofObject()
            mutate(&report)
            let proof = try fixture.writeNativeLifecycleProof(report, name: name)

            XCTAssertThrowsError(
                try ManagedHostPromotion.review(
                    base: fixture.base,
                    iosurfaceCandidate: fixture.iosurfaceCandidate,
                    angleCandidate: fixture.angleCandidate,
                    composedCandidate: fixture.composedCandidate,
                    runtimeProof: proof
                ),
                "Mutation \(name) must not make the candidate eligible"
            ) { error in
                let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                XCTAssertTrue(
                    reason.localizedCaseInsensitiveContains(expectedFragment),
                    "Mutation \(name) produced unexpected reason: \(reason)"
                )
            }
        }
    }
}

private final class ManagedHostPromotionFixture {
    let parent: URL
    let baseRoot: URL
    let iosurfaceRoot: URL
    let angleRoot: URL
    let angle0020Root: URL
    let composedRoot: URL
    let composed0020Root: URL
    private(set) var base: ManagedHostPromotion.PackageSnapshot!
    private(set) var iosurfaceCandidate: ManagedHostPromotion.PackageSnapshot!
    private(set) var angleCandidate: ManagedHostPromotion.PackageSnapshot!
    private(set) var angle0020Candidate: ManagedHostPromotion.PackageSnapshot!
    private(set) var composedCandidate: ManagedHostPromotion.PackageSnapshot!
    private(set) var composed0020Candidate: ManagedHostPromotion.PackageSnapshot!

    func nativeLifecycleProofObject() -> [String: Any] {
        let candidateRoot = composedCandidate.root.path
        let engine = composedCandidate.inventory[Self.enginePath]!.sha256
        let adb = composedCandidate.inventory[Self.adbPath]!.sha256
        let image = imageInventorySHA256(composedCandidate)
        let canonical: [String: Any] = [
            "root": candidateRoot,
            "manifest_sha256": composedCandidate.manifestSHA256,
            "engine_sha256": engine,
            "adb_sha256": adb,
            "image_sha256": image,
            "inventory_count": composedCandidate.inventory.count,
        ]
        let claims: [String: Any] = [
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
        ]
        let frameArrival: [String: Any] = [
            "published_frame_count": 3,
            "sequence_start": 10,
            "sequence_end": 13,
            "sequence_delta": 3,
            "sequence_gap_count": 0,
            "interval_sample_count": 2,
            "first_arrival_uptime": 100.0,
            "last_arrival_uptime": 100.1,
        ]
        let workload: [String: Any] = [
            "requested_duration_seconds": 900.0,
            "duration_seconds": 900.0,
            "transport": "native DisplayBridge IOSurface",
            "online_games": false,
            "contexts": [["name": "home"], ["name": "settings"]],
            "frame_arrival": frameArrival,
            "pixel_probe": [
                "sample_count": 3,
                "nonzero_sample_count": 1,
            ],
        ]
        return [
            "schema": "meomeoplayer.managed-android-long-lifecycle.v1",
            "status": "passed",
            "stage": "complete",
            "errors": [Any](),
            "package_path": candidateRoot,
            "managed_system": [
                "release_id": composedCandidate.manifest.releaseID,
                "manifest_sha256": composedCandidate.manifestSHA256,
                "engine_sha256": engine,
                "engine_path": composedCandidate.root.appendingPathComponent(Self.enginePath).path,
                "adb_path": composedCandidate.root.appendingPathComponent(Self.adbPath).path,
                "image_path": composedCandidate.root.appendingPathComponent(Self.imageDirectoryPath).path,
            ],
            "canonical_before": canonical,
            "canonical_after": canonical,
            "claims": claims,
            "root": ["is_root": true, "adb_uid": 0],
            "configuration": [
                "graphics": "host",
                "display_width": 1600,
                "display_height": 900,
            ],
            "display": [
                "transport": "iosurface",
                "uses_iosurface": true,
                "uses_shared_memory": false,
                "width": 1600,
                "height": 900,
                "frame_sequence": 13,
                "fps": 60.0,
                "last_frame_arrival_uptime": 100.1,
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
                "software_markers": [Any](),
            ],
            "duration_requested_seconds": 900.0,
            "elapsed_seconds": 900.0,
            "workload": workload,
            "progress": [
                "elapsed_seconds": 900.0,
                "requested_duration_seconds": 900.0,
                "online_games": false,
                "frame_arrival": frameArrival,
            ],
            "cleanup": [
                "errors": [Any](),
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
                    "ini_path": parent.appendingPathComponent("netsim.ini").path,
                ],
            ],
            "diagnostics_after_stop": [
                "new_engine_reports": [Any](),
                "new_runtime_artifacts": [Any](),
            ],
        ]
    }

    @discardableResult
    func writeNativeLifecycleProof(
        _ report: [String: Any]? = nil,
        name: String = "native-lifecycle"
    ) throws -> URL {
        let url = parent.appendingPathComponent("\(name).json")
        let value = report ?? nativeLifecycleProofObject()
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: url, options: [.atomic])
        return url
    }

    func currentAngleSnapshot() throws -> ManagedHostPromotion.PackageSnapshot {
        try makeSnapshot(at: angleRoot)
    }

    func currentAngle0020Snapshot() throws -> ManagedHostPromotion.PackageSnapshot {
        try makeSnapshot(at: angle0020Root)
    }

    private let encoder = JSONEncoder()

    init() throws {
        let fileManager = FileManager.default
        parent = fileManager.temporaryDirectory.appendingPathComponent(
            "meomeoplayer-host-promotion-\(UUID().uuidString)",
            isDirectory: true
        )
        baseRoot = parent.appendingPathComponent("base", isDirectory: true)
        iosurfaceRoot = parent.appendingPathComponent("new0018r1", isDirectory: true)
        angleRoot = parent.appendingPathComponent("new0019", isDirectory: true)
        angle0020Root = parent.appendingPathComponent("new0020", isDirectory: true)
        composedRoot = parent.appendingPathComponent("composed", isDirectory: true)
        composed0020Root = parent.appendingPathComponent("composed-0020", isDirectory: true)
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

        try createBase(at: baseRoot)
        base = try makeSnapshot(at: baseRoot)
        try createIOSurfaceCandidate(at: iosurfaceRoot, base: base)
        iosurfaceCandidate = try makeSnapshot(at: iosurfaceRoot)
        try createAngleCandidate(at: angleRoot, base: iosurfaceCandidate)
        angleCandidate = try makeSnapshot(at: angleRoot)
        try createAngle0020Candidate(at: angle0020Root, base: angleCandidate)
        angle0020Candidate = try makeSnapshot(at: angle0020Root)
        try createComposedCandidate(at: composedRoot, host: angleCandidate)
        composedCandidate = try makeSnapshot(at: composedRoot)
        try createComposedCandidate(at: composed0020Root, host: angle0020Candidate)
        composed0020Candidate = try makeSnapshot(at: composed0020Root)
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }

    private func createBase(at root: URL) throws {
        try createDirectories(at: root)
        try write(Data("engine".utf8), to: root, path: "emulator/emulator")
        try write(Data("adb".utf8), to: root, path: "platform-tools/adb")
        try write(Data("backend-base".utf8), to: root, path: Self.backendPath)
        try write(Data("angle-base".utf8), to: root, path: Self.anglePath)
        try write(Data("egl".utf8), to: root, path: Self.eglPath)
        try writeGuest(at: root, value: "guest-base")
        try writeHost(at: root, object: [
            "schema": ManagedAndroidSystem.hostProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "source_schema": ManagedAndroidSystem.hostSourceSchema,
            "engine_path": "emulator/emulator",
            "engine_sha256": Self.digest(Data("engine".utf8)),
        ])
        try writeImages(at: root, suffix: "base")
        _ = try makeSnapshot(at: root, releaseID: "new0016-base")
    }

    private func createIOSurfaceCandidate(
        at root: URL,
        base: ManagedHostPromotion.PackageSnapshot
    ) throws {
        try clone(baseRoot, to: root)
        try write(Data("backend-0018".utf8), to: root, path: Self.backendPath)
        let backendDigest = Self.digest(Data("backend-0018".utf8))
        let receiptPath = "provenance/host/new0018r1-iosurface-candidate-receipt.json"
        let deltaPath = "provenance/host/new0018r1-iosurface-candidate-delta.json"
        let receipt = ["schema": "meomeoplayer.android-engine.iosurface-patch-stack-candidate-build.v1"]
        let receiptData = try jsonData(receipt)
        try write(receiptData, to: root, path: receiptPath)
        let receiptDigest = Self.digest(receiptData)
        let candidateRelease = "new0018r1-candidate"
        let hostObject: [String: Any] = [
            "schema": ManagedAndroidSystem.hostProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "source_schema": ManagedAndroidSystem.hostSourceSchema,
            "engine_path": "emulator/emulator",
            "engine_sha256": Self.digest(Data("engine".utf8)),
            "candidate_iosurface_layer": [
                "schema": "meomeoplayer.managed-android-host-iosurface-candidate.v1",
                "release_id": candidateRelease,
                "base_release_id": base.manifest.releaseID,
                "base_manifest_sha256": base.manifestSHA256,
                "base_host_provenance_sha256": base.manifest.hostSourceProvenance.sha256,
                "candidate_backend_path": Self.backendPath,
                "candidate_backend_sha256": backendDigest,
                "candidate_receipt_path": receiptPath,
                "candidate_receipt_sha256": receiptDigest,
                "host_gpu_required": true,
                "software_rendering_fallback": false,
                "production_rollout_accepted": false,
                "base_guest_preserved": true,
            ],
        ]
        let hostData = try jsonData(hostObject)
        try write(hostData, to: root, path: Self.hostPath)
        let hostDigest = Self.digest(hostData)
        try write(try jsonData([
            "schema": "meomeoplayer.iosurface-transport-host-delta-provenance.v1",
            "base_release_id": base.manifest.releaseID,
            "base_system": [
                "manifest_sha256": base.manifestSHA256,
                "host_provenance_sha256": base.manifest.hostSourceProvenance.sha256,
                "backend_sha256": base.inventory[Self.backendPath]!.sha256,
            ],
            "candidate_backend": ["path": Self.backendPath, "sha256": backendDigest],
            "candidate_host_provenance": ["path": Self.hostPath, "candidate_sha256": hostDigest],
            "candidate_receipt": ["path": receiptPath, "sha256": receiptDigest],
            "changed_paths": Self.edge0018Paths,
            "policy": [
                "base_guest_preserved": true,
                "guest_files_changed": false,
                "host_gpu_required": true,
                "software_rendering_fallback": false,
                "production_rollout_accepted": false,
                "installation_performed": false,
                "runtime_launched": false,
                "canonical_system_mutated": false,
                "user_data_changed": false,
            ],
        ]), to: root, path: deltaPath)
        _ = try makeSnapshot(at: root, releaseID: candidateRelease)
    }

    private func createAngleCandidate(
        at root: URL,
        base: ManagedHostPromotion.PackageSnapshot
    ) throws {
        try clone(iosurfaceRoot, to: root)
        try write(Data("angle-0019".utf8), to: root, path: Self.anglePath)
        let artifactDigest = Self.digest(Data("angle-0019".utf8))
        let receiptPath = "provenance/host/new0019-angle-candidate-receipt.json"
        let deltaPath = "provenance/host/new0019-angle-candidate-delta.json"
        let receipt = try jsonData([
            "schema": "meomeoplayer.android-engine.angle-new0019-candidate-build.v1",
            "base_system": ["manifest_sha256": base.manifestSHA256],
            "angle_artifact": ["before_sha256": Self.digest(Data("angle-base".utf8)), "after_sha256": artifactDigest],
        ])
        try write(receipt, to: root, path: receiptPath)
        let receiptDigest = Self.digest(receipt)
        let candidateRelease = "new0019-candidate"
        let hostObject: [String: Any] = [
            "schema": ManagedAndroidSystem.hostProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "source_schema": ManagedAndroidSystem.hostSourceSchema,
            "engine_path": "emulator/emulator",
            "engine_sha256": Self.digest(Data("engine".utf8)),
            "derived_angle_0019_layer": [
                "schema": "meomeoplayer.managed-android-host-angle-0019-reference.v1",
                "release_id": candidateRelease,
                "base_release_id": base.manifest.releaseID,
                "base_manifest_sha256": base.manifestSHA256,
                "base_host_provenance_sha256": base.manifest.hostSourceProvenance.sha256,
                "artifact_path": Self.anglePath,
                "base_artifact_sha256": Self.digest(Data("angle-base".utf8)),
                "derived_artifact_sha256": artifactDigest,
                "candidate_receipt_path": receiptPath,
                "candidate_receipt_sha256": receiptDigest,
                "host_gpu_required": true,
                "software_rendering_fallback": false,
                "production_rollout_accepted": false,
                "guest_preserved": true,
            ],
        ]
        let hostData = try jsonData(hostObject)
        try write(hostData, to: root, path: Self.hostPath)
        let hostDigest = Self.digest(hostData)
        try write(try jsonData([
            "schema": "meomeoplayer.android-engine.angle-new0019-candidate-delta.v1",
            "base_release_id": base.manifest.releaseID,
            "base_manifest_sha256": base.manifestSHA256,
            "base_host_provenance_sha256": base.manifest.hostSourceProvenance.sha256,
            "artifact": [
                "path": Self.anglePath,
                "base_sha256": Self.digest(Data("angle-base".utf8)),
                "derived_sha256": artifactDigest,
                "receipt_sha256": receiptDigest,
            ],
            "changed_paths": Self.edge0019Paths,
            "policy": [
                "base_guest_preserved": true,
                "all_other_host_bytes_preserved": true,
                "host_gpu_required": true,
                "software_rendering_fallback": false,
                "production_rollout_accepted": false,
                "installation_performed": false,
                "runtime_launch": false,
                "canonical_system_mutated": false,
            ],
        ]), to: root, path: deltaPath)
        _ = hostDigest
        _ = try makeSnapshot(at: root, releaseID: candidateRelease)
    }

    private func createAngle0020Candidate(
        at root: URL,
        base: ManagedHostPromotion.PackageSnapshot
    ) throws {
        try clone(angleRoot, to: root)
        try write(Data("angle-0020".utf8), to: root, path: Self.anglePath)
        let artifactDigest = Self.digest(Data("angle-0020".utf8))
        let baseArtifactDigest = base.inventory[Self.anglePath]!.sha256
        let receiptPath = "provenance/host/new0020-angle-candidate-receipt.json"
        let deltaPath = "provenance/host/new0020-angle-candidate-delta.json"
        let receipt = try jsonData([
            "schema": "meomeoplayer.android-engine.metal-render-target-move-format-candidate-build.v1",
            "status": "built_candidate_external_incremental",
            "scope_status": "candidate_only_not_installed",
            "runtime": [
                "installed": false,
                "launched": false,
                "runtime_900_soak": false,
                "vm_modified": false,
                "canonical_engine_modified": false,
                "canonical_source_modified": false,
                "applications_modified": false,
                "software_rendering_fallback": false,
            ],
        ])
        try write(receipt, to: root, path: receiptPath)
        let receiptDigest = Self.digest(receipt)
        let candidateRelease = "new0020-candidate"
        let hostObject: [String: Any] = [
            "schema": ManagedAndroidSystem.hostProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "source_schema": ManagedAndroidSystem.hostSourceSchema,
            "engine_path": "emulator/emulator",
            "engine_sha256": Self.digest(Data("engine".utf8)),
            "derived_angle_0019_layer": [
                "schema": "meomeoplayer.managed-android-host-angle-0019-reference.v1",
                "release_id": base.manifest.releaseID,
                "artifact_path": Self.anglePath,
                "derived_artifact_sha256": baseArtifactDigest,
                "production_rollout_accepted": false,
            ],
            "derived_angle_0020_layer": [
                "schema": "meomeoplayer.managed-android-host-angle-0020-reference.v1",
                "release_id": candidateRelease,
                "base_release_id": base.manifest.releaseID,
                "base_manifest_sha256": base.manifestSHA256,
                "base_host_provenance_sha256": base.manifest.hostSourceProvenance.sha256,
                "artifact_path": Self.anglePath,
                "base_artifact_sha256": baseArtifactDigest,
                "derived_artifact_sha256": artifactDigest,
                "candidate_receipt_path": receiptPath,
                "candidate_receipt_sha256": receiptDigest,
                "delta_provenance_path": deltaPath,
                "host_gpu_required": true,
                "software_rendering_fallback": false,
                "production_rollout_accepted": false,
                "guest_preserved": true,
                "parent_angle_layer": "derived_angle_0019_layer",
                "parent_angle_artifact_sha256": baseArtifactDigest,
            ],
        ]
        let hostData = try jsonData(hostObject)
        try write(hostData, to: root, path: Self.hostPath)
        let delta = try jsonData([
            "schema": "meomeoplayer.android-engine.angle-new0020-candidate-delta.v1",
            "release_id": candidateRelease,
            "base_release_id": base.manifest.releaseID,
            "base_manifest_sha256": base.manifestSHA256,
            "base_host_provenance_sha256": base.manifest.hostSourceProvenance.sha256,
            "base_guest_provenance_sha256": base.manifest.guestSourceProvenance.sha256,
            "artifact": [
                "path": Self.anglePath,
                "base_sha256": baseArtifactDigest,
                "derived_sha256": artifactDigest,
                "receipt_sha256": receiptDigest,
            ],
            "parent_angle_layer": [
                "name": "derived_angle_0019_layer",
                "artifact_sha256": baseArtifactDigest,
            ],
            "changed_paths": Self.edge0020Paths,
            "policy": [
                "base_guest_preserved": true,
                "all_other_host_bytes_preserved": true,
                "host_gpu_required": true,
                "software_rendering_fallback": false,
                "installation_performed": false,
                "runtime_launch": false,
                "production_rollout_accepted": false,
                "canonical_system_mutated": false,
                "parent_candidate_preserved": true,
            ],
        ])
        try write(delta, to: root, path: deltaPath)
        _ = try makeSnapshot(at: root, releaseID: candidateRelease)
    }

    private func createComposedCandidate(
        at root: URL,
        host: ManagedHostPromotion.PackageSnapshot
    ) throws {
        try clone(host.root, to: root)
        try write(Data("guest-composed".utf8), to: root, path: Self.guestPath)
        try write(Data("system-composed".utf8), to: root, path: Self.systemImagePath)
        try write(Data("vendor-composed".utf8), to: root, path: Self.vendorImagePath)
        try write(Data("userdata-composed".utf8), to: root, path: Self.userdataImagePath)
        let preCompositionInventory = try inventory(at: root)
        let preCompositionEntries = Dictionary(uniqueKeysWithValues: preCompositionInventory.map { ($0.path, $0) })
        var changed = Set<String>()
        var allPaths = Set<String>()
        allPaths.formUnion(host.inventory.keys)
        allPaths.formUnion(preCompositionEntries.keys)
        for path in allPaths where host.inventory[path] != preCompositionEntries[path] {
            changed.insert(path)
        }
        changed.insert(ManagedHostPromotionFixture.compositionPath)
        changed.insert(ManagedAndroidSystem.manifestFilename)
        let hostEntries = host.inventory.filter { !Self.isGuestPath($0.key) }
        let composition: [String: Any] = [
            "schema": "meomeoplayer.managed-android-guest-composition.v1",
            "status": "candidate_only_not_installed",
            "input_manifests": [
                "host_system": ["sha256": host.manifestSHA256, "release_id": host.manifest.releaseID],
            ],
            "changed_paths": changed.sorted(),
            "sources_before_after_unchanged": true,
            "host_preservation": [
                "unchanged": true,
                "host_provenance_path": Self.hostPath,
                "host_provenance_sha256": host.manifest.hostSourceProvenance.sha256,
                "non_guest_entries": hostEntries.count,
                "derived_iosurface_transport_layer_production_rollout_accepted": false,
            ],
            "replacement": ["prefixes": ["system-images/", "provenance/guest/"]],
            "recomputed_inventory": [
                "bound_by_output_system_json": true,
                "entry_count": host.inventory.count + 1,
            ],
            "policy": [
                "fresh_guest_composition": true,
                "canonical_system_mutated": false,
                "installation_performed": false,
                "production_rollout_accepted": false,
                "runtime_launched": false,
                "software_rendering_fallback_added": false,
            ],
        ]
        try write(try jsonData(composition), to: root, path: Self.compositionPath)
        _ = try makeSnapshot(at: root, releaseID: "composed-candidate")
    }

    private func makeSnapshot(at root: URL, releaseID: String? = nil) throws -> ManagedHostPromotion.PackageSnapshot {
        let existingManifestURL = root.appendingPathComponent(ManagedAndroidSystem.manifestFilename)
        let existingManifest: ManagedAndroidSystemManifest?
        if let data = try? Data(contentsOf: existingManifestURL) {
            existingManifest = try? JSONDecoder().decode(ManagedAndroidSystemManifest.self, from: data)
        } else {
            existingManifest = nil
        }
        let files = try inventory(at: root)
        let guestURL = root.appendingPathComponent(Self.guestPath)
        let hostURL = root.appendingPathComponent(Self.hostPath)
        let guestData = try Data(contentsOf: guestURL)
        let hostData = try Data(contentsOf: hostURL)
        let manifest = ManagedAndroidSystemManifest(
            releaseID: releaseID ?? existingManifest?.releaseID ?? "fixture-release",
            guestSourceProvenance: .init(path: Self.guestPath, sha256: Self.digest(guestData)),
            hostSourceProvenance: .init(path: Self.hostPath, sha256: Self.digest(hostData)),
            files: files
        )
        let data = try encoder.encode(manifest)
        try data.write(to: existingManifestURL, options: [.atomic])
        let entries = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })
        return ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: root,
            manifest: manifest,
            manifestSHA256: Self.digest(data),
            inventory: entries
        )
    }

    private func inventory(at root: URL) throws -> [ManagedAndroidSystemFile] {
        // FileManager's temporary directory can be a `/var` symlink while the
        // enumerator yields `/private/var` URLs.  Resolve both sides before
        // slicing the relative path so the fixture mirrors the loader's root
        // normalization and never invents UUID/path prefixes.
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let enumerator = FileManager.default.enumerator(at: canonicalRoot, includingPropertiesForKeys: [.isRegularFileKey], options: [])!
        var result: [ManagedAndroidSystemFile] = []
        for case let url as URL in enumerator {
            guard url.lastPathComponent != ManagedAndroidSystem.manifestFilename,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let canonicalURL = url.resolvingSymlinksInPath().standardizedFileURL
            let relative = String(canonicalURL.path.dropFirst(canonicalRoot.path.count + 1))
            let data = try Data(contentsOf: url)
            result.append(.init(path: relative, size: UInt64(data.count), sha256: Self.digest(data)))
        }
        return result.sorted { $0.path < $1.path }
    }

    private func createDirectories(at root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for path in ["emulator/lib64/gles_angle", "provenance/guest", "provenance/host", "platform-tools", "system-images/android-36/meomeo/arm64-v8a"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    private func writeImages(at root: URL, suffix: String) throws {
        for (path, value) in [
            (Self.systemImagePath, "system-\(suffix)"),
            (Self.vendorImagePath, "vendor-\(suffix)"),
            (Self.userdataImagePath, "userdata-\(suffix)"),
            (Self.kernelPath, "kernel-\(suffix)"),
        ] {
            try write(Data(value.utf8), to: root, path: path)
        }
    }

    private func writeGuest(at root: URL, value: String) throws {
        try write(try jsonData([
            "schema": ManagedAndroidSystem.guestProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "product_id": ManagedAndroidSystem.productID,
            "variant": ManagedAndroidSystem.variant,
            "abi": ManagedAndroidSystem.abi,
            "source_tag": "fixture",
            "google_bundle_status": "PREBAKED_IN_GUEST",
            "google_bundle_sha256": String(repeating: "c", count: 64),
            "root_service": "meomeorootd",
            "root_client": "su",
            "fixture_value": value,
        ]), to: root, path: Self.guestPath)
    }

    private func writeHost(at root: URL, object: [String: Any]) throws {
        try write(try jsonData(object), to: root, path: Self.hostPath)
    }

    private func write(_ data: Data, to root: URL, path: String) throws {
        let url = root.appendingPathComponent(path, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    private func clone(_ source: URL, to destination: URL) throws {
        try FileManager.default.copyItem(at: source, to: destination)
    }

    private func jsonData(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func imageInventorySHA256(_ package: ManagedHostPromotion.PackageSnapshot) -> String {
        let prefix = Self.imageDirectoryPath + "/"
        let records = package.inventory.values
            .filter { $0.path == Self.imageDirectoryPath || $0.path.hasPrefix(prefix) }
            .sorted { $0.path < $1.path }
            .map { entry in
                [
                    entry.path,
                    entry.kind.rawValue,
                    String(entry.size),
                    entry.sha256.lowercased(),
                    entry.target ?? "",
                ].joined(separator: "\u{1f}")
            }
            .joined(separator: "\n")
        return Self.digest(Data(records.utf8))
    }

    private static func isGuestPath(_ path: String) -> Bool {
        path.hasPrefix("system-images/") || path.hasPrefix("provenance/guest/")
    }

    private static let enginePath = "emulator/emulator"
    private static let adbPath = "platform-tools/adb"
    private static let imageDirectoryPath = "system-images/android-36/meomeo/arm64-v8a"
    private static let backendPath = "emulator/lib64/libgfxstream_backend.dylib"
    private static let anglePath = "emulator/lib64/gles_angle/libGLESv2.dylib"
    private static let eglPath = "emulator/lib64/gles_angle/libEGL.dylib"
    private static let hostPath = "provenance/host/managed-host-provenance.json"
    private static let guestPath = "provenance/guest/managed-guest-provenance.json"
    private static let systemImagePath = "system-images/android-36/meomeo/arm64-v8a/system.img"
    private static let vendorImagePath = "system-images/android-36/meomeo/arm64-v8a/vendor.img"
    private static let userdataImagePath = "system-images/android-36/meomeo/arm64-v8a/userdata.img"
    private static let kernelPath = "system-images/android-36/meomeo/arm64-v8a/kernel-ranchu"
    private static let compositionPath = "provenance/guest/managed-guest-composition.json"
    private static let edge0018Paths = [
        backendPath,
        hostPath,
        "provenance/host/new0018r1-iosurface-candidate-receipt.json",
        "provenance/host/new0018r1-iosurface-candidate-delta.json",
        "system.json",
    ]
    private static let edge0019Paths = [
        anglePath,
        hostPath,
        "provenance/host/new0019-angle-candidate-receipt.json",
        "provenance/host/new0019-angle-candidate-delta.json",
        "system.json",
    ]
    private static let edge0020Paths = [
        anglePath,
        hostPath,
        "provenance/host/new0020-angle-candidate-receipt.json",
        "provenance/host/new0020-angle-candidate-delta.json",
        "system.json",
    ]
}
