import CryptoKit
import EmulatorPlatform
import Foundation
import XCTest

final class AndroidHostUpdateCompatibilityTests: XCTestCase {
    func testGuestImageIdentityMismatchUsesRecoveryGuidance() throws {
        let error = AndroidHostUpdateCompatibility.Error.identityMismatch(
            field: "image_sha256",
            expected: String(repeating: "a", count: 64),
            actual: String(repeating: "b", count: 64)
        )

        XCTAssertEqual(
            error.errorDescription,
            "The Android system image changed, so this device cannot be migrated automatically. Create a new device to use the updated image. Your existing data is preserved."
        )
    }

    func testReviewedAngleMetalHostUpdatePreservesGuestAndReturnsAuditRecord() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        let review = try AndroidHostUpdateCompatibility.review(
            existing: fixture.existing,
            base: fixture.base,
            candidate: fixture.candidate
        )

        XCTAssertEqual(review.baseManifestSHA256, fixture.base.manifestSHA256)
        XCTAssertEqual(review.candidateManifestSHA256, fixture.candidate.manifestSHA256)
        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        XCTAssertEqual(
            Set(review.changedPaths),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "emulator/lib64/meomeo-angle-metal.json",
                "provenance/host/angle-metal-delta-provenance.json",
                "provenance/host/managed-host-provenance.json",
            ]
        )
    }

    func testHostUpdateRejectsChangedGuestImageEvenWhenDeltaClaimsHostOnly() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        let imageFile = fixture.candidate.image.directory.appendingPathComponent("system.img")
        try Data("guest changed".utf8).write(to: imageFile, options: .atomic)
        // Rebuild the candidate manifest so the package remains a normally
        // loadable distribution whose guest inventory digest has changed.
        // The host-only policy must then reject the new guest identity.
        try fixture.refreshCandidate()

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.identityMismatch(let field, _, _) = error else {
                return XCTFail("Expected image identity rejection, got \(error)")
            }
            XCTAssertEqual(field, "image_sha256")
        }
    }

    func testHostUpdateRejectsWrongParentManifestAndUnreviewedMarker() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        let deltaURL = fixture.candidate.root.appendingPathComponent(
            "provenance/host/angle-metal-delta-provenance.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaURL), options: []) as? [String: Any]
        )
        var clone = try XCTUnwrap(delta["clone"] as? [String: Any])
        clone["base_manifest_sha256"] = String(repeating: "0", count: 64)
        delta["clone"] = clone
        try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys]).write(to: deltaURL, options: .atomic)
        try fixture.refreshCandidate()

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidDelta(let reason) = error else {
                return XCTFail("Expected parent manifest rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("base_manifest_sha256"))
        }

        // Restore the reviewed delta and change only the marker.  This is
        // intentionally tested after the parent check so either boundary
        // cannot silently authorize an arbitrary host payload.
        try fixture.writeReviewedDelta()
        try fixture.refreshCandidate()
        let markerURL = fixture.candidate.root.appendingPathComponent(
            "emulator/lib64/meomeo-angle-metal.json"
        )
        let markerData = Data(#"{"schema":"meomeoplayer.angle-metal-loader.v1","backend":"swiftshader"}"#.utf8)
        try markerData.write(to: markerURL, options: .atomic)
        // Keep the delta's file hash synchronized so this assertion reaches
        // marker schema/backend validation rather than the earlier inventory
        // fence.
        var markerDelta = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: deltaURL),
                options: []
            ) as? [String: Any]
        )
        var markerObject = try XCTUnwrap(markerDelta["angle_metal_marker"] as? [String: Any])
        markerObject["sha256"] = fixture.digest(markerData)
        markerDelta["angle_metal_marker"] = markerObject
        try JSONSerialization.data(withJSONObject: markerDelta, options: [.sortedKeys])
            .write(to: deltaURL, options: .atomic)
        try fixture.refreshCandidate()

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidMarker(let reason) = error else {
                return XCTFail("Expected marker rejection, got \(error)")
            }
            XCTAssertEqual(reason, "marker.backend")
        }
    }

    func testReviewedNativeQEMUShutdownUpdatePreservesGuestAndReturnsAuditRecord() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareNativeCandidate()
        let review = try AndroidHostUpdateCompatibility.review(
            existing: fixture.existing,
            base: fixture.base,
            candidate: fixture.candidate
        )

        XCTAssertEqual(review.baseManifestSHA256, fixture.base.manifestSHA256)
        XCTAssertEqual(review.candidateManifestSHA256, fixture.candidate.manifestSHA256)
        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        XCTAssertEqual(
            Set(review.changedPaths),
            [
                "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
                "provenance/host/native-shutdown-regression.json",
            ]
        )
    }

    func testNativeQEMUUpdateRejectsChangedGuestImage() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareNativeCandidate()
        try Data("guest changed".utf8).write(
            to: fixture.candidate.image.directory.appendingPathComponent("system.img"),
            options: .atomic
        )
        try fixture.refreshCandidate(releaseID: "native-shutdown-release")

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.identityMismatch(let field, _, _) = error else {
                return XCTFail("Expected image identity rejection, got \(error)")
            }
            XCTAssertEqual(field, "image_sha256")
        }
    }

    func testNativeQEMUUpdateRejectsExtraHostLibrary() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareNativeCandidate()
        try Data("unreviewed host code".utf8).write(
            to: fixture.candidate.root.appendingPathComponent("emulator/lib64/unreviewed.dylib"),
            options: .atomic
        )
        try fixture.refreshCandidate(releaseID: "native-shutdown-release")

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.inventoryMismatch(let reason) = error else {
                return XCTFail("Expected extra host inventory rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("native-shutdown-regression.json"))
        }
    }

    func testNativeQEMUUpdateRejectsForgedQEMUHashProof() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareNativeCandidate()
        let proofURL = fixture.candidate.root.appendingPathComponent(
            "provenance/host/native-shutdown-regression.json"
        )
        var proof = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: proofURL),
                options: []
            ) as? [String: Any]
        )
        var engineIdentity = try XCTUnwrap(proof["engine_identity"] as? [String: Any])
        engineIdentity["package_qemu_sha256"] = String(repeating: "0", count: 64)
        proof["engine_identity"] = engineIdentity
        try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
            .write(to: proofURL, options: .atomic)
        try fixture.refreshCandidate(releaseID: "native-shutdown-release")

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidProvenance(let reason) = error else {
                return XCTFail("Expected forged QEMU proof rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("package_qemu_sha256"))
        }
    }

    func testNativeQEMUUpdateRejectsWrongBaseManifestProof() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareNativeCandidate()
        let proofURL = fixture.candidate.root.appendingPathComponent(
            "provenance/host/native-shutdown-regression.json"
        )
        var proof = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: proofURL),
                options: []
            ) as? [String: Any]
        )
        var clone = try XCTUnwrap(proof["clone"] as? [String: Any])
        clone["base_manifest_sha256"] = String(repeating: "0", count: 64)
        proof["clone"] = clone
        try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
            .write(to: proofURL, options: .atomic)
        try fixture.refreshCandidate(releaseID: "native-shutdown-release")

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidProvenance(let reason) = error else {
                return XCTFail("Expected base manifest proof rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("base_manifest_sha256"))
        }
    }

    func testReviewedAsyncCaptureUpdatePreservesAngleAndReturnsAuditRecord() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareAsyncCandidate()
        let review = try AndroidHostUpdateCompatibility.review(
            existing: fixture.asyncExisting,
            base: fixture.asyncBase,
            candidate: fixture.asyncCandidate
        )

        XCTAssertEqual(review.baseManifestSHA256, fixture.asyncBase.manifestSHA256)
        XCTAssertEqual(review.candidateManifestSHA256, fixture.asyncCandidate.manifestSHA256)
        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        XCTAssertEqual(
            Set(review.changedPaths),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "provenance/host/async-native-capture-delta-provenance.json",
                "provenance/host/managed-host-provenance.json",
            ]
        )
    }

    func testAsyncCaptureUpdateRejectsSoftwareFallbackPolicyClaim() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareAsyncCandidate()
        let deltaURL = fixture.asyncCandidate.root.appendingPathComponent(
            "provenance/host/async-native-capture-delta-provenance.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaURL), options: []) as? [String: Any]
        )
        var policy = try XCTUnwrap(delta["policy"] as? [String: Any])
        policy["software_rendering_fallback_added"] = true
        delta["policy"] = policy
        try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
            .write(to: deltaURL, options: .atomic)
        try fixture.refreshAsyncCandidate()

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.asyncExisting,
                base: fixture.asyncBase,
                candidate: fixture.asyncCandidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidDelta(let reason) = error else {
                return XCTFail("Expected async fallback-policy rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("software_rendering_fallback_added"), reason)
        }
    }

    func testAsyncCaptureUpdateRejectsTamperedFrozenSourceHash() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        try fixture.prepareAsyncCandidate()
        let deltaURL = fixture.asyncCandidate.root.appendingPathComponent(
            "provenance/host/async-native-capture-delta-provenance.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaURL), options: []) as? [String: Any]
        )
        var source = try XCTUnwrap(delta["async_source"] as? [String: Any])
        var verification = try XCTUnwrap(source["verification"] as? [String: Any])
        var candidateHashes = try XCTUnwrap(verification["candidate_source_hashes"] as? [String: Any])
        candidateHashes["host/frame_buffer.cpp"] = String(repeating: "0", count: 64)
        verification["candidate_source_hashes"] = candidateHashes
        source["verification"] = verification
        delta["async_source"] = source
        try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
            .write(to: deltaURL, options: .atomic)
        try fixture.refreshAsyncCandidate()

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.asyncExisting,
                base: fixture.asyncBase,
                candidate: fixture.asyncCandidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidDelta(let reason) = error else {
                return XCTFail("Expected async source-freeze rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("candidate source hash mismatch"), reason)
        }
    }

    func testStagedAsyncCapturePackageReviewsAgainstExistingPackageWhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set MEOMEO_HOST_UPDATE_BASE_PACKAGE and MEOMEO_HOST_UPDATE_CANDIDATE_PACKAGE for a staged-package smoke review.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let candidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: candidateURL.path) else {
            throw XCTSkip("The requested staged package paths are not available.")
        }

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let candidate = try ManagedAndroidSystem.load(from: candidateURL)
        let review = try AndroidHostUpdateCompatibility.review(
            existing: base.runtimeDistributionIdentity,
            base: base,
            candidate: candidate
        )

        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        XCTAssertEqual(
            Set(review.changedPaths),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "provenance/host/async-native-capture-delta-provenance.json",
                "provenance/host/managed-host-provenance.json",
            ]
        )
    }

    func testStagedGPU0042HostOnlyPackageReviewsAgainstGPU0041WhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0041_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0042_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set MEOMEO_HOST_UPDATE_GPU0041_BASE_PACKAGE and MEOMEO_HOST_UPDATE_GPU0042_CANDIDATE_PACKAGE for a GPU0042 staged-package smoke review.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let candidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: candidateURL.path) else {
            throw XCTSkip("The requested GPU0041/GPU0042 staged package paths are not available.")
        }

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let candidate = try ManagedAndroidSystem.load(from: candidateURL)
        let review = try AndroidHostUpdateCompatibility.review(
            existing: base.runtimeDistributionIdentity,
            base: base,
            candidate: candidate
        )

        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        let baseMarkerSHA = base.manifest.files.first {
            $0.path == "emulator/lib64/meomeo-gpu-model.json"
        }?.sha256
        let candidateMarkerSHA = candidate.manifest.files.first {
            $0.path == "emulator/lib64/meomeo-gpu-model.json"
        }?.sha256
        var expectedChanged: Set<String> = [
            "emulator/lib64/libgfxstream_backend.dylib",
            "provenance/host/managed-host-provenance.json",
            "provenance/host/new0042-gpu-model-candidate-delta.json",
            "provenance/host/new0042-gpu-model-candidate-receipt.json",
        ]
        if baseMarkerSHA != candidateMarkerSHA {
            expectedChanged.insert("emulator/lib64/meomeo-gpu-model.json")
        }
        XCTAssertEqual(
            Set(review.changedPaths),
            expectedChanged
        )
    }

    func testStagedGPU0045HostOnlyPackageReviewsAgainstGPU0043WhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0043_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0045_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set MEOMEO_HOST_UPDATE_GPU0043_BASE_PACKAGE and MEOMEO_HOST_UPDATE_GPU0045_CANDIDATE_PACKAGE for a GPU0045 staged-package review.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let candidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: candidateURL.path) else {
            throw XCTSkip("The requested GPU0043/GPU0045 staged package paths are not available.")
        }

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let candidate = try ManagedAndroidSystem.load(from: candidateURL)
        let review = try AndroidHostUpdateCompatibility.review(
            existing: base.runtimeDistributionIdentity,
            base: base,
            candidate: candidate
        )

        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        XCTAssertEqual(
            Set(review.changedPaths),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "emulator/lib64/meomeo-gpu-model.json",
                "emulator/lib64/meomeo-gpu-model-scope.json",
                "provenance/host/managed-host-provenance.json",
                "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json",
                "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json",
            ]
        )

        let deltaURL = candidate.root.appendingPathComponent(
            "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json",
            isDirectory: false
        )
        let delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaURL), options: []) as? [String: Any]
        )
        XCTAssertEqual(
            Set(try XCTUnwrap(delta["changed_paths"] as? [String])),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "emulator/lib64/meomeo-gpu-model.json",
                "emulator/lib64/meomeo-gpu-model-scope.json",
                "provenance/host/managed-host-provenance.json",
                "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json",
                "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json",
                "system.json",
            ]
        )

        let expectedBackendSHA256 = "037d96314aeb7726b9f807443e812509e7ce9bf76f79f1ca1be6ca6c3617535f"
        let candidateBackendSHA256 = try XCTUnwrap(candidate.manifest.files.first {
            $0.path == "emulator/lib64/libgfxstream_backend.dylib"
        }?.sha256)
        XCTAssertEqual(candidateBackendSHA256, expectedBackendSHA256)

        for markerPath in [
            "emulator/lib64/meomeo-gpu-model.json",
            "emulator/lib64/meomeo-gpu-model-scope.json",
        ] {
            let markerURL = candidate.root.appendingPathComponent(markerPath, isDirectory: false)
            let marker = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: markerURL), options: []) as? [String: Any]
            )
            let library = try XCTUnwrap(marker["library"] as? [String: Any])
            XCTAssertEqual(library["sha256"] as? String, expectedBackendSHA256)
            XCTAssertEqual(library["path"] as? String, "lib64/libgfxstream_backend.dylib")
        }
    }

    func testStagedGPU0042RejectsMarkerOmittedFromDeltaChangedPathsWhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0041_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0042_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set GPU0041/GPU0042 staged package paths for the marker changed-path test.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let sourceCandidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: sourceCandidateURL.path) else {
            throw XCTSkip("The requested GPU0041/GPU0042 staged package paths are not available.")
        }

        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-gpu0042-marker-paths-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.copyItem(at: sourceCandidateURL, to: temporaryRoot)

        let deltaPath = temporaryRoot.appendingPathComponent(
            "provenance/host/new0042-gpu-model-candidate-delta.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaPath), options: []) as? [String: Any]
        )
        guard let marker = delta["candidate_gpu_model_marker"] as? [String: Any],
              marker["path"] as? String == "emulator/lib64/meomeo-gpu-model.json" else {
            throw XCTSkip("The staged candidate does not contain the marker-bound GPU0042 contract.")
        }
        var changedPaths = try XCTUnwrap(delta["changed_paths"] as? [String])
        guard let markerIndex = changedPaths.firstIndex(of: "emulator/lib64/meomeo-gpu-model.json") else {
            throw XCTSkip("The staged candidate delta does not declare the GPU model marker path.")
        }
        changedPaths.remove(at: markerIndex)
        delta["changed_paths"] = changedPaths
        let deltaData = try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
        try deltaData.write(to: deltaPath, options: .atomic)
        try rewriteManagedInventoryEntry(
            at: temporaryRoot,
            path: "provenance/host/new0042-gpu-model-candidate-delta.json",
            data: deltaData
        )

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let tampered = try ManagedAndroidSystem.load(from: temporaryRoot)
        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: base.runtimeDistributionIdentity,
                base: base,
                candidate: tampered
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidDelta(let reason) = error else {
                return XCTFail("Expected marker changed-path rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("changed_paths"), reason)
        }
    }

    func testStagedGPU0042RejectsWrongMarkerLibraryHashWhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0041_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0042_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set GPU0041/GPU0042 staged package paths for the marker hash test.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let sourceCandidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: sourceCandidateURL.path) else {
            throw XCTSkip("The requested GPU0041/GPU0042 staged package paths are not available.")
        }

        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-gpu0042-marker-hash-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.copyItem(at: sourceCandidateURL, to: temporaryRoot)

        let markerPath = "emulator/lib64/meomeo-gpu-model.json"
        let markerURL = temporaryRoot.appendingPathComponent(markerPath)
        var marker = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: markerURL), options: []) as? [String: Any]
        )
        var library = try XCTUnwrap(marker["library"] as? [String: Any])
        library["sha256"] = String(repeating: "0", count: 64)
        marker["library"] = library
        let markerData = try JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys])
        try markerData.write(to: markerURL, options: .atomic)
        let markerSHA = digest(markerData)
        try rewriteManagedInventoryEntry(at: temporaryRoot, path: markerPath, data: markerData)

        let hostPath = "provenance/host/managed-host-provenance.json"
        let hostURL = temporaryRoot.appendingPathComponent(hostPath)
        var host = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: hostURL), options: []) as? [String: Any]
        )
        var layer = try XCTUnwrap(host["derived_gpu_model_0042_layer"] as? [String: Any])
        layer["derived_gpu_model_marker_sha256"] = markerSHA
        host["derived_gpu_model_0042_layer"] = layer
        let hostData = try JSONSerialization.data(withJSONObject: host, options: [.sortedKeys])
        try hostData.write(to: hostURL, options: .atomic)
        let hostSHA = digest(hostData)
        try rewriteManagedInventoryEntry(at: temporaryRoot, path: hostPath, data: hostData)

        let deltaPath = temporaryRoot.appendingPathComponent(
            "provenance/host/new0042-gpu-model-candidate-delta.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaPath), options: []) as? [String: Any]
        )
        var markerRecord = try XCTUnwrap(delta["candidate_gpu_model_marker"] as? [String: Any])
        markerRecord["sha256"] = markerSHA
        delta["candidate_gpu_model_marker"] = markerRecord
        var candidateHost = try XCTUnwrap(delta["candidate_host_provenance"] as? [String: Any])
        candidateHost["candidate_sha256"] = hostSHA
        delta["candidate_host_provenance"] = candidateHost
        let deltaData = try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
        try deltaData.write(to: deltaPath, options: .atomic)
        try rewriteManagedInventoryEntry(
            at: temporaryRoot,
            path: "provenance/host/new0042-gpu-model-candidate-delta.json",
            data: deltaData
        )

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let tampered = try ManagedAndroidSystem.load(from: temporaryRoot)
        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: base.runtimeDistributionIdentity,
                base: base,
                candidate: tampered
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidMarker(let reason) = error else {
                return XCTFail("Expected marker library hash rejection, got \(error)")
            }
            XCTAssertEqual(reason, "gpu0042_marker.library.sha256")
        }
    }

    func testStagedGPU0042RejectsChangedGuestImageAndLeavesDonorUnchangedWhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0041_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0042_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set GPU0041/GPU0042 staged package paths for the guest preservation test.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let sourceCandidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: sourceCandidateURL.path) else {
            throw XCTSkip("The requested GPU0041/GPU0042 staged package paths are not available.")
        }

        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-gpu0042-guest-preservation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.copyItem(at: sourceCandidateURL, to: temporaryRoot)

        let guestImagePath = "system-images/android-36/meomeo/arm64-v8a/system.img"
        let guestImageURL = temporaryRoot.appendingPathComponent(guestImagePath, isDirectory: false)
        try Data("guest changed".utf8).write(to: guestImageURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: temporaryRoot, path: guestImagePath, data: Data("guest changed".utf8))

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let donorIdentity = base.runtimeDistributionIdentity
        let tampered = try ManagedAndroidSystem.load(from: temporaryRoot)
        XCTAssertNotEqual(tampered.runtimeDistributionIdentity.imageSHA256, donorIdentity.imageSHA256)

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: donorIdentity,
                base: base,
                candidate: tampered
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.identityMismatch(let field, _, _) = error else {
                return XCTFail("Expected GPU0042 guest image rejection, got \(error)")
            }
            XCTAssertEqual(field, "image_sha256")
        }
        XCTAssertEqual(base.runtimeDistributionIdentity, donorIdentity)
    }

    func testStagedGPU0042RejectsTamperedDeltaPolicyWhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0041_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0042_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set GPU0041/GPU0042 staged package paths for the tamper test.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let sourceCandidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: sourceCandidateURL.path) else {
            throw XCTSkip("The requested GPU0041/GPU0042 staged package paths are not available.")
        }

        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-gpu0042-tamper-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.copyItem(at: sourceCandidateURL, to: temporaryRoot)

        let deltaPath = temporaryRoot.appendingPathComponent(
            "provenance/host/new0042-gpu-model-candidate-delta.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaPath), options: []) as? [String: Any]
        )
        var policy = try XCTUnwrap(delta["policy"] as? [String: Any])
        policy["host_gpu_required"] = false
        delta["policy"] = policy
        let deltaData = try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
        try deltaData.write(to: deltaPath, options: .atomic)
        try rewriteManagedInventoryEntry(
            at: temporaryRoot,
            path: "provenance/host/new0042-gpu-model-candidate-delta.json",
            data: deltaData
        )

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let tampered = try ManagedAndroidSystem.load(from: temporaryRoot)
        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: base.runtimeDistributionIdentity,
                base: base,
                candidate: tampered
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidDelta(let reason) = error else {
                return XCTFail("Expected GPU0042 host-GPU policy rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("host_gpu_required"), reason)
        }
    }

    func testStagedIOSurfaceTransportPackageReviewsAgainstCanonicalV6WhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_IOSURFACE_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_IOSURFACE_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set MEOMEO_HOST_UPDATE_IOSURFACE_BASE_PACKAGE and MEOMEO_HOST_UPDATE_IOSURFACE_CANDIDATE_PACKAGE for an IOSurface staged-package smoke review.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let candidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: candidateURL.path) else {
            throw XCTSkip("The requested IOSurface staged package paths are not available.")
        }

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let candidate = try ManagedAndroidSystem.load(from: candidateURL)
        let review = try AndroidHostUpdateCompatibility.review(
            existing: base.runtimeDistributionIdentity,
            base: base,
            candidate: candidate
        )

        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        XCTAssertEqual(
            Set(review.changedPaths),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "provenance/host/iosurface-transport-delta-provenance.json",
                "provenance/host/managed-host-provenance.json",
            ]
        )
    }

    func testStagedGPU0046HostOnlyPackageReviewsAgainstGPU0045WhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0045_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0046_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set MEOMEO_HOST_UPDATE_GPU0045_BASE_PACKAGE and MEOMEO_HOST_UPDATE_GPU0046_CANDIDATE_PACKAGE for a GPU0046 staged-package review.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let candidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: candidateURL.path) else {
            throw XCTSkip("The requested GPU0045/GPU0046 staged package paths are not available.")
        }

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let candidate = try ManagedAndroidSystem.load(from: candidateURL)
        let review = try AndroidHostUpdateCompatibility.review(
            existing: base.runtimeDistributionIdentity,
            base: base,
            candidate: candidate
        )

        XCTAssertTrue(review.guestInventoryPreserved)
        XCTAssertEqual(review.snapshotPolicy, .archiveBeforeMigration)
        XCTAssertEqual(
            Set(review.changedPaths),
            [
                "emulator/lib64/libgfxstream_backend.dylib",
                "emulator/lib64/meomeo-gpu-model.json",
                "emulator/lib64/meomeo-gpu-model-scope.json",
                "provenance/host/managed-host-provenance.json",
                "provenance/host/new0046-empty-invalidation-candidate-delta.json",
                "provenance/host/new0046-empty-invalidation-candidate-receipt.json",
            ]
        )

        // The donor GPU0045 receipt and delta are intentionally outside the
        // changed-path set. Their bytes and inventory entries must survive
        // the host-only successor unchanged.
        for path in [
            "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json",
            "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json",
        ] {
            let baseData = try Data(contentsOf: base.root.appendingPathComponent(path, isDirectory: false))
            let candidateData = try Data(contentsOf: candidate.root.appendingPathComponent(path, isDirectory: false))
            XCTAssertEqual(candidateData, baseData, path)
        }
    }

    func testStagedGPU0046RejectsForgedGPU0045DeltaAfterInventoryRefreshWhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0045_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0046_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set MEOMEO_HOST_UPDATE_GPU0045_BASE_PACKAGE and MEOMEO_HOST_UPDATE_GPU0046_CANDIDATE_PACKAGE for the GPU0045 parent mutation test.")
        }
        let sourceBaseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let sourceCandidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: sourceBaseURL.path),
              FileManager.default.fileExists(atPath: sourceCandidateURL.path) else {
            throw XCTSkip("The requested GPU0045/GPU0046 staged package paths are not available.")
        }

        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-gpu0045-parent-delta-tamper-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let baseURL = temporaryRoot.appendingPathComponent("base", isDirectory: true)
        let candidateURL = temporaryRoot.appendingPathComponent("candidate", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sourceBaseURL, to: baseURL)
        try FileManager.default.copyItem(at: sourceCandidateURL, to: candidateURL)

        // Refresh the donor inventory after changing the old GPU0045 delta.
        // ManagedAndroidSystem.load must still accept this package; the
        // successor review is responsible for validating the typed parent
        // receipt/delta contract.
        let oldDeltaPath = "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json"
        let oldDeltaURL = baseURL.appendingPathComponent(oldDeltaPath, isDirectory: false)
        var oldDelta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: oldDeltaURL), options: []) as? [String: Any]
        )
        oldDelta["status"] = "production_rollout_accepted"
        let oldDeltaData = try JSONSerialization.data(withJSONObject: oldDelta, options: [.sortedKeys])
        try oldDeltaData.write(to: oldDeltaURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: baseURL, path: oldDeltaPath, data: oldDeltaData)
        let tamperedBase = try ManagedAndroidSystem.load(from: baseURL)

        // Rebind the candidate's explicit GPU0046 base-manifest claims to the
        // refreshed donor so the review reaches the historical GPU0045 delta
        // rather than stopping at the generic package identity fence.
        let hostPath = "provenance/host/managed-host-provenance.json"
        let candidateHostURL = candidateURL.appendingPathComponent(hostPath, isDirectory: false)
        var candidateHost = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: candidateHostURL), options: []) as? [String: Any]
        )
        var candidateLayer = try XCTUnwrap(candidateHost["derived_gpu_model_0046_layer"] as? [String: Any])
        candidateLayer["base_manifest_sha256"] = tamperedBase.manifestSHA256
        candidateHost["derived_gpu_model_0046_layer"] = candidateLayer
        let candidateHostData = try JSONSerialization.data(withJSONObject: candidateHost, options: [.sortedKeys])
        try candidateHostData.write(to: candidateHostURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: candidateURL, path: hostPath, data: candidateHostData)

        let candidateDeltaPath = "provenance/host/new0046-empty-invalidation-candidate-delta.json"
        let candidateDeltaURL = candidateURL.appendingPathComponent(candidateDeltaPath, isDirectory: false)
        var candidateDelta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: candidateDeltaURL), options: []) as? [String: Any]
        )
        var candidateBaseSystem = try XCTUnwrap(candidateDelta["base_system"] as? [String: Any])
        candidateBaseSystem["manifest_sha256"] = tamperedBase.manifestSHA256
        candidateDelta["base_system"] = candidateBaseSystem
        var candidateClone = try XCTUnwrap(candidateDelta["clone"] as? [String: Any])
        candidateClone["base_manifest_sha256"] = tamperedBase.manifestSHA256
        candidateDelta["clone"] = candidateClone
        var candidateHostProvenance = try XCTUnwrap(candidateDelta["candidate_host_provenance"] as? [String: Any])
        candidateHostProvenance["candidate_sha256"] = digest(candidateHostData)
        candidateDelta["candidate_host_provenance"] = candidateHostProvenance
        let candidateDeltaData = try JSONSerialization.data(withJSONObject: candidateDelta, options: [.sortedKeys])
        try candidateDeltaData.write(to: candidateDeltaURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: candidateURL, path: candidateDeltaPath, data: candidateDeltaData)

        let candidate = try ManagedAndroidSystem.load(from: candidateURL)
        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: tamperedBase.runtimeDistributionIdentity,
                base: tamperedBase,
                candidate: candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidDelta(let reason) = error else {
                return XCTFail("Expected forged GPU0045 delta rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("gpu0045_delta.status"), reason)
        }
    }

    func testGPU0043PartialScopeMarkerCannotFallThroughToLegacyPolicy() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        let markerURL = fixture.candidateRoot.appendingPathComponent(
            "emulator/lib64/meomeo-gpu-model-scope.json"
        )
        try FileManager.default.createDirectory(
            at: markerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(#"{"schema":"meomeoplayer.gpu-model-scope.v1","scope":"android-package-list"}"#.utf8)
            .write(to: markerURL, options: .atomic)
        try fixture.refreshCandidate(releaseID: "gpu0043-partial")

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidProvenance(let reason) = error else {
                return XCTFail("Expected GPU0043 dispatch rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("gpu0043.base.release_id"), reason)
        }
    }

    func testGPU0045MarkerDispatchesBeforeGPU0043Policy() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        // This fixture intentionally has no GPU0043 parent lineage. Adding a
        // GPU0045 delta marker must therefore enter the new GPU0045 branch
        // and fail at its parent-lineage gate, rather than falling through to
        // the older GPU0043 prefix check.
        let deltaURL = fixture.candidateRoot.appendingPathComponent(
            "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json"
        )
        try FileManager.default.createDirectory(
            at: deltaURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(#"{"schema":"meomeoplayer.android-engine.gpu0045-candidate-system-delta.v1"}"#.utf8)
            .write(to: deltaURL, options: .atomic)
        let hostURL = fixture.candidateRoot.appendingPathComponent(
            "provenance/host/managed-host-provenance.json"
        )
        var host = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: hostURL), options: []) as? [String: Any]
        )
        host.removeValue(forKey: "derived_host_layer")
        host["derived_gpu_model_0045_layer"] = [:]
        let hostData = try JSONSerialization.data(withJSONObject: host, options: [.sortedKeys])
        try hostData.write(to: hostURL, options: .atomic)
        try rewriteManagedInventoryEntry(
            at: fixture.candidateRoot,
            path: "provenance/host/managed-host-provenance.json",
            data: hostData
        )
        try fixture.refreshCandidate(releaseID: "gpu0045-partial")

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidMarker(let reason) = error else {
                return XCTFail("Expected GPU0045 parent-lineage rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("gpu0045.base_gpu0043_marker"), reason)
        }
    }

    func testGPU0046MarkerDispatchesBeforeGPU0045Policy() throws {
        let fixture = try HostUpdateFixture()
        defer { fixture.remove() }

        // This fixture intentionally has no GPU0045 parent lineage. Adding a
        // GPU0046 delta marker must enter the GPU0046 branch and fail at its
        // parent-lineage gate, rather than falling through to GPU0045/43.
        let deltaURL = fixture.candidateRoot.appendingPathComponent(
            "provenance/host/new0046-empty-invalidation-candidate-delta.json"
        )
        try FileManager.default.createDirectory(
            at: deltaURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(#"{"schema":"meomeoplayer.android-engine.gpu0046-candidate-system-delta.v1"}"#.utf8)
            .write(to: deltaURL, options: .atomic)
        let hostURL = fixture.candidateRoot.appendingPathComponent(
            "provenance/host/managed-host-provenance.json"
        )
        var host = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: hostURL), options: []) as? [String: Any]
        )
        host.removeValue(forKey: "derived_host_layer")
        host["derived_gpu_model_0046_layer"] = [:]
        let hostData = try JSONSerialization.data(withJSONObject: host, options: [.sortedKeys])
        try hostData.write(to: hostURL, options: .atomic)
        try rewriteManagedInventoryEntry(
            at: fixture.candidateRoot,
            path: "provenance/host/managed-host-provenance.json",
            data: hostData
        )
        try fixture.refreshCandidate(releaseID: "gpu0046-alpha3-partial")

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: fixture.existing,
                base: fixture.base,
                candidate: fixture.candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidMarker(let reason) = error else {
                return XCTFail("Expected GPU0046 parent-lineage rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("gpu0046"), reason)
        }
    }

    func testStagedGPU0046RejectsForgedGPU0045GuestBindingAfterInventoryRefreshWhenProvided() throws {
        let fixture = try makeGPU0046MutationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let oldDeltaPath = "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json"
        let oldDeltaURL = fixture.baseURL.appendingPathComponent(oldDeltaPath, isDirectory: false)
        var oldDelta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: oldDeltaURL), options: []) as? [String: Any]
        )
        var baseSystem = try XCTUnwrap(oldDelta["base_system"] as? [String: Any])
        baseSystem["guest_provenance_sha256"] = String(repeating: "0", count: 64)
        oldDelta["base_system"] = baseSystem
        let oldDeltaData = try JSONSerialization.data(withJSONObject: oldDelta, options: [.sortedKeys])
        try oldDeltaData.write(to: oldDeltaURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: fixture.baseURL, path: oldDeltaPath, data: oldDeltaData)

        let tamperedBase = try ManagedAndroidSystem.load(from: fixture.baseURL)
        try rebindGPU0046Candidate(at: fixture.candidateURL, to: tamperedBase)
        let candidate = try ManagedAndroidSystem.load(from: fixture.candidateURL)

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: tamperedBase.runtimeDistributionIdentity,
                base: tamperedBase,
                candidate: candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidProvenance(let reason) = error else {
                return XCTFail("Expected forged GPU0045 guest binding rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("guest_provenance_sha256"), reason)
        }
    }

    func testStagedGPU0046RejectsUnboundGPU0045FingerprintAfterInventoryRefreshWhenProvided() throws {
        let fixture = try makeGPU0046MutationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let hostPath = "provenance/host/managed-host-provenance.json"
        let hostURL = fixture.baseURL.appendingPathComponent(hostPath, isDirectory: false)
        var host = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: hostURL), options: []) as? [String: Any]
        )
        var parentLayer = try XCTUnwrap(host["derived_gpu_model_0045_layer"] as? [String: Any])
        parentLayer["input_fingerprint_sha256"] = String(repeating: "0", count: 64)
        host["derived_gpu_model_0045_layer"] = parentLayer
        let hostData = try JSONSerialization.data(withJSONObject: host, options: [.sortedKeys])
        try hostData.write(to: hostURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: fixture.baseURL, path: hostPath, data: hostData)

        // The candidate must preserve the donor's host fields before the
        // GPU0046 layer is reviewed. Mirror the forged historical GPU0045
        // layer into the candidate so the test reaches the new fingerprint
        // cross-binding fence instead of the legitimate host-preservation
        // check.
        let candidateHostURL = fixture.candidateURL.appendingPathComponent(hostPath, isDirectory: false)
        var candidateHost = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: candidateHostURL), options: []) as? [String: Any]
        )
        var candidateParentLayer = try XCTUnwrap(candidateHost["derived_gpu_model_0045_layer"] as? [String: Any])
        candidateParentLayer["input_fingerprint_sha256"] = String(repeating: "0", count: 64)
        candidateHost["derived_gpu_model_0045_layer"] = candidateParentLayer
        let candidateHostData = try JSONSerialization.data(withJSONObject: candidateHost, options: [.sortedKeys])
        try candidateHostData.write(to: candidateHostURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: fixture.candidateURL, path: hostPath, data: candidateHostData)

        let tamperedBase = try ManagedAndroidSystem.load(from: fixture.baseURL)
        try rebindGPU0046Candidate(at: fixture.candidateURL, to: tamperedBase) { layer in
            layer["base_host_provenance_sha256"] = tamperedBase.manifest.hostSourceProvenance.sha256
        }
        let candidate = try ManagedAndroidSystem.load(from: fixture.candidateURL)

        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: tamperedBase.runtimeDistributionIdentity,
                base: tamperedBase,
                candidate: candidate
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidProvenance(let reason) = error else {
                return XCTFail("Expected unbound GPU0045 fingerprint rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("input_fingerprint_sha256"), reason)
        }
    }

    func testStagedIOSurfaceTransportRejectsTamperedHostGPUPolicyWhenProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_IOSURFACE_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_IOSURFACE_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set IOSurface staged-package paths for the tamper test.")
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let sourceCandidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: sourceCandidateURL.path) else {
            throw XCTSkip("The requested IOSurface staged package paths are not available.")
        }

        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-iosurface-tamper-(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.copyItem(at: sourceCandidateURL, to: temporaryRoot)

        let deltaPath = temporaryRoot.appendingPathComponent(
            "provenance/host/iosurface-transport-delta-provenance.json"
        )
        var delta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: deltaPath), options: []) as? [String: Any]
        )
        var policy = try XCTUnwrap(delta["policy"] as? [String: Any])
        policy["host_gpu_required"] = false
        delta["policy"] = policy
        let deltaData = try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
        try deltaData.write(to: deltaPath, options: .atomic)
        try rewriteManagedInventoryEntry(
            at: temporaryRoot,
            path: "provenance/host/iosurface-transport-delta-provenance.json",
            data: deltaData
        )

        let base = try ManagedAndroidSystem.load(from: baseURL)
        let tampered = try ManagedAndroidSystem.load(from: temporaryRoot)
        XCTAssertThrowsError(
            try AndroidHostUpdateCompatibility.review(
                existing: base.runtimeDistributionIdentity,
                base: base,
                candidate: tampered
            )
        ) { error in
            guard case AndroidHostUpdateCompatibility.Error.invalidDelta(let reason) = error else {
                return XCTFail("Expected IOSurface host-GPU policy rejection, got (error)")
            }
            XCTAssertTrue(reason.contains("host_gpu_required"), reason)
        }
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeGPU0046MutationFixture() throws -> (root: URL, baseURL: URL, candidateURL: URL) {
        let environment = ProcessInfo.processInfo.environment
        guard let basePath = environment["MEOMEO_HOST_UPDATE_GPU0045_BASE_PACKAGE"],
              let candidatePath = environment["MEOMEO_HOST_UPDATE_GPU0046_CANDIDATE_PACKAGE"] else {
            throw XCTSkip("Set MEOMEO_HOST_UPDATE_GPU0045_BASE_PACKAGE and MEOMEO_HOST_UPDATE_GPU0046_CANDIDATE_PACKAGE for the GPU0045 parent mutation test.")
        }
        let sourceBaseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let sourceCandidateURL = URL(fileURLWithPath: candidatePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: sourceBaseURL.path),
              FileManager.default.fileExists(atPath: sourceCandidateURL.path) else {
            throw XCTSkip("The requested GPU0045/GPU0046 staged package paths are not available.")
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-gpu0045-lineage-mutation-\(UUID().uuidString)", isDirectory: true)
        let baseURL = root.appendingPathComponent("base", isDirectory: true)
        let candidateURL = root.appendingPathComponent("candidate", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sourceBaseURL, to: baseURL)
        try FileManager.default.copyItem(at: sourceCandidateURL, to: candidateURL)
        return (root, baseURL, candidateURL)
    }

    private func rebindGPU0046Candidate(
        at candidateURL: URL,
        to base: VerifiedManagedAndroidSystem,
        updateLayer: ((inout [String: Any]) throws -> Void)? = nil
    ) throws {
        let hostPath = "provenance/host/managed-host-provenance.json"
        let candidateHostURL = candidateURL.appendingPathComponent(hostPath, isDirectory: false)
        var candidateHost = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: candidateHostURL), options: []) as? [String: Any]
        )
        var candidateLayer = try XCTUnwrap(candidateHost["derived_gpu_model_0046_layer"] as? [String: Any])
        candidateLayer["base_manifest_sha256"] = base.manifestSHA256
        try updateLayer?(&candidateLayer)
        candidateHost["derived_gpu_model_0046_layer"] = candidateLayer
        let candidateHostData = try JSONSerialization.data(withJSONObject: candidateHost, options: [.sortedKeys])
        try candidateHostData.write(to: candidateHostURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: candidateURL, path: hostPath, data: candidateHostData)

        let candidateDeltaPath = "provenance/host/new0046-empty-invalidation-candidate-delta.json"
        let candidateDeltaURL = candidateURL.appendingPathComponent(candidateDeltaPath, isDirectory: false)
        var candidateDelta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: candidateDeltaURL), options: []) as? [String: Any]
        )
        var candidateBaseSystem = try XCTUnwrap(candidateDelta["base_system"] as? [String: Any])
        candidateBaseSystem["manifest_sha256"] = base.manifestSHA256
        candidateBaseSystem["host_provenance_sha256"] = base.manifest.hostSourceProvenance.sha256
        candidateDelta["base_system"] = candidateBaseSystem
        var candidateClone = try XCTUnwrap(candidateDelta["clone"] as? [String: Any])
        candidateClone["base_manifest_sha256"] = base.manifestSHA256
        candidateDelta["clone"] = candidateClone
        var candidateHostProvenance = try XCTUnwrap(candidateDelta["candidate_host_provenance"] as? [String: Any])
        candidateHostProvenance["base_sha256"] = base.manifest.hostSourceProvenance.sha256
        candidateHostProvenance["candidate_sha256"] = digest(candidateHostData)
        candidateDelta["candidate_host_provenance"] = candidateHostProvenance
        let candidateDeltaData = try JSONSerialization.data(withJSONObject: candidateDelta, options: [.sortedKeys])
        try candidateDeltaData.write(to: candidateDeltaURL, options: .atomic)
        try rewriteManagedInventoryEntry(at: candidateURL, path: candidateDeltaPath, data: candidateDeltaData)
    }

    private func rewriteManagedInventoryEntry(at package: URL, path: String, data: Data) throws {
        let manifestURL = package.appendingPathComponent("system.json")
        var manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL), options: []) as? [String: Any]
        )
        var files = try XCTUnwrap(manifest["files"] as? [[String: Any]])
        guard let index = files.firstIndex(where: { ($0["path"] as? String) == path }) else {
            throw XCTSkip("The candidate inventory does not contain (path).")
        }
        let sha256 = digest(data)
        files[index]["size"] = data.count
        files[index]["sha256"] = sha256
        manifest["files"] = files
        if var hostProvenance = manifest["host_source_provenance"] as? [String: Any],
           hostProvenance["path"] as? String == path {
            hostProvenance["sha256"] = sha256
            manifest["host_source_provenance"] = hostProvenance
        }
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            .write(to: manifestURL, options: .atomic)
    }

    private final class HostUpdateFixture {
        let root: URL
        let baseRoot: URL
        let candidateRoot: URL
        let asyncBaseRoot: URL
        let asyncCandidateRoot: URL
        // These are initialized after the package directories are created.
        // IUO storage gives Swift a fully initialized fixture before the
        // helper methods are called from init; each value is assigned before
        // the fixture escapes to a test.
        var base: VerifiedManagedAndroidSystem!
        var candidate: VerifiedManagedAndroidSystem!
        var existing: AndroidRuntimeDistributionIdentity!
        var asyncBase: VerifiedManagedAndroidSystem!
        var asyncCandidate: VerifiedManagedAndroidSystem!
        var asyncExisting: AndroidRuntimeDistributionIdentity!
        private let baseBackend = Data("base-host-backend".utf8)
        private let derivedBackend = Data("derived-angle-metal-backend".utf8)
        private let asyncBackend = Data("derived-async-native-capture-backend".utf8)
        private let baseQEMU = Data("base-qemu".utf8)
        private let nativeQEMU = Data("native-qemu-with-nullguard".utf8)

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("meomeoplayer-host-update-\(UUID().uuidString)", isDirectory: true)
            baseRoot = root.appendingPathComponent("base", isDirectory: true)
            candidateRoot = root.appendingPathComponent("candidate", isDirectory: true)
            asyncBaseRoot = root.appendingPathComponent("async-base", isDirectory: true)
            asyncCandidateRoot = root.appendingPathComponent("async-candidate", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try makePackage(at: baseRoot, releaseID: "base-release", backend: baseBackend)
            base = try ManagedAndroidSystem.load(from: baseRoot)
            existing = base.runtimeDistributionIdentity
            try FileManager.default.copyItem(at: baseRoot, to: candidateRoot)
            try makeCandidate()
            candidate = try ManagedAndroidSystem.load(from: candidateRoot)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        func writeReviewedDelta() throws {
            let baseEntries = Dictionary(uniqueKeysWithValues: base.manifest.files.map { ($0.path, $0) })
            let candidateBackendHash = digest(derivedBackend)
            let markerData = Data((#"{"schema":"meomeoplayer.angle-metal-loader.v1","backend":"angle-metal"}"# + "\n").utf8)
            let markerHash = digest(markerData)
            let baseHostHash = base.manifest.hostSourceProvenance.sha256
            let delta: [String: Any] = [
                "schema": "meomeoplayer.angle-metal-host-delta-provenance.v1",
                "release_id": "angle-metal-release",
                "base_release_id": base.releaseID,
                "clone": [
                    "base_manifest_sha256": base.manifestSHA256,
                    "base_guest_unchanged": true,
                ],
                "base_archive_lineage": [
                    "base_manifest_sha256": base.manifestSHA256,
                    "engine_sha256": base.engineSHA256,
                    "guest_provenance_path": base.manifest.guestSourceProvenance.path,
                    "host_provenance_path": base.manifest.hostSourceProvenance.path,
                    "guest_provenance_sha256": base.manifest.guestSourceProvenance.sha256,
                    "host_provenance_sha256": baseHostHash,
                ],
                "backend_delta": [
                    "path": "emulator/lib64/libgfxstream_backend.dylib",
                    "base_sha256": baseEntries["emulator/lib64/libgfxstream_backend.dylib"]?.sha256 ?? "",
                    "derived_sha256": candidateBackendHash,
                ],
                "angle_metal_marker": [
                    "path": "emulator/lib64/meomeo-angle-metal.json",
                    "schema": "meomeoplayer.angle-metal-loader.v1",
                    "backend": "angle-metal",
                    "sha256": markerHash,
                ],
                "source_delta": [
                    "project": "hardware/google/gfxstream",
                    "patch_chain": [
                        ["name": "new0004-explicit-angle-libraries.patch"],
                        ["name": "new0005-egl-on-egl-es-profile.patch"],
                    ],
                ],
                "changed_paths": [
                    "emulator/lib64/libgfxstream_backend.dylib",
                    "emulator/lib64/meomeo-angle-metal.json",
                    "provenance/host/angle-metal-delta-provenance.json",
                    "provenance/host/managed-host-provenance.json",
                    "system.json",
                ],
                "policy": [
                    "canonical_system_mutated": false,
                    "canonical_receipts_mutated": false,
                    "base_archive_falsified": false,
                    "guest_files_changed": false,
                    "software_rendering_fallback_added": false,
                    "installation_performed": false,
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
            try data.write(to: candidateRoot.appendingPathComponent("provenance/host/angle-metal-delta-provenance.json"), options: .atomic)
        }

        func refreshCandidate(releaseID: String = "angle-metal-release") throws {
            try writeManifest(
                at: candidateRoot,
                releaseID: releaseID,
                guestPath: base.manifest.guestSourceProvenance.path,
                hostPath: base.manifest.hostSourceProvenance.path
            )
            candidate = try ManagedAndroidSystem.load(from: candidateRoot)
        }

        func prepareAsyncCandidate() throws {
            try? FileManager.default.removeItem(at: asyncBaseRoot)
            try? FileManager.default.removeItem(at: asyncCandidateRoot)
            try FileManager.default.copyItem(at: candidateRoot, to: asyncBaseRoot)
            asyncBase = try ManagedAndroidSystem.load(from: asyncBaseRoot)
            asyncExisting = asyncBase.runtimeDistributionIdentity
            try FileManager.default.copyItem(at: asyncBaseRoot, to: asyncCandidateRoot)

            try asyncBackend.write(
                to: asyncCandidateRoot.appendingPathComponent(
                    "emulator/lib64/libgfxstream_backend.dylib"
                ),
                options: .atomic
            )

            let hostURL = asyncCandidateRoot.appendingPathComponent(
                "provenance/host/managed-host-provenance.json"
            )
            var host = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: hostURL), options: []) as? [String: Any]
            )
            host["derived_async_capture_layer"] = [
                "schema": "meomeoplayer.managed-android-host-async-reference.v1",
                "release_id": "async-capture-release",
                "base_release_id": asyncBase.releaseID,
                "base_manifest_sha256": asyncBase.manifestSHA256,
                "base_angle_delta_path": "provenance/host/angle-metal-delta-provenance.json",
                "base_angle_delta_sha256": asyncBase.manifest.files.first(where: { $0.path == "provenance/host/angle-metal-delta-provenance.json" })?.sha256 ?? "",
                "base_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "base_backend_sha256": asyncBase.manifest.files.first(where: { $0.path == "emulator/lib64/libgfxstream_backend.dylib" })?.sha256 ?? "",
                "derived_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_sha256": digest(asyncBackend),
                "delta_provenance_path": "provenance/host/async-native-capture-delta-provenance.json",
                "base_host_provenance_sha256": asyncBase.manifest.hostSourceProvenance.sha256,
                "base_engine_lineage_preserved": true,
                "base_guest_preserved": true,
                "build_receipt_path": "/tmp/MeoMeoPlayer/async-capture-build-receipt.json",
                "build_receipt_sha256": String(repeating: "e", count: 64),
                "source_provenance_path": "/tmp/MeoMeoPlayer/async-capture-source-provenance.json",
                "source_provenance_sha256": String(repeating: "f", count: 64),
            ]
            try JSONSerialization.data(withJSONObject: host, options: [.sortedKeys])
                .write(to: hostURL, options: .atomic)
            try writeAsyncReviewedDelta()
            try writeManifest(
                at: asyncCandidateRoot,
                releaseID: "async-capture-release",
                guestPath: asyncBase.manifest.guestSourceProvenance.path,
                hostPath: asyncBase.manifest.hostSourceProvenance.path
            )
            asyncCandidate = try ManagedAndroidSystem.load(from: asyncCandidateRoot)
        }

        func refreshAsyncCandidate(releaseID: String = "async-capture-release") throws {
            try writeManifest(
                at: asyncCandidateRoot,
                releaseID: releaseID,
                guestPath: asyncBase.manifest.guestSourceProvenance.path,
                hostPath: asyncBase.manifest.hostSourceProvenance.path
            )
            asyncCandidate = try ManagedAndroidSystem.load(from: asyncCandidateRoot)
        }

        private func writeAsyncReviewedDelta() throws {
            let sourcePaths = [
                "host/common/include/gfxstream/host/readback_worker.h",
                "host/frame_buffer.cpp",
                "host/frame_buffer.h",
                "host/gl/color_buffer_gl.cpp",
                "host/gl/color_buffer_gl.h",
                "host/gl/readback_worker_gl.cpp",
                "host/gl/readback_worker_gl.h",
                "host/renderer_impl.cpp",
            ]
            let sourceHashes = Dictionary(uniqueKeysWithValues: sourcePaths.map {
                ($0, String(repeating: "a", count: 64))
            })
            let sourceRecords: [String: Any] = Dictionary(uniqueKeysWithValues: sourcePaths.map {
                ($0, [
                    "path": "/tmp/gfxstream/\($0)",
                    "relative_path": $0,
                    "sha256": sourceHashes[$0]!,
                    "size": 1,
                ] as [String: Any])
            })
            let preimages = Dictionary(uniqueKeysWithValues: sourcePaths.map {
                ($0, String(repeating: "b", count: 64))
            })
            let patchPath = "/tmp/NativeRuntime/AndroidEngine/patches/new0010-async-native-capture.patch"
            let candidateHostURL = asyncCandidateRoot.appendingPathComponent(
                "provenance/host/managed-host-provenance.json"
            )
            let candidateHostSHA = digest(try Data(contentsOf: candidateHostURL))
            let baseEntries = Dictionary(uniqueKeysWithValues: asyncBase.manifest.files.map { ($0.path, $0) })
            let delta: [String: Any] = [
                "schema": "meomeoplayer.async-native-capture-host-delta-provenance.v1",
                "release_id": "async-capture-release",
                "base_release_id": asyncBase.releaseID,
                "clone": [
                    "base_manifest_sha256": asyncBase.manifestSHA256,
                    "base_engine_lineage_preserved": true,
                    "base_guest_unchanged": true,
                    "base_system_path": "/tmp/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem",
                    "method": "cp -cR (APFS copy-on-write clone)",
                ],
                "base_angle_lineage": [
                    "base_backend_sha256": baseEntries["emulator/lib64/libgfxstream_backend.dylib"]?.sha256 ?? "",
                    "delta_path": "provenance/host/angle-metal-delta-provenance.json",
                    "delta_sha256": baseEntries["provenance/host/angle-metal-delta-provenance.json"]?.sha256 ?? "",
                    "marker_path": "emulator/lib64/meomeo-angle-metal.json",
                    "marker_sha256": baseEntries["emulator/lib64/meomeo-angle-metal.json"]?.sha256 ?? "",
                ],
                "base_engine_lineage": [
                    "build_provenance_path": "provenance/host/engine-build-provenance.json",
                    "build_provenance_sha256": String(repeating: "d", count: 64),
                    "engine_path": "emulator/emulator",
                    "engine_receipt_path": "provenance/host/engine-receipt.json",
                    "engine_receipt_sha256": String(repeating: "e", count: 64),
                    "engine_sha256": asyncBase.engineSHA256,
                    "pinned_manifest_path": "provenance/host/engine-pinned-manifest.xml",
                    "pinned_manifest_sha256": String(repeating: "f", count: 64),
                    "source_path": "provenance/host/engine-source-provenance.json",
                    "source_sha256": String(repeating: "b", count: 64),
                ],
                "backend_delta": [
                    "path": "emulator/lib64/libgfxstream_backend.dylib",
                    "base_sha256": baseEntries["emulator/lib64/libgfxstream_backend.dylib"]?.sha256 ?? "",
                    "derived_sha256": digest(asyncBackend),
                    "staged_backend_path": "/tmp/MeoMeoPlayer/libgfxstream_backend.dylib",
                ],
                "changed_paths": [
                    "emulator/lib64/libgfxstream_backend.dylib",
                    "provenance/host/async-native-capture-delta-provenance.json",
                    "provenance/host/managed-host-provenance.json",
                    "system.json",
                ],
                "policy": [
                    "angle_marker_changed": false,
                    "base_angle_delta_preserved": true,
                    "base_engine_lineage_preserved": true,
                    "canonical_receipts_mutated": false,
                    "canonical_system_mutated": false,
                    "guest_files_changed": false,
                    "installation_performed": false,
                    "runtime_launched": false,
                    "software_rendering_fallback_added": false,
                ],
                "derived_host_provenance": [
                    "base_sha256": asyncBase.manifest.hostSourceProvenance.sha256,
                    "derived_sha256": candidateHostSHA,
                    "path": "provenance/host/managed-host-provenance.json",
                ],
                "async_source": [
                    "schema": "meomeoplayer.android-engine.async-native-capture.v3",
                    "baseline_commit": String(repeating: "1", count: 40),
                    "repository": "/tmp/AndroidEngine/source/hardware/google/gfxstream",
                    "main_candidate_source": "host/frame_buffer.cpp",
                    "affected_files": sourcePaths,
                    "candidate_source_names": sourcePaths,
                    "candidate": sourceRecords,
                    "patch": [
                        "path": patchPath,
                        "sha256": String(repeating: "2", count: 64),
                        "size": 100,
                    ],
                    "provenance_path": "/tmp/MeoMeoPlayer/async-source.json",
                    "provenance_sha256": String(repeating: "3", count: 64),
                    "activation": [
                        "default": "disabled",
                        "environment": "MEOMEOPLAYER_ASYNC_CAPTURE=1",
                        "mode_log": "MeoMeoPlayer async native capture: mode=<test>",
                        "readback_type_policy": "GL_UNSIGNED_BYTE for GLES/ANGLE",
                    ],
                    "verification": [
                        "candidate_source_hashes": sourceHashes,
                        "candidate_source_sha256": String(repeating: "4", count: 64),
                        "patch_sha256": String(repeating: "5", count: 64),
                        "preimage_sha256": String(repeating: "6", count: 64),
                        "git_diff_check": "pass: no whitespace errors",
                        "patch_dry_run_against_preimage": "pass: exact source preimages",
                        "runtime_eligibility_static": "pass: native dimensions only",
                    ],
                ],
                "build_evidence": [
                    "schema": "meomeoplayer.async-native-capture-build-receipt.v1",
                    "status": "built",
                    "engine_link": "pass",
                    "software_rendering_fallback": false,
                    "receipt_path": "/tmp/MeoMeoPlayer/async-build.json",
                    "receipt_sha256": String(repeating: "e", count: 64),
                    "candidate_freeze": [
                        "schema": "meomeoplayer.async-native-capture.candidate-source-freeze.v2",
                        "status": "frozen",
                        "affected_files": sourcePaths,
                        "patch": ["path": patchPath, "sha256": String(repeating: "2", count: 64)],
                        "preimages": preimages,
                        "sha256": String(repeating: "7", count: 64),
                    ],
                    "source_freeze_hashes": sourceHashes,
                    "outputs": [
                        "backend_dylib": [
                            "path": "/tmp/MeoMeoPlayer/libgfxstream_backend.dylib",
                            "sha256": digest(asyncBackend),
                            "size": asyncBackend.count,
                        ],
                    ],
                ],
            ]
            try JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])
                .write(
                    to: asyncCandidateRoot.appendingPathComponent(
                        "provenance/host/async-native-capture-delta-provenance.json"
                    ),
                    options: .atomic
                )
        }

        func prepareNativeCandidate() throws {
            try FileManager.default.removeItem(at: candidateRoot)
            try FileManager.default.copyItem(at: baseRoot, to: candidateRoot)
            try nativeQEMU.write(
                to: candidateRoot.appendingPathComponent(
                    "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"
                ),
                options: .atomic
            )

            let baseEntries = Dictionary(uniqueKeysWithValues: base.manifest.files.map { ($0.path, $0) })
            let proof: [String: Any] = [
                "schema": "meomeoplayer.native-shutdown-regression.v1",
                "clone": [
                    "base_manifest_sha256": base.manifestSHA256,
                    "canonical_mutated": false,
                ],
                "engine_identity": [
                    "angle_backend_sha256": baseEntries["emulator/lib64/libgfxstream_backend.dylib"]?.sha256 ?? "",
                    "angle_marker_sha256": baseEntries["emulator/lib64/meomeo-angle-metal.json"]?.sha256 ?? "",
                    "canonical_qemu_sha256": baseEntries["emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"]?.sha256 ?? "",
                    "package_emulator_sha256": base.engineSHA256,
                    "package_manifest_sha256_before_regression": base.manifestSHA256,
                    "package_qemu_sha256": digest(nativeQEMU),
                    "qemu_relative_path": "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
                ],
                "policy": [
                    "backend_replaced": false,
                    "guest_files_changed": false,
                    "installed": false,
                    "only_qemu_replaced": true,
                    "software_fallback": false,
                ],
            ]
            try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
                .write(
                    to: candidateRoot.appendingPathComponent(
                        "provenance/host/native-shutdown-regression.json"
                    ),
                    options: .atomic
                )
            try refreshCandidate(releaseID: "native-shutdown-release")
        }

        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        private func makePackage(at package: URL, releaseID: String, backend: Data) throws {
            let image = package.appendingPathComponent("system-images/android-36/meomeo/arm64-v8a", isDirectory: true)
            try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: package.appendingPathComponent("emulator/lib64", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: package.appendingPathComponent("platform-tools", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: package.appendingPathComponent("provenance/guest", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: package.appendingPathComponent("provenance/host", isDirectory: true), withIntermediateDirectories: true)

            let engine = package.appendingPathComponent("emulator/emulator")
            try Data([0xcf, 0xfa, 0xed, 0xfe] + Array(repeating: 0x41, count: 64)).write(to: engine)
            try Data("#!/bin/sh\n".utf8).write(to: package.appendingPathComponent("platform-tools/adb"))
            try backend.write(to: package.appendingPathComponent("emulator/lib64/libgfxstream_backend.dylib"))
            try FileManager.default.createDirectory(
                at: package.appendingPathComponent("emulator/qemu/darwin-aarch64", isDirectory: true),
                withIntermediateDirectories: true
            )
            try baseQEMU.write(
                to: package.appendingPathComponent(
                    "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"
                )
            )
            try Data((#"{"backend":"angle-metal","schema":"meomeoplayer.angle-metal-loader.v1"}"# + "\n").utf8)
                .write(to: package.appendingPathComponent("emulator/lib64/meomeo-angle-metal.json"))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: package.appendingPathComponent("platform-tools/adb").path)

            try Data("SystemImage.Abi=arm64-v8a\nSystemImage.TagId=meomeo\nAndroidVersion.ApiLevel=36\nPkg.Path=system-images;android-36;meomeo;arm64-v8a\n".utf8)
                .write(to: image.appendingPathComponent("source.properties"))
            for name in [
                "kernel-ranchu", "kernel_cmdline.txt", "ramdisk.img", "system.img", "vendor.img",
                "userdata.img", "VerifiedBootParams.textproto", "advancedFeatures.ini", "encryptionkey.img",
                "build.prop", "NOTICE.txt"
            ] {
                let data = name == "build.prop" ? Data("ro.build.version.sdk=36\n".utf8) : Data(name.utf8)
                try data.write(to: image.appendingPathComponent(name))
            }

            let engineHash = digest(try Data(contentsOf: engine))
            let guestPath = "provenance/guest/managed-guest-provenance.json"
            let hostPath = "provenance/host/managed-host-provenance.json"
            let guestObject: [String: Any] = [
                "schema": ManagedAndroidSystem.guestProvenanceSchema,
                "product": ManagedAndroidSystem.product,
                "product_id": ManagedAndroidSystem.productID,
                "variant": ManagedAndroidSystem.variant,
                "abi": ManagedAndroidSystem.abi,
                "source_tag": "android-16.0.0_r4",
                "google_bundle_status": "PREBAKED_IN_GUEST",
                "google_bundle_sha256": String(repeating: "c", count: 64),
                "root_service": "meomeorootd",
                "root_client": "su",
            ]
            try JSONSerialization.data(withJSONObject: guestObject, options: [.sortedKeys])
                .write(to: package.appendingPathComponent(guestPath), options: .atomic)
            let hostObject: [String: Any] = [
                "schema": ManagedAndroidSystem.hostProvenanceSchema,
                "product": ManagedAndroidSystem.product,
                "source_schema": ManagedAndroidSystem.hostSourceSchema,
                "source_sha256": String(repeating: "b", count: 64),
                "engine_path": "emulator/emulator",
                "engine_sha256": engineHash,
                "archive_sha256": String(repeating: "a", count: 64),
                "build_provenance_path": "provenance/host/engine-build-provenance.json",
                "build_provenance_sha256": String(repeating: "d", count: 64),
                "engine_receipt_path": "provenance/host/engine-receipt.json",
                "engine_receipt_sha256": String(repeating: "e", count: 64),
                "pinned_manifest_path": "provenance/host/engine-pinned-manifest.xml",
                "pinned_manifest_sha256": String(repeating: "f", count: 64),
                "source_path": "provenance/host/engine-source-provenance.json",
                "configuration": "release",
                "target": "darwin_aarch64",
            ]
            try JSONSerialization.data(withJSONObject: hostObject, options: [.sortedKeys])
                .write(to: package.appendingPathComponent(hostPath), options: .atomic)

            try writeManifest(at: package, releaseID: releaseID, guestPath: guestPath, hostPath: hostPath)
        }

        private func makeCandidate() throws {
            try derivedBackend.write(to: candidateRoot.appendingPathComponent("emulator/lib64/libgfxstream_backend.dylib"), options: .atomic)
            let markerData = Data((#"{"schema":"meomeoplayer.angle-metal-loader.v1","backend":"angle-metal"}"# + "\n").utf8)
            try markerData.write(to: candidateRoot.appendingPathComponent("emulator/lib64/meomeo-angle-metal.json"), options: .atomic)
            let hostPath = candidateRoot.appendingPathComponent("provenance/host/managed-host-provenance.json")
            var host = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hostPath), options: []) as? [String: Any])
            host["derived_host_layer"] = [
                "schema": "meomeoplayer.managed-android-host-delta-reference.v1",
                "release_id": "angle-metal-release",
                "base_release_id": base.releaseID,
                "delta_provenance_path": "provenance/host/angle-metal-delta-provenance.json",
                "base_manifest_sha256": base.manifestSHA256,
                "base_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "base_backend_sha256": base.manifest.files.first(where: { $0.path == "emulator/lib64/libgfxstream_backend.dylib" })?.sha256 ?? "",
                "derived_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_sha256": digest(derivedBackend),
                "angle_metal_marker_path": "emulator/lib64/meomeo-angle-metal.json",
                "angle_metal_marker_sha256": digest(markerData),
                "base_archive_preserved": true,
                "base_receipts_preserved": true,
            ]
            try JSONSerialization.data(withJSONObject: host, options: [.sortedKeys]).write(to: hostPath, options: .atomic)
            try writeReviewedDelta()
            try writeManifest(at: candidateRoot, releaseID: "angle-metal-release", guestPath: base.manifest.guestSourceProvenance.path, hostPath: base.manifest.hostSourceProvenance.path)
        }

        private func writeManifest(at package: URL, releaseID: String, guestPath: String, hostPath: String) throws {
            let entries = try inventory(package).sorted { $0.path < $1.path }
            let guestHash = entries.first(where: { $0.path == guestPath })!.sha256
            let hostHash = entries.first(where: { $0.path == hostPath })!.sha256
            let manifest = ManagedAndroidSystemManifest(
                releaseID: releaseID,
                guestSourceProvenance: ManagedAndroidProvenance(path: guestPath, sha256: guestHash),
                hostSourceProvenance: ManagedAndroidProvenance(path: hostPath, sha256: hostHash),
                files: entries
            )
            try JSONEncoder().encode(manifest).write(to: package.appendingPathComponent("system.json"), options: .atomic)
        }

        private func inventory(_ package: URL) throws -> [ManagedAndroidSystemFile] {
            let fm = FileManager.default
            let urls = fm.enumerator(at: package, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])!.compactMap { $0 as? URL }
            return try urls.filter { $0.lastPathComponent != "system.json" }.compactMap { url in
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory != true else { return nil }
                let path = relativePath(url, from: package)
                let data = try Data(contentsOf: url)
                return ManagedAndroidSystemFile(path: path, size: UInt64(data.count), sha256: digest(data))
            }
        }

        private func relativePath(_ url: URL, from root: URL) -> String {
            let canonicalURL = url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
            precondition(canonicalURL.path.hasPrefix(prefix), "Fixture path escaped package root: \(canonicalURL.path)")
            return String(canonicalURL.path.dropFirst(prefix.count))
        }

    }
}
