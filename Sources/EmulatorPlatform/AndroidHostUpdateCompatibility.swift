import CryptoKit
import Foundation

/// The only managed-package update that may reuse existing Android userdata.
///
/// A host-only update is deliberately much narrower than a normal package
/// replacement.  The guest inventory, guest provenance, ADB binary, emulator
/// executable, and image directory must remain identical.  The candidate
/// package must carry one of the explicit, reviewed host-only provenance
/// records recognized below: the existing ANGLE/Metal delta, the narrow
/// native QEMU shutdown-regression proof, the async-capture delta layered
/// on top of the already-reviewed host package, or the strict IOSurface
/// successor layered on canonical async-capture v6.
public enum AndroidHostUpdateCompatibility {
    public enum SnapshotPolicy: String, Codable, Equatable, Sendable {
        /// Existing snapshots have not been proven across a changed host
        /// backend.  The caller must archive them before applying the update.
        case archiveBeforeMigration = "archive_before_migration"
    }

    /// Evidence returned to the caller before it writes a new applied
    /// configuration.  This is an audit record, not a statement that an
    /// Android snapshot is compatible with the new host renderer.
    public struct Review: Codable, Equatable, Sendable {
        public let from: AndroidRuntimeDistributionIdentity
        public let to: AndroidRuntimeDistributionIdentity
        public let baseManifestSHA256: String
        public let candidateManifestSHA256: String
        public let changedPaths: [String]
        public let guestInventoryPreserved: Bool
        public let snapshotPolicy: SnapshotPolicy

        public init(
            from: AndroidRuntimeDistributionIdentity,
            to: AndroidRuntimeDistributionIdentity,
            baseManifestSHA256: String,
            candidateManifestSHA256: String,
            changedPaths: [String],
            guestInventoryPreserved: Bool,
            snapshotPolicy: SnapshotPolicy
        ) {
            self.from = from
            self.to = to
            self.baseManifestSHA256 = baseManifestSHA256
            self.candidateManifestSHA256 = candidateManifestSHA256
            self.changedPaths = changedPaths
            self.guestInventoryPreserved = guestInventoryPreserved
            self.snapshotPolicy = snapshotPolicy
        }
    }

    public enum Error: Swift.Error, LocalizedError, Equatable, Sendable {
        case identityMismatch(field: String, expected: String, actual: String)
        case packageLayoutMismatch(String)
        case guestChanged(String)
        case inventoryMismatch(String)
        case invalidMarker(String)
        case invalidDelta(String)
        case invalidProvenance(String)
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case .identityMismatch(let field, let expected, let actual):
                if field == "image_sha256" || field.hasSuffix(".image_sha256") {
                    return "The Android system image changed, so this device cannot be migrated automatically. Create a new device to use the updated image. Your existing data is preserved."
                }
                return "Host-only Android update identity mismatch for \(field) (expected \(expected), got \(actual))."
            case .packageLayoutMismatch(let reason):
                return "Host-only Android update package layout mismatch: \(reason)."
            case .guestChanged(let reason):
                return "Host-only Android update changed guest content: \(reason)."
            case .inventoryMismatch(let reason):
                return "Host-only Android update inventory mismatch: \(reason)."
            case .invalidMarker(let reason):
                return "Host-only Android update has an invalid ANGLE/Metal marker: \(reason)."
            case .invalidDelta(let reason):
                return "Host-only Android update has invalid host delta provenance: \(reason)."
            case .invalidProvenance(let reason):
                return "Host-only Android update has invalid host provenance: \(reason)."
            case .unreadable(let path):
                return "Host-only Android update provenance could not be read: \(path)."
            }
        }
    }

    private static let deltaSchema = "meomeoplayer.angle-metal-host-delta-provenance.v1"
    private static let hostDeltaSchema = "meomeoplayer.managed-android-host-delta-reference.v1"
    private static let markerSchema = "meomeoplayer.angle-metal-loader.v1"
    private static let markerBackend = "angle-metal"
    private static let backendPath = "emulator/lib64/libgfxstream_backend.dylib"
    private static let markerPath = "emulator/lib64/meomeo-angle-metal.json"
    private static let deltaPath = "provenance/host/angle-metal-delta-provenance.json"
    private static let nativeShutdownProofPath = "provenance/host/native-shutdown-regression.json"
    private static let nativeShutdownProofSchema = "meomeoplayer.native-shutdown-regression.v1"
    private static let nativeQEMUPath = "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"
    private static let asyncDeltaSchema = "meomeoplayer.async-native-capture-host-delta-provenance.v1"
    private static let asyncHostReferenceSchema = "meomeoplayer.managed-android-host-async-reference.v1"
    private static let asyncDeltaPath = "provenance/host/async-native-capture-delta-provenance.json"
    private static let asyncSourceSchema = "meomeoplayer.android-engine.async-native-capture.v3"
    private static let asyncCandidateFreezeSchema = "meomeoplayer.async-native-capture.candidate-source-freeze.v2"
    private static let asyncCandidateSourcePaths: Set<String> = [
        "host/common/include/gfxstream/host/readback_worker.h",
        "host/frame_buffer.cpp",
        "host/frame_buffer.h",
        "host/gl/color_buffer_gl.cpp",
        "host/gl/color_buffer_gl.h",
        "host/gl/readback_worker_gl.cpp",
        "host/gl/readback_worker_gl.h",
        "host/renderer_impl.cpp",
    ]
    private static let asyncPatchSuffix = "/NativeRuntime/AndroidEngine/patches/new0010-async-native-capture.patch"
    private static let iosurfaceDeltaSchema = "meomeoplayer.iosurface-transport-host-delta-provenance.v1"
    private static let iosurfaceHostReferenceSchema = "meomeoplayer.managed-android-host-iosurface-reference.v1"
    private static let iosurfaceDeltaPath = "provenance/host/iosurface-transport-delta-provenance.json"
    private static let iosurfaceSourceSchemas: Set<String> = [
        "meomeoplayer.android-engine.iosurface-transport.v1",
        "meomeoplayer.android-engine.iosurface-transport.v2",
        "meomeoplayer.android-engine.iosurface-transport.composed.v1",
        "meomeoplayer.android-engine.iosurface-native-capture.v1",
        "meomeoplayer.android-engine.iosurface-native-capture.v2",
    ]
    private static let iosurfaceBuildSchemas: Set<String> = [
        "meomeoplayer.async-native-capture-build-receipt.v1",
        "meomeoplayer.iosurface-transport-build-receipt.v1",
        "meomeoplayer.android-engine.iosurface-transport-build-receipt.v2",
        "meomeoplayer.android-engine.iosurface-transport-build-receipt.composed.v1",
    ]
    private static let iosurfaceFreezeSchemas: Set<String> = [
        "meomeoplayer.async-native-capture.candidate-source-freeze.v2",
        "meomeoplayer.iosurface-transport.candidate-source-freeze.v1",
        "meomeoplayer.android-engine.iosurface-transport-source-freeze.v2",
        "meomeoplayer.android-engine.iosurface-transport-source-freeze.composed.v1",
    ]
    private static let iosurfaceBaseManifestSHA256 = "c7b03d63df9cb53e2cb1497501af54695ea0c471d767187231128c83eb8a57c7"
    private static let iosurfaceBaseBackendSHA256 = "d3250a37766f0459f8b5c5cce1162c738325672970b58ca6c416bdc8e29b6c8c"
    private static let iosurfaceBaseAngleDeltaSHA256 = "fd67e426e62bb95e6ebb751106f34850099cd022f7674c5db38df79b6f2c3e53"
    private static let iosurfaceBaseAsyncDeltaSHA256 = "43570c709894ec10339b39044169e585a1683276903c65bb27a205ed558aa804"
    private static let iosurfaceBaseAngleMarkerSHA256 = "5f159deb47476952d97327c3582b49152771d696a679634d4208e6008bad8fae"
    private static let iosurfaceBaseReleaseID = "meomeo-android-async-capture-v6-20261020"
    private static let imageRelativePath = "system-images/android-36/meomeo/arm64-v8a"
    private static let requiredPatchNames: Set<String> = [
        "new0004-explicit-angle-libraries.patch",
        "new0005-egl-on-egl-es-profile.patch",
    ]
    // GPU0042 is an incremental host-only successor of the accepted GPU0041
    // package.  It deliberately carries the historical IOSurface delta from
    // that package unchanged, so this family must be dispatched before the
    // older "new IOSurface delta" family below.
    private static let gpu0041BaseReleaseID = "gpu0041-host045-android16-home0919-sdk361-adcdda1b-composed-20261025"
    private static let gpu0041DeltaPath = "provenance/host/new0041-gpu-model-candidate-delta.json"
    private static let gpu0041ReceiptPath = "provenance/host/new0041-gpu-model-candidate-receipt.json"
    private static let gpu0042DeltaPath = "provenance/host/new0042-gpu-model-candidate-delta.json"
    private static let gpu0042ReceiptPath = "provenance/host/new0042-gpu-model-candidate-receipt.json"
    private static let gpu0042LayerKey = "derived_gpu_model_0042_layer"
    private static let gpu0042DeltaSchema = "meomeoplayer.android-engine.gpu0042-candidate-system-delta.v1"
    private static let gpu0042ReceiptSchema = "meomeoplayer.android-engine.gpu0042-candidate-build.v1"
    private static let gpu0042LayerSchema = "meomeoplayer.managed-android-host-gpu0042-candidate-reference.v1"
    private static let gpu0042MarkerPath = "emulator/lib64/meomeo-gpu-model.json"
    private static let gpu0042MarkerSchema = "meomeoplayer.gpu-model.v1"
    private static let gpu0042MarkerBackend = "gfxstream"
    private static let gpu0042MarkerLibraryPath = "lib64/libgfxstream_backend.dylib"
    private static let gpu0042MarkerOverrides: Set<String> = ["GL_RENDERER", "GL_VENDOR"]
    private static let gpu0042MarkerLayerKeys: Set<String> = [
        "base_gpu_model_marker_path",
        "base_gpu_model_marker_sha256",
        "derived_gpu_model_marker_path",
        "derived_gpu_model_marker_sha256",
        "derived_gpu_model_marker_library_sha256",
    ]
    private static let gpu0042ReceiptMemberCount = 23
    private static let gpu0042AffectedMemberCount = 14
    private static let gpu0042ReusedMemberCount = 9
    private static let gpu0042PostimageCount = 10
    private static let gpu0042SourceCommit = "04d0287b04f72d908c621a919fa2ea5c563b1a66"

    // GPU0043 is a typed, package-scoped identity successor of GPU0042.  It
    // refreshes the active gfxstream model marker and adds a separate scope
    // marker so the native selector can be constrained to the reviewed
    // Android package list.  The dynamic member/depfile proof lives in the
    // external build receipt; this gate deliberately validates the receipt's
    // partition rather than inheriting GPU0042's historical 23/14/9 counts.
    private static let gpu0043DeltaPath = "provenance/host/new0043-gpu-model-candidate-delta.json"
    private static let gpu0043ReceiptPath = "provenance/host/new0043-gpu-model-candidate-receipt.json"
    private static let gpu0043LayerKey = "derived_gpu_model_0043_layer"
    private static let gpu0043DeltaSchema = "meomeoplayer.android-engine.gpu0043-candidate-system-delta.v1"
    private static let gpu0043ReceiptSchema = "meomeoplayer.android-engine.gpu0043-candidate-build.v1"
    private static let gpu0043LayerSchema = "meomeoplayer.managed-android-host-gpu0043-candidate-reference.v1"
    private static let gpu0043MarkerPath = "emulator/lib64/meomeo-gpu-model.json"
    private static let gpu0043ScopeMarkerPath = "emulator/lib64/meomeo-gpu-model-scope.json"
    private static let gpu0043MarkerSchema = "meomeoplayer.gpu-model.v1"
    private static let gpu0043ScopeMarkerSchema = "meomeoplayer.gpu-model-scope.v1"
    private static let gpu0043MarkerBackend = "gfxstream"
    private static let gpu0043MarkerLibraryPath = "lib64/libgfxstream_backend.dylib"
    private static let gpu0043MarkerOverrides: Set<String> = ["GL_RENDERER", "GL_VENDOR"]
    private static let gpu0043Scope = "android-package-list"
    private static let gpu0043TargetPackagesEnvironment = "MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES"
    private static let gpu0043IdentityScopeEnvironment = "MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE"
    private static let gpu0043RendererEnvironment = "MEOMEOPLAYER_GUEST_GPU_RENDERER"
    private static let gpu0043VendorEnvironment = "MEOMEOPLAYER_GUEST_GPU_VENDOR"
    private static let gpu0043MaxTargetPackages = 32
    private static let gpu0043MaxTargetPackageListBytes = 4096
    private static let gpu0043SourceCommit = "04d0287b04f72d908c621a919fa2ea5c563b1a66"

    // GPU0045 is a host-only successor of the composed Host073 package.  It
    // deliberately does not create a new model marker or native-transport
    // capability: the existing GPU0043 marker/scope pair is preserved and
    // the cached gfxstream backend is verified through a new receipt/delta.
    // Keeping this family separate from GPU0043 is essential because the
    // current installed base already contains the GPU0043 lineage.
    private static let gpu0045DeltaPath = "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json"
    private static let gpu0045ReceiptPath = "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json"
    private static let gpu0045LayerKey = "derived_gpu_model_0045_layer"
    private static let gpu0045DeltaSchema = "meomeoplayer.android-engine.gpu0045-candidate-system-delta.v1"
    private static let gpu0045ReceiptSchema = "meomeoplayer.android-engine.gpu0045-candidate-build.v1"
    private static let gpu0045LayerSchema = "meomeoplayer.managed-android-host-gpu0045-candidate-reference.v1"
    private static let gpu0045GPU0043LayerKey = "derived_gpu_model_0043_layer"
    private static let gpu0045MarkerPath = "emulator/lib64/meomeo-gpu-model.json"
    private static let gpu0045ScopeMarkerPath = "emulator/lib64/meomeo-gpu-model-scope.json"

    // GPU0046 is a host-only successor of the accepted GPU0045 candidate. It
    // carries a new backend receipt/delta while preserving the GPU0045
    // receipt, delta, guest inventory, input contract, and marker fields
    // except for the backend binding hash.
    private static let gpu0046DeltaPath = "provenance/host/new0046-empty-invalidation-candidate-delta.json"
    private static let gpu0046ReceiptPath = "provenance/host/new0046-empty-invalidation-candidate-receipt.json"
    private static let gpu0046LayerKey = "derived_gpu_model_0046_layer"
    private static let gpu0046DeltaSchema = "meomeoplayer.android-engine.gpu0046-candidate-system-delta.v1"
    private static let gpu0046ReceiptSchema = "meomeoplayer.android-engine.gpu0046-candidate-build.v1"
    private static let gpu0046LayerSchema = "meomeoplayer.managed-android-host-gpu0046-candidate-reference.v1"
    private static let gpu0046GPU0045LayerKey = "derived_gpu_model_0045_layer"
    private static let gpu0046MarkerPath = "emulator/lib64/meomeo-gpu-model.json"
    private static let gpu0046ScopeMarkerPath = "emulator/lib64/meomeo-gpu-model-scope.json"

    private enum IOSurfaceModernBuildMode: Equatable {
        case incrementalV2
        case composed
    }

    /// Review whether `candidate` is the reviewed host-only ANGLE/Metal
    /// migration for the package that created `existing` userdata.
    ///
    /// Both `base` and `candidate` must have already been loaded with
    /// `ManagedAndroidSystem.load`.  That loader performs the complete normal
    /// package inventory, provenance, executable, and source-image checks;
    /// this method adds the migration-specific checks on top of that normal
    /// validation.  It does not mutate either package or any userdata.
    public static func review(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem
    ) throws -> Review {
        let baseIdentity = base.runtimeDistributionIdentity
        let candidateIdentity = candidate.runtimeDistributionIdentity

        try requireIdentity(existing, matches: baseIdentity, label: "existing userdata")
        try requireEqual(base.releaseID, candidate.releaseID, field: "release_id", differing: true)
        try requireEqual(baseIdentity.engineSHA256, candidateIdentity.engineSHA256, field: "engine_sha256")
        try requireEqual(baseIdentity.adbSHA256, candidateIdentity.adbSHA256, field: "adb_sha256")
        try requireEqual(baseIdentity.imageSHA256, candidateIdentity.imageSHA256, field: "image_sha256")
        try requireEqual(base.image.package, candidate.image.package, field: "image_package")
        try requireEqual(base.image.apiLevel, candidate.image.apiLevel, field: "image_api_level")
        try requireEqual(base.image.abi, candidate.image.abi, field: "image_abi")
        try requireEqual(base.image.variant, candidate.image.variant, field: "image_variant")

        let baseImageRelative = relativePath(base.image.directory, from: base.root)
        let candidateImageRelative = relativePath(candidate.image.directory, from: candidate.root)
        guard baseImageRelative == imageRelativePath, candidateImageRelative == imageRelativePath else {
            throw Error.packageLayoutMismatch("the managed image directory is not the fixed MeoMeo Android image path")
        }

        guard base.manifest.guestSourceProvenance == candidate.manifest.guestSourceProvenance else {
            throw Error.guestChanged("guest source provenance record differs")
        }
        guard base.manifest.packageID == candidate.manifest.packageID,
              base.manifest.product == candidate.manifest.product,
              base.manifest.productID == candidate.manifest.productID,
              base.manifest.variant == candidate.manifest.variant,
              base.manifest.abi == candidate.manifest.abi,
              base.manifest.apiLevel == candidate.manifest.apiLevel else {
            throw Error.guestChanged("managed Android product metadata differs")
        }

        let baseEntries = Dictionary(uniqueKeysWithValues: base.manifest.files.map { ($0.path, $0) })
        let candidateEntries = Dictionary(uniqueKeysWithValues: candidate.manifest.files.map { ($0.path, $0) })

        // GPU0046 is layered on the accepted GPU0045 host candidate. Detect
        // its new receipt/delta before GPU0045 so a partial package cannot
        // fall through to the older update family.
        let gpu0046Markers = [gpu0046DeltaPath, gpu0046ReceiptPath]
        let baseHasGPU0046Marker = gpu0046Markers.contains { baseEntries[$0] != nil }
        let candidateHasGPU0046Marker = gpu0046Markers.contains { candidateEntries[$0] != nil }
        if baseHasGPU0046Marker || candidateHasGPU0046Marker {
            guard candidateHasGPU0046Marker, !baseHasGPU0046Marker else {
                throw Error.invalidProvenance(
                    "GPU0046 provenance must be present only in the candidate package"
                )
            }
            return try reviewGPU0046Update(
                existing: existing,
                base: base,
                candidate: candidate,
                baseEntries: baseEntries,
                candidateEntries: candidateEntries
            )
        }

        // GPU0045 is a host-only successor of the currently composed Host073
        // package. Dispatch it before GPU0043: Host073 already contains the
        // GPU0043 receipt/delta/scope marker and must not be mistaken for a
        // fresh GPU0043 donor. Any partial GPU0045 marker is rejected rather
        // than falling through to an older, weaker update family.
        let gpu0045Markers = [gpu0045DeltaPath, gpu0045ReceiptPath]
        let baseHasGPU0045Marker = gpu0045Markers.contains { baseEntries[$0] != nil }
        let candidateHasGPU0045Marker = gpu0045Markers.contains { candidateEntries[$0] != nil }
        if baseHasGPU0045Marker || candidateHasGPU0045Marker {
            guard candidateHasGPU0045Marker, !baseHasGPU0045Marker else {
                throw Error.invalidProvenance(
                    "GPU0045 provenance must be present only in the candidate package"
                )
            }
            return try reviewGPU0045Update(
                existing: existing,
                base: base,
                candidate: candidate,
                baseEntries: baseEntries,
                candidateEntries: candidateEntries
            )
        }

        // GPU0043 is layered on the accepted GPU0042 candidate.  Detect all
        // of its new lineage markers before the older GPU0042 dispatch so a
        // partial package cannot fall through to the weaker legacy contract.
        let gpu0043Markers = [gpu0043DeltaPath, gpu0043ReceiptPath, gpu0043ScopeMarkerPath]
        let baseHasGPU0043Marker = gpu0043Markers.contains { baseEntries[$0] != nil }
        let candidateHasGPU0043Marker = gpu0043Markers.contains { candidateEntries[$0] != nil }
        if baseHasGPU0043Marker || candidateHasGPU0043Marker {
            guard candidateHasGPU0043Marker, !baseHasGPU0043Marker else {
                throw Error.invalidProvenance(
                    "GPU0043 provenance must be present only in the candidate package"
                )
            }
            return try reviewGPU0043Update(
                existing: existing,
                base: base,
                candidate: candidate,
                baseEntries: baseEntries,
                candidateEntries: candidateEntries
            )
        }

        // GPU0042 is a reviewed incremental host candidate layered on the
        // accepted GPU0041 package.  The candidate intentionally retains the
        // historical IOSurface provenance, so dispatch this family before the
        // older IOSurface branch.  Detect every GPU0042 marker here so a
        // partial or forged candidate cannot fall through to another update
        // family and be accepted under a weaker contract.
        let gpu0042Markers = [gpu0042DeltaPath, gpu0042ReceiptPath]
        let baseHasGPU0042Marker = gpu0042Markers.contains { baseEntries[$0] != nil }
        let candidateHasGPU0042Marker = gpu0042Markers.contains { candidateEntries[$0] != nil }
        if baseHasGPU0042Marker || candidateHasGPU0042Marker {
            guard candidateHasGPU0042Marker, !baseHasGPU0042Marker else {
                throw Error.invalidProvenance(
                    "GPU0042 provenance must be present only in the candidate package"
                )
            }
            return try reviewGPU0042Update(
                existing: existing,
                base: base,
                candidate: candidate,
                baseEntries: baseEntries,
                candidateEntries: candidateEntries
            )
        }

        // IOSurface is a successor host layer over the canonical async v6
        // package.  Dispatch it before the older async family so a candidate
        // carrying both the preserved v6 delta and the new IOSurface delta
        // cannot be misclassified as a fresh async update.  Upgrading an
        // already-IOSurface package is intentionally outside this bounded
        // family; it must go through a new reviewed delta.
        let baseHasIOSurfaceDelta = baseEntries[iosurfaceDeltaPath] != nil
        let candidateHasIOSurfaceDelta = candidateEntries[iosurfaceDeltaPath] != nil
        if baseHasIOSurfaceDelta || candidateHasIOSurfaceDelta {
            guard candidateHasIOSurfaceDelta, !baseHasIOSurfaceDelta else {
                throw Error.invalidProvenance(
                    "\(iosurfaceDeltaPath) must be present only in the candidate package"
                )
            }
            return try reviewIOSurfaceTransportUpdate(
                existing: existing,
                base: base,
                candidate: candidate,
                baseEntries: baseEntries,
                candidateEntries: candidateEntries
            )
        }

        // Async native capture is an additive host layer over the already
        // reviewed ANGLE/Metal package (which may itself retain the native
        // QEMU shutdown proof). Dispatch before the native-QEMU family so a
        // candidate that preserves that proof is not mistaken for a QEMU-only
        // update. A delta may be introduced exactly once; upgrading an
        // already-async package is intentionally outside this bounded path.
        let baseHasAsyncDelta = baseEntries[asyncDeltaPath] != nil
        let candidateHasAsyncDelta = candidateEntries[asyncDeltaPath] != nil
        if baseHasAsyncDelta || candidateHasAsyncDelta {
            guard candidateHasAsyncDelta, !baseHasAsyncDelta else {
                throw Error.invalidProvenance(
                    "\(asyncDeltaPath) must be present only in the candidate package"
                )
            }
            return try reviewAsyncCaptureUpdate(
                existing: existing,
                base: base,
                candidate: candidate,
                baseEntries: baseEntries,
                candidateEntries: candidateEntries
            )
        }

        // A native QEMU regression repair is a separate, deliberately narrow
        // update family.  Dispatch on the candidate's explicit proof before
        // the ANGLE derived-layer guard below.  If either side advertises the
        // proof path, require it to be present only in the candidate; this
        // prevents a malformed native package from falling through into the
        // older ANGLE migration rules.
        let baseHasNativeProof = baseEntries[nativeShutdownProofPath] != nil
        let candidateHasNativeProof = candidateEntries[nativeShutdownProofPath] != nil
        if baseHasNativeProof || candidateHasNativeProof {
            guard candidateHasNativeProof, !baseHasNativeProof else {
                throw Error.invalidProvenance(
                    "\(nativeShutdownProofPath) must be present only in the candidate package"
                )
            }
            return try reviewNativeShutdownUpdate(
                existing: existing,
                base: base,
                candidate: candidate,
                baseEntries: baseEntries,
                candidateEntries: candidateEntries
            )
        }

        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }
        let baseHost = try object(at: base.root.appendingPathComponent(baseHostPath, isDirectory: false))
        let candidateHost = try object(at: candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false))
        guard baseHost["derived_host_layer"] == nil else {
            throw Error.invalidProvenance("the base package is already a derived host layer")
        }
        try requireHostBaseFieldsPreserved(base: baseHost, candidate: candidateHost)

        let hostLayer = try dictionary(candidateHost["derived_host_layer"], name: "derived_host_layer")
        try requireString(hostLayer, key: "schema", equals: hostDeltaSchema, name: "derived_host_layer.schema")
        try requireString(hostLayer, key: "release_id", equals: candidate.releaseID, name: "derived_host_layer.release_id")
        try requireString(hostLayer, key: "base_release_id", equals: base.releaseID, name: "derived_host_layer.base_release_id")
        try requireString(hostLayer, key: "base_manifest_sha256", equals: base.manifestSHA256, name: "derived_host_layer.base_manifest_sha256")
        try requireString(hostLayer, key: "base_backend_path", equals: backendPath, name: "derived_host_layer.base_backend_path")
        try requireString(hostLayer, key: "derived_backend_path", equals: backendPath, name: "derived_host_layer.derived_backend_path")
        try requireString(hostLayer, key: "delta_provenance_path", equals: deltaPath, name: "derived_host_layer.delta_provenance_path")
        try requireString(hostLayer, key: "angle_metal_marker_path", equals: markerPath, name: "derived_host_layer.angle_metal_marker_path")
        try requireBool(hostLayer, key: "base_archive_preserved", equals: true, name: "derived_host_layer.base_archive_preserved")
        try requireBool(hostLayer, key: "base_receipts_preserved", equals: true, name: "derived_host_layer.base_receipts_preserved")

        try requireCurrentFileMatches(
            candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false),
            entry: candidateEntries[candidateHostPath],
            name: candidateHostPath
        )

        let deltaURL = candidate.root.appendingPathComponent(deltaPath, isDirectory: false)
        let delta = try object(at: deltaURL)
        try requireCurrentFileMatches(deltaURL, entry: candidateEntries[deltaPath], name: deltaPath)
        try validateDelta(
            delta,
            base: base,
            candidate: candidate,
            existing: existing,
            baseHostPath: baseHostPath,
            candidateHostPath: candidateHostPath,
            baseHost: baseHost,
            candidateHost: candidateHost
        )

        let markerURL = candidate.root.appendingPathComponent(markerPath, isDirectory: false)
        let marker = try object(at: markerURL)
        try requireCurrentFileMatches(markerURL, entry: candidateEntries[markerPath], name: markerPath)
        try requireString(marker, key: "schema", equals: markerSchema, name: "marker.schema", marker: true)
        try requireString(marker, key: "backend", equals: markerBackend, name: "marker.backend", marker: true)

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter { baseEntries[$0] != candidateEntries[$0] }
        let expectedChanged: Set<String> = [backendPath, markerPath, deltaPath, baseHostPath]
        guard Set(changed) == expectedChanged else {
            throw Error.inventoryMismatch("only the reviewed backend, marker, delta, and host provenance paths may differ; got \(changed.sorted())")
        }
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(stringValue(hostLayer["derived_backend_sha256"])) == .orderedSame else {
            throw Error.inventoryMismatch("candidate backend inventory does not match derived_host_layer")
        }
        guard baseEntries[backendPath]?.sha256.caseInsensitiveCompare(stringValue(hostLayer["base_backend_sha256"])) == .orderedSame else {
            throw Error.inventoryMismatch("base backend inventory does not match derived_host_layer")
        }

        return Review(
            from: existing,
            to: candidateIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    /// Review the async native-capture layer.  This family changes only the
    /// gfxstream backend and its host provenance, while retaining the ANGLE
    /// marker/delta and any native-QEMU proof already present in the base
    /// package.  The package is therefore safe to migrate only through the
    /// same archive-before-migration path as the other host-only updates.
    ///
    /// The provenance gates below check structural and static build evidence
    /// only.  Runtime pixel, throughput, or fallback claims remain runtime
    /// validation concerns and are deliberately not inferred from metadata.
    private static func reviewAsyncCaptureUpdate(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> Review {
        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }

        guard baseEntries[asyncDeltaPath] == nil,
              let asyncDeltaEntry = candidateEntries[asyncDeltaPath],
              asyncDeltaEntry.kind == .regular else {
            throw Error.invalidProvenance(
                "\(asyncDeltaPath) must be a new regular file in the candidate package"
            )
        }

        let baseHostURL = base.root.appendingPathComponent(baseHostPath, isDirectory: false)
        let candidateHostURL = candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false)
        let baseHost = try object(at: baseHostURL)
        let candidateHost = try object(at: candidateHostURL)

        guard baseHost["derived_async_capture_layer"] == nil else {
            throw Error.invalidProvenance("the base package already contains an async capture layer")
        }
        let baseAngleLayer = try provenanceDictionary(
            baseHost["derived_host_layer"],
            name: "host.derived_host_layer"
        )
        let candidateAngleLayer = try provenanceDictionary(
            candidateHost["derived_host_layer"],
            name: "host.derived_host_layer"
        )
        try validatePreservedAngleLayer(baseAngleLayer, base: base, baseEntries: baseEntries)
        try requireJSONEqual(
            baseAngleLayer,
            candidateAngleLayer,
            name: "host.derived_host_layer"
        )
        try requireHostFieldsPreserved(
            base: baseHost,
            candidate: candidateHost,
            excluding: ["derived_async_capture_layer"]
        )

        let asyncLayer = try provenanceDictionary(
            candidateHost["derived_async_capture_layer"],
            name: "host.derived_async_capture_layer"
        )
        try validateAsyncHostLayer(
            asyncLayer,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )

        try requireCurrentFileMatches(
            candidateHostURL,
            entry: candidateEntries[candidateHostPath],
            name: candidateHostPath
        )

        let asyncDeltaURL = candidate.root.appendingPathComponent(asyncDeltaPath, isDirectory: false)
        let asyncDelta = try object(at: asyncDeltaURL)
        try requireCurrentFileMatches(asyncDeltaURL, entry: asyncDeltaEntry, name: asyncDeltaPath)
        try validateAsyncDelta(
            asyncDelta,
            base: base,
            candidate: candidate,
            existing: existing,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseHost: baseHost,
            candidateHost: candidateHost,
            baseHostPath: baseHostPath,
            candidateHostPath: candidateHostPath
        )

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter {
            baseEntries[$0] != candidateEntries[$0]
        }
        let expectedChanged: Set<String> = [backendPath, asyncDeltaPath, baseHostPath]
        guard Set(changed) == expectedChanged else {
            throw Error.inventoryMismatch(
                "only the reviewed async backend, delta, and host provenance paths may differ; got \(changed.sorted())"
            )
        }
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(asyncLayer["derived_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch("candidate backend inventory does not match derived_async_capture_layer")
        }
        guard baseEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(asyncLayer["base_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch("base backend inventory does not match derived_async_capture_layer")
        }

        return Review(
            from: existing,
            to: candidate.runtimeDistributionIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    private static func reviewGPU0045Update(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> Review {
        guard candidate.releaseID.hasPrefix("gpu0045-") else {
            throw Error.invalidProvenance(
                "gpu0045 candidate release_id must use the reviewed gpu0045- prefix"
            )
        }

        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }

        let baseHostURL = base.root.appendingPathComponent(baseHostPath, isDirectory: false)
        let candidateHostURL = candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false)
        let baseHost = try object(at: baseHostURL)
        let candidateHost = try object(at: candidateHostURL)
        guard baseHost[gpu0045LayerKey] == nil else {
            throw Error.invalidProvenance("the base package already contains a GPU0045 host layer")
        }
        try requireHostFieldsPreserved(
            base: baseHost,
            candidate: candidateHost,
            excluding: [gpu0045LayerKey]
        )

        // The existing GPU0043 marker/scope pair is the parent identity
        // boundary. GPU0045 may rebind only library.sha256 to the replacement
        // backend; every other marker field remains identical to the base.
        let baseBackendSHA = try inventoryHash(baseEntries, path: backendPath)
        try validateGPU0043ModelMarker(
            root: base.root,
            entries: baseEntries,
            expectedBackendSHA256: baseBackendSHA,
            name: "gpu0045.base_gpu0043_marker"
        )
        try validateGPU0043ScopeMarker(
            root: base.root,
            entries: baseEntries,
            expectedBackendSHA256: baseBackendSHA,
            name: "gpu0045.base_gpu0043_scope_marker"
        )
        let candidateBackendSHA = try inventoryHash(candidateEntries, path: backendPath)
        try validateGPU0043ModelMarker(
            root: candidate.root,
            entries: candidateEntries,
            expectedBackendSHA256: candidateBackendSHA,
            name: "gpu0045.candidate_gpu0043_marker"
        )
        try requireGPU0043MarkerFieldsPreservedExceptLibrarySHA(
            baseRoot: base.root,
            candidateRoot: candidate.root,
            path: gpu0043MarkerPath,
            name: "gpu0045.candidate_gpu0043_marker"
        )
        try validateGPU0043ScopeMarker(
            root: candidate.root,
            entries: candidateEntries,
            expectedBackendSHA256: candidateBackendSHA,
            name: "gpu0045.candidate_gpu0043_scope_marker"
        )
        try requireGPU0043MarkerFieldsPreservedExceptLibrarySHA(
            baseRoot: base.root,
            candidateRoot: candidate.root,
            path: gpu0043ScopeMarkerPath,
            name: "gpu0045.candidate_gpu0043_scope_marker"
        )

        let baseGPU0043Layer = try provenanceDictionary(
            baseHost[gpu0045GPU0043LayerKey],
            name: "host.(gpu0045GPU0043LayerKey)"
        )
        try requireString(
            baseGPU0043Layer,
            key: "schema",
            equals: gpu0043LayerSchema,
            name: "host.(gpu0045GPU0043LayerKey).schema",
            provenance: true
        )
        try requireString(
            baseGPU0043Layer,
            key: "derived_backend_sha256",
            equals: baseBackendSHA,
            name: "host.(gpu0045GPU0043LayerKey).derived_backend_sha256",
            provenance: true
        )

        let layer = try provenanceDictionary(
            candidateHost[gpu0045LayerKey],
            name: "host.(gpu0045LayerKey)"
        )
        try validateGPU0045HostLayer(
            layer,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseGPU0043Layer: baseGPU0043Layer
        )
        try requireCurrentFileMatches(
            candidateHostURL,
            entry: candidateEntries[candidateHostPath],
            name: candidateHostPath
        )

        guard let receiptEntry = candidateEntries[gpu0045ReceiptPath],
              receiptEntry.kind == .regular,
              baseEntries[gpu0045ReceiptPath] == nil else {
            throw Error.invalidProvenance(
                "(gpu0045ReceiptPath) must be a new regular file in the candidate package"
            )
        }
        guard let deltaEntry = candidateEntries[gpu0045DeltaPath],
              deltaEntry.kind == .regular,
              baseEntries[gpu0045DeltaPath] == nil else {
            throw Error.invalidProvenance(
                "(gpu0045DeltaPath) must be a new regular file in the candidate package"
            )
        }

        let receiptURL = candidate.root.appendingPathComponent(gpu0045ReceiptPath, isDirectory: false)
        let receipt = try object(at: receiptURL)
        try requireCurrentFileMatches(receiptURL, entry: receiptEntry, name: gpu0045ReceiptPath)
        let receiptFingerprint = try validateGPU0045Receipt(
            receipt,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )

        let deltaURL = candidate.root.appendingPathComponent(gpu0045DeltaPath, isDirectory: false)
        let delta = try object(at: deltaURL)
        try requireCurrentFileMatches(deltaURL, entry: deltaEntry, name: gpu0045DeltaPath)
        try validateGPU0045Delta(
            delta,
            base: base,
            candidate: candidate,
            existing: existing,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseHostPath: baseHostPath,
            baseGPU0043Layer: baseGPU0043Layer,
            receiptFingerprint: receiptFingerprint
        )

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter {
            baseEntries[$0] != candidateEntries[$0]
        }
        let expectedChanged: Set<String> = [
            backendPath,
            gpu0043MarkerPath,
            gpu0043ScopeMarkerPath,
            baseHostPath,
            gpu0045ReceiptPath,
            gpu0045DeltaPath,
        ]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.inventoryMismatch(
                "only the reviewed GPU0045 host paths may differ; got \(changed.sorted())"
            )
        }
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(layer["derived_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch(
                "candidate backend inventory does not match derived_gpu_model_0045_layer"
            )
        }

        return Review(
            from: existing,
            to: candidate.runtimeDistributionIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    private static func validateGPU0045HostLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseGPU0043Layer: [String: Any]
    ) throws {
        try requireString(layer, key: "schema", equals: gpu0045LayerSchema, name: "host.(gpu0045LayerKey).schema", provenance: true)
        try requireString(layer, key: "release_id", equals: candidate.releaseID, name: "host.(gpu0045LayerKey).release_id", provenance: true)
        try requireString(layer, key: "base_release_id", equals: base.releaseID, name: "host.(gpu0045LayerKey).base_release_id", provenance: true)
        try requireString(layer, key: "base_manifest_sha256", equals: base.manifestSHA256, name: "host.(gpu0045LayerKey).base_manifest_sha256", provenance: true)
        try requireString(layer, key: "base_host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "host.(gpu0045LayerKey).base_host_provenance_sha256", provenance: true)
        try requireString(layer, key: "base_backend_path", equals: backendPath, name: "host.(gpu0045LayerKey).base_backend_path", provenance: true)
        try requireString(layer, key: "derived_backend_path", equals: backendPath, name: "host.(gpu0045LayerKey).derived_backend_path", provenance: true)
        try requireString(layer, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.(gpu0045LayerKey).base_backend_sha256", provenance: true)
        try requireString(layer, key: "derived_backend_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "host.(gpu0045LayerKey).derived_backend_sha256", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_marker_path", equals: gpu0045MarkerPath, name: "host.(gpu0045LayerKey).preserved_gpu_model_marker_path", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_marker_sha256", equals: try inventoryHash(baseEntries, path: gpu0045MarkerPath), name: "host.(gpu0045LayerKey).preserved_gpu_model_marker_sha256", provenance: true)
        try requireString(layer, key: "candidate_gpu_model_marker_sha256", equals: try inventoryHash(candidateEntries, path: gpu0045MarkerPath), name: "host.(gpu0045LayerKey).candidate_gpu_model_marker_sha256", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_scope_path", equals: gpu0045ScopeMarkerPath, name: "host.(gpu0045LayerKey).preserved_gpu_model_scope_path", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_scope_sha256", equals: try inventoryHash(baseEntries, path: gpu0045ScopeMarkerPath), name: "host.(gpu0045LayerKey).preserved_gpu_model_scope_sha256", provenance: true)
        try requireString(layer, key: "candidate_gpu_model_scope_sha256", equals: try inventoryHash(candidateEntries, path: gpu0045ScopeMarkerPath), name: "host.(gpu0045LayerKey).candidate_gpu_model_scope_sha256", provenance: true)
        try requireString(layer, key: "candidate_receipt_path", equals: gpu0045ReceiptPath, name: "host.(gpu0045LayerKey).candidate_receipt_path", provenance: true)
        try requireString(layer, key: "delta_provenance_path", equals: gpu0045DeltaPath, name: "host.(gpu0045LayerKey).delta_provenance_path", provenance: true)
        try requireString(layer, key: "candidate_receipt_sha256", equals: try inventoryHash(candidateEntries, path: gpu0045ReceiptPath), name: "host.(gpu0045LayerKey).candidate_receipt_sha256", provenance: true)
        _ = try requireSHA256(layer, key: "input_fingerprint_sha256", name: "host.(gpu0045LayerKey).input_fingerprint_sha256", provenance: true)

        let lineage = try provenanceDictionary(layer["gpu0043_lineage"], name: "host.(gpu0045LayerKey).gpu0043_lineage")
        try requireString(lineage, key: "layer_key", equals: gpu0045GPU0043LayerKey, name: "host.(gpu0045LayerKey).gpu0043_lineage.layer_key", provenance: true)
        try requireString(lineage, key: "release_id", equals: baseGPU0043Layer["release_id"] as? String ?? "", name: "host.(gpu0045LayerKey).gpu0043_lineage.release_id", provenance: true)
        try requireString(lineage, key: "base_release_id", equals: baseGPU0043Layer["base_release_id"] as? String ?? "", name: "host.(gpu0045LayerKey).gpu0043_lineage.base_release_id", provenance: true)
        try requireString(lineage, key: "derived_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.(gpu0045LayerKey).gpu0043_lineage.derived_backend_sha256", provenance: true)
        try requireString(lineage, key: "receipt_path", equals: baseGPU0043Layer["candidate_receipt_path"] as? String ?? "", name: "host.(gpu0045LayerKey).gpu0043_lineage.receipt_path", provenance: true)
        try requireString(lineage, key: "delta_path", equals: baseGPU0043Layer["delta_provenance_path"] as? String ?? "", name: "host.(gpu0045LayerKey).gpu0043_lineage.delta_path", provenance: true)

        for key in ["host_gpu_required", "guest_preserved", "qa_only"] {
            try requireBoolProvenance(layer, key: key, equals: true, name: "host.(gpu0045LayerKey).(key)")
        }
        for key in ["software_rendering_fallback", "runtime_verified", "installation_performed", "runtime_launch", "production_rollout_accepted"] {
            try requireBoolProvenance(layer, key: key, equals: false, name: "host.(gpu0045LayerKey).(key)")
        }
    }

    private static func validateGPU0045Receipt(
        _ receipt: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> String {
        try requireString(receipt, key: "schema", equals: gpu0045ReceiptSchema, name: "gpu0045_receipt.schema", delta: true)
        try requireString(receipt, key: "candidate", equals: "GPU0045", name: "gpu0045_receipt.candidate", delta: true)
        try requireString(receipt, key: "status", equals: "built_candidate_external_incremental", name: "gpu0045_receipt.status", delta: true)
        try requireString(receipt, key: "scope_status", equals: "candidate_only_not_installed", name: "gpu0045_receipt.scope_status", delta: true)
        let fingerprint = try requireSHA256(receipt, key: "input_fingerprint_sha256", name: "gpu0045_receipt.input_fingerprint_sha256")
        for key in ["installed", "installation_performed", "runtime_launch", "vm_modified", "adb_performed", "gui_performed", "production_rollout_accepted", "software_rendering_fallback"] where receipt[key] != nil {
            try requireBool(receipt, key: key, equals: false, name: "gpu0045_receipt.(key)", delta: true)
        }

        let baseline = try dictionary(receipt["baseline"] ?? receipt["baseline_backend"], name: "gpu0045_receipt.baseline")
        try requireString(baseline, key: "backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0045_receipt.baseline.backend_sha256", delta: true)

        let link = try dictionary(receipt["link"], name: "gpu0045_receipt.link")
        try requireString(link, key: "status", equals: "verified", name: "gpu0045_receipt.link.status", delta: true)
        try requireString(link, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0045_receipt.link.sha256", delta: true)
        try requireNonEmptyString(link, key: "path", name: "gpu0045_receipt.link.path")
        guard let size = link["size_bytes"] as? NSNumber,
              size.int64Value == Int64(candidateEntries[backendPath]?.size ?? 0) else {
            throw Error.inventoryMismatch("gpu0045_receipt.link.size_bytes does not match candidate backend inventory")
        }
        guard try inventoryHash(baseEntries, path: backendPath).caseInsensitiveCompare(try inventoryHash(candidateEntries, path: backendPath)) != .orderedSame else {
            throw Error.invalidDelta("GPU0045 candidate backend must differ from the base backend")
        }

        let build = try dictionary(receipt["build"] ?? receipt["source_inputs"], name: "gpu0045_receipt.build")
        if build["source_project"] == nil {
            try requireNonEmptyString(build, key: "gfxstream_project", name: "gpu0045_receipt.build.gfxstream_project")
        } else {
            try requireNonEmptyString(build, key: "source_project", name: "gpu0045_receipt.build.source_project")
        }
        if build["source_revision"] == nil {
            try requireNonEmptyString(build, key: "source_commit", name: "gpu0045_receipt.build.source_commit")
        } else {
            try requireNonEmptyString(build, key: "source_revision", name: "gpu0045_receipt.build.source_revision")
        }

        let closure = try dictionary(receipt["dependency_closure"], name: "gpu0045_receipt.dependency_closure")
        let affected = try objectStringArray(closure["affected_members"], name: "gpu0045_receipt.dependency_closure.affected_members")
        let reused = closure["reused_members"] == nil ? [] : try objectStringArray(closure["reused_members"], name: "gpu0045_receipt.dependency_closure.reused_members")
        try requireInteger(closure, key: "member_count", equals: affected.count + reused.count, name: "gpu0045_receipt.dependency_closure.member_count")
        guard Set(affected).isDisjoint(with: Set(reused)) else {
            throw Error.invalidDelta("gpu0045 dependency closure member partition overlaps")
        }
        let archive = try dictionary(receipt["archive"], name: "gpu0045_receipt.archive")
        try requireString(archive, key: "status", equals: "verified", name: "gpu0045_receipt.archive.status", delta: true)
        try requireInteger(archive, key: "member_count", equals: affected.count + reused.count, name: "gpu0045_receipt.archive.member_count")
        guard Set(try objectStringArray(archive["members"], name: "gpu0045_receipt.archive.members")) == Set(affected).union(reused) else {
            throw Error.invalidDelta("gpu0045 archive members do not match dependency closure")
        }
        let compileResults = try array(receipt["compile_results"], name: "gpu0045_receipt.compile_results")
        let compileMembers = Set(try compileResults.map { result -> String in
            let member = try nonEmptyString(result["member"], name: "gpu0045_receipt.compile_results.member")
            guard affected.contains(member) || reused.contains(member) else {
                throw Error.invalidDelta("gpu0045 compile result member is outside dependency closure")
            }
            guard let status = result["status"] as? String,
                  status == "compiled" || status == "reused_verified" else {
                throw Error.invalidDelta("gpu0045 compile result status is not bounded: \(member)")
            }
            _ = try requireSHA256(result, key: "object_sha256", name: "gpu0045_receipt.compile_results.\(member).object_sha256")
            _ = try requireSHA256(result, key: "depfile_sha256", name: "gpu0045_receipt.compile_results.\(member).depfile_sha256")
            return member
        })
        guard compileMembers == Set(affected).union(reused) else {
            throw Error.invalidDelta("gpu0045 compile_results do not cover dependency closure")
        }
        let verification = try dictionary(receipt["verification"], name: "gpu0045_receipt.verification")
        let dynamicClosure = (verification["dynamic_dependency_closure"] as? Bool) ?? (verification["dynamic_depfile_closure"] as? Bool)
        guard dynamicClosure == true else {
            throw Error.invalidDelta("gpu0045 verification does not prove dynamic dependency closure")
        }
        try requireBool(verification, key: "software_rendering_fallback", equals: false, name: "gpu0045_receipt.verification.software_rendering_fallback", delta: true)
        if verification["vm_adb_gui_performed"] != nil {
            try requireBool(verification, key: "vm_adb_gui_performed", equals: false, name: "gpu0045_receipt.verification.vm_adb_gui_performed", delta: true)
        }
        _ = base
        _ = candidate
        return fingerprint
    }

    private static func validateGPU0045Delta(
        _ delta: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        existing: AndroidRuntimeDistributionIdentity,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseHostPath: String,
        baseGPU0043Layer: [String: Any],
        receiptFingerprint: String
    ) throws {
        try requireString(delta, key: "schema", equals: gpu0045DeltaSchema, name: "gpu0045_delta.schema", delta: true)
        try requireString(delta, key: "status", equals: "candidate_only_not_installed", name: "gpu0045_delta.status", delta: true)
        try requireString(delta, key: "release_id", equals: candidate.releaseID, name: "gpu0045_delta.release_id", delta: true)
        try requireString(delta, key: "base_release_id", equals: base.releaseID, name: "gpu0045_delta.base_release_id", delta: true)

        let baseSystem = try dictionary(delta["base_system"], name: "gpu0045_delta.base_system")
        try requireNonEmptyString(baseSystem, key: "path", name: "gpu0045_delta.base_system.path")
        try requireString(baseSystem, key: "manifest_sha256", equals: base.manifestSHA256, name: "gpu0045_delta.base_system.manifest_sha256", delta: true)
        try requireString(baseSystem, key: "host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0045_delta.base_system.host_provenance_sha256", delta: true)
        try requireString(baseSystem, key: "backend_path", equals: backendPath, name: "gpu0045_delta.base_system.backend_path", delta: true)
        try requireString(baseSystem, key: "backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0045_delta.base_system.backend_sha256", delta: true)
        try requireString(baseSystem, key: "guest_provenance_path", equals: base.manifest.guestSourceProvenance.path, name: "gpu0045_delta.base_system.guest_provenance_path", delta: true)
        try requireString(baseSystem, key: "guest_provenance_sha256", equals: base.manifest.guestSourceProvenance.sha256, name: "gpu0045_delta.base_system.guest_provenance_sha256", delta: true)

        let backend = try dictionary(delta["candidate_backend"], name: "gpu0045_delta.candidate_backend")
        try requireString(backend, key: "path", equals: backendPath, name: "gpu0045_delta.candidate_backend.path", delta: true)
        try requireString(backend, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0045_delta.candidate_backend.sha256", delta: true)
        guard let bytes = backend["bytes"] as? NSNumber,
              bytes.int64Value == Int64(candidateEntries[backendPath]?.size ?? 0) else {
            throw Error.inventoryMismatch("gpu0045_delta.candidate_backend.bytes does not match candidate backend inventory")
        }

        let candidateHost = try dictionary(delta["candidate_host_provenance"], name: "gpu0045_delta.candidate_host_provenance")
        try requireString(candidateHost, key: "path", equals: baseHostPath, name: "gpu0045_delta.candidate_host_provenance.path", delta: true)
        try requireString(candidateHost, key: "base_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0045_delta.candidate_host_provenance.base_sha256", delta: true)
        try requireString(candidateHost, key: "candidate_sha256", equals: try inventoryHash(candidateEntries, path: baseHostPath), name: "gpu0045_delta.candidate_host_provenance.candidate_sha256", delta: true)

        let preserved = try dictionary(delta["preserved_gpu0043_lineage"], name: "gpu0045_delta.preserved_gpu0043_lineage")
        try requireString(preserved, key: "layer_key", equals: gpu0045GPU0043LayerKey, name: "gpu0045_delta.preserved_gpu0043_lineage.layer_key", delta: true)
        try requireString(preserved, key: "release_id", equals: baseGPU0043Layer["release_id"] as? String ?? "", name: "gpu0045_delta.preserved_gpu0043_lineage.release_id", delta: true)
        try requireString(preserved, key: "base_release_id", equals: baseGPU0043Layer["base_release_id"] as? String ?? "", name: "gpu0045_delta.preserved_gpu0043_lineage.base_release_id", delta: true)
        try requireString(preserved, key: "derived_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0045_delta.preserved_gpu0043_lineage.derived_backend_sha256", delta: true)
        try requireString(preserved, key: "marker_path", equals: gpu0045MarkerPath, name: "gpu0045_delta.preserved_gpu0043_lineage.marker_path", delta: true)
        try requireString(preserved, key: "marker_sha256", equals: try inventoryHash(baseEntries, path: gpu0045MarkerPath), name: "gpu0045_delta.preserved_gpu0043_lineage.marker_sha256", delta: true)
        try requireString(preserved, key: "candidate_marker_sha256", equals: try inventoryHash(candidateEntries, path: gpu0045MarkerPath), name: "gpu0045_delta.preserved_gpu0043_lineage.candidate_marker_sha256", delta: true)
        try requireString(preserved, key: "scope_path", equals: gpu0045ScopeMarkerPath, name: "gpu0045_delta.preserved_gpu0043_lineage.scope_path", delta: true)
        try requireString(preserved, key: "scope_sha256", equals: try inventoryHash(baseEntries, path: gpu0045ScopeMarkerPath), name: "gpu0045_delta.preserved_gpu0043_lineage.scope_sha256", delta: true)
        try requireString(preserved, key: "candidate_scope_sha256", equals: try inventoryHash(candidateEntries, path: gpu0045ScopeMarkerPath), name: "gpu0045_delta.preserved_gpu0043_lineage.candidate_scope_sha256", delta: true)

        let updatedMarkers = try dictionary(delta["updated_gpu0043_marker_bindings"], name: "gpu0045_delta.updated_gpu0043_marker_bindings")
        try validateGPU0045MarkerBindingRecord(
            updatedMarkers,
            key: gpu0045MarkerPath,
            baseHash: try inventoryHash(baseEntries, path: gpu0045MarkerPath),
            candidateHash: try inventoryHash(candidateEntries, path: gpu0045MarkerPath),
            name: "gpu0045_delta.updated_gpu0043_marker_bindings.\(gpu0045MarkerPath)"
        )
        try validateGPU0045MarkerBindingRecord(
            updatedMarkers,
            key: gpu0045ScopeMarkerPath,
            baseHash: try inventoryHash(baseEntries, path: gpu0045ScopeMarkerPath),
            candidateHash: try inventoryHash(candidateEntries, path: gpu0045ScopeMarkerPath),
            name: "gpu0045_delta.updated_gpu0043_marker_bindings.\(gpu0045ScopeMarkerPath)"
        )

        let receipt = try dictionary(delta["candidate_receipt"], name: "gpu0045_delta.candidate_receipt")
        try requireString(receipt, key: "path", equals: gpu0045ReceiptPath, name: "gpu0045_delta.candidate_receipt.path", delta: true)
        try requireString(receipt, key: "schema", equals: gpu0045ReceiptSchema, name: "gpu0045_delta.candidate_receipt.schema", delta: true)
        try requireString(receipt, key: "sha256", equals: try inventoryHash(candidateEntries, path: gpu0045ReceiptPath), name: "gpu0045_delta.candidate_receipt.sha256", delta: true)
        try requireString(receipt, key: "input_fingerprint_sha256", equals: receiptFingerprint, name: "gpu0045_delta.candidate_receipt.input_fingerprint_sha256", delta: true)
        try requireNonEmptyString(receipt, key: "external_receipt_path", name: "gpu0045_delta.candidate_receipt.external_receipt_path")

        let clone = try dictionary(delta["clone"], name: "gpu0045_delta.clone")
        try requireString(clone, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "gpu0045_delta.clone.base_manifest_sha256", delta: true)
        try requireBool(clone, key: "base_guest_unchanged", equals: true, name: "gpu0045_delta.clone.base_guest_unchanged", delta: true)
        try requireBool(clone, key: "canonical_package_mutated", equals: false, name: "gpu0045_delta.clone.canonical_package_mutated", delta: true)
        try requireNonEmptyString(clone, key: "base_package_path", name: "gpu0045_delta.clone.base_package_path")
        try requireNonEmptyString(clone, key: "method", name: "gpu0045_delta.clone.method")

        let policy = try dictionary(delta["policy"], name: "gpu0045_delta.policy")
        for key in ["canonical_system_mutated", "canonical_receipts_mutated", "guest_files_changed", "user_data_changed", "installation_performed", "production_rollout_accepted", "runtime_launched", "vm_started", "adb_used", "gui_used", "software_rendering_fallback"] {
            try requireBool(policy, key: key, equals: false, name: "gpu0045_delta.policy.(key)", delta: true)
        }
        for key in ["base_engine_lineage_preserved", "base_guest_preserved", "host_gpu_required"] {
            try requireBool(policy, key: key, equals: true, name: "gpu0045_delta.policy.(key)", delta: true)
        }

        let qaGate = try dictionary(delta["qa_gate"], name: "gpu0045_delta.qa_gate")
        try requireBool(qaGate, key: "production_rollout", equals: false, name: "gpu0045_delta.qa_gate.production_rollout", delta: true)
        try requireBool(qaGate, key: "native_transport_promotion", equals: false, name: "gpu0045_delta.qa_gate.native_transport_promotion", delta: true)
        try requireBool(qaGate, key: "runtime_verified", equals: false, name: "gpu0045_delta.qa_gate.runtime_verified", delta: true)

        let changed = try stringArray(delta["changed_paths"], name: "gpu0045_delta.changed_paths")
        let expectedChanged: Set<String> = [
            backendPath,
            gpu0045MarkerPath,
            gpu0045ScopeMarkerPath,
            baseHostPath,
            gpu0045ReceiptPath,
            gpu0045DeltaPath,
            ManagedAndroidSystem.manifestFilename,
        ]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.invalidDelta("changed_paths is not the reviewed GPU0045 host-only path set")
        }
        let limitations = try stringArray(delta["limitations"], name: "gpu0045_delta.limitations")
        guard !limitations.isEmpty else {
            throw Error.invalidDelta("gpu0045_delta.limitations must describe candidate-only scope")
        }
    }

    private static func objectStringArray(_ value: Any?, name: String) throws -> [String] {
        guard let value = value as? [String], !value.isEmpty, Set(value).count == value.count else {
            throw Error.invalidDelta("(name) must contain unique non-empty strings")
        }
        return value
    }

    /// Validate the complete GPU0045 package that is being used as the donor
    /// for GPU0046.  `ManagedAndroidSystem.load` verifies the generic file
    /// inventory and provenance hashes, but it intentionally does not know
    /// the GPU0045 receipt/delta contract.  GPU0046 must therefore revalidate
    /// that historical boundary before it accepts the new successor layer.
    ///
    /// The old GPU0045 base package is no longer present in the donor package,
    /// so the old backend and marker hashes are reconstructed from the
    /// preserved GPU0045 delta.  The synthetic snapshots are only values for
    /// the existing typed validators; no package is written or treated as
    /// runtime evidence.
    private static func validateGPU0045ParentLineage(
        base: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        baseHost: [String: Any],
        baseGPU0045Layer: [String: Any]
    ) throws {
        guard let receiptEntry = baseEntries[gpu0045ReceiptPath], receiptEntry.kind == .regular else {
            throw Error.invalidProvenance("gpu0045 parent receipt is missing from the donor package")
        }
        guard let deltaEntry = baseEntries[gpu0045DeltaPath], deltaEntry.kind == .regular else {
            throw Error.invalidProvenance("gpu0045 parent delta is missing from the donor package")
        }

        let receiptURL = base.root.appendingPathComponent(gpu0045ReceiptPath, isDirectory: false)
        let deltaURL = base.root.appendingPathComponent(gpu0045DeltaPath, isDirectory: false)
        try requireCurrentFileMatches(receiptURL, entry: receiptEntry, name: gpu0045ReceiptPath)
        try requireCurrentFileMatches(deltaURL, entry: deltaEntry, name: gpu0045DeltaPath)
        let receipt = try object(at: receiptURL)
        let delta = try object(at: deltaURL)

        let baseSystem = try dictionary(delta["base_system"], name: "gpu0045_parent_delta.base_system")
        let parentManifestSHA = try requireSHA256(
            baseSystem,
            key: "manifest_sha256",
            name: "gpu0045_parent_delta.base_system.manifest_sha256"
        )
        let parentHostSHA = try requireSHA256(
            baseSystem,
            key: "host_provenance_sha256",
            name: "gpu0045_parent_delta.base_system.host_provenance_sha256"
        )
        let parentBackendSHA = try requireSHA256(
            baseSystem,
            key: "backend_sha256",
            name: "gpu0045_parent_delta.base_system.backend_sha256"
        )
        let parentGuestPath = try nonEmptyString(
            baseSystem["guest_provenance_path"],
            name: "gpu0045_parent_delta.base_system.guest_provenance_path"
        )
        let parentGuestSHA = try requireSHA256(
            baseSystem,
            key: "guest_provenance_sha256",
            name: "gpu0045_parent_delta.base_system.guest_provenance_sha256"
        )
        guard parentGuestPath == base.manifest.guestSourceProvenance.path else {
            throw Error.invalidProvenance(
                "gpu0045_parent_delta.base_system.guest_provenance_path does not match the donor guest provenance"
            )
        }
        guard parentGuestSHA.caseInsensitiveCompare(base.manifest.guestSourceProvenance.sha256) == .orderedSame else {
            throw Error.invalidProvenance(
                "gpu0045_parent_delta.base_system.guest_provenance_sha256 does not match the donor guest provenance"
            )
        }
        let parentReleaseID = try nonEmptyString(
            delta["base_release_id"],
            name: "gpu0045_parent_delta.base_release_id"
        )

        // Bind the historical layer to the same base values claimed by its
        // delta before invoking the detailed validators below.
        try requireString(
            baseGPU0045Layer,
            key: "schema",
            equals: gpu0045LayerSchema,
            name: "host.(gpu0045LayerKey).schema",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "release_id",
            equals: base.releaseID,
            name: "host.(gpu0045LayerKey).release_id",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "base_release_id",
            equals: parentReleaseID,
            name: "host.(gpu0045LayerKey).base_release_id",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "base_manifest_sha256",
            equals: parentManifestSHA,
            name: "host.(gpu0045LayerKey).base_manifest_sha256",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "base_host_provenance_sha256",
            equals: parentHostSHA,
            name: "host.(gpu0045LayerKey).base_host_provenance_sha256",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "base_backend_sha256",
            equals: parentBackendSHA,
            name: "host.(gpu0045LayerKey).base_backend_sha256",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "derived_backend_sha256",
            equals: try inventoryHash(baseEntries, path: backendPath),
            name: "host.(gpu0045LayerKey).derived_backend_sha256",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "candidate_receipt_path",
            equals: gpu0045ReceiptPath,
            name: "host.(gpu0045LayerKey).candidate_receipt_path",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "delta_provenance_path",
            equals: gpu0045DeltaPath,
            name: "host.(gpu0045LayerKey).delta_provenance_path",
            provenance: true
        )
        try requireString(
            baseGPU0045Layer,
            key: "candidate_receipt_sha256",
            equals: try inventoryHash(baseEntries, path: gpu0045ReceiptPath),
            name: "host.(gpu0045LayerKey).candidate_receipt_sha256",
            provenance: true
        )

        let parentGPU0043Layer = try provenanceDictionary(
            baseHost[gpu0045GPU0043LayerKey],
            name: "host.(gpu0045GPU0043LayerKey)"
        )
        try requireString(
            parentGPU0043Layer,
            key: "schema",
            equals: gpu0043LayerSchema,
            name: "host.(gpu0045GPU0043LayerKey).schema",
            provenance: true
        )
        // Keep the historical lineage object required and type-checked.  The
        // detailed GPU0043 fields are validated by the existing parent-layer
        // validator below; this fence ensures a malformed/non-object lineage
        // cannot be silently ignored before that validation runs.
        _ = try provenanceDictionary(
            baseGPU0045Layer["gpu0043_lineage"],
            name: "host.(gpu0045LayerKey).gpu0043_lineage"
        )

        let parentBase = lineageSnapshot(
            from: base,
            releaseID: parentReleaseID,
            manifestSHA256: parentManifestSHA,
            hostPath: base.manifest.hostSourceProvenance.path,
            hostSHA256: parentHostSHA,
            guestPath: parentGuestPath,
            guestSHA256: parentGuestSHA
        )
        let parentCandidate = lineageSnapshot(
            from: base,
            releaseID: base.releaseID,
            manifestSHA256: base.manifestSHA256,
            hostPath: base.manifest.hostSourceProvenance.path,
            hostSHA256: base.manifest.hostSourceProvenance.sha256,
            guestPath: base.manifest.guestSourceProvenance.path,
            guestSHA256: base.manifest.guestSourceProvenance.sha256
        )

        // The old backend and marker files are represented by their recorded
        // hashes. Their bytes are no longer in the GPU0045 donor, while the
        // current marker bytes are checked separately against the current
        // backend by reviewGPU0046Update.
        var parentEntries = baseEntries
        if let currentBackend = baseEntries[backendPath] {
            parentEntries[backendPath] = ManagedAndroidSystemFile(
                path: currentBackend.path,
                kind: currentBackend.kind,
                size: currentBackend.size,
                sha256: parentBackendSHA,
                target: currentBackend.target
            )
        }
        let preserved = try dictionary(
            delta["preserved_gpu0043_lineage"],
            name: "gpu0045_parent_delta.preserved_gpu0043_lineage"
        )
        let parentMarkerSHA = try requireSHA256(
            preserved,
            key: "marker_sha256",
            name: "gpu0045_parent_delta.preserved_gpu0043_lineage.marker_sha256"
        )
        let parentScopeSHA = try requireSHA256(
            preserved,
            key: "scope_sha256",
            name: "gpu0045_parent_delta.preserved_gpu0043_lineage.scope_sha256"
        )
        for (path, digest) in [(gpu0045MarkerPath, parentMarkerSHA), (gpu0045ScopeMarkerPath, parentScopeSHA)] {
            guard let current = baseEntries[path] else {
                throw Error.inventoryMismatch("gpu0045 parent marker is missing: \(path)")
            }
            parentEntries[path] = ManagedAndroidSystemFile(
                path: current.path,
                kind: current.kind,
                size: current.size,
                sha256: digest,
                target: current.target
            )
        }

        try validateGPU0045HostLayer(
            baseGPU0045Layer,
            base: parentBase,
            candidate: parentCandidate,
            baseEntries: parentEntries,
            candidateEntries: baseEntries,
            baseGPU0043Layer: parentGPU0043Layer
        )
        let layerFingerprint = try requireSHA256(
            baseGPU0045Layer,
            key: "input_fingerprint_sha256",
            name: "host.(gpu0045LayerKey).input_fingerprint_sha256",
            provenance: true
        )
        let receiptFingerprint = try validateGPU0045Receipt(
            receipt,
            base: parentBase,
            candidate: parentCandidate,
            baseEntries: parentEntries,
            candidateEntries: baseEntries
        )
        guard layerFingerprint.caseInsensitiveCompare(receiptFingerprint) == .orderedSame else {
            throw Error.invalidProvenance(
                "host.(gpu0045LayerKey).input_fingerprint_sha256 does not match gpu0045 receipt"
            )
        }
        let deltaReceipt = try dictionary(
            delta["candidate_receipt"],
            name: "gpu0045_parent_delta.candidate_receipt"
        )
        let deltaFingerprint = try requireSHA256(
            deltaReceipt,
            key: "input_fingerprint_sha256",
            name: "gpu0045_parent_delta.candidate_receipt.input_fingerprint_sha256",
            provenance: true
        )
        guard layerFingerprint.caseInsensitiveCompare(deltaFingerprint) == .orderedSame else {
            throw Error.invalidProvenance(
                "host.(gpu0045LayerKey).input_fingerprint_sha256 does not match gpu0045 delta"
            )
        }
        try validateGPU0045Delta(
            delta,
            base: parentBase,
            candidate: parentCandidate,
            existing: parentBase.runtimeDistributionIdentity,
            baseEntries: parentEntries,
            candidateEntries: baseEntries,
            baseHostPath: parentBase.manifest.hostSourceProvenance.path,
            baseGPU0043Layer: parentGPU0043Layer,
            receiptFingerprint: receiptFingerprint
        )

        let updatedMarkers = try dictionary(
            delta["updated_gpu0043_marker_bindings"],
            name: "gpu0045_parent_delta.updated_gpu0043_marker_bindings"
        )
        try validateGPU0045MarkerBindingRecord(
            updatedMarkers,
            key: gpu0045MarkerPath,
            baseHash: parentMarkerSHA,
            candidateHash: try inventoryHash(baseEntries, path: gpu0045MarkerPath),
            name: "gpu0045_parent_delta.updated_gpu0043_marker_bindings.\(gpu0045MarkerPath)"
        )
        try validateGPU0045MarkerBindingRecord(
            updatedMarkers,
            key: gpu0045ScopeMarkerPath,
            baseHash: parentScopeSHA,
            candidateHash: try inventoryHash(baseEntries, path: gpu0045ScopeMarkerPath),
            name: "gpu0045_parent_delta.updated_gpu0043_marker_bindings.\(gpu0045ScopeMarkerPath)"
        )
    }

    private static func lineageSnapshot(
        from current: VerifiedManagedAndroidSystem,
        releaseID: String,
        manifestSHA256: String,
        hostPath: String,
        hostSHA256: String,
        guestPath: String,
        guestSHA256: String
    ) -> VerifiedManagedAndroidSystem {
        let currentManifest = current.manifest
        let manifest = ManagedAndroidSystemManifest(
            schema: currentManifest.schema,
            releaseID: releaseID,
            displayName: currentManifest.displayName,
            packageID: currentManifest.packageID,
            product: currentManifest.product,
            productID: currentManifest.productID,
            variant: currentManifest.variant,
            abi: currentManifest.abi,
            apiLevel: currentManifest.apiLevel,
            guestSourceProvenance: ManagedAndroidProvenance(path: guestPath, sha256: guestSHA256),
            hostSourceProvenance: ManagedAndroidProvenance(path: hostPath, sha256: hostSHA256),
            files: currentManifest.files
        )
        return VerifiedManagedAndroidSystem(
            releaseID: releaseID,
            sdk: current.sdk,
            image: current.image,
            root: current.root,
            engineSHA256: current.engineSHA256,
            manifestSHA256: manifestSHA256,
            manifest: manifest,
            distributionMode: current.distributionMode,
            nativeIOSurfaceTransportVerified: current.nativeIOSurfaceTransportVerified,
            inputDeviceContract: current.inputDeviceContract
        )
    }

    private static func reviewGPU0046Update(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> Review {
        guard candidate.releaseID.hasPrefix("gpu0046-") else {
            throw Error.invalidProvenance(
                "gpu0046 candidate release_id must use the reviewed gpu0046- prefix"
            )
        }

        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }

        let baseHostURL = base.root.appendingPathComponent(baseHostPath, isDirectory: false)
        let candidateHostURL = candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false)
        let baseHost = try object(at: baseHostURL)
        let candidateHost = try object(at: candidateHostURL)
        guard baseHost[gpu0046LayerKey] == nil else {
            throw Error.invalidProvenance("the base package already contains a GPU0046 host layer")
        }
        try requireHostFieldsPreserved(
            base: baseHost,
            candidate: candidateHost,
            excluding: [gpu0046LayerKey]
        )

        // The existing GPU0043 marker/scope pair is the parent identity
        // boundary. GPU0046 may rebind only library.sha256 to the replacement
        // backend; every other marker field remains identical to the base.
        let baseBackendSHA = try inventoryHash(baseEntries, path: backendPath)
        try validateGPU0043ModelMarker(
            root: base.root,
            entries: baseEntries,
            expectedBackendSHA256: baseBackendSHA,
            name: "gpu0046.base_gpu0043_marker"
        )
        try validateGPU0043ScopeMarker(
            root: base.root,
            entries: baseEntries,
            expectedBackendSHA256: baseBackendSHA,
            name: "gpu0046.base_gpu0043_scope_marker"
        )
        let candidateBackendSHA = try inventoryHash(candidateEntries, path: backendPath)
        try validateGPU0043ModelMarker(
            root: candidate.root,
            entries: candidateEntries,
            expectedBackendSHA256: candidateBackendSHA,
            name: "gpu0046.candidate_gpu0043_marker"
        )
        try requireGPU0043MarkerFieldsPreservedExceptLibrarySHA(
            baseRoot: base.root,
            candidateRoot: candidate.root,
            path: gpu0043MarkerPath,
            name: "gpu0046.candidate_gpu0043_marker"
        )
        try validateGPU0043ScopeMarker(
            root: candidate.root,
            entries: candidateEntries,
            expectedBackendSHA256: candidateBackendSHA,
            name: "gpu0046.candidate_gpu0043_scope_marker"
        )
        try requireGPU0043MarkerFieldsPreservedExceptLibrarySHA(
            baseRoot: base.root,
            candidateRoot: candidate.root,
            path: gpu0043ScopeMarkerPath,
            name: "gpu0046.candidate_gpu0043_scope_marker"
        )

        let baseGPU0045Layer = try provenanceDictionary(
            baseHost[gpu0046GPU0045LayerKey],
            name: "host.(gpu0046GPU0045LayerKey)"
        )
        try validateGPU0045ParentLineage(
            base: base,
            baseEntries: baseEntries,
            baseHost: baseHost,
            baseGPU0045Layer: baseGPU0045Layer
        )

        let layer = try provenanceDictionary(
            candidateHost[gpu0046LayerKey],
            name: "host.(gpu0046LayerKey)"
        )
        try validateGPU0046HostLayer(
            layer,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseGPU0045Layer: baseGPU0045Layer
        )
        try requireCurrentFileMatches(
            candidateHostURL,
            entry: candidateEntries[candidateHostPath],
            name: candidateHostPath
        )

        guard let receiptEntry = candidateEntries[gpu0046ReceiptPath],
              receiptEntry.kind == .regular,
              baseEntries[gpu0046ReceiptPath] == nil else {
            throw Error.invalidProvenance(
                "(gpu0046ReceiptPath) must be a new regular file in the candidate package"
            )
        }
        guard let deltaEntry = candidateEntries[gpu0046DeltaPath],
              deltaEntry.kind == .regular,
              baseEntries[gpu0046DeltaPath] == nil else {
            throw Error.invalidProvenance(
                "(gpu0046DeltaPath) must be a new regular file in the candidate package"
            )
        }

        let receiptURL = candidate.root.appendingPathComponent(gpu0046ReceiptPath, isDirectory: false)
        let receipt = try object(at: receiptURL)
        try requireCurrentFileMatches(receiptURL, entry: receiptEntry, name: gpu0046ReceiptPath)
        let receiptFingerprint = try validateGPU0046Receipt(
            receipt,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )

        let deltaURL = candidate.root.appendingPathComponent(gpu0046DeltaPath, isDirectory: false)
        let delta = try object(at: deltaURL)
        try requireCurrentFileMatches(deltaURL, entry: deltaEntry, name: gpu0046DeltaPath)
        try validateGPU0046Delta(
            delta,
            base: base,
            candidate: candidate,
            existing: existing,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseHostPath: baseHostPath,
            baseGPU0045Layer: baseGPU0045Layer,
            receiptFingerprint: receiptFingerprint
        )

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter {
            baseEntries[$0] != candidateEntries[$0]
        }
        let expectedChanged: Set<String> = [
            backendPath,
            gpu0043MarkerPath,
            gpu0043ScopeMarkerPath,
            baseHostPath,
            gpu0046ReceiptPath,
            gpu0046DeltaPath,
        ]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.inventoryMismatch(
                "only the reviewed GPU0046 host paths may differ; got \(changed.sorted())"
            )
        }
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(layer["derived_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch(
                "candidate backend inventory does not match derived_gpu_model_0045_layer"
            )
        }

        return Review(
            from: existing,
            to: candidate.runtimeDistributionIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    private static func validateGPU0046HostLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseGPU0045Layer: [String: Any]
    ) throws {
        try requireString(layer, key: "schema", equals: gpu0046LayerSchema, name: "host.(gpu0046LayerKey).schema", provenance: true)
        try requireString(layer, key: "release_id", equals: candidate.releaseID, name: "host.(gpu0046LayerKey).release_id", provenance: true)
        try requireString(layer, key: "base_release_id", equals: base.releaseID, name: "host.(gpu0046LayerKey).base_release_id", provenance: true)
        try requireString(layer, key: "base_manifest_sha256", equals: base.manifestSHA256, name: "host.(gpu0046LayerKey).base_manifest_sha256", provenance: true)
        try requireString(layer, key: "base_host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "host.(gpu0046LayerKey).base_host_provenance_sha256", provenance: true)
        try requireString(layer, key: "base_backend_path", equals: backendPath, name: "host.(gpu0046LayerKey).base_backend_path", provenance: true)
        try requireString(layer, key: "derived_backend_path", equals: backendPath, name: "host.(gpu0046LayerKey).derived_backend_path", provenance: true)
        try requireString(layer, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.(gpu0046LayerKey).base_backend_sha256", provenance: true)
        try requireString(layer, key: "derived_backend_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "host.(gpu0046LayerKey).derived_backend_sha256", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_marker_path", equals: gpu0046MarkerPath, name: "host.(gpu0046LayerKey).preserved_gpu_model_marker_path", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_marker_sha256", equals: try inventoryHash(baseEntries, path: gpu0046MarkerPath), name: "host.(gpu0046LayerKey).preserved_gpu_model_marker_sha256", provenance: true)
        try requireString(layer, key: "candidate_gpu_model_marker_sha256", equals: try inventoryHash(candidateEntries, path: gpu0046MarkerPath), name: "host.(gpu0046LayerKey).candidate_gpu_model_marker_sha256", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_scope_path", equals: gpu0046ScopeMarkerPath, name: "host.(gpu0046LayerKey).preserved_gpu_model_scope_path", provenance: true)
        try requireString(layer, key: "preserved_gpu_model_scope_sha256", equals: try inventoryHash(baseEntries, path: gpu0046ScopeMarkerPath), name: "host.(gpu0046LayerKey).preserved_gpu_model_scope_sha256", provenance: true)
        try requireString(layer, key: "candidate_gpu_model_scope_sha256", equals: try inventoryHash(candidateEntries, path: gpu0046ScopeMarkerPath), name: "host.(gpu0046LayerKey).candidate_gpu_model_scope_sha256", provenance: true)
        try requireString(layer, key: "candidate_receipt_path", equals: gpu0046ReceiptPath, name: "host.(gpu0046LayerKey).candidate_receipt_path", provenance: true)
        try requireString(layer, key: "delta_provenance_path", equals: gpu0046DeltaPath, name: "host.(gpu0046LayerKey).delta_provenance_path", provenance: true)
        try requireString(layer, key: "candidate_receipt_sha256", equals: try inventoryHash(candidateEntries, path: gpu0046ReceiptPath), name: "host.(gpu0046LayerKey).candidate_receipt_sha256", provenance: true)
        _ = try requireSHA256(layer, key: "input_fingerprint_sha256", name: "host.(gpu0046LayerKey).input_fingerprint_sha256", provenance: true)

        let lineage = try provenanceDictionary(layer["gpu0045_lineage"], name: "host.(gpu0046LayerKey).gpu0045_lineage")
        try requireString(lineage, key: "layer_key", equals: gpu0046GPU0045LayerKey, name: "host.(gpu0046LayerKey).gpu0045_lineage.layer_key", provenance: true)
        try requireString(lineage, key: "release_id", equals: baseGPU0045Layer["release_id"] as? String ?? "", name: "host.(gpu0046LayerKey).gpu0045_lineage.release_id", provenance: true)
        try requireString(lineage, key: "base_release_id", equals: baseGPU0045Layer["base_release_id"] as? String ?? "", name: "host.(gpu0046LayerKey).gpu0045_lineage.base_release_id", provenance: true)
        try requireString(lineage, key: "derived_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.(gpu0046LayerKey).gpu0045_lineage.derived_backend_sha256", provenance: true)
        try requireString(lineage, key: "receipt_path", equals: baseGPU0045Layer["candidate_receipt_path"] as? String ?? "", name: "host.(gpu0046LayerKey).gpu0045_lineage.receipt_path", provenance: true)
        try requireString(lineage, key: "delta_path", equals: baseGPU0045Layer["delta_provenance_path"] as? String ?? "", name: "host.(gpu0046LayerKey).gpu0045_lineage.delta_path", provenance: true)

        for key in ["host_gpu_required", "guest_preserved", "qa_only"] {
            try requireBoolProvenance(layer, key: key, equals: true, name: "host.(gpu0046LayerKey).(key)")
        }
        for key in ["software_rendering_fallback", "runtime_verified", "installation_performed", "runtime_launch", "production_rollout_accepted"] {
            try requireBoolProvenance(layer, key: key, equals: false, name: "host.(gpu0046LayerKey).(key)")
        }
    }

    private static func validateGPU0046Receipt(
        _ receipt: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> String {
        try requireString(receipt, key: "schema", equals: gpu0046ReceiptSchema, name: "gpu0046_receipt.schema", delta: true)
        try requireString(receipt, key: "candidate", equals: "GPU0046", name: "gpu0046_receipt.candidate", delta: true)
        try requireString(receipt, key: "status", equals: "built_candidate_external_incremental", name: "gpu0046_receipt.status", delta: true)
        try requireString(receipt, key: "scope_status", equals: "candidate_only_not_installed", name: "gpu0046_receipt.scope_status", delta: true)
        let fingerprint = try requireSHA256(receipt, key: "input_fingerprint_sha256", name: "gpu0046_receipt.input_fingerprint_sha256")
        for key in ["installed", "installation_performed", "runtime_launch", "vm_modified", "adb_performed", "gui_performed", "production_rollout_accepted", "software_rendering_fallback"] where receipt[key] != nil {
            try requireBool(receipt, key: key, equals: false, name: "gpu0046_receipt.(key)", delta: true)
        }

        let baseline = try dictionary(receipt["baseline"] ?? receipt["baseline_backend"], name: "gpu0046_receipt.baseline")
        try requireString(baseline, key: "backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0046_receipt.baseline.backend_sha256", delta: true)

        let link = try dictionary(receipt["link"], name: "gpu0046_receipt.link")
        try requireString(link, key: "status", equals: "verified", name: "gpu0046_receipt.link.status", delta: true)
        try requireString(link, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0046_receipt.link.sha256", delta: true)
        try requireNonEmptyString(link, key: "path", name: "gpu0046_receipt.link.path")
        guard let size = link["size_bytes"] as? NSNumber,
              size.int64Value == Int64(candidateEntries[backendPath]?.size ?? 0) else {
            throw Error.inventoryMismatch("gpu0046_receipt.link.size_bytes does not match candidate backend inventory")
        }
        guard try inventoryHash(baseEntries, path: backendPath).caseInsensitiveCompare(try inventoryHash(candidateEntries, path: backendPath)) != .orderedSame else {
            throw Error.invalidDelta("GPU0046 candidate backend must differ from the base backend")
        }

        let build = try dictionary(receipt["build"] ?? receipt["source_inputs"], name: "gpu0046_receipt.build")
        if build["source_project"] == nil {
            try requireNonEmptyString(build, key: "gfxstream_project", name: "gpu0046_receipt.build.gfxstream_project")
        } else {
            try requireNonEmptyString(build, key: "source_project", name: "gpu0046_receipt.build.source_project")
        }
        if build["source_revision"] == nil {
            try requireNonEmptyString(build, key: "source_commit", name: "gpu0046_receipt.build.source_commit")
        } else {
            try requireNonEmptyString(build, key: "source_revision", name: "gpu0046_receipt.build.source_revision")
        }

        let closure = try dictionary(receipt["dependency_closure"], name: "gpu0046_receipt.dependency_closure")
        let affected = try objectStringArray(closure["affected_members"], name: "gpu0046_receipt.dependency_closure.affected_members")
        let reused = closure["reused_members"] == nil ? [] : try objectStringArray(closure["reused_members"], name: "gpu0046_receipt.dependency_closure.reused_members")
        try requireInteger(closure, key: "member_count", equals: affected.count + reused.count, name: "gpu0046_receipt.dependency_closure.member_count")
        guard Set(affected).isDisjoint(with: Set(reused)) else {
            throw Error.invalidDelta("gpu0046 dependency closure member partition overlaps")
        }
        let archive = try dictionary(receipt["archive"], name: "gpu0046_receipt.archive")
        try requireString(archive, key: "status", equals: "verified", name: "gpu0046_receipt.archive.status", delta: true)
        try requireInteger(archive, key: "member_count", equals: affected.count + reused.count, name: "gpu0046_receipt.archive.member_count")
        guard Set(try objectStringArray(archive["members"], name: "gpu0046_receipt.archive.members")) == Set(affected).union(reused) else {
            throw Error.invalidDelta("gpu0046 archive members do not match dependency closure")
        }
        let compileResults = try array(receipt["compile_results"], name: "gpu0046_receipt.compile_results")
        let compileMembers = Set(try compileResults.map { result -> String in
            let member = try nonEmptyString(result["member"], name: "gpu0046_receipt.compile_results.member")
            guard affected.contains(member) || reused.contains(member) else {
                throw Error.invalidDelta("gpu0046 compile result member is outside dependency closure")
            }
            guard let status = result["status"] as? String,
                  status == "compiled" || status == "reused_verified" else {
                throw Error.invalidDelta("gpu0046 compile result status is not bounded: \(member)")
            }
            _ = try requireSHA256(result, key: "object_sha256", name: "gpu0046_receipt.compile_results.\(member).object_sha256")
            _ = try requireSHA256(result, key: "depfile_sha256", name: "gpu0046_receipt.compile_results.\(member).depfile_sha256")
            return member
        })
        guard compileMembers == Set(affected).union(reused) else {
            throw Error.invalidDelta("gpu0046 compile_results do not cover dependency closure")
        }
        let verification = try dictionary(receipt["verification"], name: "gpu0046_receipt.verification")
        let dynamicClosure = (verification["dynamic_dependency_closure"] as? Bool) ?? (verification["dynamic_depfile_closure"] as? Bool)
        guard dynamicClosure == true else {
            throw Error.invalidDelta("gpu0046 verification does not prove dynamic dependency closure")
        }
        try requireBool(verification, key: "software_rendering_fallback", equals: false, name: "gpu0046_receipt.verification.software_rendering_fallback", delta: true)
        if verification["vm_adb_gui_performed"] != nil {
            try requireBool(verification, key: "vm_adb_gui_performed", equals: false, name: "gpu0046_receipt.verification.vm_adb_gui_performed", delta: true)
        }
        _ = base
        _ = candidate
        return fingerprint
    }

    private static func validateGPU0046Delta(
        _ delta: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        existing: AndroidRuntimeDistributionIdentity,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseHostPath: String,
        baseGPU0045Layer: [String: Any],
        receiptFingerprint: String
    ) throws {
        try requireString(delta, key: "schema", equals: gpu0046DeltaSchema, name: "gpu0046_delta.schema", delta: true)
        try requireString(delta, key: "status", equals: "candidate_only_not_installed", name: "gpu0046_delta.status", delta: true)
        try requireString(delta, key: "release_id", equals: candidate.releaseID, name: "gpu0046_delta.release_id", delta: true)
        try requireString(delta, key: "base_release_id", equals: base.releaseID, name: "gpu0046_delta.base_release_id", delta: true)

        let baseSystem = try dictionary(delta["base_system"], name: "gpu0046_delta.base_system")
        try requireNonEmptyString(baseSystem, key: "path", name: "gpu0046_delta.base_system.path")
        try requireString(baseSystem, key: "manifest_sha256", equals: base.manifestSHA256, name: "gpu0046_delta.base_system.manifest_sha256", delta: true)
        try requireString(baseSystem, key: "host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0046_delta.base_system.host_provenance_sha256", delta: true)
        try requireString(baseSystem, key: "backend_path", equals: backendPath, name: "gpu0046_delta.base_system.backend_path", delta: true)
        try requireString(baseSystem, key: "backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0046_delta.base_system.backend_sha256", delta: true)
        try requireString(baseSystem, key: "guest_provenance_path", equals: base.manifest.guestSourceProvenance.path, name: "gpu0046_delta.base_system.guest_provenance_path", delta: true)
        try requireString(baseSystem, key: "guest_provenance_sha256", equals: base.manifest.guestSourceProvenance.sha256, name: "gpu0046_delta.base_system.guest_provenance_sha256", delta: true)

        let backend = try dictionary(delta["candidate_backend"], name: "gpu0046_delta.candidate_backend")
        try requireString(backend, key: "path", equals: backendPath, name: "gpu0046_delta.candidate_backend.path", delta: true)
        try requireString(backend, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0046_delta.candidate_backend.sha256", delta: true)
        guard let bytes = backend["bytes"] as? NSNumber,
              bytes.int64Value == Int64(candidateEntries[backendPath]?.size ?? 0) else {
            throw Error.inventoryMismatch("gpu0046_delta.candidate_backend.bytes does not match candidate backend inventory")
        }

        let candidateHost = try dictionary(delta["candidate_host_provenance"], name: "gpu0046_delta.candidate_host_provenance")
        try requireString(candidateHost, key: "path", equals: baseHostPath, name: "gpu0046_delta.candidate_host_provenance.path", delta: true)
        try requireString(candidateHost, key: "base_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0046_delta.candidate_host_provenance.base_sha256", delta: true)
        try requireString(candidateHost, key: "candidate_sha256", equals: try inventoryHash(candidateEntries, path: baseHostPath), name: "gpu0046_delta.candidate_host_provenance.candidate_sha256", delta: true)

        let preserved = try dictionary(delta["preserved_gpu0045_lineage"], name: "gpu0046_delta.preserved_gpu0045_lineage")
        try requireString(preserved, key: "layer_key", equals: gpu0046GPU0045LayerKey, name: "gpu0046_delta.preserved_gpu0045_lineage.layer_key", delta: true)
        try requireString(preserved, key: "release_id", equals: baseGPU0045Layer["release_id"] as? String ?? "", name: "gpu0046_delta.preserved_gpu0045_lineage.release_id", delta: true)
        try requireString(preserved, key: "base_release_id", equals: baseGPU0045Layer["base_release_id"] as? String ?? "", name: "gpu0046_delta.preserved_gpu0045_lineage.base_release_id", delta: true)
        try requireString(preserved, key: "derived_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0046_delta.preserved_gpu0045_lineage.derived_backend_sha256", delta: true)
        try requireString(preserved, key: "marker_path", equals: gpu0046MarkerPath, name: "gpu0046_delta.preserved_gpu0045_lineage.marker_path", delta: true)
        try requireString(preserved, key: "marker_sha256", equals: try inventoryHash(baseEntries, path: gpu0046MarkerPath), name: "gpu0046_delta.preserved_gpu0045_lineage.marker_sha256", delta: true)
        try requireString(preserved, key: "candidate_marker_sha256", equals: try inventoryHash(candidateEntries, path: gpu0046MarkerPath), name: "gpu0046_delta.preserved_gpu0045_lineage.candidate_marker_sha256", delta: true)
        try requireString(preserved, key: "scope_path", equals: gpu0046ScopeMarkerPath, name: "gpu0046_delta.preserved_gpu0045_lineage.scope_path", delta: true)
        try requireString(preserved, key: "scope_sha256", equals: try inventoryHash(baseEntries, path: gpu0046ScopeMarkerPath), name: "gpu0046_delta.preserved_gpu0045_lineage.scope_sha256", delta: true)
        try requireString(preserved, key: "candidate_scope_sha256", equals: try inventoryHash(candidateEntries, path: gpu0046ScopeMarkerPath), name: "gpu0046_delta.preserved_gpu0045_lineage.candidate_scope_sha256", delta: true)

        let updatedMarkers = try dictionary(delta["updated_gpu0045_marker_bindings"], name: "gpu0046_delta.updated_gpu0045_marker_bindings")
        try validateGPU0045MarkerBindingRecord(
            updatedMarkers,
            key: gpu0046MarkerPath,
            baseHash: try inventoryHash(baseEntries, path: gpu0046MarkerPath),
            candidateHash: try inventoryHash(candidateEntries, path: gpu0046MarkerPath),
            name: "gpu0046_delta.updated_gpu0045_marker_bindings.\(gpu0046MarkerPath)"
        )
        try validateGPU0045MarkerBindingRecord(
            updatedMarkers,
            key: gpu0046ScopeMarkerPath,
            baseHash: try inventoryHash(baseEntries, path: gpu0046ScopeMarkerPath),
            candidateHash: try inventoryHash(candidateEntries, path: gpu0046ScopeMarkerPath),
            name: "gpu0046_delta.updated_gpu0045_marker_bindings.\(gpu0046ScopeMarkerPath)"
        )

        let receipt = try dictionary(delta["candidate_receipt"], name: "gpu0046_delta.candidate_receipt")
        try requireString(receipt, key: "path", equals: gpu0046ReceiptPath, name: "gpu0046_delta.candidate_receipt.path", delta: true)
        try requireString(receipt, key: "schema", equals: gpu0046ReceiptSchema, name: "gpu0046_delta.candidate_receipt.schema", delta: true)
        try requireString(receipt, key: "sha256", equals: try inventoryHash(candidateEntries, path: gpu0046ReceiptPath), name: "gpu0046_delta.candidate_receipt.sha256", delta: true)
        try requireString(receipt, key: "input_fingerprint_sha256", equals: receiptFingerprint, name: "gpu0046_delta.candidate_receipt.input_fingerprint_sha256", delta: true)
        try requireNonEmptyString(receipt, key: "external_receipt_path", name: "gpu0046_delta.candidate_receipt.external_receipt_path")

        let clone = try dictionary(delta["clone"], name: "gpu0046_delta.clone")
        try requireString(clone, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "gpu0046_delta.clone.base_manifest_sha256", delta: true)
        try requireBool(clone, key: "base_guest_unchanged", equals: true, name: "gpu0046_delta.clone.base_guest_unchanged", delta: true)
        try requireBool(clone, key: "canonical_package_mutated", equals: false, name: "gpu0046_delta.clone.canonical_package_mutated", delta: true)
        try requireNonEmptyString(clone, key: "base_package_path", name: "gpu0046_delta.clone.base_package_path")
        try requireNonEmptyString(clone, key: "method", name: "gpu0046_delta.clone.method")

        let policy = try dictionary(delta["policy"], name: "gpu0046_delta.policy")
        for key in ["canonical_system_mutated", "canonical_receipts_mutated", "guest_files_changed", "user_data_changed", "installation_performed", "production_rollout_accepted", "runtime_launched", "vm_started", "adb_used", "gui_used", "software_rendering_fallback"] {
            try requireBool(policy, key: key, equals: false, name: "gpu0046_delta.policy.(key)", delta: true)
        }
        for key in ["base_engine_lineage_preserved", "base_guest_preserved", "host_gpu_required"] {
            try requireBool(policy, key: key, equals: true, name: "gpu0046_delta.policy.(key)", delta: true)
        }

        let qaGate = try dictionary(delta["qa_gate"], name: "gpu0046_delta.qa_gate")
        try requireBool(qaGate, key: "production_rollout", equals: false, name: "gpu0046_delta.qa_gate.production_rollout", delta: true)
        try requireBool(qaGate, key: "native_transport_promotion", equals: false, name: "gpu0046_delta.qa_gate.native_transport_promotion", delta: true)
        try requireBool(qaGate, key: "runtime_verified", equals: false, name: "gpu0046_delta.qa_gate.runtime_verified", delta: true)

        let changed = try stringArray(delta["changed_paths"], name: "gpu0046_delta.changed_paths")
        let expectedChanged: Set<String> = [
            backendPath,
            gpu0046MarkerPath,
            gpu0046ScopeMarkerPath,
            baseHostPath,
            gpu0046ReceiptPath,
            gpu0046DeltaPath,
            ManagedAndroidSystem.manifestFilename,
        ]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.invalidDelta("changed_paths is not the reviewed GPU0046 host-only path set")
        }
        let limitations = try stringArray(delta["limitations"], name: "gpu0046_delta.limitations")
        guard !limitations.isEmpty else {
            throw Error.invalidDelta("gpu0046_delta.limitations must describe candidate-only scope")
        }
    }

    private static func reviewGPU0043Update(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> Review {
        guard base.releaseID.hasPrefix("gpu0042-") else {
            throw Error.invalidProvenance("gpu0043.base.release_id must use the reviewed gpu0042- prefix")
        }
        guard candidate.releaseID.hasPrefix("gpu0043-") else {
            throw Error.invalidProvenance("gpu0043 candidate release_id must use the reviewed gpu0043- prefix")
        }

        // GPU0043 changes the host-side GL identity selection boundary.  The
        // candidate is therefore usable only with a guest that carries the
        // reviewed new0010 process-metadata capability.  Preserving the old
        // guest inventory from GPU0042 is not evidence that this boundary is
        // present; validate the candidate package and its selected image
        // before accepting any host-only lineage.
        do {
            _ = try GuestGPUProcessMetadataCapability.validate(
                packageRoot: candidate.root,
                imageDirectory: candidate.image.directory
            )
        } catch {
            throw Error.invalidProvenance(
                "gpu0043 guest process-metadata capability: \(error.localizedDescription)"
            )
        }

        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }

        try validatePreservedGPU0042Lineage(
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )

        let baseHostURL = base.root.appendingPathComponent(baseHostPath, isDirectory: false)
        let candidateHostURL = candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false)
        let baseHost = try object(at: baseHostURL)
        let candidateHost = try object(at: candidateHostURL)
        guard baseHost[gpu0043LayerKey] == nil else {
            throw Error.invalidProvenance("the base package already contains a GPU0043 host layer")
        }
        try requireHostFieldsPreserved(base: baseHost, candidate: candidateHost, excluding: [gpu0043LayerKey])

        let layer = try provenanceDictionary(
            candidateHost[gpu0043LayerKey],
            name: "host.\(gpu0043LayerKey)"
        )
        let layerPackages = try validateGPU0043HostLayer(
            layer,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )
        try requireCurrentFileMatches(
            candidateHostURL,
            entry: candidateEntries[candidateHostPath],
            name: candidateHostPath
        )

        guard let receiptEntry = candidateEntries[gpu0043ReceiptPath],
              receiptEntry.kind == .regular,
              baseEntries[gpu0043ReceiptPath] == nil else {
            throw Error.invalidProvenance("\(gpu0043ReceiptPath) must be a new regular file in the candidate package")
        }
        guard let deltaEntry = candidateEntries[gpu0043DeltaPath],
              deltaEntry.kind == .regular,
              baseEntries[gpu0043DeltaPath] == nil else {
            throw Error.invalidProvenance("\(gpu0043DeltaPath) must be a new regular file in the candidate package")
        }
        guard let scopeEntry = candidateEntries[gpu0043ScopeMarkerPath],
              scopeEntry.kind == .regular,
              baseEntries[gpu0043ScopeMarkerPath] == nil else {
            throw Error.invalidProvenance("\(gpu0043ScopeMarkerPath) must be a new regular file in the candidate package")
        }
        try validateGPU0043ScopeMarker(
            root: candidate.root,
            entries: candidateEntries,
            expectedBackendSHA256: try inventoryHash(candidateEntries, path: backendPath),
            name: "gpu0043_scope_marker"
        )

        let receiptURL = candidate.root.appendingPathComponent(gpu0043ReceiptPath, isDirectory: false)
        let receipt = try object(at: receiptURL)
        try requireCurrentFileMatches(receiptURL, entry: receiptEntry, name: gpu0043ReceiptPath)
        let receiptFingerprint = try validateGPU0043Receipt(
            receipt,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )

        let deltaURL = candidate.root.appendingPathComponent(gpu0043DeltaPath, isDirectory: false)
        let delta = try object(at: deltaURL)
        try requireCurrentFileMatches(deltaURL, entry: deltaEntry, name: gpu0043DeltaPath)
        try validateGPU0043Delta(
            delta,
            base: base,
            candidate: candidate,
            existing: existing,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseHostPath: baseHostPath,
            targetPackages: layerPackages,
            receipt: receipt,
            receiptFingerprint: receiptFingerprint
        )

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter {
            baseEntries[$0] != candidateEntries[$0]
        }
        // Managed inventories exclude system.json. Its digest is bound
        // separately above; the declared delta also records the manifest.
        let expectedChanged: Set<String> = [
            backendPath,
            gpu0043MarkerPath,
            gpu0043ScopeMarkerPath,
            baseHostPath,
            gpu0043ReceiptPath,
            gpu0043DeltaPath,
        ]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.inventoryMismatch(
                "only the reviewed GPU0043 host paths may differ; got \(changed.sorted())"
            )
        }
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(layer["derived_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch("candidate backend inventory does not match derived_gpu_model_0043_layer")
        }

        return Review(
            from: existing,
            to: candidate.runtimeDistributionIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    private static func validatePreservedGPU0042Lineage(
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        for path in [gpu0042DeltaPath, gpu0042ReceiptPath] {
            guard let baseEntry = baseEntries[path],
                  let candidateEntry = candidateEntries[path],
                  baseEntry.kind == .regular,
                  candidateEntry.kind == .regular,
                  baseEntry == candidateEntry else {
                throw Error.inventoryMismatch("preserved GPU0042 lineage changed or is missing: \(path)")
            }
            try requireCurrentFileMatches(
                base.root.appendingPathComponent(path, isDirectory: false),
                entry: baseEntry,
                name: "base.\(path)"
            )
            try requireCurrentFileMatches(
                candidate.root.appendingPathComponent(path, isDirectory: false),
                entry: candidateEntry,
                name: "candidate.\(path)"
            )
        }

        // GPU0042's active marker is intentionally refreshed by GPU0043, but
        // both versions must remain valid gfxstream markers bound to their
        // respective backend inventory entries.
        try validateGPU0043ModelMarker(
            root: base.root,
            entries: baseEntries,
            expectedBackendSHA256: try inventoryHash(baseEntries, path: backendPath),
            name: "gpu0042_marker"
        )
        try validateGPU0043ModelMarker(
            root: candidate.root,
            entries: candidateEntries,
            expectedBackendSHA256: try inventoryHash(candidateEntries, path: backendPath),
            name: "gpu0043_marker"
        )
        guard baseEntries[gpu0043ScopeMarkerPath] == nil else {
            throw Error.invalidProvenance("GPU0043 scope marker must not already exist in the GPU0042 base")
        }
    }

    private static func validateGPU0043HostLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> [String] {
        try requireString(layer, key: "schema", equals: gpu0043LayerSchema, name: "host.\(gpu0043LayerKey).schema", provenance: true)
        try requireString(layer, key: "release_id", equals: candidate.releaseID, name: "host.\(gpu0043LayerKey).release_id", provenance: true)
        try requireString(layer, key: "base_release_id", equals: base.releaseID, name: "host.\(gpu0043LayerKey).base_release_id", provenance: true)
        try requireString(layer, key: "base_manifest_sha256", equals: base.manifestSHA256, name: "host.\(gpu0043LayerKey).base_manifest_sha256", provenance: true)
        try requireString(layer, key: "base_host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "host.\(gpu0043LayerKey).base_host_provenance_sha256", provenance: true)
        try requireString(layer, key: "base_backend_path", equals: backendPath, name: "host.\(gpu0043LayerKey).base_backend_path", provenance: true)
        try requireString(layer, key: "derived_backend_path", equals: backendPath, name: "host.\(gpu0043LayerKey).derived_backend_path", provenance: true)
        try requireString(layer, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.\(gpu0043LayerKey).base_backend_sha256", provenance: true)
        try requireString(layer, key: "derived_backend_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "host.\(gpu0043LayerKey).derived_backend_sha256", provenance: true)
        try requireString(layer, key: "base_gpu_model_marker_path", equals: gpu0043MarkerPath, name: "host.\(gpu0043LayerKey).base_gpu_model_marker_path", provenance: true)
        try requireString(layer, key: "derived_gpu_model_marker_path", equals: gpu0043MarkerPath, name: "host.\(gpu0043LayerKey).derived_gpu_model_marker_path", provenance: true)
        try requireString(layer, key: "base_gpu_model_marker_sha256", equals: try inventoryHash(baseEntries, path: gpu0043MarkerPath), name: "host.\(gpu0043LayerKey).base_gpu_model_marker_sha256", provenance: true)
        try requireString(layer, key: "derived_gpu_model_marker_sha256", equals: try inventoryHash(candidateEntries, path: gpu0043MarkerPath), name: "host.\(gpu0043LayerKey).derived_gpu_model_marker_sha256", provenance: true)
        try requireString(layer, key: "derived_gpu_model_marker_library_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "host.\(gpu0043LayerKey).derived_gpu_model_marker_library_sha256", provenance: true)
        try requireString(layer, key: "gpu_model_scope_marker_path", equals: gpu0043ScopeMarkerPath, name: "host.\(gpu0043LayerKey).gpu_model_scope_marker_path", provenance: true)
        try requireString(layer, key: "gpu_model_scope_marker_sha256", equals: try inventoryHash(candidateEntries, path: gpu0043ScopeMarkerPath), name: "host.\(gpu0043LayerKey).gpu_model_scope_marker_sha256", provenance: true)
        try requireString(layer, key: "gpu_model_scope_marker_schema", equals: gpu0043ScopeMarkerSchema, name: "host.\(gpu0043LayerKey).gpu_model_scope_marker_schema", provenance: true)
        try requireString(layer, key: "gpu_model_scope", equals: gpu0043Scope, name: "host.\(gpu0043LayerKey).gpu_model_scope", provenance: true)
        try requireString(layer, key: "target_packages_environment", equals: gpu0043TargetPackagesEnvironment, name: "host.\(gpu0043LayerKey).target_packages_environment", provenance: true)
        try requireString(layer, key: "identity_scope_environment", equals: gpu0043IdentityScopeEnvironment, name: "host.\(gpu0043LayerKey).identity_scope_environment", provenance: true)
        try requireString(layer, key: "candidate_receipt_path", equals: gpu0043ReceiptPath, name: "host.\(gpu0043LayerKey).candidate_receipt_path", provenance: true)
        try requireString(layer, key: "delta_provenance_path", equals: gpu0043DeltaPath, name: "host.\(gpu0043LayerKey).delta_provenance_path", provenance: true)
        try requireString(layer, key: "candidate_receipt_sha256", equals: try inventoryHash(candidateEntries, path: gpu0043ReceiptPath), name: "host.\(gpu0043LayerKey).candidate_receipt_sha256", provenance: true)
        _ = try requireSHA256(layer, key: "input_fingerprint_sha256", name: "host.\(gpu0043LayerKey).input_fingerprint_sha256", provenance: true)
        for key in ["host_gpu_required", "guest_preserved", "qa_only"] {
            try requireBoolProvenance(layer, key: key, equals: true, name: "host.\(gpu0043LayerKey).\(key)")
        }
        for key in ["software_rendering_fallback", "runtime_verified", "installation_performed", "runtime_launch", "production_rollout_accepted"] {
            try requireBoolProvenance(layer, key: key, equals: false, name: "host.\(gpu0043LayerKey).\(key)")
        }
        let packages = try gpu0043TargetPackageArray(layer["target_packages"], name: "host.\(gpu0043LayerKey).target_packages")
        let identity = try provenanceDictionary(layer["native_identity_lineage"], name: "host.\(gpu0043LayerKey).native_identity_lineage")
        try validateGPU0043Identity(identity, name: "host.\(gpu0043LayerKey).native_identity_lineage")
        return packages
    }

    private static func validateGPU0043ModelMarker(
        root: URL,
        entries: [String: ManagedAndroidSystemFile],
        expectedBackendSHA256: String,
        name: String
    ) throws {
        guard let entry = entries[gpu0043MarkerPath], entry.kind == .regular else {
            throw Error.invalidMarker("\(name) is missing")
        }
        let url = root.appendingPathComponent(gpu0043MarkerPath, isDirectory: false)
        try requireCurrentFileMatches(url, entry: entry, name: gpu0043MarkerPath)
        let marker = try object(at: url)
        try requireString(marker, key: "schema", equals: gpu0043MarkerSchema, name: "\(name).schema", marker: true)
        try requireString(marker, key: "backend", equals: gpu0043MarkerBackend, name: "\(name).backend", marker: true)
        guard let overrides = marker["overrides"] as? [String], Set(overrides) == gpu0043MarkerOverrides, overrides.count == gpu0043MarkerOverrides.count else {
            throw Error.invalidMarker("\(name).overrides")
        }
        guard let library = marker["library"] as? [String: Any] else {
            throw Error.invalidMarker("\(name).library")
        }
        try requireString(library, key: "path", equals: gpu0043MarkerLibraryPath, name: "\(name).library.path", marker: true)
        try requireString(library, key: "sha256", equals: expectedBackendSHA256, name: "\(name).library.sha256", marker: true)
    }

    private static func validateGPU0043ScopeMarker(
        root: URL,
        entries: [String: ManagedAndroidSystemFile],
        expectedBackendSHA256: String,
        name: String
    ) throws {
        guard let entry = entries[gpu0043ScopeMarkerPath], entry.kind == .regular else {
            throw Error.invalidMarker("\(name) is missing")
        }
        let url = root.appendingPathComponent(gpu0043ScopeMarkerPath, isDirectory: false)
        try requireCurrentFileMatches(url, entry: entry, name: gpu0043ScopeMarkerPath)
        let marker = try object(at: url)
        try requireString(marker, key: "schema", equals: gpu0043ScopeMarkerSchema, name: "\(name).schema", marker: true)
        try requireString(marker, key: "backend", equals: gpu0043MarkerBackend, name: "\(name).backend", marker: true)
        try requireString(marker, key: "scope", equals: gpu0043Scope, name: "\(name).scope", marker: true)
        try requireString(marker, key: "target_packages_environment", equals: gpu0043TargetPackagesEnvironment, name: "\(name).target_packages_environment", marker: true)
        try requireString(marker, key: "identity_scope_environment", equals: gpu0043IdentityScopeEnvironment, name: "\(name).identity_scope_environment", marker: true)
        try requireString(marker, key: "renderer_environment", equals: gpu0043RendererEnvironment, name: "\(name).renderer_environment", marker: true)
        try requireString(marker, key: "vendor_environment", equals: gpu0043VendorEnvironment, name: "\(name).vendor_environment", marker: true)
        try requireInteger(marker, key: "max_target_packages", equals: gpu0043MaxTargetPackages, name: "\(name).max_target_packages")
        try requireInteger(marker, key: "max_target_package_list_bytes", equals: gpu0043MaxTargetPackageListBytes, name: "\(name).max_target_package_list_bytes")
        guard let library = marker["library"] as? [String: Any] else {
            throw Error.invalidMarker("\(name).library")
        }
        try requireString(library, key: "path", equals: gpu0043MarkerLibraryPath, name: "\(name).library.path", marker: true)
        try requireString(library, key: "sha256", equals: expectedBackendSHA256, name: "\(name).library.sha256", marker: true)
    }

    private static func validateGPU0045MarkerBindingRecord(
        _ records: [String: Any],
        key: String,
        baseHash: String,
        candidateHash: String,
        name: String
    ) throws {
        let record = try dictionary(records[key], name: name)
        try requireString(record, key: "base_sha256", equals: baseHash, name: "\(name).base_sha256", delta: true)
        try requireString(record, key: "candidate_sha256", equals: candidateHash, name: "\(name).candidate_sha256", delta: true)
        guard baseHash.caseInsensitiveCompare(candidateHash) != .orderedSame else {
            throw Error.invalidDelta("\(name) must bind distinct base and candidate marker hashes")
        }
    }

    private static func requireGPU0043MarkerFieldsPreservedExceptLibrarySHA(
        baseRoot: URL,
        candidateRoot: URL,
        path: String,
        name: String
    ) throws {
        let baseMarker = try object(at: baseRoot.appendingPathComponent(path, isDirectory: false))
        let candidateMarker = try object(at: candidateRoot.appendingPathComponent(path, isDirectory: false))
        guard var baseLibrary = baseMarker["library"] as? [String: Any],
              var candidateLibrary = candidateMarker["library"] as? [String: Any] else {
            throw Error.invalidMarker("\(name).library")
        }
        guard baseLibrary["sha256"] is String,
              candidateLibrary["sha256"] is String else {
            throw Error.invalidMarker("\(name).library.sha256")
        }
        baseLibrary.removeValue(forKey: "sha256")
        candidateLibrary.removeValue(forKey: "sha256")
        var baseWithoutBinding = baseMarker
        var candidateWithoutBinding = candidateMarker
        baseWithoutBinding["library"] = baseLibrary
        candidateWithoutBinding["library"] = candidateLibrary
        try requireJSONEqual(
            baseWithoutBinding,
            candidateWithoutBinding,
            name: "\(name) fields other than library.sha256"
        )
    }

    private static func validateGPU0043Identity(_ identity: [String: Any], name: String) throws {
        try requireString(identity, key: "scope", equals: gpu0043Scope, name: "\(name).scope", provenance: true)
        try requireString(identity, key: "target_packages_environment", equals: gpu0043TargetPackagesEnvironment, name: "\(name).target_packages_environment", provenance: true)
        try requireString(identity, key: "scope_environment", equals: gpu0043IdentityScopeEnvironment, name: "\(name).scope_environment", provenance: true)
    }

    private static func gpu0043TargetPackageArray(_ value: Any?, name: String) throws -> [String] {
        guard let packages = value as? [String], !packages.isEmpty,
              packages.count <= gpu0043MaxTargetPackages,
              Set(packages).count == packages.count,
              packages.allSatisfy(isGPU0043PackageName) else {
            throw Error.invalidProvenance("\(name) must contain 1..\(gpu0043MaxTargetPackages) unique Android package names")
        }
        let bytes = packages.joined(separator: ":").data(using: .utf8)?.count ?? Int.max
        guard bytes <= gpu0043MaxTargetPackageListBytes else {
            throw Error.invalidProvenance("\(name) exceeds the package-list byte limit")
        }
        return packages
    }

    private static func isGPU0043PackageName(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 255 else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty else { return false }
            let scalars = part.unicodeScalars
            guard scalars.allSatisfy({ scalar in
                (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 90) ||
                (scalar.value >= 97 && scalar.value <= 122) ||
                scalar.value == 95
            }) else { return false }
            if index == 0 {
                guard let first = part.unicodeScalars.first,
                      (first.value >= 65 && first.value <= 90) ||
                      (first.value >= 97 && first.value <= 122) else {
                    return false
                }
            }
        }
        return true
    }

    private static func validateGPU0043Receipt(
        _ receipt: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> String {
        try requireString(receipt, key: "schema", equals: gpu0043ReceiptSchema, name: "gpu0043_receipt.schema", delta: true)
        try requireString(receipt, key: "candidate", equals: "GPU0043", name: "gpu0043_receipt.candidate", delta: true)
        try requireString(receipt, key: "status", equals: "built_candidate_external_incremental", name: "gpu0043_receipt.status", delta: true)
        try requireString(receipt, key: "scope_status", equals: "candidate_only_not_installed", name: "gpu0043_receipt.scope_status", delta: true)
        try requireNonEmptyString(receipt, key: "candidate_root", name: "gpu0043_receipt.candidate_root")
        try requireNonEmptyString(receipt, key: "created_at", name: "gpu0043_receipt.created_at")
        let fingerprint = try requireSHA256(receipt, key: "input_fingerprint_sha256", name: "gpu0043_receipt.input_fingerprint_sha256")

        let baseline = try dictionary(receipt["baseline_gpu0042"], name: "gpu0043_receipt.baseline_gpu0042")
        try requireString(baseline, key: "backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0043_receipt.baseline_gpu0042.backend_sha256", delta: true)
        try requireNonEmptyString(baseline, key: "candidate_root", name: "gpu0043_receipt.baseline_gpu0042.candidate_root")
        _ = try requireSHA256(baseline, key: "receipt_sha256", name: "gpu0043_receipt.baseline_gpu0042.receipt_sha256")

        let sourceInputs = try dictionary(receipt["source_inputs"], name: "gpu0043_receipt.source_inputs")
        for key in ["source_root", "gfxstream_project", "baseline_candidate", "baseline_closure"] {
            try requireNonEmptyString(sourceInputs, key: key, name: "gpu0043_receipt.source_inputs.\(key)")
        }
        let patch = try dictionary(receipt["patch"], name: "gpu0043_receipt.patch")
        try requireString(patch, key: "source_commit", equals: gpu0043SourceCommit, name: "gpu0043_receipt.patch.source_commit", delta: true)
        try requireString(patch, key: "project", equals: "hardware/google/gfxstream", name: "gpu0043_receipt.patch.project", delta: true)
        try requireNonEmptyString(patch, key: "path", name: "gpu0043_receipt.patch.path")
        _ = try requireSHA256(patch, key: "sha256", name: "gpu0043_receipt.patch.sha256")
        if patch["provenance_sha256"] != nil {
            _ = try requireSHA256(patch, key: "provenance_sha256", name: "gpu0043_receipt.patch.provenance_sha256")
        }
        let patchPaths = try stringArray(receiptArrayValue(patch["paths"], name: "gpu0043_receipt.patch.paths"), name: "gpu0043_receipt.patch.paths")
        guard Set(patchPaths).count == patchPaths.count,
              patchPaths.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("/") && !$0.contains("..") }) else {
            throw Error.invalidDelta("gpu0043_receipt.patch.paths contains unsafe or duplicate paths")
        }

        let closure = try dictionary(receipt["dependency_closure"], name: "gpu0043_receipt.dependency_closure")
        guard let memberCount = (closure["member_count"] as? NSNumber)?.intValue,
              memberCount > 0,
              let affectedCount = (closure["affected_count"] as? NSNumber)?.intValue,
              let reusedCount = (closure["reused_count"] as? NSNumber)?.intValue,
              affectedCount > 0, reusedCount >= 0,
              affectedCount + reusedCount == memberCount else {
            throw Error.invalidDelta("gpu0043_receipt.dependency_closure counts are not a complete dynamic partition")
        }
        let affected = try gpu0043MemberArray(closure["affected_members"], name: "gpu0043_receipt.dependency_closure.affected_members", allowEmpty: false)
        let reused = try gpu0043MemberArray(closure["reused_members"], name: "gpu0043_receipt.dependency_closure.reused_members", allowEmpty: true)
        guard affected.count == affectedCount,
              reused.count == reusedCount,
              Set(affected).isDisjoint(with: Set(reused)),
              Set(affected).union(reused).count == memberCount else {
            throw Error.invalidDelta("gpu0043_receipt.dependency_closure member partition is not complete")
        }
        let sourcePaths = try receiptStringDictionary(closure["source_relative_paths"], name: "gpu0043_receipt.dependency_closure.source_relative_paths")
        guard Set(sourcePaths.keys) == Set(affected).union(reused) else {
            throw Error.invalidDelta("gpu0043_receipt.dependency_closure.source_relative_paths does not cover the member partition")
        }
        guard let dependencyRecords = closure["dependency_records"] as? [String: Any],
              Set(dependencyRecords.keys) == Set(sourcePaths.keys) else {
            throw Error.invalidDelta("gpu0043_receipt.dependency_closure.dependency_records does not cover the member partition")
        }
        for (member, value) in dependencyRecords {
            guard let records = value as? [[String: Any]], !records.isEmpty else {
                throw Error.invalidDelta("gpu0043_receipt.dependency_closure.dependency_records.\(member) is empty")
            }
            for (index, record) in records.enumerated() {
                try requireNonEmptyString(record, key: "path", name: "gpu0043_receipt.dependency_closure.dependency_records.\(member)[\(index)].path")
                _ = try requireSHA256(record, key: "sha256", name: "gpu0043_receipt.dependency_closure.dependency_records.\(member)[\(index)].sha256")
                try requireNonEmptyString(record, key: "kind", name: "gpu0043_receipt.dependency_closure.dependency_records.\(member)[\(index)].kind")
                try requireNonNegativeInteger(record, key: "size_bytes", name: "gpu0043_receipt.dependency_closure.dependency_records.\(member)[\(index)].size_bytes")
            }
        }

        let archive = try dictionary(receipt["archive"], name: "gpu0043_receipt.archive")
        try requireInteger(archive, key: "member_count", equals: memberCount, name: "gpu0043_receipt.archive.member_count")
        try requireString(archive, key: "status", equals: "verified", name: "gpu0043_receipt.archive.status", delta: true)
        _ = try requireSHA256(archive, key: "sha256", name: "gpu0043_receipt.archive.sha256")
        try requirePositiveInteger(archive, key: "size_bytes", name: "gpu0043_receipt.archive.size_bytes")
        let archiveMembers = try gpu0043MemberArray(archive["members"], name: "gpu0043_receipt.archive.members", allowEmpty: false)
        guard archiveMembers.count == memberCount, Set(archiveMembers) == Set(affected).union(reused) else {
            throw Error.invalidDelta("gpu0043_receipt.archive.members does not match the dynamic member partition")
        }
        try requireNonEmptyString(archive, key: "path", name: "gpu0043_receipt.archive.path")

        let compileResults = try array(receipt["compile_results"], name: "gpu0043_receipt.compile_results")
        guard compileResults.count == memberCount else {
            throw Error.invalidDelta("gpu0043_receipt.compile_results does not cover every archive member")
        }
        var compileMembers = Set<String>()
        for (index, result) in compileResults.enumerated() {
            let prefix = "gpu0043_receipt.compile_results[\(index)]"
            let member = try nonEmptyString(result["member"], name: "\(prefix).member")
            guard compileMembers.insert(member).inserted, Set(archiveMembers).contains(member) else {
                throw Error.invalidDelta("\(prefix).member is duplicated or outside archive.members")
            }
            try requireNonEmptyString(result, key: "object", name: "\(prefix).object")
            _ = try requireSHA256(result, key: "object_sha256", name: "\(prefix).object_sha256")
            try requireNonEmptyString(result, key: "depfile", name: "\(prefix).depfile")
            _ = try requireSHA256(result, key: "depfile_sha256", name: "\(prefix).depfile_sha256")
            try requireNonEmptyString(result, key: "status", name: "\(prefix).status")
            if affected.contains(member) {
                guard let dependencies = result["postimage_dependencies"] as? [String], !dependencies.isEmpty else {
                    throw Error.invalidDelta("\(prefix).postimage_dependencies is missing")
                }
            }
        }
        guard compileMembers == Set(archiveMembers) else {
            throw Error.invalidDelta("gpu0043_receipt.compile_results members do not match archive.members")
        }
        let evidence = try stringArray(receiptArrayValue(receipt["postimage_dependency_evidence"], name: "gpu0043_receipt.postimage_dependency_evidence"), name: "gpu0043_receipt.postimage_dependency_evidence")
        guard Set(evidence) == Set(patchPaths) else {
            throw Error.invalidDelta("gpu0043_receipt.postimage_dependency_evidence does not cover patch paths")
        }

        let reuse = try dictionary(receipt["reuse_proof"], name: "gpu0043_receipt.reuse_proof")
        try requireBool(reuse, key: "eligible", equals: true, name: "gpu0043_receipt.reuse_proof.eligible", delta: true)
        try requireBool(reuse, key: "full_engine_build", equals: false, name: "gpu0043_receipt.reuse_proof.full_engine_build", delta: true)
        guard let failures = reuse["failures"] as? [Any], failures.isEmpty else {
            throw Error.invalidDelta("gpu0043_receipt.reuse_proof.failures must be empty")
        }
        let reusedProof = try gpu0043MemberArray(reuse["reused_members"], name: "gpu0043_receipt.reuse_proof.reused_members", allowEmpty: true)
        guard Set(reusedProof) == Set(reused) else {
            throw Error.invalidDelta("gpu0043_receipt.reuse_proof.reused_members does not match the closure")
        }

        let verification = try dictionary(receipt["verification"], name: "gpu0043_receipt.verification")
        try requireBool(verification, key: "full_engine_build", equals: false, name: "gpu0043_receipt.verification.full_engine_build", delta: true)
        try requireBool(verification, key: "software_rendering_fallback", equals: false, name: "gpu0043_receipt.verification.software_rendering_fallback", delta: true)
        try requireBool(verification, key: "vm_adb_gui_performed", equals: false, name: "gpu0043_receipt.verification.vm_adb_gui_performed", delta: true)
        try requireBool(verification, key: "dynamic_depfile_closure", equals: true, name: "gpu0043_receipt.verification.dynamic_depfile_closure", delta: true)

        let link = try dictionary(receipt["link"], name: "gpu0043_receipt.link")
        try requireString(link, key: "status", equals: "verified", name: "gpu0043_receipt.link.status", delta: true)
        try requireNonEmptyString(link, key: "path", name: "gpu0043_receipt.link.path")
        try requireString(link, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0043_receipt.link.sha256", delta: true)
        try requireInteger(link, key: "size_bytes", equals: Int(candidateEntries[backendPath]?.size ?? 0), name: "gpu0043_receipt.link.size_bytes")
        let baseBackendSHA = try inventoryHash(baseEntries, path: backendPath)
        let candidateBackendSHA = try inventoryHash(candidateEntries, path: backendPath)
        guard baseBackendSHA.caseInsensitiveCompare(candidateBackendSHA) != .orderedSame else {
            throw Error.invalidDelta("gpu0043 candidate backend must differ from GPU0042")
        }

        let identity = try provenanceDictionary(receipt["native_identity_lineage"], name: "gpu0043_receipt.native_identity_lineage")
        try validateGPU0043Identity(identity, name: "gpu0043_receipt.native_identity_lineage")
        _ = candidate
        return fingerprint
    }

    private static func gpu0043MemberArray(_ value: Any?, name: String, allowEmpty: Bool) throws -> [String] {
        guard let members = value as? [String], (allowEmpty || !members.isEmpty),
              members.allSatisfy({ $0.hasSuffix(".o") && !$0.isEmpty }),
              Set(members).count == members.count else {
            throw Error.invalidDelta("\(name) must contain unique object members")
        }
        return members
    }

    private static func validateGPU0043Delta(
        _ delta: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        existing: AndroidRuntimeDistributionIdentity,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseHostPath: String,
        targetPackages: [String],
        receipt: [String: Any],
        receiptFingerprint: String
    ) throws {
        try requireString(delta, key: "schema", equals: gpu0043DeltaSchema, name: "gpu0043_delta.schema", delta: true)
        try requireString(delta, key: "status", equals: "candidate_only_not_installed", name: "gpu0043_delta.status", delta: true)
        try requireString(delta, key: "release_id", equals: candidate.releaseID, name: "gpu0043_delta.release_id", delta: true)
        try requireString(delta, key: "base_release_id", equals: base.releaseID, name: "gpu0043_delta.base_release_id", delta: true)
        let baseSystem = try dictionary(delta["base_system"], name: "gpu0043_delta.base_system")
        try requireNonEmptyString(baseSystem, key: "path", name: "gpu0043_delta.base_system.path")
        try requireString(baseSystem, key: "manifest_sha256", equals: base.manifestSHA256, name: "gpu0043_delta.base_system.manifest_sha256", delta: true)
        try requireString(baseSystem, key: "host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0043_delta.base_system.host_provenance_sha256", delta: true)
        try requireString(baseSystem, key: "backend_path", equals: backendPath, name: "gpu0043_delta.base_system.backend_path", delta: true)
        try requireString(baseSystem, key: "backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0043_delta.base_system.backend_sha256", delta: true)
        try requireString(baseSystem, key: "gpu0042_receipt_path", equals: gpu0042ReceiptPath, name: "gpu0043_delta.base_system.gpu0042_receipt_path", delta: true)
        try requireString(baseSystem, key: "gpu0042_receipt_sha256", equals: try inventoryHash(baseEntries, path: gpu0042ReceiptPath), name: "gpu0043_delta.base_system.gpu0042_receipt_sha256", delta: true)
        try requireString(baseSystem, key: "gpu0042_delta_path", equals: gpu0042DeltaPath, name: "gpu0043_delta.base_system.gpu0042_delta_path", delta: true)
        try requireString(baseSystem, key: "gpu0042_delta_sha256", equals: try inventoryHash(baseEntries, path: gpu0042DeltaPath), name: "gpu0043_delta.base_system.gpu0042_delta_sha256", delta: true)

        let backend = try dictionary(delta["candidate_backend"], name: "gpu0043_delta.candidate_backend")
        try requireString(backend, key: "path", equals: backendPath, name: "gpu0043_delta.candidate_backend.path", delta: true)
        try requireString(backend, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0043_delta.candidate_backend.sha256", delta: true)
        guard let bytes = backend["bytes"] as? NSNumber,
              bytes.int64Value == Int64(candidateEntries[backendPath]?.size ?? 0) else {
            throw Error.inventoryMismatch("gpu0043_delta.candidate_backend.bytes does not match candidate backend inventory")
        }

        let candidateHost = try dictionary(delta["candidate_host_provenance"], name: "gpu0043_delta.candidate_host_provenance")
        try requireString(candidateHost, key: "path", equals: baseHostPath, name: "gpu0043_delta.candidate_host_provenance.path", delta: true)
        try requireString(candidateHost, key: "base_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0043_delta.candidate_host_provenance.base_sha256", delta: true)
        try requireString(candidateHost, key: "candidate_sha256", equals: try inventoryHash(candidateEntries, path: baseHostPath), name: "gpu0043_delta.candidate_host_provenance.candidate_sha256", delta: true)

        let model = try dictionary(delta["candidate_gpu_model_marker"], name: "gpu0043_delta.candidate_gpu_model_marker")
        try requireString(model, key: "path", equals: gpu0043MarkerPath, name: "gpu0043_delta.candidate_gpu_model_marker.path", delta: true)
        try requireString(model, key: "schema", equals: gpu0043MarkerSchema, name: "gpu0043_delta.candidate_gpu_model_marker.schema", delta: true)
        try requireString(model, key: "backend", equals: gpu0043MarkerBackend, name: "gpu0043_delta.candidate_gpu_model_marker.backend", delta: true)
        try requireString(model, key: "library_path", equals: gpu0043MarkerLibraryPath, name: "gpu0043_delta.candidate_gpu_model_marker.library_path", delta: true)
        try requireString(model, key: "library_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0043_delta.candidate_gpu_model_marker.library_sha256", delta: true)
        try requireString(model, key: "sha256", equals: try inventoryHash(candidateEntries, path: gpu0043MarkerPath), name: "gpu0043_delta.candidate_gpu_model_marker.sha256", delta: true)
        try requireString(model, key: "base_sha256", equals: try inventoryHash(baseEntries, path: gpu0043MarkerPath), name: "gpu0043_delta.candidate_gpu_model_marker.base_sha256", delta: true)
        let modelOverrides = try stringArray(model["overrides"], name: "gpu0043_delta.candidate_gpu_model_marker.overrides")
        guard modelOverrides.count == gpu0043MarkerOverrides.count, Set(modelOverrides) == gpu0043MarkerOverrides else {
            throw Error.invalidDelta("gpu0043_delta.candidate_gpu_model_marker.overrides is not the reviewed pair")
        }

        let scope = try dictionary(delta["candidate_gpu_model_scope_marker"], name: "gpu0043_delta.candidate_gpu_model_scope_marker")
        try requireString(scope, key: "path", equals: gpu0043ScopeMarkerPath, name: "gpu0043_delta.candidate_gpu_model_scope_marker.path", delta: true)
        try requireString(scope, key: "schema", equals: gpu0043ScopeMarkerSchema, name: "gpu0043_delta.candidate_gpu_model_scope_marker.schema", delta: true)
        try requireString(scope, key: "scope", equals: gpu0043Scope, name: "gpu0043_delta.candidate_gpu_model_scope_marker.scope", delta: true)
        try requireString(scope, key: "sha256", equals: try inventoryHash(candidateEntries, path: gpu0043ScopeMarkerPath), name: "gpu0043_delta.candidate_gpu_model_scope_marker.sha256", delta: true)
        try requireString(scope, key: "library_path", equals: gpu0043MarkerLibraryPath, name: "gpu0043_delta.candidate_gpu_model_scope_marker.library_path", delta: true)
        try requireString(scope, key: "library_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0043_delta.candidate_gpu_model_scope_marker.library_sha256", delta: true)
        try requireString(scope, key: "target_packages_environment", equals: gpu0043TargetPackagesEnvironment, name: "gpu0043_delta.candidate_gpu_model_scope_marker.target_packages_environment", delta: true)
        try requireString(scope, key: "identity_scope_environment", equals: gpu0043IdentityScopeEnvironment, name: "gpu0043_delta.candidate_gpu_model_scope_marker.identity_scope_environment", delta: true)
        try requireString(scope, key: "renderer_environment", equals: gpu0043RendererEnvironment, name: "gpu0043_delta.candidate_gpu_model_scope_marker.renderer_environment", delta: true)
        try requireString(scope, key: "vendor_environment", equals: gpu0043VendorEnvironment, name: "gpu0043_delta.candidate_gpu_model_scope_marker.vendor_environment", delta: true)
        try requireInteger(scope, key: "max_target_packages", equals: gpu0043MaxTargetPackages, name: "gpu0043_delta.candidate_gpu_model_scope_marker.max_target_packages")
        try requireInteger(scope, key: "max_target_package_list_bytes", equals: gpu0043MaxTargetPackageListBytes, name: "gpu0043_delta.candidate_gpu_model_scope_marker.max_target_package_list_bytes")
        let deltaPackages = try gpu0043TargetPackageArray(scope["target_packages"], name: "gpu0043_delta.candidate_gpu_model_scope_marker.target_packages")
        guard deltaPackages == targetPackages else {
            throw Error.invalidDelta("GPU0043 target package list differs between host layer and delta")
        }

        let candidateReceipt = try dictionary(delta["candidate_receipt"], name: "gpu0043_delta.candidate_receipt")
        try requireString(candidateReceipt, key: "path", equals: gpu0043ReceiptPath, name: "gpu0043_delta.candidate_receipt.path", delta: true)
        try requireString(candidateReceipt, key: "schema", equals: gpu0043ReceiptSchema, name: "gpu0043_delta.candidate_receipt.schema", delta: true)
        try requireString(candidateReceipt, key: "sha256", equals: try inventoryHash(candidateEntries, path: gpu0043ReceiptPath), name: "gpu0043_delta.candidate_receipt.sha256", delta: true)
        try requireString(candidateReceipt, key: "input_fingerprint_sha256", equals: receiptFingerprint, name: "gpu0043_delta.candidate_receipt.input_fingerprint_sha256", delta: true)
        try requireNonEmptyString(candidateReceipt, key: "external_receipt_path", name: "gpu0043_delta.candidate_receipt.external_receipt_path")
        try requireNonEmptyString(candidateReceipt, key: "candidate_root", name: "gpu0043_delta.candidate_receipt.candidate_root")

        let identity = try provenanceDictionary(delta["native_identity_lineage"], name: "gpu0043_delta.native_identity_lineage")
        let receiptIdentity = try provenanceDictionary(receipt["native_identity_lineage"], name: "gpu0043_receipt.native_identity_lineage")
        try validateGPU0043Identity(identity, name: "gpu0043_delta.native_identity_lineage")
        try requireJSONEqual(identity, receiptIdentity, name: "GPU0043 native identity lineage")

        let preserved = try dictionary(delta["preserved_gpu0042_lineage"], name: "gpu0043_delta.preserved_gpu0042_lineage")
        try requireString(preserved, key: "receipt_path", equals: gpu0042ReceiptPath, name: "gpu0043_delta.preserved_gpu0042_lineage.receipt_path", delta: true)
        try requireString(preserved, key: "receipt_sha256", equals: try inventoryHash(baseEntries, path: gpu0042ReceiptPath), name: "gpu0043_delta.preserved_gpu0042_lineage.receipt_sha256", delta: true)
        try requireString(preserved, key: "delta_path", equals: gpu0042DeltaPath, name: "gpu0043_delta.preserved_gpu0042_lineage.delta_path", delta: true)
        try requireString(preserved, key: "delta_sha256", equals: try inventoryHash(baseEntries, path: gpu0042DeltaPath), name: "gpu0043_delta.preserved_gpu0042_lineage.delta_sha256", delta: true)

        let clone = try dictionary(delta["clone"], name: "gpu0043_delta.clone")
        try requireString(clone, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "gpu0043_delta.clone.base_manifest_sha256", delta: true)
        try requireBool(clone, key: "base_guest_unchanged", equals: true, name: "gpu0043_delta.clone.base_guest_unchanged", delta: true)
        try requireBool(clone, key: "canonical_package_mutated", equals: false, name: "gpu0043_delta.clone.canonical_package_mutated", delta: true)
        try requireNonEmptyString(clone, key: "base_package_path", name: "gpu0043_delta.clone.base_package_path")
        try requireNonEmptyString(clone, key: "method", name: "gpu0043_delta.clone.method")

        let policy = try dictionary(delta["policy"], name: "gpu0043_delta.policy")
        for key in ["canonical_system_mutated", "canonical_receipts_mutated", "guest_files_changed", "installation_performed", "production_rollout_accepted", "runtime_launched", "vm_started", "adb_used", "gui_used", "software_rendering_fallback"] {
            try requireBool(policy, key: key, equals: false, name: "gpu0043_delta.policy.\(key)", delta: true)
        }
        for key in ["base_engine_lineage_preserved", "base_guest_preserved", "host_gpu_required"] {
            try requireBool(policy, key: key, equals: true, name: "gpu0043_delta.policy.\(key)", delta: true)
        }
        let qa = try dictionary(delta["qa_gate"], name: "gpu0043_delta.qa_gate")
        try requireBool(qa, key: "production_rollout", equals: false, name: "gpu0043_delta.qa_gate.production_rollout", delta: true)
        try requireString(qa, key: "scope", equals: gpu0043Scope, name: "gpu0043_delta.qa_gate.scope", delta: true)
        try requireString(qa, key: "target_packages_environment", equals: gpu0043TargetPackagesEnvironment, name: "gpu0043_delta.qa_gate.target_packages_environment", delta: true)
        try requireString(qa, key: "identity_scope_environment", equals: gpu0043IdentityScopeEnvironment, name: "gpu0043_delta.qa_gate.identity_scope_environment", delta: true)
        guard try gpu0043TargetPackageArray(qa["target_packages"], name: "gpu0043_delta.qa_gate.target_packages") == targetPackages else {
            throw Error.invalidDelta("GPU0043 qa_gate target package list differs from the host layer")
        }

        let changed = try stringArray(delta["changed_paths"], name: "gpu0043_delta.changed_paths")
        let expectedChanged: Set<String> = [
            backendPath,
            gpu0043MarkerPath,
            gpu0043ScopeMarkerPath,
            baseHostPath,
            gpu0043ReceiptPath,
            gpu0043DeltaPath,
            ManagedAndroidSystem.manifestFilename,
        ]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.invalidDelta("changed_paths is not the reviewed GPU0043 host-only path set")
        }
        let limitations = try stringArray(delta["limitations"], name: "gpu0043_delta.limitations")
        guard !limitations.isEmpty else {
            throw Error.invalidDelta("gpu0043_delta.limitations must describe candidate-only scope")
        }
        _ = candidate
    }

    /// Review the GPU0042 incremental backend candidate over the accepted
    /// GPU0041 package.  GPU0041 already contains the historical IOSurface
    /// delta, therefore that record is lineage which must be preserved rather
    /// than a newly introduced IOSurface update.  This branch is intentionally
    /// independent of `reviewIOSurfaceTransportUpdate` and only authorizes the
    /// four legacy inventory changes, or the five inventory changes in the
    /// marker-bound GPU0042 system delta.
    private static func reviewGPU0042Update(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> Review {
        try requireEqual(base.releaseID, gpu0041BaseReleaseID, field: "gpu0042.base.release_id")
        guard candidate.releaseID.hasPrefix("gpu0042-") else {
            throw Error.invalidProvenance(
                "gpu0042 candidate release_id must use the reviewed gpu0042- prefix"
            )
        }

        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }

        // The accepted GPU0041 evidence and the historical IOSurface delta
        // are all retained byte-for-byte.  In particular, the historical
        // IOSurface layer's old backend digest is not compared with the new
        // backend; it is an ancestor record, not the current candidate proof.
        try requirePreservedGPU0041Lineage(
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )

        let baseHostURL = base.root.appendingPathComponent(baseHostPath, isDirectory: false)
        let candidateHostURL = candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false)
        let baseHost = try object(at: baseHostURL)
        let candidateHost = try object(at: candidateHostURL)
        guard baseHost[gpu0042LayerKey] == nil else {
            throw Error.invalidProvenance(
                "the base package already contains a GPU0042 host layer"
            )
        }
        try requireHostFieldsPreserved(
            base: baseHost,
            candidate: candidateHost,
            excluding: [gpu0042LayerKey]
        )

        let layer = try provenanceDictionary(
            candidateHost[gpu0042LayerKey],
            name: "host.\(gpu0042LayerKey)"
        )
        let markerChanged = baseEntries[gpu0042MarkerPath] != candidateEntries[gpu0042MarkerPath]
        let markerContract = gpu0042MarkerLayerKeys.contains { layer[$0] != nil } || markerChanged
        try validateGPU0042HostLayer(
            layer,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            markerContract: markerContract
        )
        try requireCurrentFileMatches(
            candidateHostURL,
            entry: candidateEntries[candidateHostPath],
            name: candidateHostPath
        )

        guard let deltaEntry = candidateEntries[gpu0042DeltaPath],
              deltaEntry.kind == .regular,
              baseEntries[gpu0042DeltaPath] == nil else {
            throw Error.invalidProvenance(
                "\(gpu0042DeltaPath) must be a new regular file in the candidate package"
            )
        }
        guard let receiptEntry = candidateEntries[gpu0042ReceiptPath],
              receiptEntry.kind == .regular,
              baseEntries[gpu0042ReceiptPath] == nil else {
            throw Error.invalidProvenance(
                "\(gpu0042ReceiptPath) must be a new regular file in the candidate package"
            )
        }

        let deltaURL = candidate.root.appendingPathComponent(gpu0042DeltaPath, isDirectory: false)
        let delta = try object(at: deltaURL)
        try requireCurrentFileMatches(deltaURL, entry: deltaEntry, name: gpu0042DeltaPath)
        try validateGPU0042Delta(
            delta,
            base: base,
            candidate: candidate,
            existing: existing,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseHostPath: baseHostPath,
            markerContract: markerContract
        )

        let receiptURL = candidate.root.appendingPathComponent(gpu0042ReceiptPath, isDirectory: false)
        let receipt = try object(at: receiptURL)
        try requireCurrentFileMatches(receiptURL, entry: receiptEntry, name: gpu0042ReceiptPath)
        try validateGPU0042Receipt(
            receipt,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )
        let receiptFence = try dictionary(receipt["input_fence"], name: "gpu0042_receipt.input_fence")
        let receiptFenceSHA = try nonEmptyString(
            receiptFence["postlink_sha256"],
            name: "gpu0042_receipt.input_fence.postlink_sha256"
        )
        try requireString(
            layer,
            key: "input_fingerprint_sha256",
            equals: receiptFenceSHA,
            name: "host.\(gpu0042LayerKey).input_fingerprint_sha256",
            provenance: true
        )
        let deltaReceipt = try dictionary(delta["candidate_receipt"], name: "gpu0042_delta.candidate_receipt")
        try requireString(
            deltaReceipt,
            key: "input_fingerprint_sha256",
            equals: receiptFenceSHA,
            name: "gpu0042_delta.candidate_receipt.input_fingerprint_sha256",
            delta: true
        )

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter {
            baseEntries[$0] != candidateEntries[$0]
        }
        let expectedChanged: Set<String> = markerContract
            ? [backendPath, gpu0042MarkerPath, baseHostPath, gpu0042DeltaPath, gpu0042ReceiptPath]
            : [backendPath, baseHostPath, gpu0042DeltaPath, gpu0042ReceiptPath]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.inventoryMismatch(
                "only the reviewed GPU0042 host paths may differ; got \(changed.sorted())"
            )
        }
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(layer["derived_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch(
                "candidate backend inventory does not match derived_gpu_model_0042_layer"
            )
        }

        return Review(
            from: existing,
            to: candidate.runtimeDistributionIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    private static func requirePreservedGPU0041Lineage(
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        let preservedPaths = [
            gpu0041DeltaPath,
            gpu0041ReceiptPath,
            iosurfaceDeltaPath,
        ]
        for path in preservedPaths {
            guard let baseEntry = baseEntries[path],
                  let candidateEntry = candidateEntries[path],
                  baseEntry.kind == .regular,
                  candidateEntry.kind == .regular,
                  baseEntry == candidateEntry else {
                throw Error.inventoryMismatch(
                    "preserved GPU0041/Iosurface lineage changed or is missing: \(path)"
                )
            }
            try requireCurrentFileMatches(
                base.root.appendingPathComponent(path, isDirectory: false),
                entry: baseEntry,
                name: "base.\(path)"
            )
            try requireCurrentFileMatches(
                candidate.root.appendingPathComponent(path, isDirectory: false),
                entry: candidateEntry,
                name: "candidate.\(path)"
            )
        }
        guard baseEntries[gpu0042DeltaPath] == nil,
              baseEntries[gpu0042ReceiptPath] == nil else {
            throw Error.invalidProvenance(
                "GPU0042 delta and receipt must not already exist in the GPU0041 base"
            )
        }
    }

    private static func validateGPU0042HostLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        markerContract: Bool
    ) throws {
        try requireString(layer, key: "schema", equals: gpu0042LayerSchema, name: "host.\(gpu0042LayerKey).schema", provenance: true)
        try requireString(layer, key: "release_id", equals: candidate.releaseID, name: "host.\(gpu0042LayerKey).release_id", provenance: true)
        try requireString(layer, key: "base_release_id", equals: base.releaseID, name: "host.\(gpu0042LayerKey).base_release_id", provenance: true)
        try requireString(layer, key: "base_manifest_sha256", equals: base.manifestSHA256, name: "host.\(gpu0042LayerKey).base_manifest_sha256", provenance: true)
        try requireString(layer, key: "base_host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "host.\(gpu0042LayerKey).base_host_provenance_sha256", provenance: true)
        try requireString(layer, key: "base_backend_path", equals: backendPath, name: "host.\(gpu0042LayerKey).base_backend_path", provenance: true)
        try requireString(layer, key: "derived_backend_path", equals: backendPath, name: "host.\(gpu0042LayerKey).derived_backend_path", provenance: true)
        try requireString(layer, key: "delta_provenance_path", equals: gpu0042DeltaPath, name: "host.\(gpu0042LayerKey).delta_provenance_path", provenance: true)
        try requireString(layer, key: "candidate_receipt_path", equals: gpu0042ReceiptPath, name: "host.\(gpu0042LayerKey).candidate_receipt_path", provenance: true)
        try requireString(layer, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.\(gpu0042LayerKey).base_backend_sha256", provenance: true)
        try requireString(layer, key: "derived_backend_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "host.\(gpu0042LayerKey).derived_backend_sha256", provenance: true)
        try requireString(layer, key: "candidate_receipt_sha256", equals: try inventoryHash(candidateEntries, path: gpu0042ReceiptPath), name: "host.\(gpu0042LayerKey).candidate_receipt_sha256", provenance: true)
        _ = try requireSHA256(layer, key: "input_fingerprint_sha256", name: "host.\(gpu0042LayerKey).input_fingerprint_sha256", provenance: true)

        if markerContract {
            try requireString(layer, key: "base_gpu_model_marker_path", equals: gpu0042MarkerPath, name: "host.\(gpu0042LayerKey).base_gpu_model_marker_path", provenance: true)
            try requireString(layer, key: "derived_gpu_model_marker_path", equals: gpu0042MarkerPath, name: "host.\(gpu0042LayerKey).derived_gpu_model_marker_path", provenance: true)
            try requireString(
                layer,
                key: "base_gpu_model_marker_sha256",
                equals: try inventoryHash(baseEntries, path: gpu0042MarkerPath),
                name: "host.\(gpu0042LayerKey).base_gpu_model_marker_sha256",
                provenance: true
            )
            try requireString(
                layer,
                key: "derived_gpu_model_marker_sha256",
                equals: try inventoryHash(candidateEntries, path: gpu0042MarkerPath),
                name: "host.\(gpu0042LayerKey).derived_gpu_model_marker_sha256",
                provenance: true
            )
            try requireString(
                layer,
                key: "derived_gpu_model_marker_library_sha256",
                equals: try inventoryHash(candidateEntries, path: backendPath),
                name: "host.\(gpu0042LayerKey).derived_gpu_model_marker_library_sha256",
                provenance: true
            )
        } else if gpu0042MarkerLayerKeys.contains(where: { layer[$0] != nil }) {
            throw Error.invalidProvenance(
                "host.\(gpu0042LayerKey) contains a partial GPU model marker contract"
            )
        }

        for key in ["guest_preserved", "host_gpu_required", "qa_only"] {
            try requireBoolProvenance(layer, key: key, equals: true, name: "host.\(gpu0042LayerKey).\(key)")
        }
        for key in ["installation_performed", "production_rollout_accepted", "runtime_launch", "runtime_verified", "software_rendering_fallback"] {
            try requireBoolProvenance(layer, key: key, equals: false, name: "host.\(gpu0042LayerKey).\(key)")
        }
        let environment = try provenanceDictionary(
            layer["diagnostics_environment"],
            name: "host.\(gpu0042LayerKey).diagnostics_environment"
        )
        try requireString(
            environment,
            key: "MEOMEOPLAYER_IOSURFACE",
            equals: "1",
            name: "host.\(gpu0042LayerKey).diagnostics_environment.MEOMEOPLAYER_IOSURFACE",
            provenance: true
        )
    }

    private static func validateGPU0042Delta(
        _ delta: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        existing: AndroidRuntimeDistributionIdentity,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseHostPath: String,
        markerContract: Bool
    ) throws {
        try requireString(delta, key: "schema", equals: gpu0042DeltaSchema, name: "gpu0042_delta.schema", delta: true)
        try requireString(delta, key: "release_id", equals: candidate.releaseID, name: "gpu0042_delta.release_id", delta: true)
        try requireString(delta, key: "base_release_id", equals: base.releaseID, name: "gpu0042_delta.base_release_id", delta: true)
        try requireString(delta, key: "status", equals: "candidate_only_not_installed", name: "gpu0042_delta.status", delta: true)

        let baseSystem = try dictionary(delta["base_system"], name: "gpu0042_delta.base_system")
        try requireString(baseSystem, key: "backend_path", equals: backendPath, name: "gpu0042_delta.base_system.backend_path", delta: true)
        try requireString(baseSystem, key: "backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "gpu0042_delta.base_system.backend_sha256", delta: true)
        try requireString(baseSystem, key: "host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0042_delta.base_system.host_provenance_sha256", delta: true)
        try requireString(baseSystem, key: "manifest_sha256", equals: base.manifestSHA256, name: "gpu0042_delta.base_system.manifest_sha256", delta: true)
        try requireNonEmptyString(baseSystem, key: "path", name: "gpu0042_delta.base_system.path")

        let backend = try dictionary(delta["candidate_backend"], name: "gpu0042_delta.candidate_backend")
        try requireString(backend, key: "path", equals: backendPath, name: "gpu0042_delta.candidate_backend.path", delta: true)
        try requireString(backend, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0042_delta.candidate_backend.sha256", delta: true)
        guard let backendBytes = backend["bytes"] as? NSNumber,
              backendBytes.int64Value == Int64(candidateEntries[backendPath]?.size ?? 0) else {
            throw Error.inventoryMismatch("gpu0042_delta.candidate_backend.bytes does not match candidate backend inventory")
        }

        let candidateHost = try dictionary(delta["candidate_host_provenance"], name: "gpu0042_delta.candidate_host_provenance")
        try requireString(candidateHost, key: "path", equals: baseHostPath, name: "gpu0042_delta.candidate_host_provenance.path", delta: true)
        try requireString(candidateHost, key: "base_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "gpu0042_delta.candidate_host_provenance.base_sha256", delta: true)
        try requireString(candidateHost, key: "candidate_sha256", equals: try inventoryHash(candidateEntries, path: baseHostPath), name: "gpu0042_delta.candidate_host_provenance.candidate_sha256", delta: true)

        let candidateReceipt = try dictionary(delta["candidate_receipt"], name: "gpu0042_delta.candidate_receipt")
        try requireString(candidateReceipt, key: "path", equals: gpu0042ReceiptPath, name: "gpu0042_delta.candidate_receipt.path", delta: true)
        try requireString(candidateReceipt, key: "schema", equals: gpu0042ReceiptSchema, name: "gpu0042_delta.candidate_receipt.schema", delta: true)
        try requireString(candidateReceipt, key: "sha256", equals: try inventoryHash(candidateEntries, path: gpu0042ReceiptPath), name: "gpu0042_delta.candidate_receipt.sha256", delta: true)
        _ = try requireSHA256(candidateReceipt, key: "input_fingerprint_sha256", name: "gpu0042_delta.candidate_receipt.input_fingerprint_sha256")
        try requireNonEmptyString(candidateReceipt, key: "candidate_root", name: "gpu0042_delta.candidate_receipt.candidate_root")
        try requireNonEmptyString(candidateReceipt, key: "external_receipt_path", name: "gpu0042_delta.candidate_receipt.external_receipt_path")

        if markerContract {
            let markerRecord = try dictionary(
                delta["candidate_gpu_model_marker"],
                name: "gpu0042_delta.candidate_gpu_model_marker"
            )
            try requireString(
                markerRecord,
                key: "path",
                equals: gpu0042MarkerPath,
                name: "gpu0042_delta.candidate_gpu_model_marker.path",
                delta: true
            )
            try requireString(
                markerRecord,
                key: "sha256",
                equals: try inventoryHash(candidateEntries, path: gpu0042MarkerPath),
                name: "gpu0042_delta.candidate_gpu_model_marker.sha256",
                delta: true
            )
            try requireString(
                markerRecord,
                key: "schema",
                equals: gpu0042MarkerSchema,
                name: "gpu0042_delta.candidate_gpu_model_marker.schema",
                delta: true
            )
            try requireString(
                markerRecord,
                key: "backend",
                equals: gpu0042MarkerBackend,
                name: "gpu0042_delta.candidate_gpu_model_marker.backend",
                delta: true
            )
            let declaredOverrides = try stringArray(
                markerRecord["overrides"],
                name: "gpu0042_delta.candidate_gpu_model_marker.overrides"
            )
            guard declaredOverrides.count == gpu0042MarkerOverrides.count,
                  Set(declaredOverrides) == gpu0042MarkerOverrides else {
                throw Error.invalidDelta(
                    "gpu0042_delta.candidate_gpu_model_marker.overrides must be exactly GL_RENDERER and GL_VENDOR"
                )
            }
            try requireString(
                markerRecord,
                key: "library_path",
                equals: gpu0042MarkerLibraryPath,
                name: "gpu0042_delta.candidate_gpu_model_marker.library_path",
                delta: true
            )
            try requireString(
                markerRecord,
                key: "library_sha256",
                equals: try inventoryHash(candidateEntries, path: backendPath),
                name: "gpu0042_delta.candidate_gpu_model_marker.library_sha256",
                delta: true
            )
            try requireString(
                markerRecord,
                key: "base_sha256",
                equals: try inventoryHash(baseEntries, path: gpu0042MarkerPath),
                name: "gpu0042_delta.candidate_gpu_model_marker.base_sha256",
                delta: true
            )

            let markerURL = candidate.root.appendingPathComponent(gpu0042MarkerPath, isDirectory: false)
            let marker = try object(at: markerURL)
            try requireCurrentFileMatches(
                markerURL,
                entry: candidateEntries[gpu0042MarkerPath],
                name: gpu0042MarkerPath
            )
            try requireString(marker, key: "schema", equals: gpu0042MarkerSchema, name: "gpu0042_marker.schema", marker: true)
            try requireString(marker, key: "backend", equals: gpu0042MarkerBackend, name: "gpu0042_marker.backend", marker: true)
            let markerOverrides: [String]
            guard let rawOverrides = marker["overrides"] as? [String] else {
                throw Error.invalidMarker("gpu0042_marker.overrides")
            }
            markerOverrides = rawOverrides
            guard markerOverrides.count == gpu0042MarkerOverrides.count,
                  Set(markerOverrides) == gpu0042MarkerOverrides else {
                throw Error.invalidMarker("gpu0042_marker.overrides")
            }
            guard let markerLibrary = marker["library"] as? [String: Any] else {
                throw Error.invalidMarker("gpu0042_marker.library")
            }
            try requireString(
                markerLibrary,
                key: "path",
                equals: gpu0042MarkerLibraryPath,
                name: "gpu0042_marker.library.path",
                marker: true
            )
            try requireString(
                markerLibrary,
                key: "sha256",
                equals: try inventoryHash(candidateEntries, path: backendPath),
                name: "gpu0042_marker.library.sha256",
                marker: true
            )
        } else if delta["candidate_gpu_model_marker"] != nil {
            throw Error.invalidDelta(
                "gpu0042_delta.candidate_gpu_model_marker requires the complete marker-bound contract"
            )
        }

        let clone = try dictionary(delta["clone"], name: "gpu0042_delta.clone")
        try requireString(clone, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "gpu0042_delta.clone.base_manifest_sha256", delta: true)
        try requireBool(clone, key: "base_guest_unchanged", equals: true, name: "gpu0042_delta.clone.base_guest_unchanged", delta: true)
        try requireBool(clone, key: "canonical_package_mutated", equals: false, name: "gpu0042_delta.clone.canonical_package_mutated", delta: true)
        try requireNonEmptyString(clone, key: "base_package_path", name: "gpu0042_delta.clone.base_package_path")
        try requireNonEmptyString(clone, key: "method", name: "gpu0042_delta.clone.method")

        let policy = try dictionary(delta["policy"], name: "gpu0042_delta.policy")
        let falseKeys = ["adb_used", "canonical_receipts_mutated", "canonical_system_mutated", "guest_files_changed", "gui_used", "installation_performed", "production_rollout_accepted", "runtime_launched", "software_rendering_fallback", "vm_started"]
        for key in falseKeys {
            try requireBool(policy, key: key, equals: false, name: "gpu0042_delta.policy.\(key)", delta: true)
        }
        for key in ["base_engine_lineage_preserved", "base_guest_preserved", "host_gpu_required"] {
            try requireBool(policy, key: key, equals: true, name: "gpu0042_delta.policy.\(key)", delta: true)
        }
        let qaGate = try dictionary(delta["qa_gate"], name: "gpu0042_delta.qa_gate")
        try requireString(qaGate, key: "override", equals: "MEOMEOPLAYER_IOSURFACE=1", name: "gpu0042_delta.qa_gate.override", delta: true)
        try requireBool(qaGate, key: "production_rollout", equals: false, name: "gpu0042_delta.qa_gate.production_rollout", delta: true)
        let environment = try dictionary(qaGate["environment"], name: "gpu0042_delta.qa_gate.environment")
        try requireString(environment, key: "MEOMEOPLAYER_IOSURFACE", equals: "1", name: "gpu0042_delta.qa_gate.environment.MEOMEOPLAYER_IOSURFACE", delta: true)

        let changed = try stringArray(delta["changed_paths"], name: "gpu0042_delta.changed_paths")
        let expectedChanged: Set<String> = markerContract
            ? [backendPath, gpu0042MarkerPath, baseHostPath, gpu0042DeltaPath, gpu0042ReceiptPath, ManagedAndroidSystem.manifestFilename]
            : [backendPath, baseHostPath, gpu0042DeltaPath, gpu0042ReceiptPath, ManagedAndroidSystem.manifestFilename]
        guard Set(changed) == expectedChanged, changed.count == expectedChanged.count else {
            throw Error.invalidDelta("changed_paths is not the reviewed GPU0042 host-only path set")
        }
        let limitations = try stringArray(delta["limitations"], name: "gpu0042_delta.limitations")
        guard limitations.count >= 1 else {
            throw Error.invalidDelta("gpu0042_delta.limitations must describe candidate-only scope")
        }
    }

    private static func validateGPU0042Receipt(
        _ receipt: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        try requireString(receipt, key: "schema", equals: gpu0042ReceiptSchema, name: "gpu0042_receipt.schema", delta: true)
        try requireString(receipt, key: "candidate", equals: "GPU0042", name: "gpu0042_receipt.candidate", delta: true)
        try requireString(receipt, key: "status", equals: "built_candidate_external_incremental", name: "gpu0042_receipt.status", delta: true)
        try requireString(receipt, key: "scope_status", equals: "candidate_only_not_installed", name: "gpu0042_receipt.scope_status", delta: true)
        try requireBool(receipt, key: "replacement_not_historical_restoration", equals: true, name: "gpu0042_receipt.replacement_not_historical_restoration", delta: true)
        try requireNonEmptyString(receipt, key: "candidate_root", name: "gpu0042_receipt.candidate_root")
        try requireNonEmptyString(receipt, key: "created_at", name: "gpu0042_receipt.created_at")

        let archive = try dictionary(receipt["archive"], name: "gpu0042_receipt.archive")
        try requireInteger(archive, key: "member_count", equals: gpu0042ReceiptMemberCount, name: "gpu0042_receipt.archive.member_count")
        try requireString(archive, key: "status", equals: "verified", name: "gpu0042_receipt.archive.status", delta: true)
        _ = try requireSHA256(archive, key: "sha256", name: "gpu0042_receipt.archive.sha256")
        try requirePositiveInteger(archive, key: "size_bytes", name: "gpu0042_receipt.archive.size_bytes")
        let members = try stringArray(receiptArrayValue(archive["members"], name: "gpu0042_receipt.archive.members"), name: "gpu0042_receipt.archive.members")
        guard members.count == gpu0042ReceiptMemberCount, Set(members).count == members.count else {
            throw Error.invalidDelta("gpu0042_receipt.archive.members must contain 23 unique members")
        }
        try requireNonEmptyString(archive, key: "path", name: "gpu0042_receipt.archive.path")

        let compileResults = try array(receipt["compile_results"], name: "gpu0042_receipt.compile_results")
        guard compileResults.count == gpu0042ReceiptMemberCount else {
            throw Error.invalidDelta("gpu0042_receipt.compile_results must contain 23 members")
        }
        var compileMembers = Set<String>()
        for (index, result) in compileResults.enumerated() {
            let prefix = "gpu0042_receipt.compile_results[\(index)]"
            let member = try nonEmptyString(result["member"], name: "\(prefix).member")
            guard compileMembers.insert(member).inserted else {
                throw Error.invalidDelta("\(prefix).member is duplicated")
            }
            try requireNonEmptyString(result, key: "object", name: "\(prefix).object")
            _ = try requireSHA256(result, key: "object_sha256", name: "\(prefix).object_sha256")
            try requireNonEmptyString(result, key: "depfile", name: "\(prefix).depfile")
            _ = try requireSHA256(result, key: "depfile_sha256", name: "\(prefix).depfile_sha256")
            try requireNonEmptyString(result, key: "status", name: "\(prefix).status")
        }
        guard compileMembers == Set(members) else {
            throw Error.invalidDelta("gpu0042_receipt.compile_results members do not match archive.members")
        }

        let closure = try dictionary(receipt["dependency_closure"], name: "gpu0042_receipt.dependency_closure")
        try requireInteger(closure, key: "affected_count", equals: gpu0042AffectedMemberCount, name: "gpu0042_receipt.dependency_closure.affected_count")
        try requireInteger(closure, key: "reused_members_count", equals: gpu0042ReusedMemberCount, name: "gpu0042_receipt.dependency_closure.reused_members_count", optional: true)
        let affected = try stringArray(receiptArrayValue(closure["affected_members"], name: "gpu0042_receipt.dependency_closure.affected_members"), name: "gpu0042_receipt.dependency_closure.affected_members")
        let reused = try stringArray(receiptArrayValue(closure["reused_members"], name: "gpu0042_receipt.dependency_closure.reused_members"), name: "gpu0042_receipt.dependency_closure.reused_members")
        guard affected.count == gpu0042AffectedMemberCount,
              reused.count == gpu0042ReusedMemberCount,
              Set(affected).isDisjoint(with: Set(reused)),
              Set(affected).union(reused).count == gpu0042ReceiptMemberCount else {
            throw Error.invalidDelta("gpu0042_receipt.dependency_closure member partition is not 14 plus 9")
        }
        let sourcePaths = try receiptStringDictionary(closure["source_relative_paths"], name: "gpu0042_receipt.dependency_closure.source_relative_paths")
        guard sourcePaths.count == gpu0042ReceiptMemberCount else {
            throw Error.invalidDelta("gpu0042_receipt.dependency_closure.source_relative_paths must cover all 23 members")
        }
        guard let records = closure["dependency_records"] as? [String: Any],
              records.count == gpu0042ReceiptMemberCount,
              Set(records.keys) == Set(sourcePaths.keys) else {
            throw Error.invalidDelta("gpu0042_receipt.dependency_closure.dependency_records must cover all 23 members")
        }
        for (member, value) in records {
            guard let dependencies = value as? [[String: Any]], !dependencies.isEmpty else {
                throw Error.invalidDelta("gpu0042_receipt.dependency_closure.dependency_records.\(member) must be a non-empty array")
            }
            for (index, dependency) in dependencies.enumerated() {
                try requireNonEmptyString(dependency, key: "path", name: "gpu0042_receipt.dependency_closure.dependency_records.\(member)[\(index)].path")
                _ = try requireSHA256(dependency, key: "sha256", name: "gpu0042_receipt.dependency_closure.dependency_records.\(member)[\(index)].sha256")
                try requireNonEmptyString(dependency, key: "kind", name: "gpu0042_receipt.dependency_closure.dependency_records.\(member)[\(index)].kind")
                try requireNonNegativeInteger(dependency, key: "size_bytes", name: "gpu0042_receipt.dependency_closure.dependency_records.\(member)[\(index)].size_bytes")
            }
        }

        let depfileContract = try dictionary(receipt["depfile_contract"], name: "gpu0042_receipt.depfile_contract")
        try requireBool(depfileContract, key: "all_10_postimages_used", equals: true, name: "gpu0042_receipt.depfile_contract.all_10_postimages_used", delta: true)
        try requireInteger(depfileContract, key: "compiled_member_count", equals: gpu0042AffectedMemberCount, name: "gpu0042_receipt.depfile_contract.compiled_member_count")
        let depfiles = try array(
            receiptArrayValue(depfileContract["depfiles"], name: "gpu0042_receipt.depfile_contract.depfiles"),
            name: "gpu0042_receipt.depfile_contract.depfiles"
        )
        guard depfiles.count == gpu0042AffectedMemberCount else {
            throw Error.invalidDelta("gpu0042_receipt.depfile_contract.depfiles must contain 14 depfiles")
        }
        var depfileMembers = Set<String>()
        for (index, depfile) in depfiles.enumerated() {
            let prefix = "gpu0042_receipt.depfile_contract.depfiles[\(index)]"
            let member = try nonEmptyString(depfile["member"], name: "\(prefix).member")
            guard depfileMembers.insert(member).inserted else {
                throw Error.invalidDelta("\(prefix).member is duplicated")
            }
            try requireNonEmptyString(depfile, key: "path", name: "\(prefix).path")
            _ = try requireSHA256(depfile, key: "sha256", name: "\(prefix).sha256")
            try requireNonEmptyString(depfile, key: "source", name: "\(prefix).source")
            try requireNonNegativeInteger(depfile, key: "dependency_count", name: "\(prefix).dependency_count")
        }
        guard depfileMembers == Set(affected) else {
            throw Error.invalidDelta("gpu0042_receipt.depfile_contract.depfiles must cover the affected members")
        }
        guard let postimages = depfileContract["postimages"] as? [String: Any], postimages.count == gpu0042PostimageCount else {
            throw Error.invalidDelta("gpu0042_receipt.depfile_contract.postimages must contain all 10 postimages")
        }
        for (path, value) in postimages {
            guard !path.isEmpty, let record = value as? [String: Any] else {
                throw Error.invalidDelta("gpu0042_receipt.depfile_contract.postimages contains a malformed record")
            }
            _ = try requireSHA256(record, key: "sha256", name: "gpu0042_receipt.depfile_contract.postimages.\(path).sha256")
        }

        let fence = try dictionary(receipt["input_fence"], name: "gpu0042_receipt.input_fence")
        try requireBool(fence, key: "all_equal", equals: true, name: "gpu0042_receipt.input_fence.all_equal", delta: true)
        let fenceHashes = try [
            nonEmptyString(fence["before_build_sha256"], name: "gpu0042_receipt.input_fence.before_build_sha256"),
            nonEmptyString(fence["after_compile_sha256"], name: "gpu0042_receipt.input_fence.after_compile_sha256"),
            nonEmptyString(fence["after_staging_sha256"], name: "gpu0042_receipt.input_fence.after_staging_sha256"),
            nonEmptyString(fence["before_relink_sha256"], name: "gpu0042_receipt.input_fence.before_relink_sha256"),
            nonEmptyString(fence["postlink_sha256"], name: "gpu0042_receipt.input_fence.postlink_sha256"),
            nonEmptyString(fence["plan_sha256"], name: "gpu0042_receipt.input_fence.plan_sha256"),
        ]
        guard fenceHashes.allSatisfy(isSHA256), Set(fenceHashes).count == 1 else {
            throw Error.invalidDelta("gpu0042_receipt.input_fence hashes are not one stable SHA-256 fence")
        }
        let contract = try dictionary(fence["contract"], name: "gpu0042_receipt.input_fence.contract")
        try requireString(contract, key: "schema", equals: "meomeoplayer.android-engine.gpu0042-input-fingerprint.v1", name: "gpu0042_receipt.input_fence.contract.schema", delta: true)
        try requireString(contract, key: "source_commit", equals: gpu0042SourceCommit, name: "gpu0042_receipt.input_fence.contract.source_commit", delta: true)
        try requireString(contract, key: "baseline_commit", equals: gpu0042SourceCommit, name: "gpu0042_receipt.input_fence.contract.baseline_commit", delta: true)
        try requireNonEmptyString(contract, key: "source_root", name: "gpu0042_receipt.input_fence.contract.source_root")
        let inventory = try array(
            receiptArrayValue(contract["inventory"], name: "gpu0042_receipt.input_fence.contract.inventory"),
            name: "gpu0042_receipt.input_fence.contract.inventory"
        )
        guard inventory.count == gpu0042PostimageCount else {
            throw Error.invalidDelta("gpu0042_receipt.input_fence.contract.inventory must contain 10 entries")
        }
        var inventoryPaths = Set<String>()
        for (index, record) in inventory.enumerated() {
            let prefix = "gpu0042_receipt.input_fence.contract.inventory[\(index)]"
            let path = try nonEmptyString(record["path"], name: "\(prefix).path")
            guard inventoryPaths.insert(path).inserted else {
                throw Error.invalidDelta("\(prefix).path is duplicated")
            }
            _ = try requireSHA256(record, key: "postimage_sha256", name: "\(prefix).postimage_sha256")
            _ = try requireSHA256(record, key: "preimage_sha256", name: "\(prefix).preimage_sha256")
            try requireNonNegativeInteger(record, key: "postimage_size_bytes", name: "\(prefix).postimage_size_bytes")
        }
        let membersContract = try array(receiptArrayValue(contract["members"], name: "gpu0042_receipt.input_fence.contract.members"), name: "gpu0042_receipt.input_fence.contract.members")
        guard membersContract.count == gpu0042ReceiptMemberCount else {
            throw Error.invalidDelta("gpu0042_receipt.input_fence.contract.members must cover 23 members")
        }
        var memberContractNames = Set<String>()
        for (index, member) in membersContract.enumerated() {
            let name = try nonEmptyString(member["member"], name: "gpu0042_receipt.input_fence.contract.members[\(index)].member")
            guard memberContractNames.insert(name).inserted else {
                throw Error.invalidDelta("gpu0042_receipt.input_fence.contract.members contains a duplicate member")
            }
        }
        guard memberContractNames == Set(members) else {
            throw Error.invalidDelta("gpu0042_receipt.input_fence.contract.members must match archive.members")
        }
        let patch = try dictionary(contract["patch"], name: "gpu0042_receipt.input_fence.contract.patch")
        try requireString(patch, key: "sha256", equals: "ed1b0b3ea43de0ae14f83a1010ec69e173a8f0c4df3decf127affae8479c2359", name: "gpu0042_receipt.input_fence.contract.patch.sha256", delta: true)
        try requireNonEmptyString(patch, key: "path", name: "gpu0042_receipt.input_fence.contract.patch.path")
        let provenance = try dictionary(contract["provenance"], name: "gpu0042_receipt.input_fence.contract.provenance")
        try requireNonEmptyString(provenance, key: "path", name: "gpu0042_receipt.input_fence.contract.provenance.path")
        _ = try requireSHA256(provenance, key: "sha256", name: "gpu0042_receipt.input_fence.contract.provenance.sha256")
        let supportArchive = try dictionary(contract["support_archive"], name: "gpu0042_receipt.input_fence.contract.support_archive")
        try requireString(supportArchive, key: "schema", equals: "meomeoplayer.android-engine.gpu0042-support-archive-fingerprint.v1", name: "gpu0042_receipt.input_fence.contract.support_archive.schema", delta: true)
        try requireBool(supportArchive, key: "replacement_not_historical_restoration", equals: true, name: "gpu0042_receipt.input_fence.contract.support_archive.replacement_not_historical_restoration", delta: true)

        let link = try dictionary(receipt["link"], name: "gpu0042_receipt.link")
        try requireString(link, key: "architecture", equals: "arm64", name: "gpu0042_receipt.link.architecture", delta: true)
        try requireString(link, key: "status", equals: "verified", name: "gpu0042_receipt.link.status", delta: true)
        try requireString(link, key: "sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "gpu0042_receipt.link.sha256", delta: true)
        try requireInteger(link, key: "size_bytes", equals: Int(candidateEntries[backendPath]?.size ?? 0), name: "gpu0042_receipt.link.size_bytes")
        try requireNonEmptyString(link, key: "path", name: "gpu0042_receipt.link.path")
        let signature = try dictionary(link["signature"], name: "gpu0042_receipt.link.signature")
        try requireBool(signature, key: "strict_verify", equals: true, name: "gpu0042_receipt.link.signature.strict_verify", delta: true)
        try requireString(signature, key: "signing", equals: "adhoc", name: "gpu0042_receipt.link.signature.signing", delta: true)
        let rtld = try dictionary(link["rtld_now_probe"], name: "gpu0042_receipt.link.rtld_now_probe")
        try requireString(rtld, key: "status", equals: "pass", name: "gpu0042_receipt.link.rtld_now_probe.status", delta: true)
        try requireString(rtld, key: "load", equals: "RTLD_NOW", name: "gpu0042_receipt.link.rtld_now_probe.load", delta: true)

        let overlay = try dictionary(receipt["overlay"], name: "gpu0042_receipt.overlay")
        try requireNonEmptyString(overlay, key: "project", name: "gpu0042_receipt.overlay.project")
        let includeRoots = try stringArray(receiptArrayValue(overlay["include_roots"], name: "gpu0042_receipt.overlay.include_roots"), name: "gpu0042_receipt.overlay.include_roots")
        guard includeRoots.count == 2 else { throw Error.invalidDelta("gpu0042_receipt.overlay.include_roots must contain two roots") }
        let mirroredSources = try array(
            receiptArrayValue(overlay["mirrored_affected_sources"], name: "gpu0042_receipt.overlay.mirrored_affected_sources"),
            name: "gpu0042_receipt.overlay.mirrored_affected_sources"
        )
        guard mirroredSources.count == gpu0042AffectedMemberCount else { throw Error.invalidDelta("gpu0042_receipt.overlay.mirrored_affected_sources must contain 14 sources") }
        for (index, source) in mirroredSources.enumerated() {
            let prefix = "gpu0042_receipt.overlay.mirrored_affected_sources[\(index)]"
            try requireNonEmptyString(source, key: "member", name: "\(prefix).member")
            try requireNonEmptyString(source, key: "path", name: "\(prefix).path")
            let sourceKind = try nonEmptyString(source["source"], name: "\(prefix).source")
            if sourceKind == "patched_postimage" {
                // The three affected translation units copied from the
                // patch are represented by their postimage inventory rather
                // than a second source hash in this receipt.
                continue
            }
            _ = try requireSHA256(source, key: "sha256", name: "\(prefix).sha256")
            try requireNonNegativeInteger(source, key: "size_bytes", name: "\(prefix).size_bytes")
        }
        let postimageList = try array(
            receiptArrayValue(overlay["postimages"], name: "gpu0042_receipt.overlay.postimages"),
            name: "gpu0042_receipt.overlay.postimages"
        )
        guard postimageList.count == gpu0042PostimageCount else { throw Error.invalidDelta("gpu0042_receipt.overlay.postimages must contain 10 postimages") }
        for (index, postimage) in postimageList.enumerated() {
            let prefix = "gpu0042_receipt.overlay.postimages[\(index)]"
            try requireNonEmptyString(postimage, key: "path", name: "\(prefix).path")
            _ = try requireSHA256(postimage, key: "sha256", name: "\(prefix).sha256")
            try requireNonNegativeInteger(postimage, key: "size_bytes", name: "\(prefix).size_bytes")
        }

        let patchRecord = try dictionary(receipt["patch"], name: "gpu0042_receipt.patch")
        try requireString(patchRecord, key: "sha256", equals: "ed1b0b3ea43de0ae14f83a1010ec69e173a8f0c4df3decf127affae8479c2359", name: "gpu0042_receipt.patch.sha256", delta: true)
        _ = try requireSHA256(patchRecord, key: "provenance_sha256", name: "gpu0042_receipt.patch.provenance_sha256")
        try requireNonEmptyString(patchRecord, key: "path", name: "gpu0042_receipt.patch.path")
        try requireNonEmptyString(patchRecord, key: "provenance_path", name: "gpu0042_receipt.patch.provenance_path")
        let patchInventory = try array(
            receiptArrayValue(patchRecord["inventory"], name: "gpu0042_receipt.patch.inventory"),
            name: "gpu0042_receipt.patch.inventory"
        )
        guard patchInventory.count == gpu0042PostimageCount else { throw Error.invalidDelta("gpu0042_receipt.patch.inventory must contain 10 entries") }
        for (index, record) in patchInventory.enumerated() {
            let prefix = "gpu0042_receipt.patch.inventory[\(index)]"
            try requireNonEmptyString(record, key: "path", name: "\(prefix).path")
            _ = try requireSHA256(record, key: "sha256", name: "\(prefix).sha256")
            try requireNonNegativeInteger(record, key: "size_bytes", name: "\(prefix).size_bytes")
        }

        let sourceInputs = try dictionary(receipt["source_inputs"], name: "gpu0042_receipt.source_inputs")
        for key in ["baseline_candidate", "engine_root", "preimage_snapshot", "source_root"] {
            try requireNonEmptyString(sourceInputs, key: key, name: "gpu0042_receipt.source_inputs.\(key)")
        }
        try requireString(sourceInputs, key: "gfxstream_commit", equals: gpu0042SourceCommit, name: "gpu0042_receipt.source_inputs.gfxstream_commit", delta: true)

        let reuse = try dictionary(receipt["reuse_proof"], name: "gpu0042_receipt.reuse_proof")
        try requireBool(reuse, key: "eligible", equals: true, name: "gpu0042_receipt.reuse_proof.eligible", delta: true)
        let failures = try receiptArrayValue(reuse["failures"], name: "gpu0042_receipt.reuse_proof.failures")
        guard (failures as? [Any])?.isEmpty == true else { throw Error.invalidDelta("gpu0042_receipt.reuse_proof.failures must be empty") }
        let reusedProof = try stringArray(receiptArrayValue(reuse["reused_members"], name: "gpu0042_receipt.reuse_proof.reused_members"), name: "gpu0042_receipt.reuse_proof.reused_members")
        guard reusedProof.count == gpu0042ReusedMemberCount else { throw Error.invalidDelta("gpu0042_receipt.reuse_proof.reused_members must contain 9 members") }

        let verification = try dictionary(receipt["verification"], name: "gpu0042_receipt.verification")
        for key in ["adhoc_codesign_strict_verify", "affected_translation_units_mirrored", "all_10_postimages_match", "archive_member_order_match", "compiled_postimage_dependencies", "input_fence_all_equal", "macho_load_command_contract", "rtld_now_dlsym"] {
            try requireBool(verification, key: key, equals: true, name: "gpu0042_receipt.verification.\(key)", delta: true)
        }
        for key in ["full_engine_build", "installed", "software_rendering_fallback", "vm_adb_gui_performed"] {
            try requireBool(verification, key: key, equals: false, name: "gpu0042_receipt.verification.\(key)", delta: true)
        }
        try requireInteger(verification, key: "archive_members", equals: gpu0042ReceiptMemberCount, name: "gpu0042_receipt.verification.archive_members")

        let toolchain = try dictionary(receipt["toolchain"], name: "gpu0042_receipt.toolchain")
        try requireInteger(toolchain, key: "jobs", equals: 2, name: "gpu0042_receipt.toolchain.jobs")
        try requireNonEmptyString(toolchain, key: "compiler_commands_from", name: "gpu0042_receipt.toolchain.compiler_commands_from")
        try requireNonEmptyString(toolchain, key: "sdk", name: "gpu0042_receipt.toolchain.sdk")
        let resourceBinding = try dictionary(receipt["resource_binding"], name: "gpu0042_receipt.resource_binding")
        let buildDecision = try dictionary(resourceBinding["build_decision"], name: "gpu0042_receipt.resource_binding.build_decision")
        try requireBool(buildDecision, key: "sufficient_for_plan", equals: true, name: "gpu0042_receipt.resource_binding.build_decision.sufficient_for_plan", delta: true)
        try requireInteger(buildDecision, key: "compile_member_count", equals: gpu0042AffectedMemberCount, name: "gpu0042_receipt.resource_binding.build_decision.compile_member_count")
        try requireInteger(buildDecision, key: "reused_member_count", equals: gpu0042ReusedMemberCount, name: "gpu0042_receipt.resource_binding.build_decision.reused_member_count")
        let observedBinding = try dictionary(resourceBinding["observed"], name: "gpu0042_receipt.resource_binding.observed")
        let reviewedBinding = try dictionary(resourceBinding["reviewed"], name: "gpu0042_receipt.resource_binding.reviewed")
        try requireString(observedBinding, key: "sha256", equals: try nonEmptyString(reviewedBinding["sha256"], name: "gpu0042_receipt.resource_binding.reviewed.sha256"), name: "gpu0042_receipt.resource_binding.observed.sha256", delta: true)

        let receiptSupportArchive = try dictionary(receipt["support_archive"], name: "gpu0042_receipt.support_archive")
        try requireString(receiptSupportArchive, key: "schema", equals: "meomeoplayer.android-engine.gpu0042-support-archive-fingerprint.v1", name: "gpu0042_receipt.support_archive.schema", delta: true)
        try requireBool(receiptSupportArchive, key: "replacement_not_historical_restoration", equals: true, name: "gpu0042_receipt.support_archive.replacement_not_historical_restoration", delta: true)
        let supportManifest = try dictionary(receiptSupportArchive["manifest"], name: "gpu0042_receipt.support_archive.manifest")
        try requireString(supportManifest, key: "kind", equals: "regular", name: "gpu0042_receipt.support_archive.manifest.kind", delta: true)
        try requireString(supportManifest, key: "role", equals: "manifest", name: "gpu0042_receipt.support_archive.manifest.role", delta: true)
        try requireNonEmptyString(supportManifest, key: "path", name: "gpu0042_receipt.support_archive.manifest.path")
        _ = try requireSHA256(supportManifest, key: "sha256", name: "gpu0042_receipt.support_archive.manifest.sha256")
        try requirePositiveInteger(supportManifest, key: "size_bytes", name: "gpu0042_receipt.support_archive.manifest.size_bytes")
        let replacements = try array(receiptArrayValue(receiptSupportArchive["replacements"], name: "gpu0042_receipt.support_archive.replacements"), name: "gpu0042_receipt.support_archive.replacements")
        guard replacements.count == 2 else {
            throw Error.invalidDelta("gpu0042_receipt.support_archive.replacements must contain the reviewed two fresh archives")
        }
        var replacementRoles = Set<String>()
        for (index, replacement) in replacements.enumerated() {
            let prefix = "gpu0042_receipt.support_archive.replacements[\(index)]"
            let role = try nonEmptyString(replacement["role"], name: "\(prefix).role")
            guard ["gl_server", "gles_v2"].contains(role), replacementRoles.insert(role).inserted else {
                throw Error.invalidDelta("\(prefix).role is not one of the two reviewed support archives")
            }
            try requireNonEmptyString(replacement, key: "historical_path", name: "\(prefix).historical_path")
            _ = try requireSHA256(replacement, key: "historical_sha256", name: "\(prefix).historical_sha256")
            for key in ["fresh_archive", "fresh_receipt"] {
                let record = try dictionary(replacement[key], name: "\(prefix).\(key)")
                try requireString(record, key: "kind", equals: "regular", name: "\(prefix).\(key).kind", delta: true)
                try requireNonEmptyString(record, key: "path", name: "\(prefix).\(key).path")
                _ = try requireSHA256(record, key: "sha256", name: "\(prefix).\(key).sha256")
                try requirePositiveInteger(record, key: "size_bytes", name: "\(prefix).\(key).size_bytes")
            }
            let gates = try dictionary(replacement["gates"], name: "\(prefix).gates")
            for gateKey in ["dependencies", "provenance", "source", "toolchain"] {
                let gate = try dictionary(gates[gateKey], name: "\(prefix).gates.\(gateKey)")
                _ = try requireSHA256(gate, key: "sha256", name: "\(prefix).gates.\(gateKey).sha256")
                try requireNonEmptyString(gate, key: "kind", name: "\(prefix).gates.\(gateKey).kind")
            }
        }
        _ = base
    }

    private static func validatePreservedAngleLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        expectedDerivedBackendSHA256: String? = nil
    ) throws {
        try requireString(layer, key: "schema", equals: hostDeltaSchema, name: "host.derived_host_layer.schema", provenance: true)
        try requireString(layer, key: "base_backend_path", equals: backendPath, name: "host.derived_host_layer.base_backend_path", provenance: true)
        try requireString(layer, key: "derived_backend_path", equals: backendPath, name: "host.derived_host_layer.derived_backend_path", provenance: true)
        try requireString(layer, key: "delta_provenance_path", equals: deltaPath, name: "host.derived_host_layer.delta_provenance_path", provenance: true)
        try requireString(layer, key: "angle_metal_marker_path", equals: markerPath, name: "host.derived_host_layer.angle_metal_marker_path", provenance: true)
        // This is the manifest that created the existing ANGLE layer, not the
        // manifest of the current (already-derived) base package.  Bind its
        // shape and preserve the exact object; the async delta binds the
        // current base manifest separately.
        _ = try requireSHA256(layer, key: "base_manifest_sha256", name: "host.derived_host_layer.base_manifest_sha256", provenance: true)
        try requireBoolProvenance(layer, key: "base_archive_preserved", equals: true, name: "host.derived_host_layer.base_archive_preserved")
        try requireBoolProvenance(layer, key: "base_receipts_preserved", equals: true, name: "host.derived_host_layer.base_receipts_preserved")

        guard let angleDeltaEntry = baseEntries[deltaPath], angleDeltaEntry.kind == .regular,
              let markerEntry = baseEntries[markerPath], markerEntry.kind == .regular else {
            throw Error.inventoryMismatch("the base package must retain the reviewed ANGLE/Metal marker and delta")
        }
        // The ANGLE layer's base hash points to the backend before that
        // layer was applied.  The current base package must instead match its
        // recorded derived hash below.
        _ = try requireSHA256(layer, key: "base_backend_sha256", name: "host.derived_host_layer.base_backend_sha256", provenance: true)
        try requireString(
            layer,
            key: "derived_backend_sha256",
            equals: expectedDerivedBackendSHA256 ?? (try inventoryHash(baseEntries, path: backendPath)),
            name: "host.derived_host_layer.derived_backend_sha256",
            provenance: true
        )
        try requireString(layer, key: "angle_metal_marker_sha256", equals: markerEntry.sha256, name: "host.derived_host_layer.angle_metal_marker_sha256", provenance: true)
        _ = angleDeltaEntry
    }

    /// Review the IOSurface transport as a successor host layer over the
    /// canonical async-capture v6 package.  The old ANGLE, native-QEMU, and
    /// async provenance are treated as immutable lineage here; their runtime
    /// claims are not re-evaluated as if they were the current IOSurface
    /// candidate.  Only the new IOSurface provenance and build evidence are
    /// interpreted for this family.
    private static func reviewIOSurfaceTransportUpdate(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> Review {
        try requireEqual(
            base.releaseID,
            iosurfaceBaseReleaseID,
            field: "iosurface.base.release_id"
        )
        try requireEqual(
            base.manifestSHA256,
            iosurfaceBaseManifestSHA256,
            field: "iosurface.base.manifest_sha256"
        )
        try requireEqual(
            try inventoryHash(baseEntries, path: backendPath),
            iosurfaceBaseBackendSHA256,
            field: "iosurface.base.backend_sha256"
        )

        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }
        guard let iosurfaceDeltaEntry = candidateEntries[iosurfaceDeltaPath],
              iosurfaceDeltaEntry.kind == .regular,
              baseEntries[iosurfaceDeltaPath] == nil else {
            throw Error.invalidProvenance(
                "\(iosurfaceDeltaPath) must be a new regular file in the candidate package"
            )
        }

        // These checks establish that the package being upgraded really is
        // the reviewed v6 stack and that the successor did not rewrite any
        // earlier host layer or QEMU artifact.
        try validatePreservedIOSurfaceLineage(
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )

        let baseHostURL = base.root.appendingPathComponent(baseHostPath, isDirectory: false)
        let candidateHostURL = candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false)
        let baseHost = try object(at: baseHostURL)
        let candidateHost = try object(at: candidateHostURL)
        guard baseHost["derived_iosurface_transport_layer"] == nil else {
            throw Error.invalidProvenance("the base package already contains an IOSurface transport layer")
        }
        try requireHostFieldsPreserved(
            base: baseHost,
            candidate: candidateHost,
            excluding: ["derived_iosurface_transport_layer"]
        )
        try requireJSONEqual(
            try provenanceDictionary(baseHost["derived_host_layer"], name: "host.derived_host_layer"),
            try provenanceDictionary(candidateHost["derived_host_layer"], name: "host.derived_host_layer"),
            name: "host.derived_host_layer"
        )
        try requireJSONEqual(
            try provenanceDictionary(baseHost["derived_async_capture_layer"], name: "host.derived_async_capture_layer"),
            try provenanceDictionary(candidateHost["derived_async_capture_layer"], name: "host.derived_async_capture_layer"),
            name: "host.derived_async_capture_layer"
        )

        let iosurfaceLayer = try provenanceDictionary(
            candidateHost["derived_iosurface_transport_layer"],
            name: "host.derived_iosurface_transport_layer"
        )
        try validateIOSurfaceHostLayer(
            iosurfaceLayer,
            base: base,
            candidate: candidate,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries
        )
        try requireCurrentFileMatches(
            candidateHostURL,
            entry: candidateEntries[candidateHostPath],
            name: candidateHostPath
        )

        let deltaURL = candidate.root.appendingPathComponent(iosurfaceDeltaPath, isDirectory: false)
        let delta = try object(at: deltaURL)
        try requireCurrentFileMatches(
            deltaURL,
            entry: iosurfaceDeltaEntry,
            name: iosurfaceDeltaPath
        )
        try validateIOSurfaceDelta(
            delta,
            base: base,
            candidate: candidate,
            existing: existing,
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            baseHost: baseHost,
            candidateHost: candidateHost,
            baseHostPath: baseHostPath
        )

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter {
            baseEntries[$0] != candidateEntries[$0]
        }
        let expectedChanged: Set<String> = [backendPath, iosurfaceDeltaPath, baseHostPath]
        guard Set(changed) == expectedChanged else {
            throw Error.inventoryMismatch(
                "only the reviewed IOSurface backend, delta, and host provenance paths may differ; got \(changed.sorted())"
            )
        }
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(iosurfaceLayer["derived_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch(
                "candidate backend inventory does not match derived_iosurface_transport_layer"
            )
        }
        guard baseEntries[backendPath]?.sha256.caseInsensitiveCompare(
            stringValue(iosurfaceLayer["base_backend_sha256"])
        ) == .orderedSame else {
            throw Error.inventoryMismatch(
                "base backend inventory does not match derived_iosurface_transport_layer"
            )
        }

        return Review(
            from: existing,
            to: candidate.runtimeDistributionIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    private static func validatePreservedIOSurfaceLineage(
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        let preservedFiles = [
            markerPath,
            deltaPath,
            asyncDeltaPath,
            nativeShutdownProofPath,
            nativeQEMUPath,
        ]
        for path in preservedFiles {
            guard let baseEntry = baseEntries[path],
                  let candidateEntry = candidateEntries[path],
                  baseEntry.kind == .regular,
                  candidateEntry.kind == .regular,
                  baseEntry == candidateEntry else {
                throw Error.inventoryMismatch(
                    "preserved v6 lineage changed or is missing: \(path)"
                )
            }
            try requireCurrentFileMatches(
                base.root.appendingPathComponent(path, isDirectory: false),
                entry: baseEntry,
                name: "base.\(path)"
            )
            try requireCurrentFileMatches(
                candidate.root.appendingPathComponent(path, isDirectory: false),
                entry: candidateEntry,
                name: "candidate.\(path)"
            )
        }
        try requireEqual(
            try inventoryHash(baseEntries, path: deltaPath),
            iosurfaceBaseAngleDeltaSHA256,
            field: "iosurface.base.angle_delta_sha256"
        )
        try requireEqual(
            try inventoryHash(baseEntries, path: asyncDeltaPath),
            iosurfaceBaseAsyncDeltaSHA256,
            field: "iosurface.base.async_delta_sha256"
        )
        try requireEqual(
            try inventoryHash(baseEntries, path: markerPath),
            iosurfaceBaseAngleMarkerSHA256,
            field: "iosurface.base.angle_marker_sha256"
        )

        let baseHostPath = base.manifest.hostSourceProvenance.path
        let candidateHostPath = candidate.manifest.hostSourceProvenance.path
        guard baseHostPath == candidateHostPath else {
            throw Error.invalidProvenance("host provenance path changed")
        }
        let baseHost = try object(at: base.root.appendingPathComponent(baseHostPath, isDirectory: false))
        let candidateHost = try object(at: candidate.root.appendingPathComponent(candidateHostPath, isDirectory: false))
        let asyncLayer = try provenanceDictionary(
            baseHost["derived_async_capture_layer"],
            name: "host.derived_async_capture_layer"
        )
        // The ANGLE reference layer records the backend produced before the
        // async-capture layer was added. On a v6 base package that historical
        // digest is therefore the async layer's base backend, rather than the
        // package's current (async) backend.
        let asyncBaseBackendSHA = try requireSHA256(
            asyncLayer,
            key: "base_backend_sha256",
            name: "iosurface.base.derived_async_capture_layer.base_backend_sha256",
            provenance: true
        )
        let angleLayer = try provenanceDictionary(
            baseHost["derived_host_layer"],
            name: "host.derived_host_layer"
        )
        try validatePreservedAngleLayer(
            angleLayer,
            base: base,
            baseEntries: baseEntries,
            expectedDerivedBackendSHA256: asyncBaseBackendSHA
        )
        try validatePreservedAsyncCaptureLayer(
            asyncLayer,
            base: base,
            baseEntries: baseEntries
        )
        guard candidateHost["derived_host_layer"] is [String: Any],
              candidateHost["derived_async_capture_layer"] is [String: Any] else {
            throw Error.invalidProvenance(
                "candidate host provenance lost the v6 ANGLE or async layer"
            )
        }

        let nativeProof = try object(
            at: base.root.appendingPathComponent(nativeShutdownProofPath, isDirectory: false)
        )
        try requireString(
            nativeProof,
            key: "schema",
            equals: nativeShutdownProofSchema,
            name: "iosurface.base.native_shutdown.schema",
            provenance: true
        )
        let nativeIdentity = try provenanceDictionary(
            nativeProof["engine_identity"],
            name: "iosurface.base.native_shutdown.engine_identity"
        )
        try requireString(
            nativeIdentity,
            key: "qemu_relative_path",
            equals: nativeQEMUPath,
            name: "iosurface.base.native_shutdown.qemu_relative_path",
            provenance: true
        )
        try requireString(
            nativeIdentity,
            key: "package_qemu_sha256",
            equals: try inventoryHash(baseEntries, path: nativeQEMUPath),
            name: "iosurface.base.native_shutdown.package_qemu_sha256",
            provenance: true
        )
        try requireString(
            nativeIdentity,
            key: "package_emulator_sha256",
            equals: base.engineSHA256,
            name: "iosurface.base.native_shutdown.package_emulator_sha256",
            provenance: true
        )
        try requireString(
            nativeIdentity,
            key: "angle_backend_sha256",
            // The native-QEMU proof predates async capture and names the
            // ANGLE backend that existed when that proof was created.
            equals: asyncBaseBackendSHA,
            name: "iosurface.base.native_shutdown.angle_backend_sha256",
            provenance: true
        )
        try requireString(
            nativeIdentity,
            key: "angle_marker_sha256",
            equals: try inventoryHash(baseEntries, path: markerPath),
            name: "iosurface.base.native_shutdown.angle_marker_sha256",
            provenance: true
        )
    }

    private static func validatePreservedAsyncCaptureLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        try requireString(
            layer,
            key: "schema",
            equals: asyncHostReferenceSchema,
            name: "iosurface.base.derived_async_capture_layer.schema",
            provenance: true
        )
        try requireString(
            layer,
            key: "release_id",
            equals: base.releaseID,
            name: "iosurface.base.derived_async_capture_layer.release_id",
            provenance: true
        )
        try requireString(
            layer,
            key: "base_angle_delta_path",
            equals: deltaPath,
            name: "iosurface.base.derived_async_capture_layer.base_angle_delta_path",
            provenance: true
        )
        try requireString(
            layer,
            key: "base_angle_delta_sha256",
            equals: try inventoryHash(baseEntries, path: deltaPath),
            name: "iosurface.base.derived_async_capture_layer.base_angle_delta_sha256",
            provenance: true
        )
        try requireString(
            layer,
            key: "base_backend_path",
            equals: backendPath,
            name: "iosurface.base.derived_async_capture_layer.base_backend_path",
            provenance: true
        )
        try requireString(
            layer,
            key: "derived_backend_path",
            equals: backendPath,
            name: "iosurface.base.derived_async_capture_layer.derived_backend_path",
            provenance: true
        )
        try requireString(
            layer,
            key: "derived_backend_sha256",
            equals: try inventoryHash(baseEntries, path: backendPath),
            name: "iosurface.base.derived_async_capture_layer.derived_backend_sha256",
            provenance: true
        )
        try requireString(
            layer,
            key: "delta_provenance_path",
            equals: asyncDeltaPath,
            name: "iosurface.base.derived_async_capture_layer.delta_provenance_path",
            provenance: true
        )
        try requireBoolProvenance(
            layer,
            key: "base_engine_lineage_preserved",
            equals: true,
            name: "iosurface.base.derived_async_capture_layer.base_engine_lineage_preserved"
        )
        try requireBoolProvenance(
            layer,
            key: "base_guest_preserved",
            equals: true,
            name: "iosurface.base.derived_async_capture_layer.base_guest_preserved"
        )
        try requireNonEmptyString(
            layer,
            key: "source_provenance_path",
            name: "iosurface.base.derived_async_capture_layer.source_provenance_path",
            provenance: true
        )
        _ = try requireSHA256(
            layer,
            key: "source_provenance_sha256",
            name: "iosurface.base.derived_async_capture_layer.source_provenance_sha256",
            provenance: true
        )
        try requireNonEmptyString(
            layer,
            key: "build_receipt_path",
            name: "iosurface.base.derived_async_capture_layer.build_receipt_path",
            provenance: true
        )
        _ = try requireSHA256(
            layer,
            key: "build_receipt_sha256",
            name: "iosurface.base.derived_async_capture_layer.build_receipt_sha256",
            provenance: true
        )
        _ = base
    }

    private static func validateIOSurfaceHostLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        try requireString(
            layer,
            key: "schema",
            equals: iosurfaceHostReferenceSchema,
            name: "host.derived_iosurface_transport_layer.schema",
            provenance: true
        )
        try requireString(layer, key: "release_id", equals: candidate.releaseID, name: "host.derived_iosurface_transport_layer.release_id", provenance: true)
        try requireString(layer, key: "base_release_id", equals: base.releaseID, name: "host.derived_iosurface_transport_layer.base_release_id", provenance: true)
        try requireString(layer, key: "delta_provenance_path", equals: iosurfaceDeltaPath, name: "host.derived_iosurface_transport_layer.delta_provenance_path", provenance: true)
        try requireString(layer, key: "base_manifest_sha256", equals: base.manifestSHA256, name: "host.derived_iosurface_transport_layer.base_manifest_sha256", provenance: true)
        try requireString(layer, key: "base_host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "host.derived_iosurface_transport_layer.base_host_provenance_sha256", provenance: true)
        try requireString(layer, key: "base_angle_delta_path", equals: deltaPath, name: "host.derived_iosurface_transport_layer.base_angle_delta_path", provenance: true)
        try requireString(layer, key: "base_angle_delta_sha256", equals: try inventoryHash(baseEntries, path: deltaPath), name: "host.derived_iosurface_transport_layer.base_angle_delta_sha256", provenance: true)
        try requireString(layer, key: "base_async_delta_path", equals: asyncDeltaPath, name: "host.derived_iosurface_transport_layer.base_async_delta_path", provenance: true)
        try requireString(layer, key: "base_async_delta_sha256", equals: try inventoryHash(baseEntries, path: asyncDeltaPath), name: "host.derived_iosurface_transport_layer.base_async_delta_sha256", provenance: true)
        try requireString(layer, key: "base_backend_path", equals: backendPath, name: "host.derived_iosurface_transport_layer.base_backend_path", provenance: true)
        try requireString(layer, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.derived_iosurface_transport_layer.base_backend_sha256", provenance: true)
        try requireString(layer, key: "derived_backend_path", equals: backendPath, name: "host.derived_iosurface_transport_layer.derived_backend_path", provenance: true)
        try requireString(layer, key: "derived_backend_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "host.derived_iosurface_transport_layer.derived_backend_sha256", provenance: true)
        try requireNonEmptyString(layer, key: "source_provenance_path", name: "host.derived_iosurface_transport_layer.source_provenance_path", provenance: true)
        _ = try requireSHA256(layer, key: "source_provenance_sha256", name: "host.derived_iosurface_transport_layer.source_provenance_sha256", provenance: true)
        try requireNonEmptyString(layer, key: "build_receipt_path", name: "host.derived_iosurface_transport_layer.build_receipt_path", provenance: true)
        _ = try requireSHA256(layer, key: "build_receipt_sha256", name: "host.derived_iosurface_transport_layer.build_receipt_sha256", provenance: true)
        try requireBoolProvenance(layer, key: "base_engine_lineage_preserved", equals: true, name: "host.derived_iosurface_transport_layer.base_engine_lineage_preserved")
        try requireBoolProvenance(layer, key: "base_guest_preserved", equals: true, name: "host.derived_iosurface_transport_layer.base_guest_preserved")
        try requireBoolProvenance(layer, key: "host_gpu_required", equals: true, name: "host.derived_iosurface_transport_layer.host_gpu_required")
        try requireBoolProvenance(layer, key: "zero_copy_candidate", equals: true, name: "host.derived_iosurface_transport_layer.zero_copy_candidate")
        try validateIOSurfaceTransportDescriptor(layer["transport"], name: "host.derived_iosurface_transport_layer.transport")
    }

    private static func validateIOSurfaceDelta(
        _ delta: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        existing: AndroidRuntimeDistributionIdentity,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseHost: [String: Any],
        candidateHost: [String: Any],
        baseHostPath: String
    ) throws {
        try requireString(delta, key: "schema", equals: iosurfaceDeltaSchema, name: "iosurface_delta.schema", delta: true)
        try requireString(delta, key: "release_id", equals: candidate.releaseID, name: "iosurface_delta.release_id", delta: true)
        try requireString(delta, key: "base_release_id", equals: base.releaseID, name: "iosurface_delta.base_release_id", delta: true)

        let clone = try dictionary(delta["clone"], name: "iosurface_delta.clone")
        try requireString(clone, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "iosurface_delta.clone.base_manifest_sha256", delta: true)
        try requireBool(clone, key: "base_guest_unchanged", equals: true, name: "iosurface_delta.clone.base_guest_unchanged", delta: true)
        try requireBool(clone, key: "base_engine_lineage_preserved", equals: true, name: "iosurface_delta.clone.base_engine_lineage_preserved", delta: true)
        try requireNonEmptyString(clone, key: "method", name: "iosurface_delta.clone.method")

        let angle = try dictionary(delta["base_angle_lineage"], name: "iosurface_delta.base_angle_lineage")
        try requireString(angle, key: "delta_path", equals: deltaPath, name: "iosurface_delta.base_angle_lineage.delta_path", delta: true)
        try requireString(angle, key: "delta_sha256", equals: try inventoryHash(baseEntries, path: deltaPath), name: "iosurface_delta.base_angle_lineage.delta_sha256", delta: true)
        try requireString(angle, key: "marker_path", equals: markerPath, name: "iosurface_delta.base_angle_lineage.marker_path", delta: true)
        try requireString(angle, key: "marker_sha256", equals: try inventoryHash(baseEntries, path: markerPath), name: "iosurface_delta.base_angle_lineage.marker_sha256", delta: true)
        try requireString(angle, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "iosurface_delta.base_angle_lineage.base_backend_sha256", delta: true)

        let async = try dictionary(delta["base_async_capture_lineage"], name: "iosurface_delta.base_async_capture_lineage")
        try requireString(async, key: "delta_path", equals: asyncDeltaPath, name: "iosurface_delta.base_async_capture_lineage.delta_path", delta: true)
        try requireString(async, key: "delta_sha256", equals: try inventoryHash(baseEntries, path: asyncDeltaPath), name: "iosurface_delta.base_async_capture_lineage.delta_sha256", delta: true)
        try requireString(async, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "iosurface_delta.base_async_capture_lineage.base_backend_sha256", delta: true)

        let engineLineage = try dictionary(delta["base_engine_lineage"], name: "iosurface_delta.base_engine_lineage")
        let enginePathFields: [(String, String)] = [
            ("build_provenance_path", "build_provenance_path"),
            ("engine_path", "engine_path"),
            ("engine_receipt_path", "engine_receipt_path"),
            ("pinned_manifest_path", "pinned_manifest_path"),
            ("source_path", "source_path"),
        ]
        for (key, hostKey) in enginePathFields {
            guard let expected = baseHost[hostKey] as? String, !expected.isEmpty else {
                throw Error.invalidProvenance("base host provenance is missing \(hostKey)")
            }
            try requireString(engineLineage, key: key, equals: expected, name: "iosurface_delta.base_engine_lineage.\(key)", delta: true)
        }
        let engineHashFields: [(String, String)] = [
            ("build_provenance_sha256", "build_provenance_sha256"),
            ("engine_receipt_sha256", "engine_receipt_sha256"),
            ("pinned_manifest_sha256", "pinned_manifest_sha256"),
            ("source_sha256", "source_sha256"),
        ]
        for (key, hostKey) in engineHashFields {
            if let expected = baseHost[hostKey] as? String, isSHA256(expected) {
                try requireString(engineLineage, key: key, equals: expected, name: "iosurface_delta.base_engine_lineage.\(key)", delta: true)
            } else if key == "engine_receipt_sha256",
                      let receiptPath = baseHost["engine_receipt_path"] as? String,
                      let receiptEntry = baseEntries[receiptPath] {
                try requireString(engineLineage, key: key, equals: receiptEntry.sha256, name: "iosurface_delta.base_engine_lineage.\(key)", delta: true)
            } else {
                _ = try requireSHA256(engineLineage, key: key, name: "iosurface_delta.base_engine_lineage.\(key)")
            }
        }
        try requireString(engineLineage, key: "engine_sha256", equals: base.engineSHA256, name: "iosurface_delta.base_engine_lineage.engine_sha256", delta: true)

        let backend = try dictionary(delta["backend_delta"], name: "iosurface_delta.backend_delta")
        try requireString(backend, key: "path", equals: backendPath, name: "iosurface_delta.backend_delta.path", delta: true)
        try requireString(backend, key: "base_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "iosurface_delta.backend_delta.base_sha256", delta: true)
        try requireString(backend, key: "derived_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "iosurface_delta.backend_delta.derived_sha256", delta: true)
        try requireNonEmptyString(backend, key: "staged_backend_path", name: "iosurface_delta.backend_delta.staged_backend_path")

        let source = try dictionary(delta["iosurface_source"], name: "iosurface_delta.iosurface_source")
        try validateIOSurfaceSourceSummary(source)
        let evidence = try dictionary(delta["build_evidence"], name: "iosurface_delta.build_evidence")
        try validateIOSurfaceBuildEvidence(
            evidence,
            source: source,
            candidateEntries: candidateEntries
        )
        try requireString(
            delta,
            key: "build_receipt_reference_sha256",
            equals: try nonEmptyString(evidence["receipt_sha256"], name: "iosurface_delta.build_evidence.receipt_sha256"),
            name: "iosurface_delta.build_receipt_reference_sha256",
            delta: true
        )

        let derivedHost = try dictionary(delta["derived_host_provenance"], name: "iosurface_delta.derived_host_provenance")
        try requireString(derivedHost, key: "path", equals: baseHostPath, name: "iosurface_delta.derived_host_provenance.path", delta: true)
        try requireString(derivedHost, key: "base_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "iosurface_delta.derived_host_provenance.base_sha256", delta: true)
        try requireString(derivedHost, key: "derived_sha256", equals: candidate.manifest.hostSourceProvenance.sha256, name: "iosurface_delta.derived_host_provenance.derived_sha256", delta: true)

        let changed = try stringArray(delta["changed_paths"], name: "iosurface_delta.changed_paths")
        let expectedChanged = Set([backendPath, iosurfaceDeltaPath, baseHostPath, ManagedAndroidSystem.manifestFilename])
        guard Set(changed) == expectedChanged else {
            throw Error.invalidDelta("changed_paths is not the reviewed IOSurface host-only path set")
        }

        let policy = try dictionary(delta["policy"], name: "iosurface_delta.policy")
        for key in [
            "canonical_system_mutated",
            "canonical_receipts_mutated",
            "base_angle_delta_preserved",
            "base_async_capture_delta_preserved",
            "base_engine_lineage_preserved",
            "guest_files_changed",
            "angle_marker_changed",
            "software_rendering_fallback_added",
            "installation_performed",
            "runtime_launched",
        ] {
            let expected = [
                "base_angle_delta_preserved",
                "base_async_capture_delta_preserved",
                "base_engine_lineage_preserved",
            ].contains(key)
            try requireBool(policy, key: key, equals: expected, name: "iosurface_delta.policy.\(key)", delta: true)
        }
        try requireBool(policy, key: "host_gpu_required", equals: true, name: "iosurface_delta.policy.host_gpu_required", delta: true)
        try requireBool(policy, key: "zero_copy_transport_candidate", equals: true, name: "iosurface_delta.policy.zero_copy_transport_candidate", delta: true)

        guard candidateHost["derived_iosurface_transport_layer"] is [String: Any],
              candidateHost["derived_host_layer"] is [String: Any],
              candidateHost["derived_async_capture_layer"] is [String: Any] else {
            throw Error.invalidProvenance(
                "candidate host provenance layers are not the expected v6-plus-IOSurface shape"
            )
        }
    }

    private static func validateIOSurfaceTransportDescriptor(
        _ value: Any?,
        name: String
    ) throws {
        let descriptor: [String: Any]
        if let string = value as? String {
            descriptor = ["name": string]
        } else if let object = value as? [String: Any] {
            descriptor = object
        } else {
            throw Error.invalidDelta("\(name) must be a string or object")
        }
        let transportName = (descriptor["name"] as? String)
            ?? (descriptor["kind"] as? String)
            ?? (descriptor["mode"] as? String)
            ?? (descriptor["protocol"] as? String)
            ?? ""
        let normalized = transportName.lowercased().replacingOccurrences(of: "_", with: "-")
        let accepted: Set<String> = [
            "native-iosurface-mach-send-right",
            "iosurface-mach-send-right",
            "native-iosurface",
            "iosurface",
        ]
        guard accepted.contains(normalized) else {
            throw Error.invalidDelta(
                "\(name) must identify the native IOSurface Mach-send-right transport"
            )
        }
        for key in [
            "software_rendering_fallback",
            "software_fallback",
            "software_renderer",
            "software_rendering",
            "cpu_readback",
            "gpu_to_cpu_readback",
            "copy_to_cpu",
            "transport_fallback",
            "cpu_buffer",
            "rgba_mmap",
            "upload_frame_ring",
        ] {
            if descriptor[key] as? Bool == true {
                throw Error.invalidDelta("\(name).\(key) must not be true")
            }
        }
        if let nested = descriptor["descriptor"] as? [String: Any] {
            try validateIOSurfaceTransportDescriptor(nested, name: "\(name).descriptor")
        }
        for key in ["zero_copy", "gpu_resident", "metal_surface_backed"] {
            if let value = descriptor[key] as? Bool, !value {
                throw Error.invalidDelta("\(name).\(key) must be true when declared")
            }
        }
    }

    private static func validateIOSurfaceSourceSummary(
        _ source: [String: Any]
    ) throws {
        guard let schema = source["schema"] as? String,
              iosurfaceSourceSchemas.contains(schema) else {
            throw Error.invalidDelta("iosurface_delta.iosurface_source.schema is not a reviewed IOSurface source schema")
        }
        if schema == "meomeoplayer.android-engine.iosurface-transport.v2" {
            try validateIOSurfaceV2SourceSummary(source)
            return
        }
        if schema == "meomeoplayer.android-engine.iosurface-transport.composed.v1" {
            try validateIOSurfaceComposedSourceSummary(source)
            return
        }
        try requireNonEmptyString(
            source,
            key: "provenance_path",
            name: "iosurface_delta.iosurface_source.provenance_path"
        )
        _ = try requireSHA256(
            source,
            key: "provenance_sha256",
            name: "iosurface_delta.iosurface_source.provenance_sha256"
        )
        try requireNonEmptyString(
            source,
            key: "repository",
            name: "iosurface_delta.iosurface_source.repository"
        )
        if let baseline = source["baseline_commit"] as? String {
            guard baseline.count == 40,
                  baseline.unicodeScalars.allSatisfy(isHexScalar) else {
                throw Error.invalidDelta(
                    "iosurface_delta.iosurface_source.baseline_commit must be a 40-character commit hash"
                )
            }
        }
        try validateIOSurfaceTransportDescriptor(
            source["transport"],
            name: "iosurface_delta.iosurface_source.transport"
        )

        let candidate = try dictionary(
            source["candidate"],
            name: "iosurface_delta.iosurface_source.candidate"
        )
        let names = try stringArray(
            source["candidate_source_names"],
            name: "iosurface_delta.iosurface_source.candidate_source_names"
        )
        let affected = try stringArray(
            source["affected_files"],
            name: "iosurface_delta.iosurface_source.affected_files"
        )
        guard Set(names) == Set(candidate.keys),
              Set(affected) == Set(candidate.keys),
              names.count == candidate.count,
              affected.count == candidate.count else {
            throw Error.invalidDelta(
                "IOSurface source candidate names and affected files must bind exactly the candidate map"
            )
        }
        let main = try nonEmptyString(
            source["main_candidate_source"],
            name: "iosurface_delta.iosurface_source.main_candidate_source"
        )
        guard candidate.keys.contains(main),
              URL(fileURLWithPath: main).lastPathComponent == "frame_buffer.cpp" else {
            throw Error.invalidDelta(
                "IOSurface source main_candidate_source must identify frame_buffer.cpp"
            )
        }
        for key in candidate.keys {
            guard !key.hasPrefix("/"),
                  !key.split(separator: "/").contains("..") else {
                throw Error.invalidDelta(
                    "IOSurface source candidate path escapes its repository: \(key)"
                )
            }
            let record = try dictionary(
                candidate[key],
                name: "iosurface_delta.iosurface_source.candidate.\(key)"
            )
            try requireString(
                record,
                key: "relative_path",
                equals: key,
                name: "iosurface_delta.iosurface_source.candidate.\(key).relative_path",
                delta: true
            )
            try requireNonEmptyString(
                record,
                key: "path",
                name: "iosurface_delta.iosurface_source.candidate.\(key).path"
            )
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.iosurface_source.candidate.\(key).sha256"
            )
            guard let size = record["size"] as? NSNumber, size.int64Value >= 0 else {
                throw Error.invalidDelta(
                    "iosurface_delta.iosurface_source.candidate.\(key).size must be non-negative"
                )
            }
        }

        let patch = try dictionary(source["patch"], name: "iosurface_delta.iosurface_source.patch")
        try requireNonEmptyString(patch, key: "path", name: "iosurface_delta.iosurface_source.patch.path")
        _ = try requireSHA256(patch, key: "sha256", name: "iosurface_delta.iosurface_source.patch.sha256")
        guard let patchSize = patch["size"] as? NSNumber, patchSize.int64Value > 0 else {
            throw Error.invalidDelta("iosurface_delta.iosurface_source.patch.size must be positive")
        }
        let existingChanges = try array(
            source["existing_source_changes_required"],
            name: "iosurface_delta.iosurface_source.existing_source_changes_required"
        )
        for (index, change) in existingChanges.enumerated() {
            try requireNonEmptyString(
                change,
                key: "path",
                name: "iosurface_delta.iosurface_source.existing_source_changes_required[\(index)].path"
            )
            _ = try requireSHA256(
                change,
                key: "sha256",
                name: "iosurface_delta.iosurface_source.existing_source_changes_required[\(index)].sha256"
            )
            guard let size = change["size"] as? NSNumber, size.int64Value >= 0 else {
                throw Error.invalidDelta(
                    "iosurface_delta.iosurface_source.existing_source_changes_required[\(index)].size must be non-negative"
                )
            }
        }
        let verification = try dictionary(
            source["verification"],
            name: "iosurface_delta.iosurface_source.verification"
        )
        try requirePassStatus(
            verification,
            key: "patch_dry_run_against_preimage",
            name: "iosurface_delta.iosurface_source.verification.patch_dry_run_against_preimage"
        )
        try requirePassStatus(
            verification,
            key: "git_diff_check",
            name: "iosurface_delta.iosurface_source.verification.git_diff_check"
        )
    }

    /// Validate the source summary emitted by the composed v2 engine proof.
    ///
    /// v2 is an incremental envelope: the current source map deliberately
    /// omits the unchanged v1 files (including frame_buffer.cpp), so there is
    /// no main candidate and there is no preimage map.  The final build proof
    /// binds those omitted files and their current objects through its
    /// predecessor/composed object records below.  Keeping this distinction
    /// explicit prevents a v1 hash map from being silently treated as a v2
    /// source proof.
    private static func validateIOSurfaceV2SourceSummary(
        _ source: [String: Any]
    ) throws {
        guard source["surface_v2_shape"] as? Bool == true else {
            throw Error.invalidDelta(
                "iosurface v2 source summary does not identify its v2 shape"
            )
        }
        try requireNonEmptyString(
            source,
            key: "provenance_path",
            name: "iosurface_delta.iosurface_source.provenance_path"
        )
        _ = try requireSHA256(
            source,
            key: "provenance_sha256",
            name: "iosurface_delta.iosurface_source.provenance_sha256"
        )
        try requireNonEmptyString(
            source,
            key: "repository",
            name: "iosurface_delta.iosurface_source.repository"
        )
        try validateIOSurfaceTransportDescriptor(
            source["transport"],
            name: "iosurface_delta.iosurface_source.transport"
        )

        let candidate = try dictionary(
            source["candidate"],
            name: "iosurface_delta.iosurface_source.candidate"
        )
        let names = try stringArray(
            source["candidate_source_names"],
            name: "iosurface_delta.iosurface_source.candidate_source_names"
        )
        let affected = try stringArray(
            source["affected_files"],
            name: "iosurface_delta.iosurface_source.affected_files"
        )
        guard Set(names) == Set(candidate.keys),
              Set(affected) == Set(candidate.keys),
              names.count == candidate.count,
              affected.count == candidate.count else {
            throw Error.invalidDelta(
                "IOSurface v2 source names and affected files must bind exactly the candidate map"
            )
        }
        guard source["main_candidate_source"] == nil || source["main_candidate_source"] is NSNull else {
            throw Error.invalidDelta(
                "IOSurface v2 source must not identify a main frame_buffer.cpp candidate"
            )
        }

        let candidateSizes = try dictionary(
            source["candidate_sizes"],
            name: "iosurface_delta.iosurface_source.candidate_sizes"
        )
        guard Set(candidateSizes.keys) == Set(candidate.keys) else {
            throw Error.invalidDelta(
                "IOSurface v2 candidate_sizes must bind exactly the candidate map"
            )
        }
        for key in candidate.keys {
            guard !key.hasPrefix("/"),
                  !key.split(separator: "/").contains("..") else {
                throw Error.invalidDelta(
                    "IOSurface v2 candidate path escapes its repository: \(key)"
                )
            }
            let record = try dictionary(
                candidate[key],
                name: "iosurface_delta.iosurface_source.candidate.\(key)"
            )
            try requireString(
                record,
                key: "relative_path",
                equals: key,
                name: "iosurface_delta.iosurface_source.candidate.\(key).relative_path",
                delta: true
            )
            try requireNonEmptyString(
                record,
                key: "path",
                name: "iosurface_delta.iosurface_source.candidate.\(key).path"
            )
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.iosurface_source.candidate.\(key).sha256"
            )
            guard let size = record["size"] as? NSNumber,
                  size.int64Value >= 0,
                  let expectedSize = candidateSizes[key] as? NSNumber,
                  expectedSize.int64Value == size.int64Value else {
                throw Error.invalidDelta(
                    "IOSurface v2 candidate size does not bind \(key)"
                )
            }
        }

        let patch = try dictionary(
            source["patch"],
            name: "iosurface_delta.iosurface_source.patch"
        )
        try requireNonEmptyString(
            patch,
            key: "path",
            name: "iosurface_delta.iosurface_source.patch.path"
        )
        _ = try requireSHA256(
            patch,
            key: "sha256",
            name: "iosurface_delta.iosurface_source.patch.sha256"
        )
        guard let patchSize = patch["size"] as? NSNumber,
              patchSize.int64Value > 0 else {
            throw Error.invalidDelta(
                "IOSurface v2 source patch.size must be positive"
            )
        }

        if let existingChanges = source["existing_source_changes_required"] {
            guard let changes = existingChanges as? [[String: Any]], changes.isEmpty else {
                throw Error.invalidDelta(
                    "IOSurface v2 source must not carry unbound existing source changes"
                )
            }
        }
        let incremental = try dictionary(
            source["incremental_from"],
            name: "iosurface_delta.iosurface_source.incremental_from"
        )
        let predecessorPatch = try nonEmptyString(
            incremental["patch"],
            name: "iosurface_delta.iosurface_source.incremental_from.patch"
        )
        let predecessorSource = try nonEmptyString(
            incremental["source_candidate"],
            name: "iosurface_delta.iosurface_source.incremental_from.source_candidate"
        )
        guard predecessorPatch.localizedCaseInsensitiveContains("new0011"),
              predecessorSource.localizedCaseInsensitiveContains("new0011") else {
            throw Error.invalidDelta(
                "IOSurface v2 source does not bind the reviewed new0011 predecessor"
            )
        }
        if let deltaSHA = incremental["delta_sha256"] {
            guard let deltaSHA = deltaSHA as? String, isSHA256(deltaSHA) else {
                throw Error.invalidDelta(
                    "IOSurface v2 incremental_from.delta_sha256 must be a SHA-256 digest"
                )
            }
        }

        let transportAPI = try dictionary(
            source["transport_api"],
            name: "iosurface_delta.iosurface_source.transport_api"
        )
        let transportC = try requireSHA256(
            transportAPI,
            key: "runtime_c_sha256",
            name: "iosurface_delta.iosurface_source.transport_api.runtime_c_sha256"
        )
        let transportHeader = try requireSHA256(
            transportAPI,
            key: "runtime_header_sha256",
            name: "iosurface_delta.iosurface_source.transport_api.runtime_header_sha256"
        )
        let cKey = "host/meomeo_surface_transport.c"
        let headerKey = "host/meomeo_surface_transport.h"
        guard transportC.caseInsensitiveCompare(
            stringValue((candidate[cKey] as? [String: Any])?["sha256"])
        ) == .orderedSame,
              transportHeader.caseInsensitiveCompare(
                stringValue((candidate[headerKey] as? [String: Any])?["sha256"])
              ) == .orderedSame else {
            throw Error.invalidDelta(
                "IOSurface v2 transport_api does not bind the candidate C/header sources"
            )
        }

        let verification = try dictionary(
            source["verification"],
            name: "iosurface_delta.iosurface_source.verification"
        )
        for key in ["delta_reconstruction", "patch_whitespace", "incremental_ninja"] {
            try requirePassStatus(
                verification,
                key: key,
                name: "iosurface_delta.iosurface_source.verification.\(key)"
            )
        }
        let engineSDK = try nonEmptyString(
            verification["engine_sdk"],
            name: "iosurface_delta.iosurface_source.verification.engine_sdk"
        ).lowercased()
        guard engineSDK.contains("arm64"), engineSDK.contains("macosx26.5") else {
            throw Error.invalidDelta(
                "IOSurface v2 verification.engine_sdk does not bind the arm64 MacOSX26.5 build"
            )
        }
        let softwareRendering = try nonEmptyString(
            verification["software_rendering"],
            name: "iosurface_delta.iosurface_source.verification.software_rendering"
        ).lowercased()
        guard softwareRendering.contains("not enabled") else {
            throw Error.invalidDelta(
                "IOSurface v2 verification does not record software rendering as disabled"
            )
        }
        if let fullFreeze = source["full_composed_freeze"] {
            let record = try dictionary(
                fullFreeze,
                name: "iosurface_delta.iosurface_source.full_composed_freeze"
            )
            _ = try nonEmptyString(
                record["path"],
                name: "iosurface_delta.iosurface_source.full_composed_freeze.path"
            )
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.iosurface_source.full_composed_freeze.sha256"
            )
            // The composed freeze names this union count explicitly; older
            // v2 producers used source_count for the same 27-file binding.
            let count = (record["source_count"] as? NSNumber)
                ?? (record["composed_union_count"] as? NSNumber)
            guard count?.int64Value == 27 else {
                throw Error.invalidDelta(
                    "IOSurface v2 full_composed_freeze must bind 27 sources"
                )
            }
        }
    }

    /// Validate the normalized source summary emitted by the composed
    /// new0011...new0015 proof.  The raw composed provenance has a different
    /// envelope from the v2 incremental provenance; by the time it is inside
    /// a managed delta, however, it is normalized to the same candidate-record
    /// shape.  Keep the 27-file union and the ordered patch chain explicit so
    /// a stale predecessor map cannot be substituted for the current source.
    private static func validateIOSurfaceComposedSourceSummary(
        _ source: [String: Any]
    ) throws {
        guard source["surface_composed_shape"] as? Bool == true else {
            throw Error.invalidDelta(
                "composed IOSurface source summary does not identify its composed shape"
            )
        }
        try requireNonEmptyString(
            source,
            key: "provenance_path",
            name: "iosurface_delta.iosurface_source.provenance_path"
        )
        _ = try requireSHA256(
            source,
            key: "provenance_sha256",
            name: "iosurface_delta.iosurface_source.provenance_sha256"
        )
        try requireNonEmptyString(
            source,
            key: "repository",
            name: "iosurface_delta.iosurface_source.repository"
        )
        try validateIOSurfaceTransportDescriptor(
            source["transport"],
            name: "iosurface_delta.iosurface_source.transport"
        )

        let candidate = try dictionary(
            source["candidate"],
            name: "iosurface_delta.iosurface_source.candidate"
        )
        guard candidate.count == 27 else {
            throw Error.invalidDelta(
                "composed IOSurface source candidate must bind exactly 27 files"
            )
        }
        let names = try stringArray(
            source["candidate_source_names"],
            name: "iosurface_delta.iosurface_source.candidate_source_names"
        )
        let affected = try stringArray(
            source["affected_files"],
            name: "iosurface_delta.iosurface_source.affected_files"
        )
        guard Set(names) == Set(candidate.keys),
              Set(affected) == Set(candidate.keys),
              names.count == candidate.count,
              affected.count == candidate.count else {
            throw Error.invalidDelta(
                "composed IOSurface source names and affected files must bind exactly the 27-file candidate map"
            )
        }
        let main = try nonEmptyString(
            source["main_candidate_source"],
            name: "iosurface_delta.iosurface_source.main_candidate_source"
        )
        guard main == "host/frame_buffer.cpp",
              candidate.keys.contains(main) else {
            throw Error.invalidDelta(
                "composed IOSurface source main_candidate_source must identify host/frame_buffer.cpp"
            )
        }

        let candidateSizes = try dictionary(
            source["candidate_sizes"],
            name: "iosurface_delta.iosurface_source.candidate_sizes"
        )
        guard Set(candidateSizes.keys) == Set(candidate.keys) else {
            throw Error.invalidDelta(
                "composed IOSurface candidate_sizes must bind exactly the candidate map"
            )
        }
        for key in candidate.keys {
            guard !key.hasPrefix("/"),
                  !key.split(separator: "/").contains("..") else {
                throw Error.invalidDelta(
                    "composed IOSurface candidate path escapes its repository: \(key)"
                )
            }
            let record = try dictionary(
                candidate[key],
                name: "iosurface_delta.iosurface_source.candidate.\(key)"
            )
            try requireString(
                record,
                key: "relative_path",
                equals: key,
                name: "iosurface_delta.iosurface_source.candidate.\(key).relative_path",
                delta: true
            )
            try requireNonEmptyString(
                record,
                key: "path",
                name: "iosurface_delta.iosurface_source.candidate.\(key).path"
            )
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.iosurface_source.candidate.\(key).sha256"
            )
            guard let size = record["size"] as? NSNumber,
                  size.int64Value >= 0,
                  let expectedSize = candidateSizes[key] as? NSNumber,
                  expectedSize.int64Value == size.int64Value else {
                throw Error.invalidDelta(
                    "composed IOSurface candidate size does not bind \(key)"
                )
            }
        }

        let patch = try dictionary(
            source["patch"],
            name: "iosurface_delta.iosurface_source.patch"
        )
        try requireNonEmptyString(
            patch,
            key: "path",
            name: "iosurface_delta.iosurface_source.patch.path"
        )
        _ = try requireSHA256(
            patch,
            key: "sha256",
            name: "iosurface_delta.iosurface_source.patch.sha256"
        )
        guard let patchSize = patch["size"] as? NSNumber,
              patchSize.int64Value > 0 else {
            throw Error.invalidDelta(
                "composed IOSurface source patch.size must be positive"
            )
        }
        let existingChanges = try array(
            source["existing_source_changes_required"],
            name: "iosurface_delta.iosurface_source.existing_source_changes_required"
        )
        for (index, change) in existingChanges.enumerated() {
            try requireNonEmptyString(
                change,
                key: "path",
                name: "iosurface_delta.iosurface_source.existing_source_changes_required[\(index)].path"
            )
            _ = try requireSHA256(
                change,
                key: "sha256",
                name: "iosurface_delta.iosurface_source.existing_source_changes_required[\(index)].sha256"
            )
            guard let size = change["size"] as? NSNumber, size.int64Value >= 0 else {
                throw Error.invalidDelta(
                    "composed IOSurface source change \(index).size must be non-negative"
                )
            }
            if let affectedFiles = change["affected_files"] as? [String] {
                guard !affectedFiles.isEmpty,
                      Set(affectedFiles).isSubset(of: Set(candidate.keys)) else {
                    throw Error.invalidDelta(
                        "composed IOSurface source change \(index).affected_files is not a candidate subset"
                    )
                }
            }
        }

        let patchChain = try array(
            source["patch_chain"],
            name: "iosurface_delta.iosurface_source.patch_chain"
        )
        var chainAffected = Set<String>()
        for (index, record) in patchChain.enumerated() {
            try requireNonEmptyString(
                record,
                key: "name",
                name: "iosurface_delta.iosurface_source.patch_chain[\(index)].name"
            )
            try requireNonEmptyString(
                record,
                key: "path",
                name: "iosurface_delta.iosurface_source.patch_chain[\(index)].path"
            )
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.iosurface_source.patch_chain[\(index)].sha256"
            )
            guard let size = record["size"] as? NSNumber, size.int64Value > 0 else {
                throw Error.invalidDelta(
                    "composed IOSurface source patch_chain[\(index)].size must be positive"
                )
            }
            let files = try stringArray(
                record["affected_files"],
                name: "iosurface_delta.iosurface_source.patch_chain[\(index)].affected_files"
            )
            guard Set(files).isSubset(of: Set(candidate.keys)) else {
                throw Error.invalidDelta(
                    "composed IOSurface source patch_chain[\(index)] names a non-candidate file"
                )
            }
            chainAffected.formUnion(files)
        }
        guard chainAffected == Set(candidate.keys) else {
            throw Error.invalidDelta(
                "composed IOSurface source patch_chain does not cover all 27 candidate files"
            )
        }

        let verification = try dictionary(
            source["verification"],
            name: "iosurface_delta.iosurface_source.verification"
        )
        for key in ["full_chain_hash", "incremental_ninja", "runtime_pixel_gate"] {
            try requirePassStatus(
                verification,
                key: key,
                name: "iosurface_delta.iosurface_source.verification.\(key)"
            )
        }
        let softwareRendering = try nonEmptyString(
            verification["software_rendering"],
            name: "iosurface_delta.iosurface_source.verification.software_rendering"
        ).lowercased()
        guard softwareRendering.contains("not enabled") else {
            throw Error.invalidDelta(
                "composed IOSurface verification does not record software rendering as disabled"
            )
        }
    }

    private static func validateIOSurfaceBuildEvidence(
        _ evidence: [String: Any],
        source: [String: Any],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        guard let schema = evidence["schema"] as? String,
              iosurfaceBuildSchemas.contains(schema) else {
            throw Error.invalidDelta("iosurface_delta.build_evidence.schema is not a reviewed IOSurface build schema")
        }
        if schema == "meomeoplayer.android-engine.iosurface-transport-build-receipt.v2" {
            try validateIOSurfaceModernBuildEvidence(
                evidence,
                source: source,
                candidateEntries: candidateEntries,
                mode: .incrementalV2
            )
            return
        }
        if schema == "meomeoplayer.android-engine.iosurface-transport-build-receipt.composed.v1" {
            try validateIOSurfaceModernBuildEvidence(
                evidence,
                source: source,
                candidateEntries: candidateEntries,
                mode: .composed
            )
            return
        }
        try requireString(evidence, key: "status", equals: "built", name: "iosurface_delta.build_evidence.status", delta: true)
        try requireString(evidence, key: "engine_link", equals: "pass", name: "iosurface_delta.build_evidence.engine_link", delta: true)
        try requireBool(evidence, key: "software_rendering_fallback", equals: false, name: "iosurface_delta.build_evidence.software_rendering_fallback", delta: true)
        _ = try requireSHA256(evidence, key: "receipt_sha256", name: "iosurface_delta.build_evidence.receipt_sha256")
        let sourceCandidates = try dictionary(source["candidate"], name: "iosurface_delta.iosurface_source.candidate")

        let provenance = try dictionary(evidence["provenance"], name: "iosurface_delta.build_evidence.provenance")
        try requireString(
            provenance,
            key: "path",
            equals: try nonEmptyString(source["provenance_path"], name: "iosurface_delta.iosurface_source.provenance_path"),
            name: "iosurface_delta.build_evidence.provenance.path",
            delta: true
        )
        try requireString(
            provenance,
            key: "sha256",
            equals: try nonEmptyString(source["provenance_sha256"], name: "iosurface_delta.iosurface_source.provenance_sha256"),
            name: "iosurface_delta.build_evidence.provenance.sha256",
            delta: true
        )

        let main = try nonEmptyString(source["main_candidate_source"], name: "iosurface_delta.iosurface_source.main_candidate_source")
        let sourceRecord = try dictionary(evidence["source"], name: "iosurface_delta.build_evidence.source")
        try requireSourceRecord(sourceRecord, matches: sourceCandidates, key: main, name: "iosurface_delta.build_evidence.source")
        let receiptSources = try dictionary(evidence["sources"], name: "iosurface_delta.build_evidence.sources")
        guard Set(receiptSources.keys) == Set(sourceCandidates.keys) else {
            throw Error.invalidDelta("IOSurface build evidence sources do not cover the complete candidate map")
        }
        for key in sourceCandidates.keys {
            let record = try dictionary(receiptSources[key], name: "iosurface_delta.build_evidence.sources.\(key)")
            try requireSourceRecord(record, matches: sourceCandidates, key: key, name: "iosurface_delta.build_evidence.sources.\(key)")
        }

        if let candidateSources = evidence["candidate_sources"] {
            let records = try dictionary(candidateSources, name: "iosurface_delta.build_evidence.candidate_sources")
            guard Set(records.keys) == Set(sourceCandidates.keys) else {
                throw Error.invalidDelta("IOSurface build evidence candidate_sources are incomplete")
            }
        }
        if let preconditions = evidence["preconditions"] {
            let preconditionObject = try dictionary(preconditions, name: "iosurface_delta.build_evidence.preconditions")
            if let value = preconditionObject["sources"] {
                let records = try dictionary(value, name: "iosurface_delta.build_evidence.preconditions.sources")
                guard Set(records.keys) == Set(sourceCandidates.keys) else {
                    throw Error.invalidDelta("IOSurface build evidence precondition sources are incomplete")
                }
            }
        }
        if let freezeHashes = evidence["source_freeze_hashes"],
           !(freezeHashes is NSNull) {
            let hashes = try stringDictionary(freezeHashes, name: "iosurface_delta.build_evidence.source_freeze_hashes")
            guard Set(hashes.keys) == Set(sourceCandidates.keys) else {
                throw Error.invalidDelta("IOSurface build evidence source freeze hashes are incomplete")
            }
            for key in sourceCandidates.keys {
                guard hashes[key]?.caseInsensitiveCompare(stringValue((sourceCandidates[key] as? [String: Any])?["sha256"])) == .orderedSame else {
                    throw Error.invalidDelta("IOSurface build evidence source freeze hash mismatch for \(key)")
                }
            }
        }

        let freeze = try dictionary(evidence["candidate_freeze"], name: "iosurface_delta.build_evidence.candidate_freeze")
        guard let freezeSchema = freeze["schema"] as? String,
              iosurfaceFreezeSchemas.contains(freezeSchema) else {
            throw Error.invalidDelta("iosurface_delta.build_evidence.candidate_freeze.schema is not reviewed")
        }
        try requireString(freeze, key: "status", equals: "frozen", name: "iosurface_delta.build_evidence.candidate_freeze.status", delta: true)
        try requireNonEmptyString(freeze, key: "path", name: "iosurface_delta.build_evidence.candidate_freeze.path")
        _ = try requireSHA256(freeze, key: "sha256", name: "iosurface_delta.build_evidence.candidate_freeze.sha256")
        let freezeSources = try dictionary(freeze["sources"], name: "iosurface_delta.build_evidence.candidate_freeze.sources")
        guard Set(freezeSources.keys) == Set(sourceCandidates.keys) else {
            throw Error.invalidDelta("candidate freeze sources do not cover the complete candidate map")
        }
        for key in sourceCandidates.keys {
            let record = try dictionary(freezeSources[key], name: "iosurface_delta.build_evidence.candidate_freeze.sources.\(key)")
            try requireSourceRecord(record, matches: sourceCandidates, key: key, name: "iosurface_delta.build_evidence.candidate_freeze.sources.\(key)")
        }
        let preimages = try stringDictionary(freeze["preimages"], name: "iosurface_delta.build_evidence.candidate_freeze.preimages")
        guard Set(preimages.keys) == Set(sourceCandidates.keys),
              preimages.values.allSatisfy(isSHA256) else {
            throw Error.invalidDelta("candidate freeze preimages are incomplete or malformed")
        }
        let freezePatch = try dictionary(freeze["patch"], name: "iosurface_delta.build_evidence.candidate_freeze.patch")
        try requireNonEmptyString(freezePatch, key: "path", name: "iosurface_delta.build_evidence.candidate_freeze.patch.path")
        _ = try requireSHA256(freezePatch, key: "sha256", name: "iosurface_delta.build_evidence.candidate_freeze.patch.sha256")
        let freezeAffected = try stringArray(freeze["affected_files"], name: "iosurface_delta.build_evidence.candidate_freeze.affected_files")
        guard Set(freezeAffected) == Set(sourceCandidates.keys) else {
            throw Error.invalidDelta("candidate freeze affected_files do not cover the complete candidate map")
        }

        // The IOSurface receipt has an explicit candidate-object map and a
        // GL-server archive in addition to the backend archive and dylib.  The
        // older async-capture validator required a renderer_impl.cpp object;
        // that translation unit is not part of this candidate and must not be
        // invented or aliased here.  Bind every actual IOSurface translation
        // unit instead.
        let translationUnitNames = Set(sourceCandidates.keys.filter { key in
            switch URL(fileURLWithPath: key).pathExtension.lowercased() {
            case "c", "cc", "cpp", "cxx", "m", "mm":
                return true
            default:
                return false
            }
        })
        guard !translationUnitNames.isEmpty else {
            throw Error.invalidDelta(
                "IOSurface build evidence has no candidate translation units"
            )
        }

        let candidateObjects = try dictionary(
            evidence["candidate_objects"],
            name: "iosurface_delta.build_evidence.candidate_objects"
        )
        guard Set(candidateObjects.keys) == translationUnitNames else {
            throw Error.invalidDelta(
                "IOSurface build evidence candidate_objects must bind every candidate translation unit"
            )
        }
        var candidateObjectPaths = Set<String>()
        let sourcePaths = Set(sourceCandidates.values.compactMap { value in
            (value as? [String: Any])?["path"] as? String
        })
        for key in translationUnitNames {
            let record = try dictionary(
                candidateObjects[key],
                name: "iosurface_delta.build_evidence.candidate_objects.\(key)"
            )
            let objectPath = try nonEmptyString(
                record["path"],
                name: "iosurface_delta.build_evidence.candidate_objects.\(key).path"
            )
            guard candidateObjectPaths.insert(objectPath).inserted else {
                throw Error.invalidDelta(
                    "IOSurface build evidence candidate objects reuse one output path"
                )
            }
            guard !sourcePaths.contains(objectPath) else {
                throw Error.invalidDelta(
                    "IOSurface build evidence candidate object points at a source file: \(key)"
                )
            }
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.build_evidence.candidate_objects.\(key).sha256"
            )
            guard let size = record["size"] as? NSNumber, size.int64Value >= 0 else {
                throw Error.invalidDelta(
                    "iosurface_delta.build_evidence.candidate_objects.\(key).size must be non-negative"
                )
            }
        }

        let outputs = try dictionary(
            evidence["outputs"],
            name: "iosurface_delta.build_evidence.outputs"
        )
        let requiredOutputs = ["static_archive", "gl_archive", "backend_dylib"]
        var outputPaths = Set<String>()
        for name in requiredOutputs {
            let record = try dictionary(
                outputs[name],
                name: "iosurface_delta.build_evidence.outputs.\(name)"
            )
            let outputPath = try nonEmptyString(
                record["path"],
                name: "iosurface_delta.build_evidence.outputs.\(name).path"
            )
            guard outputPaths.insert(outputPath).inserted else {
                throw Error.invalidDelta(
                    "IOSurface build evidence archive/backend outputs reuse one path"
                )
            }
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.build_evidence.outputs.\(name).sha256"
            )
            guard let size = record["size"] as? NSNumber, size.int64Value >= 0 else {
                throw Error.invalidDelta(
                    "iosurface_delta.build_evidence.outputs.\(name).size must be non-negative"
                )
            }
        }
        guard candidateObjectPaths.isDisjoint(with: outputPaths) else {
            throw Error.invalidDelta(
                "IOSurface build evidence candidate objects overlap archive/backend outputs"
            )
        }
        let backendOutput = try dictionary(
            outputs["backend_dylib"],
            name: "iosurface_delta.build_evidence.outputs.backend_dylib"
        )
        try requireString(
            backendOutput,
            key: "sha256",
            equals: try inventoryHash(candidateEntries, path: backendPath),
            name: "iosurface_delta.build_evidence.outputs.backend_dylib.sha256",
            delta: true
        )

        let evidenceRecords = try dictionary(
            evidence["evidence"],
            name: "iosurface_delta.build_evidence.evidence"
        )
        // These are the IOSurface build's real command/log records.  The
        // static and link logs contain the exact compiler/linker invocations;
        // ninja_commands is the complete command manifest and the no-op log
        // proves the final dependency check.  Keep source_freeze as an
        // evidence role as well as the structured candidate_freeze object.
        let requiredRoles: Set<String> = [
            "forced_incremental_static_build_log",
            "forced_incremental_backend_link_log",
            "final_noop_dependency_check_log",
            "ninja_commands",
            "source_freeze",
        ]
        guard requiredRoles.isSubset(of: Set(evidenceRecords.keys)) else {
            throw Error.invalidDelta(
                "IOSurface build evidence is missing command/log roles"
            )
        }
        var evidencePaths = Set<String>()
        for role in requiredRoles {
            let record = try dictionary(
                evidenceRecords[role],
                name: "iosurface_delta.build_evidence.evidence.\(role)"
            )
            let evidencePath = try nonEmptyString(
                record["path"],
                name: "iosurface_delta.build_evidence.evidence.\(role).path"
            )
            guard evidencePaths.insert(evidencePath).inserted else {
                throw Error.invalidDelta(
                    "IOSurface build evidence command/log roles reuse one path"
                )
            }
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.build_evidence.evidence.\(role).sha256"
            )
            guard let size = record["size"] as? NSNumber, size.int64Value >= 0 else {
                throw Error.invalidDelta(
                    "IOSurface build evidence evidence.\(role).size must be non-negative"
                )
            }
        }
        try requireNonEmptyString(evidence, key: "file_description", name: "iosurface_delta.build_evidence.file_description")
    }

    /// Validate the current v2/composed build envelopes.  These receipts do
    /// not use the legacy role-based evidence layout: v2 carries a delta
    /// object map plus a composed predecessor union, while the composed
    /// receipt carries all 11 current translation-unit objects directly.
    /// The historical v1 object record is never used as the current object;
    /// the composed map must bind the bytes that the new backend was actually
    /// linked from.
    private static func validateIOSurfaceModernBuildEvidence(
        _ evidence: [String: Any],
        source: [String: Any],
        candidateEntries: [String: ManagedAndroidSystemFile],
        mode: IOSurfaceModernBuildMode
    ) throws {
        let isComposed = mode == .composed
        // The v2 source proof carries the complete 27-file union, while its
        // build receipt binds only the current incremental candidate map.
        // Use that receipt map for object/source/freeze binding; the union
        // helper below separately checks the omitted historical frame unit.
        let sourceCandidates: [String: Any]
        if isComposed {
            sourceCandidates = try dictionary(
                source["candidate"],
                name: "iosurface_delta.iosurface_source.candidate"
            )
        } else if let receiptCandidates = evidence["candidate_sources"] {
            sourceCandidates = try dictionary(
                receiptCandidates,
                name: "iosurface_delta.build_evidence.candidate_sources"
            )
        } else {
            sourceCandidates = try dictionary(
                source["candidate"],
                name: "iosurface_delta.iosurface_source.candidate"
            )
        }
        if isComposed {
            guard source["surface_composed_shape"] as? Bool == true,
                  sourceCandidates.count == 27 else {
                throw Error.invalidDelta(
                    "composed IOSurface build evidence is not paired with the full 27-file source proof"
                )
            }
        } else {
            guard source["surface_v2_shape"] as? Bool == true else {
                throw Error.invalidDelta(
                    "IOSurface v2 build evidence is not paired with the v2 source proof"
                )
            }
        }

        if isComposed {
            try requireString(
                evidence,
                key: "status",
                equals: "frozen-current-engine-build",
                name: "iosurface_delta.build_evidence.status",
                delta: true
            )
        } else {
            try requireString(
                evidence,
                key: "status",
                equals: "built",
                name: "iosurface_delta.build_evidence.status",
                delta: true
            )
        }
        if evidence["engine_link"] != nil {
            try requireString(
                evidence,
                key: "engine_link",
                equals: "pass",
                name: "iosurface_delta.build_evidence.engine_link",
                delta: true
            )
        } else if !isComposed {
            throw Error.invalidDelta(
                "IOSurface v2 build evidence has no passed engine link"
            )
        }
        try requireBool(
            evidence,
            key: "software_rendering_fallback",
            equals: false,
            name: "iosurface_delta.build_evidence.software_rendering_fallback",
            delta: true
        )
        _ = try requireSHA256(
            evidence,
            key: "receipt_sha256",
            name: "iosurface_delta.build_evidence.receipt_sha256"
        )

        let provenance = try dictionary(
            evidence["provenance"],
            name: "iosurface_delta.build_evidence.provenance"
        )
        try requireString(
            provenance,
            key: "path",
            equals: try nonEmptyString(
                source["provenance_path"],
                name: "iosurface_delta.iosurface_source.provenance_path"
            ),
            name: "iosurface_delta.build_evidence.provenance.path",
            delta: true
        )
        try requireString(
            provenance,
            key: "sha256",
            equals: try nonEmptyString(
                source["provenance_sha256"],
                name: "iosurface_delta.iosurface_source.provenance_sha256"
            ),
            name: "iosurface_delta.build_evidence.provenance.sha256",
            delta: true
        )

        let receiptSources = try dictionary(
            evidence["sources"],
            name: "iosurface_delta.build_evidence.sources"
        )
        try validateIOSurfaceSourceBindingMap(
            receiptSources,
            candidates: sourceCandidates,
            name: "iosurface_delta.build_evidence.sources"
        )
        if isComposed {
            let sourceRecord = try dictionary(
                evidence["source"],
                name: "iosurface_delta.build_evidence.source"
            )
            try requireSourceRecord(
                sourceRecord,
                matches: sourceCandidates,
                key: "host/frame_buffer.cpp",
                name: "iosurface_delta.build_evidence.source"
            )
        } else if let sourceRecord = evidence["source"] {
            guard sourceRecord is NSNull else {
                throw Error.invalidDelta(
                    "IOSurface v2 build evidence must not reintroduce a legacy main source record"
                )
            }
        }

        if let candidateSources = evidence["candidate_sources"] {
            let records = try dictionary(
                candidateSources,
                name: "iosurface_delta.build_evidence.candidate_sources"
            )
            try validateIOSurfaceSourceBindingMap(
                records,
                candidates: sourceCandidates,
                name: "iosurface_delta.build_evidence.candidate_sources"
            )
        }
        if let preconditions = evidence["preconditions"] {
            let object = try dictionary(
                preconditions,
                name: "iosurface_delta.build_evidence.preconditions"
            )
            if let value = object["sources"] {
                let records = try dictionary(
                    value,
                    name: "iosurface_delta.build_evidence.preconditions.sources"
                )
                try validateIOSurfaceSourceBindingMap(
                    records,
                    candidates: sourceCandidates,
                    name: "iosurface_delta.build_evidence.preconditions.sources"
                )
            }
        }
        if let freezeHashes = evidence["source_freeze_hashes"],
           !(freezeHashes is NSNull) {
            let hashes = try stringDictionary(
                freezeHashes,
                name: "iosurface_delta.build_evidence.source_freeze_hashes"
            )
            guard Set(hashes.keys) == Set(sourceCandidates.keys) else {
                throw Error.invalidDelta(
                    "IOSurface build evidence source freeze hashes are incomplete"
                )
            }
            for key in sourceCandidates.keys {
                let expected = try nonEmptyString(
                    (sourceCandidates[key] as? [String: Any])?["sha256"],
                    name: "iosurface_delta.iosurface_source.candidate.\(key).sha256"
                )
                guard hashes[key]?.caseInsensitiveCompare(expected) == .orderedSame else {
                    throw Error.invalidDelta(
                        "IOSurface build evidence source freeze hash mismatch for \(key)"
                    )
                }
            }
        }

        let freeze = try dictionary(
            evidence["candidate_freeze"],
            name: "iosurface_delta.build_evidence.candidate_freeze"
        )
        let expectedFreezeSchema = isComposed
            ? "meomeoplayer.android-engine.iosurface-transport-source-freeze.composed.v1"
            : "meomeoplayer.android-engine.iosurface-transport-source-freeze.v2"
        try requireString(
            freeze,
            key: "schema",
            equals: expectedFreezeSchema,
            name: "iosurface_delta.build_evidence.candidate_freeze.schema",
            delta: true
        )
        let expectedFreezeStatus = isComposed ? "frozen-current-engine-source" : "frozen"
        try requireString(
            freeze,
            key: "status",
            equals: expectedFreezeStatus,
            name: "iosurface_delta.build_evidence.candidate_freeze.status",
            delta: true
        )
        try requireNonEmptyString(
            freeze,
            key: "path",
            name: "iosurface_delta.build_evidence.candidate_freeze.path"
        )
        _ = try requireSHA256(
            freeze,
            key: "sha256",
            name: "iosurface_delta.build_evidence.candidate_freeze.sha256"
        )
        let freezeSources = try dictionary(
            freeze["sources"],
            name: "iosurface_delta.build_evidence.candidate_freeze.sources"
        )
        try validateIOSurfaceSourceBindingMap(
            freezeSources,
            candidates: sourceCandidates,
            name: "iosurface_delta.build_evidence.candidate_freeze.sources"
        )
        guard let preimages = freeze["preimages"] as? [String: Any],
              preimages.isEmpty else {
            throw Error.invalidDelta(
                "current IOSurface source freeze must have an empty preimages map"
            )
        }
        let freezePatch = try dictionary(
            freeze["patch"],
            name: "iosurface_delta.build_evidence.candidate_freeze.patch"
        )
        let sourcePatch = try dictionary(
            source["patch"],
            name: "iosurface_delta.iosurface_source.patch"
        )
        try requireString(
            freezePatch,
            key: "path",
            equals: try nonEmptyString(sourcePatch["path"], name: "iosurface_delta.iosurface_source.patch.path"),
            name: "iosurface_delta.build_evidence.candidate_freeze.patch.path",
            delta: true
        )
        try requireString(
            freezePatch,
            key: "sha256",
            equals: try nonEmptyString(sourcePatch["sha256"], name: "iosurface_delta.iosurface_source.patch.sha256"),
            name: "iosurface_delta.build_evidence.candidate_freeze.patch.sha256",
            delta: true
        )
        if let freezePatchSize = freezePatch["size"] as? NSNumber,
           let sourcePatchSize = sourcePatch["size"] as? NSNumber {
            guard freezePatchSize.int64Value == sourcePatchSize.int64Value else {
                throw Error.invalidDelta(
                    "IOSurface candidate freeze patch size does not bind source provenance"
                )
            }
        }
        let freezeAffected = try stringArray(
            freeze["affected_files"],
            name: "iosurface_delta.build_evidence.candidate_freeze.affected_files"
        )
        guard Set(freezeAffected) == Set(sourceCandidates.keys) else {
            throw Error.invalidDelta(
                "current IOSurface source freeze affected_files do not cover its candidate map"
            )
        }
        try requireBool(
            freeze,
            key: "source_content_unchanged_during_build",
            equals: true,
            name: "iosurface_delta.build_evidence.candidate_freeze.source_content_unchanged_during_build",
            delta: true
        )
        if !isComposed {
            let predecessor = try dictionary(
                source["incremental_from"],
                name: "iosurface_delta.build_evidence.candidate_freeze.incremental_from"
            )
            let predecessorText = try nonEmptyString(
                predecessor["source_candidate"],
                name: "iosurface_delta.build_evidence.candidate_freeze.incremental_from.source_candidate"
            )
            guard predecessorText.localizedCaseInsensitiveContains("new0011") else {
                throw Error.invalidDelta(
                    "IOSurface v2 source freeze does not bind the new0011 predecessor"
                )
            }
        } else {
            guard let unionCount = freeze["composed_union_count"] as? NSNumber,
                  unionCount.int64Value == 27 else {
                throw Error.invalidDelta(
                    "composed IOSurface source freeze does not bind the 27-file union"
                )
            }
            let chain = try array(
                freeze["patch_chain"],
                name: "iosurface_delta.build_evidence.candidate_freeze.patch_chain"
            )
            guard chain.count >= 2 else {
                throw Error.invalidDelta(
                    "composed IOSurface source freeze has no ordered patch chain"
                )
            }
        }

        let translationUnitNames = Set(sourceCandidates.keys.filter { key in
            switch URL(fileURLWithPath: key).pathExtension.lowercased() {
            case "c", "cc", "cpp", "cxx", "m", "mm":
                return true
            default:
                return false
            }
        })
        guard !translationUnitNames.isEmpty else {
            throw Error.invalidDelta(
                "IOSurface build evidence has no candidate translation units"
            )
        }
        if isComposed {
            guard translationUnitNames.count == 11 else {
                throw Error.invalidDelta(
                    "composed IOSurface build evidence must bind 11 translation units"
                )
            }
        }

        let candidateObjects = try dictionary(
            evidence["candidate_objects"],
            name: "iosurface_delta.build_evidence.candidate_objects"
        )
        guard Set(candidateObjects.keys) == translationUnitNames else {
            throw Error.invalidDelta(
                "IOSurface build evidence candidate_objects must bind every current translation unit"
            )
        }
        let sourcePaths = Set(sourceCandidates.values.compactMap { value in
            (value as? [String: Any])?["path"] as? String
        })
        var candidateObjectRecords: [String: [String: Any]] = [:]
        var candidateObjectPaths = Set<String>()
        for key in translationUnitNames {
            let record = try validateIOSurfaceArtifact(
                candidateObjects[key],
                name: "iosurface_delta.build_evidence.candidate_objects.\(key)",
                disallowedPaths: sourcePaths
            )
            guard candidateObjectPaths.insert(record["path"] as! String).inserted else {
                throw Error.invalidDelta(
                    "IOSurface build evidence candidate objects reuse one output path"
                )
            }
            candidateObjectRecords[key] = record
        }

        let outputs = try dictionary(
            evidence["outputs"],
            name: "iosurface_delta.build_evidence.outputs"
        )
        let requiredOutputs = ["static_archive", "backend_dylib"]
        var outputRecords: [String: [String: Any]] = [:]
        var outputPaths = Set<String>()
        for name in requiredOutputs {
            let record = try validateIOSurfaceArtifact(
                outputs[name],
                name: "iosurface_delta.build_evidence.outputs.\(name)",
                disallowedPaths: sourcePaths
            )
            let path = record["path"] as! String
            guard outputPaths.insert(path).inserted else {
                throw Error.invalidDelta(
                    "IOSurface build evidence outputs reuse one path"
                )
            }
            outputRecords[name] = record
        }
        guard candidateObjectPaths.isDisjoint(with: outputPaths) else {
            throw Error.invalidDelta(
                "IOSurface build evidence candidate objects overlap archive/backend outputs"
            )
        }
        try requireIOSurfaceArtifactMatches(
            outputRecords["backend_dylib"]!,
            expected: [
                "path": outputRecords["backend_dylib"]!["path"]!,
                "sha256": try inventoryHash(candidateEntries, path: backendPath),
                "size": outputRecords["backend_dylib"]!["size"]!,
            ],
            name: "iosurface_delta.build_evidence.outputs.backend_dylib"
        )

        let buildMetadata = try dictionary(
            source["build_metadata"],
            name: "iosurface_delta.iosurface_source.build_metadata"
        )
        let sourceOutputs = try dictionary(
            buildMetadata["outputs"],
            name: "iosurface_delta.iosurface_source.build_metadata.outputs"
        )
        for name in requiredOutputs {
            let record = try dictionary(
                sourceOutputs[name],
                name: "iosurface_delta.iosurface_source.build_metadata.outputs.\(name)"
            )
            try requireIOSurfaceArtifactMatches(
                outputRecords[name]!,
                expected: record,
                name: "iosurface_delta.iosurface_source.build_metadata.outputs.\(name)"
            )
        }
        let sourceBuildObjects = try dictionary(
            buildMetadata["candidate_objects"],
            name: "iosurface_delta.iosurface_source.build_metadata.candidate_objects"
        )
        guard Set(sourceBuildObjects.keys) == Set(translationUnitNames) else {
            throw Error.invalidDelta(
                "IOSurface source build metadata object map is incomplete"
            )
        }
        for key in translationUnitNames {
            let record = try validateIOSurfaceArtifact(
                sourceBuildObjects[key],
                name: "iosurface_delta.iosurface_source.build_metadata.candidate_objects.\(key)",
                disallowedPaths: sourcePaths
            )
            try requireIOSurfaceArtifactMatches(
                candidateObjectRecords[key]!,
                expected: record,
                name: "iosurface_delta.iosurface_source.build_metadata.candidate_objects.\(key)"
            )
        }
        let sourceBuildLog = try dictionary(
            buildMetadata["log"],
            name: "iosurface_delta.iosurface_source.build_metadata.log"
        )
        _ = try validateIOSurfaceArtifact(
            sourceBuildLog,
            name: "iosurface_delta.iosurface_source.build_metadata.log"
        )
        let toolchain = try dictionary(
            buildMetadata["toolchain"],
            name: "iosurface_delta.iosurface_source.build_metadata.toolchain"
        )
        try requireString(
            toolchain,
            key: "architecture",
            equals: "arm64",
            name: "iosurface_delta.iosurface_source.build_metadata.toolchain.architecture",
            delta: true
        )
        try requireBool(
            toolchain,
            key: "software_rendering_fallback",
            equals: false,
            name: "iosurface_delta.iosurface_source.build_metadata.toolchain.software_rendering_fallback",
            delta: true
        )
        if let install = toolchain["install"] as? Bool, install {
            throw Error.invalidDelta(
                "IOSurface source build metadata records an install"
            )
        }
        if let launched = toolchain["runtime_launch"] as? Bool, launched {
            throw Error.invalidDelta(
                "IOSurface source build metadata records a runtime launch"
            )
        }
        if let sdk = toolchain["macos_sdk"] as? String, sdk != "26.5" {
            throw Error.invalidDelta(
                "IOSurface source build metadata does not bind MacOSX26.5"
            )
        }

        let buildIdentity = try dictionary(
            evidence["build_identity"],
            name: "iosurface_delta.build_evidence.build_identity"
        )
        try requireString(
            buildIdentity,
            key: "architecture",
            equals: "arm64",
            name: "iosurface_delta.build_evidence.build_identity.architecture",
            delta: true
        )
        guard let declaredTranslationUnits = buildIdentity["candidate_translation_units"] as? NSNumber,
              declaredTranslationUnits.int64Value == Int64(translationUnitNames.count) else {
            throw Error.invalidDelta(
                "IOSurface build identity candidate_translation_units does not match the source map"
            )
        }
        try requireString(
            buildIdentity,
            key: "target",
            equals: "lib64/libgfxstream_backend.dylib",
            name: "iosurface_delta.build_evidence.build_identity.target",
            delta: true
        )
        let staticArchivePath = try nonEmptyString(
            buildIdentity["static_archive"],
            name: "iosurface_delta.build_evidence.build_identity.static_archive"
        )
        guard staticArchivePath == outputRecords["static_archive"]!["path"] as! String else {
            throw Error.invalidDelta(
                "IOSurface build identity static_archive does not bind the output"
            )
        }

        if let rawCommandMap = evidence["command_map"],
           !(rawCommandMap is NSNull) {
            let commandMap = try dictionary(
                rawCommandMap,
                name: "iosurface_delta.build_evidence.command_map"
            )
            let incrementalCommand = try nonEmptyString(
                commandMap["incremental"],
                name: "iosurface_delta.build_evidence.command_map.incremental"
            ).lowercased()
            guard incrementalCommand.contains("ninja"),
                  incrementalCommand.contains("gfxstream_backend_static"),
                  incrementalCommand.contains("lib64/libgfxstream_backend.dylib") else {
                throw Error.invalidDelta(
                    "IOSurface command_map.incremental does not bind the backend build"
                )
            }
            let finalCheck = try nonEmptyString(
                commandMap["final_dependency_check"],
                name: "iosurface_delta.build_evidence.command_map.final_dependency_check"
            ).lowercased()
            guard finalCheck.contains("ninja") || finalCheck.contains("hash") else {
                throw Error.invalidDelta(
                    "IOSurface command_map.final_dependency_check does not bind the final dependency check"
                )
            }
        } else {
            // The new0016 receipt omits the legacy command_map field. Its
            // path-keyed evidence still binds the actual build log, while
            // build_identity and engine_link bind the target and link result.
            let records = try dictionary(
                evidence["evidence"],
                name: "iosurface_delta.build_evidence.evidence"
            )
            let hasBuildLog = records.values.contains { value in
                guard let record = value as? [String: Any],
                      let path = record["path"] as? String else { return false }
                return path.lowercased().contains("build.log")
            }
            guard hasBuildLog,
                  evidence["engine_link"] as? String == "pass" else {
                throw Error.invalidDelta(
                    "IOSurface build evidence lacks an explicit command map and bound build log"
                )
            }
        }

        if mode == .incrementalV2 {
            try validateIOSurfaceComposedObjectUnion(
                evidence,
                sourceCandidates: sourceCandidates,
                candidateObjectRecords: candidateObjectRecords,
                sourcePaths: sourcePaths
            )
        } else if let composed = evidence["composed_candidate_objects"] {
            let composedRecords = try dictionary(
                composed,
                name: "iosurface_delta.build_evidence.composed_candidate_objects"
            )
            guard Set(composedRecords.keys) == Set(translationUnitNames) else {
                throw Error.invalidDelta(
                    "composed IOSurface candidate object map is incomplete"
                )
            }
            for key in translationUnitNames {
                let record = try validateIOSurfaceArtifact(
                    composedRecords[key],
                    name: "iosurface_delta.build_evidence.composed_candidate_objects.\(key)",
                    disallowedPaths: sourcePaths
                )
                try requireIOSurfaceArtifactMatches(
                    record,
                    expected: candidateObjectRecords[key]!,
                    name: "iosurface_delta.build_evidence.composed_candidate_objects.\(key)"
                )
            }
        }

        if let fullFreeze = evidence["full_composed_freeze"] {
            let record = try dictionary(
                fullFreeze,
                name: "iosurface_delta.build_evidence.full_composed_freeze"
            )
            _ = try nonEmptyString(
                record["path"],
                name: "iosurface_delta.build_evidence.full_composed_freeze.path"
            )
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.build_evidence.full_composed_freeze.sha256"
            )
            guard let count = record["source_count"] as? NSNumber, count.int64Value == 27 else {
                throw Error.invalidDelta(
                    "IOSurface full_composed_freeze must bind 27 sources"
                )
            }
        }

        let evidenceRecords = try dictionary(
            evidence["evidence"],
            name: "iosurface_delta.build_evidence.evidence"
        )
        if mode == .incrementalV2 {
            // v2's current candidate_freeze is the incremental v3 freeze;
            // the third path-keyed evidence record is the complete composed
            // predecessor freeze carried by the source proof.
            let freezeEvidence = (source["full_composed_freeze"] as? [String: Any]) ?? freeze
            let freezeEvidencePath = try nonEmptyString(
                freezeEvidence["path"],
                name: "IOSurface v2 composed freeze.path"
            )
            guard evidenceRecords.count == 3 else {
                throw Error.invalidDelta(
                    "IOSurface v2 build evidence must contain exactly the build log, freeze, and patch"
                )
            }
            let expectedLog = try dictionary(
                buildMetadata["log"],
                name: "iosurface_delta.iosurface_source.build_metadata.log"
            )
            let expectedPatch = sourcePatch
            let expectedPaths = Set([
                try nonEmptyString(expectedLog["path"], name: "IOSurface v2 build log.path"),
                try nonEmptyString(expectedPatch["path"], name: "IOSurface v2 build patch.path"),
                freezeEvidencePath,
            ])
            var seen = Set<String>()
            for (key, value) in evidenceRecords {
                let record = try validateIOSurfaceArtifact(
                    value,
                    name: "iosurface_delta.build_evidence.evidence.\(key)"
                )
                let path = record["path"] as! String
                guard key == path, expectedPaths.contains(path), seen.insert(path).inserted else {
                    throw Error.invalidDelta(
                        "IOSurface v2 build evidence contains an undeclared or duplicate path"
                    )
                }
                if path == (expectedLog["path"] as? String) {
                    try requireIOSurfaceArtifactMatches(
                        record,
                        expected: expectedLog,
                        name: "iosurface_delta.build_evidence.evidence.\(path)"
                    )
                } else if path == (expectedPatch["path"] as? String) {
                    try requireIOSurfaceArtifactMatches(
                        record,
                        expected: expectedPatch,
                        name: "iosurface_delta.build_evidence.evidence.\(path)"
                    )
                } else {
                    let freezeSHA = try requireSHA256(
                        freezeEvidence,
                        key: "sha256",
                        name: "IOSurface v2 composed freeze.sha256"
                    )
                    guard path == freezeEvidencePath,
                          (record["sha256"] as? String)?.caseInsensitiveCompare(freezeSHA) == .orderedSame else {
                        throw Error.invalidDelta(
                            "IOSurface v2 build evidence freeze record does not bind candidate_freeze"
                        )
                    }
                }
            }
            guard seen == expectedPaths else {
                throw Error.invalidDelta(
                    "IOSurface v2 build evidence does not cover its log and patch exactly"
                )
            }
        } else {
            guard evidenceRecords["build_log"] != nil,
                  evidenceRecords["static_archive"] != nil,
                  evidenceRecords["backend_dylib"] != nil else {
                throw Error.invalidDelta(
                    "composed IOSurface build evidence is missing build/output records"
                )
            }
            let buildLog = try validateIOSurfaceArtifact(
                evidenceRecords["build_log"],
                name: "iosurface_delta.build_evidence.evidence.build_log"
            )
            try requireIOSurfaceArtifactMatches(
                buildLog,
                expected: sourceBuildLog,
                name: "iosurface_delta.build_evidence.evidence.build_log"
            )
            try requireIOSurfaceArtifactMatches(
                try validateIOSurfaceArtifact(
                    evidenceRecords["static_archive"],
                    name: "iosurface_delta.build_evidence.evidence.static_archive"
                ),
                expected: outputRecords["static_archive"]!,
                name: "iosurface_delta.build_evidence.evidence.static_archive"
            )
            try requireIOSurfaceArtifactMatches(
                try validateIOSurfaceArtifact(
                    evidenceRecords["backend_dylib"],
                    name: "iosurface_delta.build_evidence.evidence.backend_dylib"
                ),
                expected: outputRecords["backend_dylib"]!,
                name: "iosurface_delta.build_evidence.evidence.backend_dylib"
            )
        }
        try requireNonEmptyString(
            evidence,
            key: "file_description",
            name: "iosurface_delta.build_evidence.file_description"
        )
    }

    private static func validateIOSurfaceSourceBindingMap(
        _ records: [String: Any],
        candidates: [String: Any],
        name: String
    ) throws {
        guard Set(records.keys) == Set(candidates.keys) else {
            throw Error.invalidDelta("\(name) must bind exactly the complete candidate source map")
        }
        for key in candidates.keys {
            let record = try dictionary(records[key], name: "\(name).\(key)")
            try requireSourceRecord(
                record,
                matches: candidates,
                key: key,
                name: "\(name).\(key)"
            )
        }
    }

    private static func validateIOSurfaceArtifact(
        _ value: Any?,
        name: String,
        disallowedPaths: Set<String> = []
    ) throws -> [String: Any] {
        let record = try dictionary(value, name: name)
        let path = try nonEmptyString(record["path"], name: "\(name).path")
        guard !disallowedPaths.contains(path) else {
            throw Error.invalidDelta("\(name) points at a source file")
        }
        let sha256 = try requireSHA256(record, key: "sha256", name: "\(name).sha256")
        guard let size = record["size"] as? NSNumber, size.int64Value >= 0 else {
            throw Error.invalidDelta("\(name).size must be a non-negative integer")
        }
        return ["path": path, "sha256": sha256, "size": size.int64Value]
    }

    private static func requireIOSurfaceArtifactMatches(
        _ actual: [String: Any],
        expected: [String: Any],
        name: String
    ) throws {
        let actualPath = try nonEmptyString(actual["path"], name: "\(name).path")
        let expectedPath = try nonEmptyString(expected["path"], name: "\(name).expected_path")
        let actualSHA = try nonEmptyString(actual["sha256"], name: "\(name).sha256")
        let expectedSHA = try nonEmptyString(expected["sha256"], name: "\(name).expected_sha256")
        guard actualPath == expectedPath,
              actualSHA.caseInsensitiveCompare(expectedSHA) == .orderedSame,
              let actualSize = actual["size"] as? NSNumber,
              let expectedSize = expected["size"] as? NSNumber,
              actualSize.int64Value == expectedSize.int64Value else {
            throw Error.invalidDelta("\(name) does not bind the expected artifact")
        }
    }

    private static func validateIOSurfaceComposedObjectUnion(
        _ evidence: [String: Any],
        sourceCandidates: [String: Any],
        candidateObjectRecords: [String: [String: Any]],
        sourcePaths: Set<String>
    ) throws {
        let predecessor = try dictionary(
            evidence["predecessor"],
            name: "iosurface_delta.build_evidence.predecessor"
        )
        try requireString(
            predecessor,
            key: "release_id",
            equals: "meomeo-android-iosurface-transport-v1",
            name: "iosurface_delta.build_evidence.predecessor.release_id",
            delta: true
        )
        _ = try requireSHA256(
            predecessor,
            key: "manifest_sha256",
            name: "iosurface_delta.build_evidence.predecessor.manifest_sha256"
        )
        for key in ["provenance", "build_receipt", "source_freeze"] {
            let record = try dictionary(
                predecessor[key],
                name: "iosurface_delta.build_evidence.predecessor.\(key)"
            )
            _ = try nonEmptyString(
                record["path"],
                name: "iosurface_delta.build_evidence.predecessor.\(key).path"
            )
            _ = try requireSHA256(
                record,
                key: "sha256",
                name: "iosurface_delta.build_evidence.predecessor.\(key).sha256"
            )
        }
        if let backend = predecessor["backend_sha256"] {
            guard let backend = backend as? String, isSHA256(backend) else {
                throw Error.invalidDelta(
                    "IOSurface predecessor backend_sha256 must be a SHA-256 digest"
                )
            }
        }
        let rebinding = try nonEmptyString(
            predecessor["object_rebinding"],
            name: "iosurface_delta.build_evidence.predecessor.object_rebinding"
        ).lowercased()
        guard rebinding.contains("composed"), rebinding.contains("current") else {
            throw Error.invalidDelta(
                "IOSurface predecessor object proof is not rebound to the current composed receipt"
            )
        }

        let v1OnlyTUs = try stringArray(
            predecessor["v1_only_translation_units"],
            name: "iosurface_delta.build_evidence.predecessor.v1_only_translation_units"
        )
        guard Set(v1OnlyTUs) == Set(["host/frame_buffer.cpp"]) else {
            throw Error.invalidDelta(
                "IOSurface predecessor must identify host/frame_buffer.cpp as its only omitted translation unit"
            )
        }
        let unchangedSources = try dictionary(
            predecessor["unchanged_sources"],
            name: "iosurface_delta.build_evidence.predecessor.unchanged_sources"
        )
        let unchangedKeys = Set(unchangedSources.keys)
        guard !unchangedKeys.isEmpty,
              unchangedKeys.isDisjoint(with: Set(sourceCandidates.keys)),
              unchangedKeys.union(Set(sourceCandidates.keys)).count == 27,
              unchangedKeys.contains("host/frame_buffer.cpp") else {
            throw Error.invalidDelta(
                "IOSurface predecessor unchanged_sources does not complete the 27-file source union"
            )
        }
        let frameSource = try dictionary(
            unchangedSources["host/frame_buffer.cpp"],
            name: "iosurface_delta.build_evidence.predecessor.unchanged_sources.host/frame_buffer.cpp"
        )
        let frameSourcePath = try nonEmptyString(
            frameSource["path"],
            name: "IOSurface predecessor frame_buffer.cpp source.path"
        )
        let frameSourceSHA = try requireSHA256(
            frameSource,
            key: "sha256",
            name: "IOSurface predecessor frame_buffer.cpp source.sha256"
        )

        let overlappingSources = try dictionary(
            predecessor["overlapping_sources"],
            name: "iosurface_delta.build_evidence.predecessor.overlapping_sources"
        )
        guard Set(overlappingSources.keys).isSubset(of: Set(sourceCandidates.keys)),
              Set(overlappingSources.keys).isDisjoint(with: unchangedKeys) else {
            throw Error.invalidDelta(
                "IOSurface predecessor overlapping_sources is inconsistent with the source union"
            )
        }

        let v1Objects = try dictionary(
            predecessor["v1_only_objects"],
            name: "iosurface_delta.build_evidence.predecessor.v1_only_objects"
        )
        guard Set(v1Objects.keys) == Set(v1OnlyTUs) else {
            throw Error.invalidDelta(
                "IOSurface predecessor v1_only_objects does not bind its omitted translation unit"
            )
        }
        let frameObjectRaw = try dictionary(
            v1Objects["host/frame_buffer.cpp"],
            name: "iosurface_delta.build_evidence.predecessor.v1_only_objects.host/frame_buffer.cpp"
        )
        _ = try validateIOSurfaceArtifact(
            frameObjectRaw,
            name: "iosurface_delta.build_evidence.predecessor.v1_only_objects.host/frame_buffer.cpp",
            disallowedPaths: sourcePaths
        )
        if let sourceSHA = frameObjectRaw["source_sha256"] as? String {
            guard isSHA256(sourceSHA), sourceSHA.caseInsensitiveCompare(frameSourceSHA) == .orderedSame else {
                throw Error.invalidDelta(
                    "IOSurface predecessor frame_buffer.cpp object does not bind its source digest"
                )
            }
        } else {
            throw Error.invalidDelta(
                "IOSurface predecessor frame_buffer.cpp object has no source digest binding"
            )
        }
        guard frameSourcePath.hasSuffix("/frame_buffer.cpp") || frameSourcePath == "host/frame_buffer.cpp" else {
            throw Error.invalidDelta(
                "IOSurface predecessor frame source path is not frame_buffer.cpp"
            )
        }

        let composedObjects = try dictionary(
            evidence["composed_candidate_objects"],
            name: "iosurface_delta.build_evidence.composed_candidate_objects"
        )
        let currentTranslationUnits = Set(candidateObjectRecords.keys)
        let union = currentTranslationUnits.union(Set(v1OnlyTUs))
        guard Set(composedObjects.keys) == union else {
            throw Error.invalidDelta(
                "IOSurface composed candidate objects do not bind the complete v1/v2 translation-unit union"
            )
        }
        for key in currentTranslationUnits {
            let composed = try validateIOSurfaceArtifact(
                composedObjects[key],
                name: "iosurface_delta.build_evidence.composed_candidate_objects.\(key)",
                disallowedPaths: sourcePaths
            )
            try requireIOSurfaceArtifactMatches(
                composed,
                expected: candidateObjectRecords[key]!,
                name: "IOSurface composed object \(key)"
            )
        }
        let composedFrame = try validateIOSurfaceArtifact(
            composedObjects["host/frame_buffer.cpp"],
            name: "iosurface_delta.build_evidence.composed_candidate_objects.host/frame_buffer.cpp",
            disallowedPaths: sourcePaths
        )
        // ``v1_only_objects`` is the immutable historical receipt.  Its
        // digest may legitimately differ after a header-triggered rebuild;
        // the current bytes are bound by composed_candidate_objects above.
        // If the packager emits an explicit current-object map, bind that map
        // to the same current composed record without rewriting the history.
        for key in ["current_objects", "composed_current_objects", "current_v1_only_objects"] {
            guard let value = predecessor[key] else { continue }
            let currentObjects = try dictionary(
                value,
                name: "iosurface_delta.build_evidence.predecessor.\(key)"
            )
            guard Set(currentObjects.keys) == Set(v1OnlyTUs) else {
                throw Error.invalidDelta(
                    "IOSurface predecessor \(key) does not bind its omitted translation unit"
                )
            }
            let currentFrame = try validateIOSurfaceArtifact(
                currentObjects["host/frame_buffer.cpp"],
                name: "iosurface_delta.build_evidence.predecessor.\(key).host/frame_buffer.cpp",
                disallowedPaths: sourcePaths
            )
            try requireIOSurfaceArtifactMatches(
                currentFrame,
                expected: composedFrame,
                name: "IOSurface predecessor current frame_buffer.cpp object"
            )
            break
        }
    }

    private static func requireSourceRecord(
        _ record: [String: Any],
        matches candidates: [String: Any],
        key: String,
        name: String
    ) throws {
        let candidate = try dictionary(candidates[key], name: "\(name).candidate")
        try requireString(record, key: "path", equals: try nonEmptyString(candidate["path"], name: "\(name).candidate.path"), name: "\(name).path", delta: true)
        try requireString(record, key: "sha256", equals: try nonEmptyString(candidate["sha256"], name: "\(name).candidate.sha256"), name: "\(name).sha256", delta: true)
        guard let expectedSize = candidate["size"] as? NSNumber,
              let actualSize = record["size"] as? NSNumber,
              expectedSize.int64Value == actualSize.int64Value else {
            throw Error.invalidDelta("\(name).size does not bind the candidate source")
        }
    }

    private static func validateAsyncHostLayer(
        _ layer: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        try requireString(layer, key: "schema", equals: asyncHostReferenceSchema, name: "host.derived_async_capture_layer.schema", provenance: true)
        try requireString(layer, key: "release_id", equals: candidate.releaseID, name: "host.derived_async_capture_layer.release_id", provenance: true)
        try requireString(layer, key: "base_release_id", equals: base.releaseID, name: "host.derived_async_capture_layer.base_release_id", provenance: true)
        try requireString(layer, key: "base_manifest_sha256", equals: base.manifestSHA256, name: "host.derived_async_capture_layer.base_manifest_sha256", provenance: true)
        try requireString(layer, key: "base_angle_delta_path", equals: deltaPath, name: "host.derived_async_capture_layer.base_angle_delta_path", provenance: true)
        try requireString(layer, key: "base_angle_delta_sha256", equals: try inventoryHash(baseEntries, path: deltaPath), name: "host.derived_async_capture_layer.base_angle_delta_sha256", provenance: true)
        try requireString(layer, key: "base_backend_path", equals: backendPath, name: "host.derived_async_capture_layer.base_backend_path", provenance: true)
        try requireString(layer, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "host.derived_async_capture_layer.base_backend_sha256", provenance: true)
        try requireString(layer, key: "derived_backend_path", equals: backendPath, name: "host.derived_async_capture_layer.derived_backend_path", provenance: true)
        try requireString(layer, key: "derived_backend_sha256", equals: try inventoryHash(candidateEntries, path: backendPath), name: "host.derived_async_capture_layer.derived_backend_sha256", provenance: true)
        try requireString(layer, key: "delta_provenance_path", equals: asyncDeltaPath, name: "host.derived_async_capture_layer.delta_provenance_path", provenance: true)
        try requireString(layer, key: "base_host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "host.derived_async_capture_layer.base_host_provenance_sha256", provenance: true)
        try requireBoolProvenance(layer, key: "base_engine_lineage_preserved", equals: true, name: "host.derived_async_capture_layer.base_engine_lineage_preserved")
        try requireBoolProvenance(layer, key: "base_guest_preserved", equals: true, name: "host.derived_async_capture_layer.base_guest_preserved")
        try requireNonEmptyString(layer, key: "source_provenance_path", name: "host.derived_async_capture_layer.source_provenance_path", provenance: true)
        _ = try requireSHA256(layer, key: "source_provenance_sha256", name: "host.derived_async_capture_layer.source_provenance_sha256", provenance: true)
        try requireNonEmptyString(layer, key: "build_receipt_path", name: "host.derived_async_capture_layer.build_receipt_path", provenance: true)
        _ = try requireSHA256(layer, key: "build_receipt_sha256", name: "host.derived_async_capture_layer.build_receipt_sha256", provenance: true)
    }

    private static func validateAsyncDelta(
        _ delta: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        existing: AndroidRuntimeDistributionIdentity,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile],
        baseHost: [String: Any],
        candidateHost: [String: Any],
        baseHostPath: String,
        candidateHostPath: String
    ) throws {
        try requireString(delta, key: "schema", equals: asyncDeltaSchema, name: "async_delta.schema", delta: true)
        try requireString(delta, key: "release_id", equals: candidate.releaseID, name: "async_delta.release_id", delta: true)
        try requireString(delta, key: "base_release_id", equals: base.releaseID, name: "async_delta.base_release_id", delta: true)

        let clone = try dictionary(delta["clone"], name: "async_delta.clone")
        try requireString(clone, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "async_delta.clone.base_manifest_sha256", delta: true)
        try requireBool(clone, key: "base_engine_lineage_preserved", equals: true, name: "async_delta.clone.base_engine_lineage_preserved", delta: true)
        try requireBool(clone, key: "base_guest_unchanged", equals: true, name: "async_delta.clone.base_guest_unchanged", delta: true)
        try requireNonEmptyString(clone, key: "method", name: "async_delta.clone.method")

        let angleLineage = try dictionary(delta["base_angle_lineage"], name: "async_delta.base_angle_lineage")
        try requireString(angleLineage, key: "base_backend_sha256", equals: try inventoryHash(baseEntries, path: backendPath), name: "async_delta.base_angle_lineage.base_backend_sha256", delta: true)
        try requireString(angleLineage, key: "delta_path", equals: deltaPath, name: "async_delta.base_angle_lineage.delta_path", delta: true)
        try requireString(angleLineage, key: "delta_sha256", equals: try inventoryHash(baseEntries, path: deltaPath), name: "async_delta.base_angle_lineage.delta_sha256", delta: true)
        try requireString(angleLineage, key: "marker_path", equals: markerPath, name: "async_delta.base_angle_lineage.marker_path", delta: true)
        try requireString(angleLineage, key: "marker_sha256", equals: try inventoryHash(baseEntries, path: markerPath), name: "async_delta.base_angle_lineage.marker_sha256", delta: true)

        let engineLineage = try dictionary(delta["base_engine_lineage"], name: "async_delta.base_engine_lineage")
        let engineLineageFields: [(String, String)] = [
            ("build_provenance_path", "build_provenance_path"),
            ("engine_path", "engine_path"),
            ("engine_receipt_path", "engine_receipt_path"),
            ("pinned_manifest_path", "pinned_manifest_path"),
            ("source_path", "source_path"),
        ]
        for (key, hostKey) in engineLineageFields {
            guard let expected = baseHost[hostKey] as? String, !expected.isEmpty else {
                throw Error.invalidProvenance("base host provenance is missing \(hostKey)")
            }
            try requireString(engineLineage, key: key, equals: expected, name: "async_delta.base_engine_lineage.\(key)", delta: true)
        }
        let engineHashFields: [(String, String)] = [
            ("build_provenance_sha256", "build_provenance_sha256"),
            ("engine_receipt_sha256", "engine_receipt_sha256"),
            ("pinned_manifest_sha256", "pinned_manifest_sha256"),
            ("source_sha256", "source_sha256"),
        ]
        for (key, hostKey) in engineHashFields {
            if let expected = baseHost[hostKey] as? String, isSHA256(expected) {
                try requireString(engineLineage, key: key, equals: expected, name: "async_delta.base_engine_lineage.\(key)", delta: true)
            } else if key == "engine_receipt_sha256",
                      let receiptPath = baseHost["engine_receipt_path"] as? String,
                      let receiptEntry = baseEntries[receiptPath] {
                try requireString(engineLineage, key: key, equals: receiptEntry.sha256, name: "async_delta.base_engine_lineage.\(key)", delta: true)
            } else {
                _ = try requireSHA256(engineLineage, key: key, name: "async_delta.base_engine_lineage.\(key)")
            }
        }
        try requireString(engineLineage, key: "engine_sha256", equals: base.engineSHA256, name: "async_delta.base_engine_lineage.engine_sha256", delta: true)

        let backend = try dictionary(delta["backend_delta"], name: "async_delta.backend_delta")
        try requireString(backend, key: "path", equals: backendPath, name: "async_delta.backend_delta.path", delta: true)
        let baseBackendHash = try string(backend["base_sha256"], name: "async_delta.backend_delta.base_sha256")
        let derivedBackendHash = try string(backend["derived_sha256"], name: "async_delta.backend_delta.derived_sha256")
        guard baseEntries[backendPath]?.sha256.caseInsensitiveCompare(baseBackendHash) == .orderedSame,
              candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(derivedBackendHash) == .orderedSame else {
            throw Error.inventoryMismatch("async delta backend hashes do not match the verified package inventories")
        }
        try requireNonEmptyString(backend, key: "staged_backend_path", name: "async_delta.backend_delta.staged_backend_path")

        let changed = try stringArray(delta["changed_paths"], name: "async_delta.changed_paths")
        let expectedChanged = Set([backendPath, asyncDeltaPath, baseHostPath, ManagedAndroidSystem.manifestFilename])
        guard Set(changed) == expectedChanged else {
            throw Error.invalidDelta("changed_paths is not the reviewed async host-only path set")
        }

        let policy = try dictionary(delta["policy"], name: "async_delta.policy")
        for key in [
            "angle_marker_changed",
            "canonical_receipts_mutated",
            "canonical_system_mutated",
            "guest_files_changed",
            "installation_performed",
            "runtime_launched",
            "software_rendering_fallback_added",
        ] {
            try requireBool(policy, key: key, equals: false, name: "async_delta.policy.\(key)", delta: true)
        }
        try requireBool(policy, key: "base_angle_delta_preserved", equals: true, name: "async_delta.policy.base_angle_delta_preserved", delta: true)
        try requireBool(policy, key: "base_engine_lineage_preserved", equals: true, name: "async_delta.policy.base_engine_lineage_preserved", delta: true)

        let derivedHost = try dictionary(delta["derived_host_provenance"], name: "async_delta.derived_host_provenance")
        try requireString(derivedHost, key: "path", equals: baseHostPath, name: "async_delta.derived_host_provenance.path", delta: true)
        try requireString(derivedHost, key: "base_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "async_delta.derived_host_provenance.base_sha256", delta: true)
        try requireString(derivedHost, key: "derived_sha256", equals: candidate.manifest.hostSourceProvenance.sha256, name: "async_delta.derived_host_provenance.derived_sha256", delta: true)

        let source = try dictionary(delta["async_source"], name: "async_delta.async_source")
        try validateAsyncSource(source)

        let buildEvidence = try dictionary(delta["build_evidence"], name: "async_delta.build_evidence")
        try validateAsyncBuildEvidence(
            buildEvidence,
            delta: delta,
            candidateEntries: candidateEntries
        )

        // The package's host provenance is allowed to add exactly one async
        // layer.  All engine/guest fields were compared before this helper;
        // retain an explicit binding here so a future producer cannot hide a
        // second layer inside the delta record.
        guard candidateHost["derived_async_capture_layer"] is [String: Any],
              candidateHost["derived_host_layer"] is [String: Any],
              baseHost["derived_async_capture_layer"] == nil else {
            throw Error.invalidProvenance("async host provenance layers are not the expected base-plus-one shape")
        }
        _ = candidateHostPath
    }

    private static func validateAsyncSource(_ source: [String: Any]) throws {
        try requireString(source, key: "schema", equals: asyncSourceSchema, name: "async_delta.async_source.schema", delta: true)
        let baseline = try nonEmptyString(source["baseline_commit"], name: "async_delta.async_source.baseline_commit")
        guard baseline.count == 40, baseline.unicodeScalars.allSatisfy({ isHexScalar($0) }) else {
            throw Error.invalidDelta("async_delta.async_source.baseline_commit must be a 40-character commit hash")
        }
        try requireString(source, key: "main_candidate_source", equals: "host/frame_buffer.cpp", name: "async_delta.async_source.main_candidate_source", delta: true)
        _ = try nonEmptyString(source["repository"], name: "async_delta.async_source.repository")
        _ = try requireSHA256(source, key: "provenance_sha256", name: "async_delta.async_source.provenance_sha256")

        guard let affected = source["affected_files"] as? [String],
              Set(affected) == asyncCandidateSourcePaths,
              affected.count == asyncCandidateSourcePaths.count else {
            throw Error.invalidDelta("async_delta.async_source.affected_files is not the frozen eight-file source set")
        }
        guard let names = source["candidate_source_names"] as? [String],
              Set(names) == asyncCandidateSourcePaths,
              names.count == asyncCandidateSourcePaths.count else {
            throw Error.invalidDelta("async_delta.async_source.candidate_source_names is not the frozen eight-file source set")
        }

        let candidate = try dictionary(source["candidate"], name: "async_delta.async_source.candidate")
        let verification = try dictionary(source["verification"], name: "async_delta.async_source.verification")
        let candidateHashes = try stringDictionary(verification["candidate_source_hashes"], name: "async_delta.async_source.verification.candidate_source_hashes")
        guard Set(candidate.keys) == asyncCandidateSourcePaths,
              Set(candidateHashes.keys) == asyncCandidateSourcePaths else {
            throw Error.invalidDelta("async source candidate hashes do not cover the frozen source set")
        }
        for path in asyncCandidateSourcePaths {
            let record = try dictionary(candidate[path], name: "async_delta.async_source.candidate.\(path)")
            try requireString(record, key: "relative_path", equals: path, name: "async_delta.async_source.candidate.\(path).relative_path", delta: true)
            let hash = try requireSHA256(record, key: "sha256", name: "async_delta.async_source.candidate.\(path).sha256")
            guard candidateHashes[path]?.caseInsensitiveCompare(hash) == .orderedSame else {
                throw Error.invalidDelta("candidate source hash mismatch for \(path)")
            }
            guard let size = record["size"] as? NSNumber, size.int64Value >= 0 else {
                throw Error.invalidDelta("async_delta.async_source.candidate.\(path).size must be non-negative")
            }
        }

        let patch = try dictionary(source["patch"], name: "async_delta.async_source.patch")
        let patchPath = try nonEmptyString(patch["path"], name: "async_delta.async_source.patch.path")
        guard patchPath.hasSuffix(asyncPatchSuffix) else {
            throw Error.invalidDelta("async_delta.async_source.patch.path is not the reviewed new0010 patch")
        }
        _ = try requireSHA256(patch, key: "sha256", name: "async_delta.async_source.patch.sha256")
        guard let patchSize = patch["size"] as? NSNumber, patchSize.int64Value > 0 else {
            throw Error.invalidDelta("async_delta.async_source.patch.size must be positive")
        }

        let activation = try dictionary(source["activation"], name: "async_delta.async_source.activation")
        // v5 recorded an explicit opt-in assignment, while v6 records the
        // variable name and describes its default/rollback policy separately.
        // These are provenance shapes, not a request to evaluate the runtime
        // gate here.  Accept only the two known families so a package cannot
        // smuggle an unrelated environment switch into this update path.
        let environment = try nonEmptyString(
            activation["environment"],
            name: "async_delta.async_source.activation.environment"
        )
        if environment == "MEOMEOPLAYER_ASYNC_CAPTURE=1" {
            // v5 opt-in metadata.
        } else if environment == "MEOMEOPLAYER_ASYNC_CAPTURE" {
            try requireNonEmptyString(
                activation,
                key: "explicit_disable",
                name: "async_delta.async_source.activation.explicit_disable"
            )
            try requireString(
                activation,
                key: "rollback",
                equals: "MEOMEOPLAYER_ASYNC_CAPTURE=0",
                name: "async_delta.async_source.activation.rollback",
                delta: true
            )
        } else {
            throw Error.invalidDelta(
                "async_delta.async_source.activation.environment must identify MEOMEOPLAYER_ASYNC_CAPTURE"
            )
        }
        try requireNonEmptyString(activation, key: "default", name: "async_delta.async_source.activation.default")
        try requireNonEmptyString(activation, key: "mode_log", name: "async_delta.async_source.activation.mode_log")
        try requireNonEmptyString(activation, key: "readback_type_policy", name: "async_delta.async_source.activation.readback_type_policy")

        // v5 used one aggregate digest here.  v6 records the frozen
        // per-file digest map so the provenance can be reproduced without a
        // second opaque aggregate.  Bind the map to candidate_source_hashes
        // when that newer shape is present.
        if let aggregate = verification["candidate_source_sha256"] as? String {
            guard isSHA256(aggregate) else {
                throw Error.invalidDelta("async_delta.async_source.verification.candidate_source_sha256 must be a valid SHA-256")
            }
        } else {
            let aggregate = try stringDictionary(
                verification["candidate_source_sha256"],
                name: "async_delta.async_source.verification.candidate_source_sha256"
            )
            guard aggregate == candidateHashes else {
                throw Error.invalidDelta("async source aggregate candidate hashes differ from candidate_source_hashes")
            }
        }
        _ = try requireSHA256(verification, key: "patch_sha256", name: "async_delta.async_source.verification.patch_sha256")
        _ = try requireSHA256(verification, key: "preimage_sha256", name: "async_delta.async_source.verification.preimage_sha256")
        for key in ["git_diff_check", "patch_dry_run_against_preimage", "runtime_eligibility_static"] {
            try requirePassStatus(verification, key: key, name: "async_delta.async_source.verification.\(key)")
        }
    }

    private static func validateAsyncBuildEvidence(
        _ evidence: [String: Any],
        delta: [String: Any],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws {
        try requireString(evidence, key: "schema", equals: "meomeoplayer.async-native-capture-build-receipt.v1", name: "async_delta.build_evidence.schema", delta: true)
        try requireString(evidence, key: "status", equals: "built", name: "async_delta.build_evidence.status", delta: true)
        try requireString(evidence, key: "engine_link", equals: "pass", name: "async_delta.build_evidence.engine_link", delta: true)
        try requireBool(evidence, key: "software_rendering_fallback", equals: false, name: "async_delta.build_evidence.software_rendering_fallback", delta: true)
        _ = try requireSHA256(evidence, key: "receipt_sha256", name: "async_delta.build_evidence.receipt_sha256")

        let freeze = try dictionary(evidence["candidate_freeze"], name: "async_delta.build_evidence.candidate_freeze")
        try requireString(freeze, key: "schema", equals: asyncCandidateFreezeSchema, name: "async_delta.build_evidence.candidate_freeze.schema", delta: true)
        try requireString(freeze, key: "status", equals: "frozen", name: "async_delta.build_evidence.candidate_freeze.status", delta: true)
        let affected = try stringArray(freeze["affected_files"], name: "async_delta.build_evidence.candidate_freeze.affected_files")
        guard Set(affected) == asyncCandidateSourcePaths else {
            throw Error.invalidDelta("candidate freeze affected_files is not the frozen eight-file source set")
        }
        _ = try requireSHA256(freeze, key: "sha256", name: "async_delta.build_evidence.candidate_freeze.sha256")

        let source = try dictionary(delta["async_source"], name: "async_delta.async_source")
        let patch = try dictionary(source["patch"], name: "async_delta.async_source.patch")
        let freezePatch = try dictionary(freeze["patch"], name: "async_delta.build_evidence.candidate_freeze.patch")
        try requireString(freezePatch, key: "path", equals: try nonEmptyString(patch["path"], name: "async_delta.async_source.patch.path"), name: "async_delta.build_evidence.candidate_freeze.patch.path", delta: true)
        try requireString(freezePatch, key: "sha256", equals: try nonEmptyString(patch["sha256"], name: "async_delta.async_source.patch.sha256"), name: "async_delta.build_evidence.candidate_freeze.patch.sha256", delta: true)
        _ = try requireSHA256(freezePatch, key: "sha256", name: "async_delta.build_evidence.candidate_freeze.patch.sha256")

        let freezeHashes = try stringDictionary(evidence["source_freeze_hashes"], name: "async_delta.build_evidence.source_freeze_hashes")
        let verification = try dictionary(source["verification"], name: "async_delta.async_source.verification")
        let candidateHashes = try stringDictionary(verification["candidate_source_hashes"], name: "async_delta.async_source.verification.candidate_source_hashes")
        guard freezeHashes == candidateHashes else {
            throw Error.invalidDelta("candidate freeze source hashes differ from async source verification")
        }
        guard Set(freezeHashes.keys) == asyncCandidateSourcePaths else {
            throw Error.invalidDelta("candidate freeze source hashes do not cover the frozen source set")
        }
        let preimages = try stringDictionary(freeze["preimages"], name: "async_delta.build_evidence.candidate_freeze.preimages")
        guard Set(preimages.keys) == asyncCandidateSourcePaths,
              preimages.values.allSatisfy(isSHA256) else {
            throw Error.invalidDelta("candidate freeze preimages are incomplete or malformed")
        }

        let outputs = try dictionary(evidence["outputs"], name: "async_delta.build_evidence.outputs")
        let backendOutput = try dictionary(outputs["backend_dylib"], name: "async_delta.build_evidence.outputs.backend_dylib")
        let backendHash = try requireSHA256(backendOutput, key: "sha256", name: "async_delta.build_evidence.outputs.backend_dylib.sha256")
        guard candidateEntries[backendPath]?.sha256.caseInsensitiveCompare(backendHash) == .orderedSame else {
            throw Error.inventoryMismatch("build evidence backend hash does not match candidate inventory")
        }
    }

    /// Review the native QEMU shutdown-regression repair.  This path is kept
    /// separate from the ANGLE/Metal migration because the existing ANGLE
    /// package may already carry a derived host layer.  The native repair is
    /// authorized only by its dedicated provenance record and may replace one
    /// fixed QEMU executable while preserving every other managed inventory
    /// entry.
    private static func reviewNativeShutdownUpdate(
        existing: AndroidRuntimeDistributionIdentity,
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        baseEntries: [String: ManagedAndroidSystemFile],
        candidateEntries: [String: ManagedAndroidSystemFile]
    ) throws -> Review {
        guard base.manifest.guestSourceProvenance == candidate.manifest.guestSourceProvenance else {
            throw Error.guestChanged("guest source provenance record differs")
        }
        guard base.manifest.hostSourceProvenance == candidate.manifest.hostSourceProvenance else {
            throw Error.invalidProvenance("host source provenance record differs")
        }

        guard let baseQEMUEntry = baseEntries[nativeQEMUPath],
              let candidateQEMUEntry = candidateEntries[nativeQEMUPath],
              baseQEMUEntry.kind == .regular,
              candidateQEMUEntry.kind == .regular else {
            throw Error.inventoryMismatch(
                "\(nativeQEMUPath) must be a regular file in both packages"
            )
        }

        let baseQEMUURL = base.root.appendingPathComponent(nativeQEMUPath, isDirectory: false)
        let candidateQEMUURL = candidate.root.appendingPathComponent(nativeQEMUPath, isDirectory: false)
        try requireCurrentFileMatches(baseQEMUURL, entry: baseQEMUEntry, name: nativeQEMUPath)
        try requireCurrentFileMatches(candidateQEMUURL, entry: candidateQEMUEntry, name: nativeQEMUPath)

        let proofURL = candidate.root.appendingPathComponent(nativeShutdownProofPath, isDirectory: false)
        guard let proofEntry = candidateEntries[nativeShutdownProofPath], proofEntry.kind == .regular else {
            throw Error.invalidProvenance("\(nativeShutdownProofPath) must be a regular file")
        }
        try requireCurrentFileMatches(proofURL, entry: proofEntry, name: nativeShutdownProofPath)
        let proof = try object(at: proofURL)
        try requireNativeString(
            proof,
            key: "schema",
            equals: nativeShutdownProofSchema,
            name: "native_shutdown.schema"
        )

        let clone = try nativeDictionary(proof["clone"], name: "native_shutdown.clone")
        try requireNativeString(
            clone,
            key: "base_manifest_sha256",
            equals: base.manifestSHA256,
            name: "native_shutdown.clone.base_manifest_sha256"
        )
        try requireNativeBool(
            clone,
            key: "canonical_mutated",
            equals: false,
            name: "native_shutdown.clone.canonical_mutated"
        )

        let policy = try nativeDictionary(proof["policy"], name: "native_shutdown.policy")
        try requireNativeBool(policy, key: "only_qemu_replaced", equals: true, name: "native_shutdown.policy.only_qemu_replaced")
        try requireNativeBool(policy, key: "backend_replaced", equals: false, name: "native_shutdown.policy.backend_replaced")
        try requireNativeBool(policy, key: "guest_files_changed", equals: false, name: "native_shutdown.policy.guest_files_changed")
        try requireNativeBool(policy, key: "software_fallback", equals: false, name: "native_shutdown.policy.software_fallback")
        try requireNativeBool(policy, key: "installed", equals: false, name: "native_shutdown.policy.installed")
        // The shipped proof records canonical_mutated under `clone`.  Accept
        // the same assertion under policy when a producer duplicates it, but
        // never allow a true value to weaken the clone-level assertion.
        if policy["canonical_mutated"] != nil {
            try requireNativeBool(policy, key: "canonical_mutated", equals: false, name: "native_shutdown.policy.canonical_mutated")
        }

        let engineIdentity = try nativeDictionary(
            proof["engine_identity"],
            name: "native_shutdown.engine_identity"
        )
        try requireNativeString(
            engineIdentity,
            key: "qemu_relative_path",
            equals: nativeQEMUPath,
            name: "native_shutdown.engine_identity.qemu_relative_path"
        )
        try requireNativeString(
            engineIdentity,
            key: "canonical_qemu_sha256",
            equals: baseQEMUEntry.sha256,
            name: "native_shutdown.engine_identity.canonical_qemu_sha256"
        )
        try requireNativeString(
            engineIdentity,
            key: "package_qemu_sha256",
            equals: candidateQEMUEntry.sha256,
            name: "native_shutdown.engine_identity.package_qemu_sha256"
        )
        guard baseQEMUEntry.sha256.caseInsensitiveCompare(candidateQEMUEntry.sha256) != .orderedSame else {
            throw Error.inventoryMismatch("the native QEMU update did not replace \(nativeQEMUPath)")
        }

        // These additional identity fields are present in the reviewed proof
        // and bind the native repair to the already-reviewed ANGLE/Metal host
        // layer and to the exact pre-regression package manifest.
        try requireNativeString(
            engineIdentity,
            key: "package_emulator_sha256",
            equals: base.engineSHA256,
            name: "native_shutdown.engine_identity.package_emulator_sha256"
        )
        try requireNativeString(
            engineIdentity,
            key: "package_manifest_sha256_before_regression",
            equals: base.manifestSHA256,
            name: "native_shutdown.engine_identity.package_manifest_sha256_before_regression"
        )
        try requireNativeString(
            engineIdentity,
            key: "angle_backend_sha256",
            equals: try inventoryHash(candidateEntries, path: backendPath),
            name: "native_shutdown.engine_identity.angle_backend_sha256"
        )
        try requireNativeString(
            engineIdentity,
            key: "angle_marker_sha256",
            equals: try inventoryHash(candidateEntries, path: markerPath),
            name: "native_shutdown.engine_identity.angle_marker_sha256"
        )

        let changed = Set(baseEntries.keys).union(candidateEntries.keys).filter {
            baseEntries[$0] != candidateEntries[$0]
        }
        let expectedChanged: Set<String> = [nativeQEMUPath, nativeShutdownProofPath]
        guard Set(changed) == expectedChanged else {
            throw Error.inventoryMismatch(
                "only \(nativeQEMUPath) and \(nativeShutdownProofPath) may differ; got \(changed.sorted())"
            )
        }
        guard baseEntries[nativeShutdownProofPath] == nil else {
            throw Error.invalidProvenance(
                "\(nativeShutdownProofPath) must be new in the candidate package"
            )
        }

        return Review(
            from: existing,
            to: candidate.runtimeDistributionIdentity,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: changed.sorted(),
            guestInventoryPreserved: true,
            snapshotPolicy: .archiveBeforeMigration
        )
    }

    private static func requireIdentity(
        _ actual: AndroidRuntimeDistributionIdentity,
        matches expected: AndroidRuntimeDistributionIdentity,
        label: String
    ) throws {
        try requireEqual(actual.releaseID, expected.releaseID, field: "\(label).release_id")
        try requireEqual(actual.manifestSHA256, expected.manifestSHA256, field: "\(label).manifest_sha256")
        try requireEqual(actual.engineSHA256, expected.engineSHA256, field: "\(label).engine_sha256")
        try requireEqual(actual.adbSHA256, expected.adbSHA256, field: "\(label).adb_sha256")
        try requireEqual(actual.imageSHA256, expected.imageSHA256, field: "\(label).image_sha256")
        if let actualRoot = actual.packageRoot, let expectedRoot = expected.packageRoot {
            try requireEqual(
                actualRoot.standardizedFileURL.resolvingSymlinksInPath().path,
                expectedRoot.standardizedFileURL.resolvingSymlinksInPath().path,
                field: "\(label).package_root"
            )
        }
    }

    private static func requireEqual<T: Equatable>(_ actual: T, _ expected: T, field: String, differing: Bool = false) throws {
        if differing {
            guard actual != expected else {
                throw Error.identityMismatch(field: field, expected: "a different value", actual: String(describing: actual))
            }
        } else if actual != expected {
            throw Error.identityMismatch(field: field, expected: String(describing: expected), actual: String(describing: actual))
        }
    }

    private static func validateDelta(
        _ delta: [String: Any],
        base: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem,
        existing: AndroidRuntimeDistributionIdentity,
        baseHostPath: String,
        candidateHostPath: String,
        baseHost: [String: Any],
        candidateHost: [String: Any]
    ) throws {
        try requireString(delta, key: "schema", equals: deltaSchema, name: "delta.schema", delta: true)
        try requireString(delta, key: "release_id", equals: candidate.releaseID, name: "delta.release_id", delta: true)
        try requireString(delta, key: "base_release_id", equals: base.releaseID, name: "delta.base_release_id", delta: true)

        let clone = try dictionary(delta["clone"], name: "delta.clone")
        try requireString(clone, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "delta.clone.base_manifest_sha256", delta: true)
        try requireBool(clone, key: "base_guest_unchanged", equals: true, name: "delta.clone.base_guest_unchanged", delta: true)

        let lineage = try dictionary(delta["base_archive_lineage"], name: "delta.base_archive_lineage")
        try requireString(lineage, key: "base_manifest_sha256", equals: existing.manifestSHA256, name: "delta.base_archive_lineage.base_manifest_sha256", delta: true)
        try requireString(lineage, key: "engine_sha256", equals: base.engineSHA256, name: "delta.base_archive_lineage.engine_sha256", delta: true)
        try requireString(lineage, key: "guest_provenance_path", equals: base.manifest.guestSourceProvenance.path, name: "delta.base_archive_lineage.guest_provenance_path", delta: true)
        try requireString(lineage, key: "host_provenance_path", equals: baseHostPath, name: "delta.base_archive_lineage.host_provenance_path", delta: true)
        try requireString(lineage, key: "guest_provenance_sha256", equals: base.manifest.guestSourceProvenance.sha256, name: "delta.base_archive_lineage.guest_provenance_sha256", delta: true)
        try requireString(lineage, key: "host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, name: "delta.base_archive_lineage.host_provenance_sha256", delta: true)

        let backend = try dictionary(delta["backend_delta"], name: "delta.backend_delta")
        try requireString(backend, key: "path", equals: backendPath, name: "delta.backend_delta.path", delta: true)
        let baseBackendHash = try string(backend["base_sha256"], name: "delta.backend_delta.base_sha256")
        let derivedBackendHash = try string(backend["derived_sha256"], name: "delta.backend_delta.derived_sha256")
        guard let baseEntry = base.manifest.files.first(where: { $0.path == backendPath }),
              let candidateEntry = candidate.manifest.files.first(where: { $0.path == backendPath }),
              baseEntry.sha256.caseInsensitiveCompare(baseBackendHash) == .orderedSame,
              candidateEntry.sha256.caseInsensitiveCompare(derivedBackendHash) == .orderedSame else {
            throw Error.inventoryMismatch("delta backend hashes do not match the verified package inventories")
        }

        let marker = try dictionary(delta["angle_metal_marker"], name: "delta.angle_metal_marker")
        try requireString(marker, key: "path", equals: markerPath, name: "delta.angle_metal_marker.path", delta: true)
        try requireString(marker, key: "schema", equals: markerSchema, name: "delta.angle_metal_marker.schema", delta: true)
        try requireString(marker, key: "backend", equals: markerBackend, name: "delta.angle_metal_marker.backend", delta: true)
        let markerHash = try string(marker["sha256"], name: "delta.angle_metal_marker.sha256")
        guard let markerEntry = candidate.manifest.files.first(where: { $0.path == markerPath }), markerEntry.sha256.caseInsensitiveCompare(markerHash) == .orderedSame else {
            throw Error.inventoryMismatch("delta marker hash does not match the verified package inventory")
        }

        let changed = try stringArray(delta["changed_paths"], name: "delta.changed_paths")
        let expectedChanged = Set([backendPath, markerPath, deltaPath, baseHostPath, ManagedAndroidSystem.manifestFilename])
        guard Set(changed) == expectedChanged else {
            throw Error.invalidDelta("changed_paths is not the reviewed host-only path set")
        }

        let policy = try dictionary(delta["policy"], name: "delta.policy")
        for key in ["canonical_system_mutated", "canonical_receipts_mutated", "base_archive_falsified", "guest_files_changed", "software_rendering_fallback_added", "installation_performed"] {
            try requireBool(policy, key: key, equals: false, name: "delta.policy.\(key)", delta: true)
        }

        let source = try dictionary(delta["source_delta"], name: "delta.source_delta")
        try requireString(source, key: "project", equals: "hardware/google/gfxstream", name: "delta.source_delta.project", delta: true)
        let patches = try array(source["patch_chain"], name: "delta.source_delta.patch_chain")
        let patchNames = Set(patches.compactMap { ($0 as? [String: Any])?["name"] as? String })
        guard patchNames == requiredPatchNames, patches.count == requiredPatchNames.count else {
            throw Error.invalidDelta("source patch chain is not the reviewed explicit-loader and ES-profile pair")
        }

        // Candidate host provenance must point at the same reviewed delta and
        // must not smuggle a guest or engine change through its wrapper.
        try requireString(candidateHost, key: "engine_path", equals: baseHost["engine_path"] as? String ?? "", name: "host.engine_path", provenance: true)
        try requireString(candidateHost, key: "engine_sha256", equals: base.engineSHA256, name: "host.engine_sha256", provenance: true)
        guard candidateHost["derived_host_layer"] is [String: Any] else {
            throw Error.invalidProvenance("host.derived_host_layer must be an object")
        }
        _ = candidateHostPath
    }

    private static func requireHostBaseFieldsPreserved(base: [String: Any], candidate: [String: Any]) throws {
        try requireHostFieldsPreserved(base: base, candidate: candidate, excluding: ["derived_host_layer"])
    }

    private static func requireHostFieldsPreserved(
        base: [String: Any],
        candidate: [String: Any],
        excluding keys: Set<String>
    ) throws {
        var baseWithoutLayers = base
        var candidateWithoutLayers = candidate
        for key in keys {
            baseWithoutLayers.removeValue(forKey: key)
            candidateWithoutLayers.removeValue(forKey: key)
        }
        try requireJSONEqual(
            baseWithoutLayers,
            candidateWithoutLayers,
            name: "host provenance base fields"
        )
    }

    private static func requireJSONEqual(
        _ lhs: [String: Any],
        _ rhs: [String: Any],
        name: String
    ) throws {
        guard JSONSerialization.isValidJSONObject(lhs),
              JSONSerialization.isValidJSONObject(rhs) else {
            throw Error.invalidProvenance("\(name) is not serializable")
        }
        let lhsData = try JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys])
        let rhsData = try JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys])
        guard lhsData == rhsData else {
            throw Error.invalidProvenance("\(name) changed")
        }
    }

    private static func object(at url: URL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONSerialization.jsonObject(with: data, options: []),
              let object = value as? [String: Any] else {
            throw Error.unreadable(url.path)
        }
        return object
    }

    private static func requireCurrentFileMatches(
        _ url: URL,
        entry: ManagedAndroidSystemFile?,
        name: String
    ) throws {
        guard let entry, entry.kind == .regular,
              let data = try? Data(contentsOf: url) else {
            throw Error.inventoryMismatch("\(name) is missing or is not a regular file")
        }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual.caseInsensitiveCompare(entry.sha256) == .orderedSame else {
            throw Error.inventoryMismatch("\(name) changed after its managed package was verified")
        }
    }

    private static func inventoryHash(
        _ entries: [String: ManagedAndroidSystemFile],
        path: String
    ) throws -> String {
        guard let entry = entries[path], entry.kind == .regular else {
            throw Error.inventoryMismatch("\(path) must be a regular file in the managed inventory")
        }
        return entry.sha256
    }

    private static func nativeDictionary(_ value: Any?, name: String) throws -> [String: Any] {
        guard let value, let result = value as? [String: Any] else {
            throw Error.invalidProvenance("\(name) must be an object")
        }
        return result
    }

    private static func provenanceDictionary(_ value: Any?, name: String) throws -> [String: Any] {
        guard let value, let result = value as? [String: Any] else {
            throw Error.invalidProvenance("\(name) must be an object")
        }
        return result
    }

    private static func requireNativeString(
        _ object: [String: Any],
        key: String,
        equals expected: String,
        name: String
    ) throws {
        guard let value = object[key] as? String,
              !value.isEmpty,
              value.caseInsensitiveCompare(expected) == .orderedSame else {
            throw Error.invalidProvenance("\(name) must equal \(expected)")
        }
    }

    private static func requireNativeBool(
        _ object: [String: Any],
        key: String,
        equals expected: Bool,
        name: String
    ) throws {
        guard let value = object[key] as? Bool, value == expected else {
            throw Error.invalidProvenance("\(name) must equal \(expected)")
        }
    }

    private static func requireBoolProvenance(
        _ object: [String: Any],
        key: String,
        equals expected: Bool,
        name: String
    ) throws {
        guard let value = object[key] as? Bool, value == expected else {
            throw Error.invalidProvenance("\(name) must equal \(expected)")
        }
    }

    private static func dictionary(_ value: Any?, name: String) throws -> [String: Any] {
        guard let value, let result = value as? [String: Any] else {
            throw Error.invalidDelta("\(name) must be an object")
        }
        return result
    }

    private static func array(_ value: Any?, name: String) throws -> [[String: Any]] {
        guard let value, let result = value as? [[String: Any]], !result.isEmpty else {
            throw Error.invalidDelta("\(name) must be a non-empty array")
        }
        return result
    }

    private static func string(_ value: Any?, name: String) throws -> String {
        guard let value = value as? String, !value.isEmpty else {
            throw Error.invalidDelta("\(name) must be a non-empty string")
        }
        return value.lowercased()
    }

    private static func stringArray(_ value: Any?, name: String) throws -> [String] {
        guard let value = value as? [String], !value.isEmpty else {
            throw Error.invalidDelta("\(name) must be a non-empty string array")
        }
        return value
    }

    private static func stringDictionary(_ value: Any?, name: String) throws -> [String: String] {
        guard let value = value as? [String: Any], !value.isEmpty else {
            throw Error.invalidDelta("\(name) must be a non-empty string dictionary")
        }
        var result: [String: String] = [:]
        for (key, rawValue) in value {
            guard let string = rawValue as? String, !string.isEmpty else {
                throw Error.invalidDelta("\(name).\(key) must be a non-empty string")
            }
            result[key] = string.lowercased()
        }
        return result
    }

    private static func stringValue(_ value: Any?) -> String {
        (value as? String ?? "").lowercased()
    }

    private static func nonEmptyString(
        _ value: Any?,
        name: String,
        provenance: Bool = false
    ) throws -> String {
        guard let value = value as? String, !value.isEmpty else {
            throw (provenance ? Error.invalidProvenance(name) : Error.invalidDelta("\(name) must be a non-empty string"))
        }
        return value
    }

    private static func requireNonEmptyString(
        _ object: [String: Any],
        key: String,
        name: String,
        provenance: Bool = false
    ) throws {
        _ = try nonEmptyString(object[key], name: name, provenance: provenance)
    }

    private static func requireSHA256(
        _ object: [String: Any],
        key: String,
        name: String,
        provenance: Bool = false
    ) throws -> String {
        let value = try nonEmptyString(object[key], name: name, provenance: provenance)
        guard isSHA256(value) else {
            throw (provenance ? Error.invalidProvenance("\(name) must be a SHA-256 digest") : Error.invalidDelta("\(name) must be a SHA-256 digest"))
        }
        return value.lowercased()
    }

    private static func requirePassStatus(
        _ object: [String: Any],
        key: String,
        name: String
    ) throws {
        let value = try nonEmptyString(object[key], name: name)
        guard value.lowercased().hasPrefix("pass") else {
            throw Error.invalidDelta("\(name) must start with pass")
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy(isHexScalar)
    }

    private static func isHexScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...70, 97...102:
            return true
        default:
            return false
        }
    }

    private static func requireString(
        _ object: [String: Any],
        key: String,
        equals expected: String,
        name: String,
        delta: Bool = false,
        marker: Bool = false,
        provenance: Bool = false,
        allowDictionary: Bool = false
    ) throws {
        if allowDictionary {
            guard object[key] is [String: Any] else {
                throw (provenance ? Error.invalidProvenance(name) : Error.invalidDelta("\(name) must be an object"))
            }
            return
        }
        guard let value = object[key] as? String,
              value.caseInsensitiveCompare(expected) == .orderedSame else {
            if marker { throw Error.invalidMarker(name) }
            if provenance { throw Error.invalidProvenance(name) }
            throw Error.invalidDelta("\(name) must equal \(expected)")
        }
    }

    private static func requireBool(
        _ object: [String: Any],
        key: String,
        equals expected: Bool,
        name: String,
        delta: Bool = false
    ) throws {
        guard let value = object[key] as? Bool, value == expected else {
            throw Error.invalidDelta("\(name) must equal \(expected)")
        }
    }

    private static func requireInteger(
        _ object: [String: Any],
        key: String,
        equals expected: Int,
        name: String,
        optional: Bool = false
    ) throws {
        guard let value = object[key] as? NSNumber else {
            if optional, object[key] == nil { return }
            throw Error.invalidDelta("\(name) must equal \(expected)")
        }
        guard value.intValue == expected else {
            throw Error.invalidDelta("\(name) must equal \(expected)")
        }
    }

    private static func requirePositiveInteger(
        _ object: [String: Any],
        key: String,
        name: String
    ) throws {
        guard let value = object[key] as? NSNumber, value.int64Value > 0 else {
            throw Error.invalidDelta("\(name) must be positive")
        }
    }

    private static func requireNonNegativeInteger(
        _ object: [String: Any],
        key: String,
        name: String
    ) throws {
        guard let value = object[key] as? NSNumber, value.int64Value >= 0 else {
            throw Error.invalidDelta("\(name) must be non-negative")
        }
    }

    private static func receiptArrayValue(
        _ value: Any?,
        name: String
    ) throws -> Any {
        guard let value,
              value is [Any] || value is [[String: Any]] || value is [String] else {
            throw Error.invalidDelta("\(name) must be an array")
        }
        return value
    }

    private static func receiptStringDictionary(
        _ value: Any?,
        name: String
    ) throws -> [String: String] {
        guard let value = value as? [String: Any], !value.isEmpty else {
            throw Error.invalidDelta("\(name) must be a non-empty string dictionary")
        }
        var result: [String: String] = [:]
        for (key, rawValue) in value {
            guard let string = rawValue as? String, !string.isEmpty else {
                throw Error.invalidDelta("\(name).\(key) must be a non-empty string")
            }
            result[key] = string
        }
        return result
    }

    private static func relativePath(_ url: URL, from root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }
}
