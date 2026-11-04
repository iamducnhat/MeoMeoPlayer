import CryptoKit
import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedGPU0043HostPromotionTests: XCTestCase {
    func testGPU0043UsesDistinctReceiptAndProofFamilies() {
        XCTAssertNotEqual(ManagedHostPromotion.gpu0043Schema, ManagedHostPromotion.gpu0042Schema)
        XCTAssertNotEqual(ManagedHostPromotion.gpu0043Schema, ManagedHostPromotion.currentSchema)
        XCTAssertEqual(
            ManagedHostPromotion.gpu0043Schema,
            "meomeoplayer.managed-host-gpu0043-promotion.v1"
        )
    }

    func testForeignGPU0042ReceiptDoesNotFallThroughAsGPU0043() throws {
        let fixture = try GPU0043PromotionFixture()
        defer { fixture.remove() }
        try fixture.writeReceipt(["schema": ManagedHostPromotion.gpu0042Schema])

        let loaded = try ManagedHostPromotion.loadAcceptedGPU0043ReviewIfApplicable(
            at: fixture.receiptURL,
            for: fixture.snapshot
        )
        XCTAssertNil(loaded)
    }

    func testRecognizedMalformedGPU0043ReceiptFailsClosed() throws {
        let fixture = try GPU0043PromotionFixture()
        defer { fixture.remove() }
        try fixture.writeReceipt(["schema": ManagedHostPromotion.gpu0043Schema])

        XCTAssertThrowsError(
            try ManagedHostPromotion.loadAcceptedGPU0043ReviewIfApplicable(
                at: fixture.receiptURL,
                for: fixture.snapshot
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("valid review"), String(describing: error))
        }
    }

    func testGPU0043ProofBundleRejectsGPU0042SchemaBeforeNativeFallback() throws {
        let fixture = try GPU0043PromotionFixture()
        defer { fixture.remove() }
        let bundleURL = fixture.parent.deletingLastPathComponent()
            .appendingPathComponent("gpu0043-foreign-proof-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        try Data(
            #"{"schema":"meomeoplayer.gpu0042-proof-bundle.v1"}"#.utf8
        ).write(to: bundleURL, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043ProofBundleForTesting(
                at: bundleURL,
                candidate: fixture.snapshot,
                backendSHA256: fixture.backendSHA256
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("gpu0043_proof_bundle.schema"), String(describing: error))
        }
    }

    func testGPU0043AcceptsExplicitUnavailableGlobalFenceCounters() throws {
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
            try ManagedHostPromotion.validateGPU0043IOSurfaceMetricsForTesting(iosurface)
        )
    }

    func testGPU0043PreservesWhitespaceAroundUnavailableGlobalFenceReason() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface.removeValue(forKey: "fence_failures")
        iosurface.removeValue(forKey: "fence_timeouts")
        iosurface.removeValue(forKey: "unsignaled_slot_recycles")
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "  native-v3 does not expose global fence lifetime counters  ",
        ]

        let observedReason = try ManagedHostPromotion.validateGPU0043IOSurfaceMetricsForTesting(iosurface)
        XCTAssertEqual(
            observedReason,
            "  native-v3 does not expose global fence lifetime counters  "
        )
    }

    func testGPU0043RejectsFabricatedZeroCountersAlongsideUnavailableClaim() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface["global_fence_counters"] = [
            "status": "unavailable",
            "scope": "native-diagnostic-and-current-metrics",
            "reason": "native-v3 does not expose global fence lifetime counters",
        ]

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("either direct fence counters"), String(describing: error))
        }
    }

    func testGPU0043RejectsNonzeroObservedFenceCounter() throws {
        var iosurface = Self.validIOSurfaceMetrics()
        iosurface["fence_timeouts"] = 1

        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("fence_timeouts"), String(describing: error))
        }
    }

    func testGPU0043RejectsWrongGlobalFenceScope() throws {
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
            try ManagedHostPromotion.validateGPU0043IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("scope"), String(describing: error))
        }
    }

    func testGPU0043RequiresLeaseGateWhenFenceCountersAreUnavailable() throws {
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
            try ManagedHostPromotion.validateGPU0043IOSurfaceMetricsForTesting(iosurface)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("lease_lifecycle"), String(describing: error))
        }
    }

    func testGPU0043ExecutionEnvelopeIdentityRequiresNestedFamilyAndRunID() throws {
        var identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0043-display-run-identity.v1")
        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0043ExecutionIdentityForTesting(
                identity,
                runID: "display-run"
            )
        )

        identity["schema"] = "meomeoplayer.gpu0042-display-run-identity.v1"
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043ExecutionIdentityForTesting(
                identity,
                runID: "display-run"
            )
        )

        identity["schema"] = "meomeoplayer.gpu0043-display-run-identity.v1"
        identity["run_id"] = "different-run"
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043ExecutionIdentityForTesting(
                identity,
                runID: "display-run"
            )
        )
    }

    func testGPU0043LoadsAndBindsAllPerRunObservationDescriptors() throws {
        let fixture = try GPU0043PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0043-display-run-identity.v1")
        var descriptors: [String: Any] = [:]

        let identityEvidence: [String: Any] = [
            "schema": "meomeoplayer.gpu0043-native-identity-observation.v1",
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
            name: "gpu0043-identity"
        )

        let graphicsEvidence: [String: Any] = [
            "schema": "meomeoplayer.gpu0043-native-graphics-observation.v1",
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
            name: "gpu0043-graphics"
        )

        var transportEvidence = Self.validTransportEvidence(manifest: manifest)
        transportEvidence["run_id"] = runID
        descriptors["transport_observation"] = try fixture.writeExternal(
            transportEvidence,
            name: "gpu0043-transport"
        )
        let transportValues = Self.validTransportValues()
        let diagnostics = [
            "identity_observation": descriptors["identity_observation"]!,
            "graphics_observation": descriptors["graphics_observation"]!,
            "transport_observation": descriptors["transport_observation"]!,
            "transport_values": transportValues,
        ]

        XCTAssertNoThrow(
            try ManagedHostPromotion.validateGPU0043ObservationDescriptorsForTesting(
                diagnostics,
                candidate: fixture.snapshot,
                expectedIdentity: identity,
                runID: runID,
                metalMetrics: ["cpuPixelBytesCopied": 0, "stagingBytes": 0],
                surfaceMetrics: ["frames": 19, "acknowledgementFailures": 0]
            )
        )
    }

    func testGPU0043RejectsMismatchedOrWrongTypeOptionalObservationRunID() throws {
        let fixture = try GPU0043PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0043-display-run-identity.v1")
        let identityDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0043-native-identity-observation.v1",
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
            name: "gpu0043-identity"
        )
        let mismatchedGraphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0043-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "run_id": "other-run",
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0043-graphics-mismatched-run"
        )
        let transportDescriptor = try fixture.writeExternal(
            Self.validTransportEvidence(manifest: manifest),
            name: "gpu0043-transport"
        )
        let baseDiagnostics: [String: Any] = [
            "identity_observation": identityDescriptor,
            "graphics_observation": mismatchedGraphicsDescriptor,
            "transport_observation": transportDescriptor,
            "transport_values": Self.validTransportValues(),
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043ObservationDescriptorsForTesting(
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
                "schema": "meomeoplayer.gpu0043-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "run_id": runID,
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0043-graphics-valid-run"
        )
        var wrongTypeTransport = Self.validTransportEvidence(manifest: manifest)
        wrongTypeTransport["run_id"] = 42
        let wrongTypeTransportDescriptor = try fixture.writeExternal(
            wrongTypeTransport,
            name: "gpu0043-transport-wrong-run-type"
        )
        let wrongTypeDiagnostics: [String: Any] = [
            "identity_observation": identityDescriptor,
            "graphics_observation": validGraphicsDescriptor,
            "transport_observation": wrongTypeTransportDescriptor,
            "transport_values": Self.validTransportValues(),
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043ObservationDescriptorsForTesting(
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

    func testGPU0043RejectsReplacedTransportObservationAndNonzeroSecondSummary() throws {
        let fixture = try GPU0043PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0043-display-run-identity.v1")
        let identityDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0043-native-identity-observation.v1",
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
            name: "gpu0043-identity"
        )
        let graphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0043-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0043-graphics"
        )
        let transportEvidence = Self.validTransportEvidence(manifest: manifest)
        let transportDescriptor = try fixture.writeExternal(
            transportEvidence,
            name: "gpu0043-transport"
        )
        try fixture.replaceExternal(
            transportEvidence.merging(["surface_frames": 20]) { _, replacement in replacement },
            name: "gpu0043-transport"
        )
        let diagnostics = [
            "identity_observation": identityDescriptor,
            "graphics_observation": graphicsDescriptor,
            "transport_observation": transportDescriptor,
            "transport_values": Self.validTransportValues(),
        ]
        XCTAssertThrowsError(
            try ManagedHostPromotion.validateGPU0043ObservationDescriptorsForTesting(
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

    func testGPU0043RejectsSoftwareGraphicsObservationAndMismatchedSummary() throws {
        let fixture = try GPU0043PromotionFixture()
        defer { fixture.remove() }
        let runID = "display-run"
        let manifest = fixture.snapshot.manifestSHA256
        let identity = Self.validExecutionIdentity(schema: "meomeoplayer.gpu0043-display-run-identity.v1")
        let identityDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0043-native-identity-observation.v1",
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
            name: "gpu0043-identity"
        )
        let graphicsDescriptor = try fixture.writeExternal(
            [
                "schema": "meomeoplayer.gpu0043-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "host_gpu": false,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "SwiftShader",
                "gpu_mode": "software",
            ],
            name: "gpu0043-graphics"
        )
        let transportEvidence = Self.validTransportEvidence(manifest: manifest)
        let transportDescriptor = try fixture.writeExternal(
            transportEvidence,
            name: "gpu0043-transport"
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
            try ManagedHostPromotion.validateGPU0043ObservationDescriptorsForTesting(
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
                "schema": "meomeoplayer.gpu0043-native-graphics-observation.v1",
                "manifest_sha256": manifest,
                "host_gpu": true,
                "angle_metal": true,
                "source": "native-observer",
                "renderer": "ANGLE Metal",
                "gpu_mode": "host-gpu",
            ],
            name: "gpu0043-graphics-valid"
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
            try ManagedHostPromotion.validateGPU0043ObservationDescriptorsForTesting(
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

    func testRealGPU0043CandidateIsIneligibleUntilProofIsPresent() throws {
        guard let path = ProcessInfo.processInfo.environment["MEOMEO_GPU0043_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("set MEOMEO_GPU0043_CANDIDATE_PACKAGE to run against the exported GPU0043 package")
        }
        let candidate = try ManagedHostPromotion.PackageSnapshot.load(from: URL(fileURLWithPath: path))
        let review = try ManagedHostPromotion.reviewGPU0043(candidate: candidate)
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
            "schema": "meomeoplayer.gpu0043-native-transport-observation.v1",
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

private final class GPU0043PromotionFixture {
    let parent: URL
    let snapshot: ManagedHostPromotion.PackageSnapshot
    let receiptURL: URL
    let backendSHA256 = String(repeating: "c", count: 64)
    private var externalFiles: [URL] = []

    init() throws {
        parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpu0043-promotion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let provenance = ManagedAndroidProvenance(
            path: "provenance/host/managed-host-provenance.json",
            sha256: String(repeating: "b", count: 64)
        )
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "gpu0043-test",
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
            .appendingPathComponent("gpu0043-receipt-\(UUID().uuidString).json")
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
            throw NSError(domain: "GPU0043PromotionFixture", code: 1)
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
