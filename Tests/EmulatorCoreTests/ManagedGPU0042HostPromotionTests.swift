import CryptoKit
import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedGPU0042HostPromotionTests: XCTestCase {
    private static let candidatePath = URL(fileURLWithPath: "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/meomeo-gpu0042-host050-home0919-sdk361-c74816c-20261025.meomeosystem")

    func testGPU0042SchemaIsSeparateFromCurrentAndRequiresNativeEvidence() {
        XCTAssertNotEqual(
            ManagedHostPromotion.gpu0042Schema,
            ManagedHostPromotion.currentSchema
        )
        XCTAssertEqual(
            ManagedHostPromotion.gpu0042Schema,
            "meomeoplayer.managed-host-gpu0042-promotion.v3"
        )
    }

    func testGPU0042StaticReviewStaysIneligibleAndMalformedProofIsRejected() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.candidatePath.path))

        let snapshot = try ManagedHostPromotion.PackageSnapshot.load(from: Self.candidatePath)
        let staticReview = try ManagedHostPromotion.reviewGPU0042(candidate: snapshot)
        XCTAssertFalse(staticReview.eligible)
        XCTAssertNil(staticReview.runtime)
        XCTAssertNil(staticReview.nativeEvidence)
        XCTAssertEqual(staticReview.backendSHA256, "df788ea5b67d9e26b22534a71018eacc15b34dbc55a1934c6422e72637d47d94")

        let proofURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpu0042-malformed-proof-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: proofURL) }
        try Data(#"{"schema":"meomeoplayer.managed-android-long-lifecycle.v1","status":"passed","stage":"complete"}"#.utf8)
            .write(to: proofURL, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.reviewGPU0042(
                candidate: snapshot,
                runtimeProof: proofURL
            )
        ) { error in
            let reason = String(describing: error)
            XCTAssertTrue(
                reason.contains("managed_system") ||
                reason.contains("canonical") ||
                reason.contains("package_path") ||
                reason.contains("gpu0042_proof_bundle"),
                reason
            )
        }
    }

    func testGPU0042ExecutionEnvelopeAcceptsTwoBoundNativeRuns() throws {
        let fixture = try GPU0042NativeEnvelopeFixture()
        defer { fixture.remove() }

        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0042ExecutionEnvelopeForTesting(
                at: fixture.proofURL,
                candidate: fixture.snapshot
            )
        )
    }

    func testGPU0042ExecutionEnvelopeRejectsCrossRunSessionReuse() throws {
        let fixture = try GPU0042NativeEnvelopeFixture()
        defer { fixture.remove() }

        var envelope = try fixture.envelopeObject()
        var second = try XCTUnwrap(envelope["second"] as? [String: Any])
        var secondIdentity = try XCTUnwrap(second["identity"] as? [String: Any])
        var observer = try XCTUnwrap(envelope["observer_identity"] as? [String: Any])
        var observerSecond = try XCTUnwrap(observer["second"] as? [String: Any])
        secondIdentity["session_epoch"] = fixture.firstSessionEpoch
        observerSecond["session_epoch"] = fixture.firstSessionEpoch
        second["identity"] = secondIdentity
        observer["second"] = observerSecond
        envelope["second"] = second
        try fixture.writeEnvelope(envelope)
        try fixture.refreshProofEnvelopeDescriptor()

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0042ExecutionEnvelopeForTesting(
                at: fixture.proofURL,
                candidate: fixture.snapshot
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("session epoch"))
        }
    }

    func testGPU0042ProofBundleAcceptsSeparateLifecycleAndDisplayRuns() throws {
        let fixture = try GPU0042NativeEnvelopeFixture()
        defer { fixture.remove() }

        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0042ProofBundleForTesting(
                at: fixture.bundleURL,
                candidate: fixture.snapshot,
                backendSHA256: fixture.backendDigest
            )
        )
    }

    func testGPU0042V2AcceptsExplicitUnavailableGlobalFenceCounters() throws {
        let fixture = try GPU0042NativeEnvelopeFixture()
        defer { fixture.remove() }

        var proof = try fixture.proofObject()
        var native = try XCTUnwrap(proof["gpu0042_native"] as? [String: Any])
        native["schema"] = "meomeoplayer.gpu0042-native-iosurface-proof.v2"
        var iosurface = try XCTUnwrap(native["iosurface"] as? [String: Any])
        iosurface.removeValue(forKey: "fence_failures")
        iosurface.removeValue(forKey: "fence_timeouts")
        iosurface.removeValue(forKey: "unsignaled_slot_recycles")
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "native-v3 producer does not emit global fence counters; idle request telemetry is not a fence metric",
        ]
        native["iosurface"] = iosurface
        proof["gpu0042_native"] = native
        try fixture.writeProofObject(proof)
        try fixture.refreshBundleDisplayProofDescriptor()

        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0042ProofBundleForTesting(
                at: fixture.bundleURL,
                candidate: fixture.snapshot,
                backendSHA256: fixture.backendDigest
            )
        )
        XCTAssertNil(iosurface["fence_failures"])
        XCTAssertNil(iosurface["fence_timeouts"])
        XCTAssertNil(iosurface["unsignaled_slot_recycles"])
    }

    func testGPU0042V2RejectsFabricatedGlobalFenceCounterFields() throws {
        let fixture = try GPU0042NativeEnvelopeFixture()
        defer { fixture.remove() }

        var proof = try fixture.proofObject()
        var native = try XCTUnwrap(proof["gpu0042_native"] as? [String: Any])
        native["schema"] = "meomeoplayer.gpu0042-native-iosurface-proof.v2"
        var iosurface = try XCTUnwrap(native["iosurface"] as? [String: Any])
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "producer did not emit global counters",
        ]
        // A v2 proof cannot smuggle an unobserved zero alongside the explicit
        // unavailable status; that would make the receipt appear stronger
        // than the producer's actual telemetry.
        iosurface["fence_failures"] = 0
        native["iosurface"] = iosurface
        proof["gpu0042_native"] = native
        try fixture.writeProofObject(proof)
        try fixture.refreshBundleDisplayProofDescriptor()

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0042ProofBundleForTesting(
                at: fixture.bundleURL,
                candidate: fixture.snapshot,
                backendSHA256: fixture.backendDigest
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("must not include unobserved global fence counters"))
        }
    }

    func testGPU0042ProofBundleRejectsCrossComponentRunReuse() throws {
        let fixture = try GPU0042NativeEnvelopeFixture()
        defer { fixture.remove() }

        var bundle = try fixture.bundleObject()
        let lifecycle = try XCTUnwrap(bundle["lifecycle_run"] as? [String: Any])
        let lifecycleRunID = try XCTUnwrap(lifecycle["run_id"] as? String)
        var display = try XCTUnwrap(bundle["display_run"] as? [String: Any])
        display["run_id"] = lifecycleRunID
        bundle["display_run"] = display
        try fixture.writeBundle(bundle)

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0042ProofBundleForTesting(
                at: fixture.bundleURL,
                candidate: fixture.snapshot,
                backendSHA256: fixture.backendDigest
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("distinct run IDs"))
        }
    }

    func testGPU0042ProofBundleRejectsTamperedLifecycleArtifact() throws {
        let fixture = try GPU0042NativeEnvelopeFixture()
        defer { fixture.remove() }

        try Data(#"{"schema":"meomeoplayer.managed-android-long-lifecycle.v1","status":"tampered"}"#.utf8)
            .write(to: fixture.lifecycleProofURL, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0042ProofBundleForTesting(
                at: fixture.bundleURL,
                candidate: fixture.snapshot,
                backendSHA256: fixture.backendDigest
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("sha256"))
        }
    }
}

private final class GPU0042NativeEnvelopeFixture {
    let parent: URL
    let candidateRoot: URL
    let snapshot: ManagedHostPromotion.PackageSnapshot
    let proofURL: URL
    let lifecycleProofURL: URL
    let envelopeURL: URL
    let bundleURL: URL
    let firstSessionEpoch = "first-session-epoch"

    private let candidateManifestSHA256 = String(repeating: "a", count: 64)
    private let hostProvenanceSHA256 = String(repeating: "b", count: 64)
    private let backendSHA256 = String(repeating: "c", count: 64)
    var backendDigest: String { backendSHA256 }
    private let firstIdentity: [String: Any] = [
        "engine_pid": 1001,
        "engine_pidversion": 10,
        "player_pid": 2001,
        "player_pidversion": 20,
        "session_epoch": "first-session-epoch",
        "boot_id": "first-boot-id",
        "surface_service_name": "surface-first",
    ]
    private let secondIdentity: [String: Any] = [
        "engine_pid": 1002,
        "engine_pidversion": 11,
        "player_pid": 2002,
        "player_pidversion": 21,
        "session_epoch": "second-session-epoch",
        "boot_id": "second-boot-id",
        "surface_service_name": "surface-second",
    ]

    init() throws {
        parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpu0042-envelope-" + UUID().uuidString, isDirectory: true)
        candidateRoot = parent.appendingPathComponent("candidate", isDirectory: true)
        try FileManager.default.createDirectory(at: candidateRoot, withIntermediateDirectories: true)
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "fixture-gpu0042-envelope",
            guestSourceProvenance: .init(path: "provenance/guest.json", sha256: String(repeating: "d", count: 64)),
            hostSourceProvenance: .init(path: "provenance/host.json", sha256: hostProvenanceSHA256),
            files: []
        )
        snapshot = ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: candidateRoot,
            manifest: manifest,
            manifestSHA256: candidateManifestSHA256,
            inventory: [:]
        )
        proofURL = parent.appendingPathComponent("lifecycle-proof.json")
        lifecycleProofURL = parent.appendingPathComponent("managed-lifecycle-proof.json")
        envelopeURL = parent.appendingPathComponent("execution-envelope.json")
        bundleURL = parent.appendingPathComponent("gpu0042-proof-bundle.json")
        try writeArtifacts(for: firstIdentity, stem: "first")
        try writeArtifacts(for: secondIdentity, stem: "second")
        let firstDiagnostics = diagnostics(stem: "first")
        let secondDiagnostics = diagnostics(stem: "second")
        let envelope: [String: Any] = [
            "schema": "meomeoplayer.gpu0042-native-execution-envelope.v1",
            "candidate_manifest_sha256": candidateManifestSHA256,
            "proof_path": proofURL.standardizedFileURL.path,
            "package_path": candidateRoot.standardizedFileURL.path,
            "observer_identity": [
                "schema": "meomeoplayer.gpu0042-native-observer-identity.v1",
                "source": "native-runtime-observer",
                "identity_fence_verified": true,
                "first": firstIdentity,
                "second": secondIdentity,
            ],
            "first": ["identity": firstIdentity, "diagnostics": firstDiagnostics],
            "second": ["identity": secondIdentity, "diagnostics": secondDiagnostics],
        ]
        try writeEnvelope(envelope)
        try writeProof(firstDiagnostics: firstDiagnostics)
        try writeLifecycleProof()
        try writeBundle()
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }

    func envelopeObject() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: envelopeURL)) as? [String: Any])
    }

    func bundleObject() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bundleURL)) as? [String: Any])
    }

    func proofObject() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: proofURL)) as? [String: Any])
    }

    func writeEnvelope(_ value: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: envelopeURL, options: [.atomic])
    }

    func writeBundle(_ value: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: bundleURL, options: [.atomic])
    }

    func writeProofObject(_ value: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: proofURL, options: [.atomic])
    }

    func refreshBundleDisplayProofDescriptor() throws {
        var bundle = try bundleObject()
        var display = try XCTUnwrap(bundle["display_run"] as? [String: Any])
        display["proof"] = descriptor(proofURL)
        bundle["display_run"] = display
        try writeBundle(bundle)
    }

    func refreshProofEnvelopeDescriptor() throws {
        var proof = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: proofURL)) as? [String: Any])
        var native = try XCTUnwrap(proof["gpu0042_native"] as? [String: Any])
        native["execution_envelope"] = descriptor(envelopeURL)
        proof["gpu0042_native"] = native
        try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
            .write(to: proofURL, options: [.atomic])
    }

    private func writeArtifacts(for identity: [String: Any], stem: String) throws {
        let enginePID = try XCTUnwrap(identity["engine_pid"] as? Int)
        let enginePIDVersion = try XCTUnwrap(identity["engine_pidversion"] as? Int)
        let service = try XCTUnwrap(identity["surface_service_name"] as? String)
        let receipt: [String: Any] = [
            "schema": "meomeoplayer.iosurface-native-diagnostic-receipt.v3",
            "status": "valid",
            "error": NSNull(),
            "checker": ["status": "valid", "returncode": 0],
            "helper": ["returncode": 0],
            "native_validation": [
                "frame_count": 19,
                "distinct_barcode_ids": 19,
                "raw_artifact_count": 19,
                "marker_failure_count": 0,
                "pixel_evidence": "marker_validated",
                "held_frame": ["attempted": true, "status": "valid", "unchanged_before_ack": true, "producer_advanced": true, "competing_frames": 3],
                "lease_lifecycle": ["status": "passed", "full_lease_gate_passed": true],
            ],
            "acceptance": ["lease_lifecycle": ["status": "passed", "full_lease_gate_passed": true], "pixel_transport": "valid"],
            "plan": plan(enginePID: enginePID, enginePIDVersion: enginePIDVersion, service: service),
        ]
        let verification: [String: Any] = [
            "schema": "meomeoplayer.iosurface-correctness-verification.v3",
            "status": "valid",
            "transport": "native-iosurface-mach-send-right",
            "frame_count": 19,
            "valid_frame_count": 19,
            "marker_failure_count": 0,
            "errors": [],
            "readback_scope": "diagnostic_only",
            "timing_scope": "excluded_from_performance_measurement",
            "lease_lifecycle": ["status": "passed", "full_lease_gate_passed": true],
            "server_pid": enginePID,
            "server_pidversion": enginePIDVersion,
        ]
        let raw: [String: Any] = [
            "schema": "meomeoplayer.iosurface-correctness.v3",
            "transport": "native-iosurface-mach-send-right",
            "readback_scope": "diagnostic_only",
            "timing_scope": "excluded_from_performance_measurement",
            "server_pid": enginePID,
            "server_pidversion": enginePIDVersion,
            "pixel_evidence": "marker_validated",
            "marker_failure_count": 0,
            "errors": [],
            "frames": Array(repeating: ["valid": true], count: 19),
            "held_frame": ["status": "valid", "unchanged_before_ack": true, "producer_advanced": true],
        ]
        let metal: [String: Any] = [
            "schema": 1,
            "generation": stem == "first" ? 1 : 2,
            "actualUploadMode": "iosurface",
            "cpuPixelBytesCopied": 0,
            "stagingBytes": 0,
            "errors": 0,
            "drawRetryExhausted": 0,
            "drawableUnavailable": 0,
            "received": 19,
            "presented": 19,
            "uniqueContentPresented": 19,
        ]
        let surface: [String: Any] = [
            "schema": 2,
            "metricsGeneration": stem + "-metrics",
            "serviceName": service,
            "expectedServerPID": enginePID,
            "errors": 0,
            "acknowledgementFailures": 0,
            "frames": 19,
            "acknowledgements": 19,
        ]
        try writeJSON(receipt, name: "\(stem)-receipt.json")
        try writeJSON(verification, name: "\(stem)-verification.json")
        try writeJSON(raw, name: "\(stem)-raw.json")
        try writeJSON(metal, name: "\(stem)-metal.json")
        try writeJSON(surface, name: "\(stem)-surface.json")
    }

    private func plan(enginePID: Int, enginePIDVersion: Int, service: String) -> [String: Any] {
        [
            "bounded_diagnostic": [
                "frames": 19, "bursts": 3, "competitor_frames": 3,
                "timeout_ms": 1500, "no_frame_retries": 600,
                "allow_marker_failures": false, "held_frame_check": true,
                "raw_readback": "one IOSurfaceLock/read-only copy per returned frame; timing excluded",
            ],
            "inputs": ["expected_server_pid": enginePID, "expected_server_pidversion": enginePIDVersion, "surface_service_name": service],
            "safety": [
                "calls_legacy_get_screenshot": false,
                "diagnostic_readback_excluded_from_performance": true,
                "iosurface_ids_or_mach_port_names_emitted": false,
                "launches_player": false, "launches_vm": false,
                "software_rendering_allowed": false, "starts_adb": false, "stops_vm": false,
            ],
        ]
    }

    private func diagnostics(stem: String) -> [String: Any] {
        [
            "native_diagnostic_receipt": descriptor(parent.appendingPathComponent("\(stem)-receipt.json")),
            "native_diagnostic_verification": descriptor(parent.appendingPathComponent("\(stem)-verification.json")),
            "raw_correctness": descriptor(parent.appendingPathComponent("\(stem)-raw.json")),
            "host_metal_metrics": descriptor(parent.appendingPathComponent("\(stem)-metal.json")),
            "host_surface_metrics": descriptor(parent.appendingPathComponent("\(stem)-surface.json")),
        ]
    }

    private func writeProof(firstDiagnostics: [String: Any]) throws {
        let first = firstIdentity
        let native: [String: Any] = [
            "schema": "meomeoplayer.gpu0042-native-iosurface-proof.v1",
            "proof_manifest_sha256": candidateManifestSHA256,
            "proof_host_provenance_sha256": hostProvenanceSHA256,
            "proof_backend_sha256": backendSHA256,
            "host_gpu": true,
            "angle_metal": true,
            "native_diagnostic_receipt": firstDiagnostics["native_diagnostic_receipt"]!,
            "native_diagnostic_verification": firstDiagnostics["native_diagnostic_verification"]!,
            "raw_correctness": firstDiagnostics["raw_correctness"]!,
            "host_metal_metrics": firstDiagnostics["host_metal_metrics"]!,
            "host_surface_metrics": firstDiagnostics["host_surface_metrics"]!,
            "execution_envelope": descriptor(envelopeURL),
            "iosurface": [
                "transport": "iosurface", "native": true,
                "pixel_sample_count": 19, "nonzero_pixel_sample_count": 19,
                "cpu_pixel_bytes_copied": 0, "staging_bytes": 0,
                "fence_failures": 0, "fence_timeouts": 0,
                "unsignaled_slot_recycles": 0, "surface_frames": 19,
                "acknowledgement_failures": 0,
            ],
            "identity": [
                "identity_fence_verified": true, "same_engine_process": true, "same_player_process": true,
                "engine_pid": first["engine_pid"]!, "engine_pidversion": first["engine_pidversion"]!,
                "player_pid": first["player_pid"]!, "player_pidversion": first["player_pidversion"]!,
                "session_epoch": first["session_epoch"]!, "boot_id": first["boot_id"]!,
                "surface_service_name": first["surface_service_name"]!,
            ],
            "restart": [
                "restart_verified": true, "attempted": true, "clean_stop": true,
                "second_boot_fence_verified": true, "second_iosurface_frame_progressed": true,
                "session_epochs_distinct": true, "first_exit_status": 0, "second_exit_status": 0,
                "second_pixel_sample_count": 19, "second_nonzero_pixel_sample_count": 19,
                "second_engine_pid": secondIdentity["engine_pid"]!, "second_engine_pidversion": secondIdentity["engine_pidversion"]!,
                "second_player_pid": secondIdentity["player_pid"]!, "second_player_pidversion": secondIdentity["player_pidversion"]!,
                "second_session_epoch": secondIdentity["session_epoch"]!, "second_boot_id": secondIdentity["boot_id"]!,
                "second_surface_service_name": secondIdentity["surface_service_name"]!,
            ],
        ]
        let proof: [String: Any] = [
            "package_path": candidateRoot.standardizedFileURL.path,
            "gpu0042_native": native,
        ]
        try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
            .write(to: proofURL, options: [.atomic])
    }

    private func writeLifecycleProof() throws {
        let proof: [String: Any] = [
            "schema": "meomeoplayer.managed-android-long-lifecycle.v1",
            "status": "passed",
            "stage": "complete",
            "package_path": candidateRoot.standardizedFileURL.path,
            "instance_id": "lifecycle-instance-1",
            "session": [
                "epoch": "lifecycle-session-epoch",
                "process_id": 3001,
                "surface_server_pid": 3001,
                "surface_service_name": "lifecycle-service",
            ],
            "boot": ["boot_id": "lifecycle-boot-id"],
        ]
        try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
            .write(to: lifecycleProofURL, options: [.atomic])
    }

    private func writeBundle() throws {
        let lifecycleRunID = "lifecycle-run-1"
        let displayRunID = "display-run-1"
        let lifecycleIdentity: [String: Any] = [
            "schema": "meomeoplayer.gpu0042-lifecycle-run-identity.v1",
            "identity_fence_verified": true,
            "run_id": lifecycleRunID,
            "instance_id": "lifecycle-instance-1",
            "session_epoch": "lifecycle-session-epoch",
            "boot_id": "lifecycle-boot-id",
            "surface_server_pid": 3001,
            "surface_service_name": "lifecycle-service",
        ]
        let displayIdentity = { (identity: [String: Any]) -> [String: Any] in
            var value = identity
            value["schema"] = "meomeoplayer.gpu0042-display-run-identity.v1"
            value["identity_fence_verified"] = true
            value["run_id"] = displayRunID
            return value
        }
        let bundle: [String: Any] = [
            "schema": "meomeoplayer.gpu0042-proof-bundle.v1",
            "candidate_manifest_sha256": candidateManifestSHA256,
            "host_provenance_sha256": hostProvenanceSHA256,
            "backend_sha256": backendSHA256,
            "relationship": [
                "identity_scope": "separate_component_runs",
                "candidate_bound": true,
                "host_provenance_bound": true,
                "backend_bound": true,
                "no_shared_process_identity_join": true,
            ],
            "lifecycle_run": [
                "component": "managed-android-long-lifecycle",
                "run_id": lifecycleRunID,
                "proof": descriptor(lifecycleProofURL),
                "identity": lifecycleIdentity,
            ],
            "display_run": [
                "component": "native-iosurface-diagnostic",
                "run_id": displayRunID,
                "identity_fence_verified": true,
                "proof": descriptor(proofURL),
                "first": displayIdentity(firstIdentity),
                "second": displayIdentity(secondIdentity),
            ],
        ]
        try writeBundle(bundle)
    }

    private func writeJSON(_ value: Any, name: String) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: parent.appendingPathComponent(name), options: [.atomic])
    }

    private func descriptor(_ url: URL) -> [String: Any] {
        let data = try! Data(contentsOf: url)
        return ["path": url.standardizedFileURL.path, "sha256": Self.digest(data)]
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
