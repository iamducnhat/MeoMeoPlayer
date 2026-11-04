import CryptoKit
import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedGPU0046HostPromotionTests: XCTestCase {
    func testGPU0046UsesDistinctReceiptAndProofFamilies() {
        XCTAssertNotEqual(ManagedHostPromotion.gpu0046Schema, ManagedHostPromotion.gpu0042Schema)
        XCTAssertNotEqual(ManagedHostPromotion.gpu0046Schema, ManagedHostPromotion.currentSchema)
        XCTAssertEqual(
            ManagedHostPromotion.gpu0046Schema,
            "meomeoplayer.managed-host-gpu0046-promotion.v1"
        )
    }

    func testForeignGPU0042ReceiptDoesNotFallThroughAsGPU0046() throws {
        let fixture = try GPU0046PromotionFixture()
        defer { fixture.remove() }
        try fixture.writeReceipt(["schema": ManagedHostPromotion.gpu0042Schema])

        let loaded = try ManagedHostPromotion.loadAcceptedGPU0046ReviewIfApplicable(
            at: fixture.receiptURL,
            for: fixture.snapshot
        )
        XCTAssertNil(loaded)
    }

    func testRecognizedMalformedGPU0046ReceiptFailsClosed() throws {
        let fixture = try GPU0046PromotionFixture()
        defer { fixture.remove() }
        try fixture.writeReceipt(["schema": ManagedHostPromotion.gpu0046Schema])

        XCTAssertThrowsError(
            try ManagedHostPromotion.loadAcceptedGPU0046ReviewIfApplicable(
                at: fixture.receiptURL,
                for: fixture.snapshot
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("valid review"), String(describing: error))
        }
    }

    func testGPU0046ProofBundleRejectsGPU0042SchemaBeforeNativeFallback() throws {
        let fixture = try GPU0046PromotionFixture()
        defer { fixture.remove() }
        let bundleURL = fixture.parent.deletingLastPathComponent()
            .appendingPathComponent("gpu0046-foreign-proof-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        try Data(
            #"{"schema":"meomeoplayer.gpu0042-proof-bundle.v1"}"#.utf8
        ).write(to: bundleURL, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ProofBundleForTesting(
                at: bundleURL,
                candidate: fixture.snapshot,
                backendSHA256: fixture.backendSHA256
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("gpu0046_proof_bundle.schema"), String(describing: error))
        }
    }

    func testGPU0046AcceptsExplicitUnavailableGlobalFenceCounters() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface.removeValue(forKey: "fence_failures")
        iosurface.removeValue(forKey: "fence_timeouts")
        iosurface.removeValue(forKey: "unsignaled_slot_recycles")
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "native-v3 does not expose global fence lifetime counters",
        ]

        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0046IOSurfaceMetricsForTesting(iosurface)
        )
    }

    func testGPU0046PreservesWhitespaceAroundUnavailableGlobalFenceReason() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface.removeValue(forKey: "fence_failures")
        iosurface.removeValue(forKey: "fence_timeouts")
        iosurface.removeValue(forKey: "unsignaled_slot_recycles")
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "  native-v3 does not expose global fence lifetime counters  ",
        ]

        let observedReason = try ManagedHostPromotion.validateGPU0046IOSurfaceMetricsForTesting(iosurface)
        XCTAssertEqual(
            observedReason,
            "  native-v3 does not expose global fence lifetime counters  "
        )
    }

    func testGPU0046RejectsFabricatedZeroCountersAlongsideUnavailableClaim() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "native-v3 does not expose global fence lifetime counters",
        ]

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("either direct fence counters"), String(describing: error))
        }
    }

    func testGPU0046RejectsNonzeroObservedFenceCounter() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface["fence_timeouts"] = 1

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("fence_timeouts"), String(describing: error))
        }
    }

    func testGPU0046RejectsWrongGlobalFenceScope() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface.removeValue(forKey: "fence_failures")
        iosurface.removeValue(forKey: "fence_timeouts")
        iosurface.removeValue(forKey: "unsignaled_slot_recycles")
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-only",
            "reason": "native-v3 does not expose global fence lifetime counters",
        ]

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("scope"), String(describing: error))
        }
    }

    func testGPU0046RequiresLeaseGateWhenFenceCountersAreUnavailable() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface.removeValue(forKey: "fence_failures")
        iosurface.removeValue(forKey: "fence_timeouts")
        iosurface.removeValue(forKey: "unsignaled_slot_recycles")
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "native-v3 does not expose global fence lifetime counters",
        ]
        iosurface.removeValue(forKey: "lease_lifecycle")

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("lease_lifecycle"), String(describing: error))
        }
    }

    func testGPU0046ExecutionEnvelopeIdentityRequiresNestedFamilyAndRunID() throws {
        var identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0046-display-run-identity.v1")
        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0046ExecutionIdentityForTesting(
                identity,
                runID: "display-run"
            )
        )

        identity["schema"] = "meomeoplayer.gpu0042-display-run-identity.v1"
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ExecutionIdentityForTesting(
                identity,
                runID: "display-run"
            )
        )

        identity["schema"] = "meomeoplayer.gpu0046-display-run-identity.v1"
        identity["run_id"] = "different-run"
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ExecutionIdentityForTesting(
                identity,
                runID: "display-run"
            )
        )
    }

    func testGPU0046ExecutionEnvelopeUsesGPU0046ObservationFamily() throws {
        let fixture = try GPU0046ExecutionEnvelopeFixture()
        defer { fixture.remove() }

        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0046ExecutionEnvelopeForTesting(
                at: fixture.proofURL,
                candidate: fixture.snapshot
            )
        )
    }

    func testGPU0046LoadsAndBindsAllPerRunObservationDescriptors() throws {
        let fixture = try GPU0046PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0046-display-run-identity.v1")
        var descriptors: [String: Any] = [:]

        let identityEvidence: [String: Any] = [
            "schema": "meomeoplayer.gpu0046-native-identity-observation.v1",
            "manifest_sha256": manifest,
            "run_id": runID,
            "identity_fence_verified": true,
            "same_engine_process": true,
            "same_player_process": true,
            "engine_pid": 101,
            "engine_pidversion": 11,
            "player_pid": 202,
            "player_pidversion": 22,
            "session_epoch": "epoch-1",
            "boot_id": "boot-1",
            "surface_service_name": "surface-1",
        ]
        descriptors["identity_observation"] = try fixture.writeExternal(
            identityEvidence,
            name: "gpu0046-identity"
        )

        let graphicsEvidence: [String: Any] = [
            "schema": "meomeoplayer.gpu0046-native-graphics-observation.v1",
            "manifest_sha256": manifest,
            "run_id": runID,
            "host_gpu": true,
            "angle_metal": true,
            "source": "native-observer",
            "renderer": "ANGLE Metal",
            "gpu_mode": "host-gpu",
        ]
        descriptors["graphics_observation"] = try fixture.writeExternal(
            graphicsEvidence,
            name: "gpu0046-graphics"
        )

        var transportEvidence = Self.validTransportEvidence(manifest: manifest)
        transportEvidence["run_id"] = runID
        descriptors["transport_observation"] = try fixture.writeExternal(
            transportEvidence,
            name: "gpu0046-transport"
        )
        let transportValues = Self.validTransportValues()
        let diagnostics = [
            "identity_observation": descriptors["identity_observation"]!,
            "graphics_observation": descriptors["graphics_observation"]!,
            "transport_observation": descriptors["transport_observation"]!,
            "transport_values": transportValues,
        ]

        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0046ObservationDescriptorsForTesting(
                diagnostics,
                candidate: fixture.snapshot,
                expectedIdentity: identity,
                runID: runID,
                metalMetrics: ["cpuPixelBytesCopied": 0, "stagingBytes": 0],
                surfaceMetrics: ["frames": 19, "acknowledgementFailures": 0]
            )
        )
    }

    func testGPU0046RejectsMismatchedOrWrongTypeOptionalObservationRunID() throws {
        let fixture = try GPU0046PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0046-display-run-identity.v1")
        let identityDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-identity-observation.v1",
                "manifest_sha256": manifest,
                "run_id": runID,
                "identity_fence_verified": true,
                "same_engine_process": true,
                "same_player_process": true,
                "engine_pid": 101,
                "engine_pidversion": 11,
                "player_pid": 202,
                "player_pidversion": 22,
                "session_epoch": "epoch-1",
                "boot_id": "boot-1",
                "surface_service_name": "surface-1",
            ],
            name: "gpu0046-identity"
        )
        let mismatchedGraphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "run_id": "other-run",
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0046-graphics-mismatched-run"
        )
        let transportDescriptor = try fixture.writeExternal(
            Self.validTransportEvidence(manifest: manifest),
            name: "gpu0046-transport"
        )
        let baseDiagnostics: [String: Any] = [
            "identity_observation": identityDescriptor,
            "graphics_observation": mismatchedGraphicsDescriptor,
            "transport_observation": transportDescriptor,
            "transport_values": Self.validTransportValues(),
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ObservationDescriptorsForTesting(
                baseDiagnostics,
                candidate: fixture.snapshot,
                expectedIdentity: identity,
                runID: runID,
                metalMetrics: ["cpuPixelBytesCopied": 0, "stagingBytes": 0],
                surfaceMetrics: ["frames": 19, "acknowledgementFailures": 0]
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("graphics_observation.run_id"), String(describing: error))
        }

        let validGraphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "run_id": runID,
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0046-graphics-valid-run"
        )
        var wrongTypeTransport = Self.validTransportEvidence(manifest: manifest)
        wrongTypeTransport["run_id"] = 42
        let wrongTypeTransportDescriptor = try fixture.writeExternal(
            wrongTypeTransport,
            name: "gpu0046-transport-wrong-run-type"
        )
        let wrongTypeDiagnostics: [String: Any] = [
            "identity_observation": identityDescriptor,
            "graphics_observation": validGraphicsDescriptor,
            "transport_observation": wrongTypeTransportDescriptor,
            "transport_values": Self.validTransportValues(),
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ObservationDescriptorsForTesting(
                wrongTypeDiagnostics,
                candidate: fixture.snapshot,
                expectedIdentity: identity,
                runID: runID,
                metalMetrics: ["cpuPixelBytesCopied": 0, "stagingBytes": 0],
                surfaceMetrics: ["frames": 19, "acknowledgementFailures": 0]
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("transport_observation.run_id"), String(describing: error))
        }
    }

    func testGPU0046RejectsReplacedTransportObservationAndNonzeroSecondSummary() throws {
        let fixture = try GPU0046PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0046-display-run-identity.v1")
        let identityDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-identity-observation.v1",
                "manifest_sha256": manifest,
                "run_id": runID,
                "identity_fence_verified": true,
                "same_engine_process": true,
                "same_player_process": true,
                "engine_pid": 101,
                "engine_pidversion": 11,
                "player_pid": 202,
                "player_pidversion": 22,
                "session_epoch": "epoch-1",
                "boot_id": "boot-1",
                "surface_service_name": "surface-1",
            ],
            name: "gpu0046-identity"
        )
        let graphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0046-graphics"
        )
        let transportEvidence = Self.validTransportEvidence(manifest: manifest)
        let transportDescriptor = try fixture.writeExternal(
            transportEvidence,
            name: "gpu0046-transport"
        )
        try fixture.replaceExternal(
            transportEvidence.merging(["surface_frames": 20]) { _, replacement in replacement },
            name: "gpu0046-transport"
        )
        let diagnostics = [
            "identity_observation": identityDescriptor,
            "graphics_observation": graphicsDescriptor,
            "transport_observation": transportDescriptor,
            "transport_values": Self.validTransportValues(),
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ObservationDescriptorsForTesting(
                diagnostics,
                candidate: fixture.snapshot,
                expectedIdentity: identity,
                runID: runID,
                metalMetrics: ["cpuPixelBytesCopied": 0, "stagingBytes": 0],
                surfaceMetrics: ["frames": 19, "acknowledgementFailures": 0]
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("sha256"), String(describing: error))
        }
    }

    func testGPU0046RejectsSoftwareGraphicsObservationAndMismatchedSummary() throws {
        let fixture = try GPU0046PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0046-display-run-identity.v1")
        let identityDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-identity-observation.v1",
                "manifest_sha256": manifest,
                "run_id": runID,
                "identity_fence_verified": true,
                "same_engine_process": true,
                "same_player_process": true,
                "engine_pid": 101,
                "engine_pidversion": 11,
                "player_pid": 202,
                "player_pidversion": 22,
                "session_epoch": "epoch-1",
                "boot_id": "boot-1",
                "surface_service_name": "surface-1",
            ],
            name: "gpu0046-identity"
        )
        let graphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "host_gpu": false,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "SwiftShader",
                "gpu_mode": "software",
            ],
            name: "gpu0046-graphics"
        )
        let transportEvidence = Self.validTransportEvidence(manifest: manifest)
        let transportDescriptor = try fixture.writeExternal(
            transportEvidence,
            name: "gpu0046-transport"
        )
        var summary = Self.validTransportValues()
        summary["surface_frames"] = 18
        let diagnostics = [
            "identity_observation": identityDescriptor,
            "graphics_observation": graphicsDescriptor,
            "transport_observation": transportDescriptor,
            "transport_values": summary,
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ObservationDescriptorsForTesting(
                diagnostics,
                candidate: fixture.snapshot,
                expectedIdentity: identity,
                runID: runID,
                metalMetrics: ["cpuPixelBytesCopied": 0, "stagingBytes": 0],
                surfaceMetrics: ["frames": 19, "acknowledgementFailures": 0]
            )
        ) { error in
            XCTAssertTrue(
                String(describing: error).contains("host_gpu") ||
                String(describing: error).contains("surface_frames"),
                String(describing: error)
            )
        }

        let validGraphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0046-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0046-graphics-valid"
        )
        var mismatchedSummary = Self.validTransportValues()
        mismatchedSummary["surface_frames"] = 20
        let mismatchDiagnostics = [
            "identity_observation": identityDescriptor,
            "graphics_observation": validGraphicsDescriptor,
            "transport_observation": transportDescriptor,
            "transport_values": mismatchedSummary,
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0046ObservationDescriptorsForTesting(
                mismatchDiagnostics,
                candidate: fixture.snapshot,
                expectedIdentity: identity,
                runID: runID,
                metalMetrics: ["cpuPixelBytesCopied": 0, "stagingBytes": 0],
                surfaceMetrics: ["frames": 19, "acknowledgementFailures": 0]
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("surface_frames"), String(describing: error))
        }
    }

    func testRealGPU0046CandidateIsIneligibleUntilProofIsPresent() throws {
        guard let path = ProcessInfo.processInfo.environment["MEOMEO_GPU0046_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("set MEOMEO_GPU0046_CANDIDATE_PACKAGE to run against the exported GPU0046 package")
        }
        let candidate = try ManagedHostPromotion.PackageSnapshot.load(from: URL(fileURLWithPath: path))
        let review = try ManagedHostPromotion.reviewGPU0046(candidate: candidate)
        XCTAssertFalse(review.eligible)
        XCTAssertNil(review.runtime)
        XCTAssertNil(review.nativeEvidence)
    }

    private static func validIOSurfaceMetrics() -> [String: Any] {
        [
            "transport": "iosurface",
            "native": true,
            "pixel_sample_count": 19,
            "nonzero_pixel_sample_count": 19,
            "cpu_pixel_bytes_copied": 0,
            "staging_bytes": 0,
            "fence_failures": 0,
            "fence_timeouts": 0,
            "unsignaled_slot_recycles": 0,
            "surface_frames": 19,
            "acknowledgement_failures": 0,
            "lease_lifecycle": [
                "status": "passed",
                "full_lease_gate_passed": true,
            ],
        ]
    }

    private static func validExecutionIdentity(schema: String) -> [String: Any] {
        [
            "schema": schema,
            "identity_fence_verified": true,
            "run_id": "display-run",
            "engine_pid": 101,
            "engine_pidversion": 11,
            "player_pid": 202,
            "player_pidversion": 22,
            "session_epoch": "epoch-1",
            "boot_id": "boot-1",
            "surface_service_name": "surface-1",
        ]
    }

    private static func validTransportEvidence(manifest: String) -> [String: Any] {
        [
            "schema": "meomeoplayer.gpu0046-native-transport-observation.v1",
            "manifest_sha256": manifest,
            "scope": "native-diagnostic-and-current-metrics",
            "global_fence_counters": [
                "status": "unavailable",
                "scope": "native-diagnostic-and-current-metrics",
                "reason": "native-v3 does not expose global fence lifetime counters",
            ],
            "cpu_pixel_bytes_copied": 0,
            "staging_bytes": 0,
            "surface_frames": 19,
            "acknowledgement_failures": 0,
        ]
    }

    private static func validTransportValues() -> [String: Any] {
        [
            "cpu_pixel_bytes_copied": 0,
            "staging_bytes": 0,
            "surface_frames": 19,
            "acknowledgement_failures": 0,
            "global_fence_counters": [
                "status": "unavailable",
                "scope": "native-diagnostic-and-current-metrics",
                "reason": "native-v3 does not expose global fence lifetime counters",
            ],
        ]
    }
}

private final class GPU0046ExecutionEnvelopeFixture {
    let parent: URL
    let candidateRoot: URL
    let snapshot: ManagedHostPromotion.PackageSnapshot
    let proofURL: URL
    let envelopeURL: URL

    private let manifestSHA256 = String(repeating: "a", count: 64)
    private let hostSHA256 = String(repeating: "b", count: 64)
    private let backendSHA256 = String(repeating: "c", count: 64)
    private let runID = "gpu0046-display-run"
    private let firstIdentity: [String: Any] = [
        "schema": "meomeoplayer.gpu0046-display-run-identity.v1",
        "identity_fence_verified": true,
        "run_id": "gpu0046-display-run",
        "engine_pid": 1001,
        "engine_pidversion": 10,
        "player_pid": 2001,
        "player_pidversion": 20,
        "session_epoch": "first-session",
        "boot_id": "first-boot",
        "surface_service_name": "surface-first",
    ]
    private let secondIdentity: [String: Any] = [
        "schema": "meomeoplayer.gpu0046-display-run-identity.v1",
        "identity_fence_verified": true,
        "run_id": "gpu0046-display-run",
        "engine_pid": 1002,
        "engine_pidversion": 11,
        "player_pid": 2002,
        "player_pidversion": 21,
        "session_epoch": "second-session",
        "boot_id": "second-boot",
        "surface_service_name": "surface-second",
    ]

    init() throws {
        parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpu0046-envelope-\(UUID().uuidString)", isDirectory: true)
        candidateRoot = parent.appendingPathComponent("candidate", isDirectory: true)
        try FileManager.default.createDirectory(at: candidateRoot, withIntermediateDirectories: true)
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "gpu0046-alpha3-envelope-fixture",
            guestSourceProvenance: .init(path: "provenance/guest.json", sha256: String(repeating: "d", count: 64)),
            hostSourceProvenance: .init(path: "provenance/host.json", sha256: hostSHA256),
            files: []
        )
        snapshot = ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: candidateRoot,
            manifest: manifest,
            manifestSHA256: manifestSHA256,
            inventory: [:]
        )
        proofURL = parent.appendingPathComponent("gpu0046-proof.json")
        envelopeURL = parent.appendingPathComponent("gpu0046-envelope.json")

        let firstDiagnostics = try writeArtifacts(for: firstIdentity, stem: "first")
        let secondDiagnostics = try writeArtifacts(for: secondIdentity, stem: "second")
        let envelope: [String: Any] = [
            "schema": "meomeoplayer.gpu0046-native-execution-envelope.v1",
            "candidate_manifest_sha256": manifestSHA256,
            "proof_path": proofURL.standardizedFileURL.path,
            "package_path": candidateRoot.standardizedFileURL.path,
            "observer_identity": [
                "schema": "meomeoplayer.gpu0046-native-observer-identity.v1",
                "source": "native-runtime-observer",
                "identity_fence_verified": true,
                "first": firstIdentity,
                "second": secondIdentity,
            ],
            "first": ["identity": firstIdentity, "diagnostics": firstDiagnostics],
            "second": ["identity": secondIdentity, "diagnostics": secondDiagnostics],
        ]
        try writeJSON(envelope, name: envelopeURL.lastPathComponent)

        let native: [String: Any] = [
            "execution_envelope": descriptor(envelopeURL),
            "native_diagnostic_receipt": firstDiagnostics["native_diagnostic_receipt"]!,
            "native_diagnostic_verification": firstDiagnostics["native_diagnostic_verification"]!,
            "raw_correctness": firstDiagnostics["raw_correctness"]!,
            "host_metal_metrics": firstDiagnostics["host_metal_metrics"]!,
            "host_surface_metrics": firstDiagnostics["host_surface_metrics"]!,
            "identity": firstIdentity,
            "iosurface": [
                "transport": "iosurface",
                "native": true,
                "cpu_pixel_bytes_copied": 0,
                "staging_bytes": 0,
                "surface_frames": 19,
                "acknowledgement_failures": 0,
                "fence_failures": 0,
                "fence_timeouts": 0,
                "unsignaled_slot_recycles": 0,
                "lease_lifecycle": ["status": "passed", "full_lease_gate_passed": true],
            ],
        ]
        try writeJSON(["package_path": candidateRoot.standardizedFileURL.path, "gpu0046_native": native], name: proofURL.lastPathComponent)
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }

    private func writeArtifacts(for identity: [String: Any], stem: String) throws -> [String: Any] {
        let enginePID = identity["engine_pid"] as! Int
        let enginePIDVersion = identity["engine_pidversion"] as! Int
        let playerPID = identity["player_pid"] as! Int
        let playerPIDVersion = identity["player_pidversion"] as! Int
        let service = identity["surface_service_name"] as! String
        let receipt: [String: Any] = [
            "schema": "meomeoplayer.iosurface-native-diagnostic-receipt.v3",
            "status": "valid", "error": NSNull(),
            "checker": ["status": "valid", "returncode": 0],
            "helper": ["returncode": 0],
            "native_validation": [
                "frame_count": 19, "distinct_barcode_ids": 19, "raw_artifact_count": 19,
                "marker_failure_count": 0, "pixel_evidence": "marker_validated",
                "held_frame": ["attempted": true, "status": "valid", "unchanged_before_ack": true, "producer_advanced": true, "competing_frames": 3],
                "lease_lifecycle": ["status": "passed", "full_lease_gate_passed": true],
            ],
            "acceptance": ["lease_lifecycle": ["status": "passed", "full_lease_gate_passed": true], "pixel_transport": "valid"],
            "plan": plan(enginePID: enginePID, enginePIDVersion: enginePIDVersion, service: service),
        ]
        let verification: [String: Any] = [
            "schema": "meomeoplayer.iosurface-correctness-verification.v3", "status": "valid",
            "transport": "native-iosurface-mach-send-right", "frame_count": 19, "valid_frame_count": 19,
            "marker_failure_count": 0, "errors": [], "readback_scope": "diagnostic_only",
            "timing_scope": "excluded_from_performance_measurement",
            "lease_lifecycle": ["status": "passed", "full_lease_gate_passed": true],
            "server_pid": enginePID, "server_pidversion": enginePIDVersion,
        ]
        let raw: [String: Any] = [
            "schema": "meomeoplayer.iosurface-correctness.v3",
            "transport": "native-iosurface-mach-send-right", "readback_scope": "diagnostic_only",
            "timing_scope": "excluded_from_performance_measurement", "server_pid": enginePID,
            "server_pidversion": enginePIDVersion, "pixel_evidence": "marker_validated",
            "marker_failure_count": 0, "errors": [],
            "frames": Array(repeating: ["valid": true], count: 19),
            "held_frame": ["status": "valid", "unchanged_before_ack": true, "producer_advanced": true],
        ]
        let metal: [String: Any] = [
            "schema": 1, "generation": stem == "first" ? 1 : 2, "actualUploadMode": "iosurface",
            "cpuPixelBytesCopied": 0, "stagingBytes": 0, "errors": 0,
            "drawRetryExhausted": 0, "drawableUnavailable": 0,
            "received": 19, "presented": 19, "uniqueContentPresented": 19,
        ]
        let surface: [String: Any] = [
            "schema": 2, "metricsGeneration": "\(stem)-metrics", "serviceName": service,
            "expectedServerPID": enginePID, "errors": 0, "acknowledgementFailures": 0,
            "frames": 19, "acknowledgements": 19,
        ]
        let identityEvidence: [String: Any] = [
            "schema": "meomeoplayer.gpu0046-native-identity-observation.v1",
            "manifest_sha256": manifestSHA256,
            "identity": identity,
            "run_id": runID,
            "identity_fence_verified": true, "same_engine_process": true, "same_player_process": true,
            "engine_pid": enginePID, "engine_pidversion": enginePIDVersion,
            "player_pid": playerPID, "player_pidversion": playerPIDVersion,
            "session_epoch": identity["session_epoch"]!, "boot_id": identity["boot_id"]!,
            "surface_service_name": service,
        ]
        let graphicsEvidence: [String: Any] = [
            "schema": "meomeoplayer.gpu0046-native-graphics-observation.v1",
            "manifest_sha256": manifestSHA256, "run_id": runID,
            "host_gpu": true, "angle_metal": true, "source": "native-observer",
            "renderer": "ANGLE Metal", "gpu_mode": "host-gpu",
        ]
        let transportEvidence: [String: Any] = [
            "schema": "meomeoplayer.gpu0046-native-transport-observation.v1",
            "manifest_sha256": manifestSHA256, "run_id": runID,
            "scope": "native-diagnostic-and-current-metrics",
            "cpu_pixel_bytes_copied": 0, "staging_bytes": 0, "surface_frames": 19,
            "acknowledgement_failures": 0, "fence_failures": 0, "fence_timeouts": 0,
            "unsignaled_slot_recycles": 0,
        ]
        let identityDescriptor = try writeJSON(identityEvidence, name: "\(stem)-identity.json")
        let graphicsDescriptor = try writeJSON(graphicsEvidence, name: "\(stem)-graphics.json")
        let transportDescriptor = try writeJSON(transportEvidence, name: "\(stem)-transport.json")
        let receiptDescriptor = try writeJSON(receipt, name: "\(stem)-receipt.json")
        let verificationDescriptor = try writeJSON(verification, name: "\(stem)-verification.json")
        let rawDescriptor = try writeJSON(raw, name: "\(stem)-raw.json")
        let metalDescriptor = try writeJSON(metal, name: "\(stem)-metal.json")
        let surfaceDescriptor = try writeJSON(surface, name: "\(stem)-surface.json")
        return [
            "native_diagnostic_receipt": receiptDescriptor,
            "native_diagnostic_verification": verificationDescriptor,
            "raw_correctness": rawDescriptor,
            "host_metal_metrics": metalDescriptor,
            "host_surface_metrics": surfaceDescriptor,
            "identity_observation": identityDescriptor,
            "graphics_observation": graphicsDescriptor,
            "transport_observation": transportDescriptor,
            "transport_values": [
                "cpu_pixel_bytes_copied": 0, "staging_bytes": 0, "surface_frames": 19,
                "acknowledgement_failures": 0, "fence_failures": 0, "fence_timeouts": 0,
                "unsignaled_slot_recycles": 0,
            ],
        ]
    }

    private func plan(enginePID: Int, enginePIDVersion: Int, service: String) -> [String: Any] {
        [
            "bounded_diagnostic": ["frames": 19, "bursts": 3, "competitor_frames": 3, "timeout_ms": 1500, "no_frame_retries": 600, "allow_marker_failures": false, "held_frame_check": true, "raw_readback": "one IOSurfaceLock/read-only copy per returned frame; timing excluded"],
            "inputs": ["expected_server_pid": enginePID, "expected_server_pidversion": enginePIDVersion, "surface_service_name": service],
            "safety": ["calls_legacy_get_screenshot": false, "diagnostic_readback_excluded_from_performance": true, "iosurface_ids_or_mach_port_names_emitted": false, "launches_player": false, "launches_vm": false, "software_rendering_allowed": false, "starts_adb": false, "stops_vm": false],
        ]
    }

    @discardableResult
    private func writeJSON(_ value: Any, name: String) throws -> [String: Any] {
        let url = parent.appendingPathComponent(name)
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try data.write(to: url, options: [.atomic])
        return ["path": url.standardizedFileURL.path, "sha256": Self.sha256(data)]
    }

    private func descriptor(_ url: URL) -> [String: Any] {
        let data = try! Data(contentsOf: url)
        return ["path": url.standardizedFileURL.path, "sha256": Self.sha256(data)]
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class GPU0046PromotionFixture {
    let parent: URL
    let snapshot: ManagedHostPromotion.PackageSnapshot
    let receiptURL: URL
    let backendSHA256 = String(repeating: "c", count: 64)
    private var externalFiles: [URL] = []

    init() throws {
        parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpu0046-promotion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let provenance = ManagedAndroidProvenance(
            path: "provenance/host/managed-host-provenance.json",
            sha256: String(repeating: "b", count: 64)
        )
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "gpu0046-test",
            guestSourceProvenance: ManagedAndroidProvenance(
                path: "provenance/guest/source.json",
                sha256: String(repeating: "a", count: 64)
            ),
            hostSourceProvenance: provenance,
            files: []
        )
        snapshot = ManagedHostPromotion.PackageSnapshot(
            uncheckedRoot: parent,
            manifest: manifest,
            manifestSHA256: String(repeating: "d", count: 64),
            inventory: [:]
        )
        receiptURL = parent.deletingLastPathComponent()
            .appendingPathComponent("gpu0046-receipt-\(UUID().uuidString).json")
    }

    func writeReceipt(_ value: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: receiptURL, options: [.atomic])
    }

    @discardableResult
    func writeExternal(_ value: [String: Any], name: String) throws -> [String: Any] {
        let url = parent.deletingLastPathComponent()
            .appendingPathComponent("\(name)-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: url, options: [.atomic])
        externalFiles.append(url)
        let data = try Data(contentsOf: url)
        return ["path": url.path, "sha256": Self.sha256(data)]
    }

    func replaceExternal(_ value: [String: Any], name: String) throws {
        let matches = try FileManager.default.contentsOfDirectory(
            at: parent.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix(name + "-") }
        guard let url = matches.last else {
            throw NSError(domain: "GPU0046PromotionFixture", code: 1)
        }
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: url, options: [.atomic])
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
        try? FileManager.default.removeItem(at: receiptURL)
        for url in externalFiles {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
