import CryptoKit
import Foundation

/// Read-only proof and promotion boundary for the reviewed host/guest chain.
///
/// This type deliberately sits beside the existing package loader and update
/// guards.  It does not change their schemas, enable a renderer, install a
/// package, or mutate the canonical system.  A caller must load each package
/// through `ManagedAndroidSystem.load` before the chain can be considered
/// eligible for a later adoption transaction.
public enum ManagedHostPromotion {
    public static let schema = "meomeoplayer.managed-host-promotion.v1"
    /// Acceptance receipts for the immutable CURRENT host package use a
    /// separate schema.  Keeping this beside the legacy v1 schema is
    /// intentional: v1 describes the historical 0016 -> 0020 chain and must
    /// continue to load unchanged.
    public static let currentSchema = "meomeoplayer.managed-host-current-promotion.v2"
    public static let currentPromotionSchema = currentSchema
    /// GPU0042 is a new acceptance boundary.  It deliberately does not
    /// reuse the v2 CURRENT receipt: that receipt describes the historical
    /// 0041 candidate and keeps its old backend/receipt/delta bindings.
    public static let gpu0042Schema = "meomeoplayer.managed-host-gpu0042-promotion.v3"
    public static let gpu0042PromotionSchema = gpu0042Schema
    /// GPU0043 is a separate promotion family.  Its receipt and proof are
    /// never interpreted as a GPU0042/CURRENT receipt, even when the package
    /// contains the older lineage records.
    public static let gpu0043Schema = "meomeoplayer.managed-host-gpu0043-promotion.v1"
    public static let gpu0043PromotionSchema = gpu0043Schema
    /// GPU0046 is a new host-backend build family over the same Android
    /// 16/API 36 guest.  Its external receipt and native proof are distinct
    /// from GPU0043 even when the package keeps the same guest/image paths.
    /// The candidate package remains ineligible until a fresh GPU0046 proof
    /// bundle is reviewed; this constant does not enable the capability.
    public static let gpu0046Schema = "meomeoplayer.managed-host-gpu0046-promotion.v1"
    public static let gpu0046PromotionSchema = gpu0046Schema
    private static let nativeLifecycleSchema = "meomeoplayer.managed-android-long-lifecycle.v1"
    private static let gpu0042ExecutionEnvelopeSchema = "meomeoplayer.gpu0042-native-execution-envelope.v1"
    private static let gpu0042ObserverIdentitySchema = "meomeoplayer.gpu0042-native-observer-identity.v1"
    private static let gpu0042RawCorrectnessSchema = "meomeoplayer.iosurface-correctness.v3"
    /// GPU0042 promotion consumes a bounded bundle because the long lifecycle
    /// runner and the native IOSurface diagnostic are separate processes.  The
    /// bundle binds their immutable package/backend inputs without pretending
    /// that their PID or frame observations came from one process.
    private static let gpu0042ProofBundleSchema = "meomeoplayer.gpu0042-proof-bundle.v1"
    private static let gpu0042LifecycleRunIdentitySchema = "meomeoplayer.gpu0042-lifecycle-run-identity.v1"
    private static let gpu0042DisplayRunIdentitySchema = "meomeoplayer.gpu0042-display-run-identity.v1"
    private static let gpu0043ExecutionEnvelopeSchema = "meomeoplayer.gpu0043-native-execution-envelope.v1"
    private static let gpu0043ObserverIdentitySchema = "meomeoplayer.gpu0043-native-observer-identity.v1"
    private static let gpu0043ProofBundleSchema = "meomeoplayer.gpu0043-proof-bundle.v1"
    private static let gpu0043LifecycleRunIdentitySchema = "meomeoplayer.gpu0043-lifecycle-run-identity.v1"
    private static let gpu0043DisplayRunIdentitySchema = "meomeoplayer.gpu0043-display-run-identity.v1"
    private static let gpu0043NativeProofSchema = "meomeoplayer.gpu0043-native-iosurface-proof.v1"
    private static let gpu0043IdentityObservationSchema = "meomeoplayer.gpu0043-native-identity-observation.v1"
    private static let gpu0043GraphicsObservationSchema = "meomeoplayer.gpu0043-native-graphics-observation.v1"
    private static let gpu0043TransportObservationSchema = "meomeoplayer.gpu0043-native-transport-observation.v1"
    private static let gpu0043TransportScope = "native-diagnostic-and-current-metrics"
    private static let gpu0046ExecutionEnvelopeSchema = "meomeoplayer.gpu0046-native-execution-envelope.v1"
    private static let gpu0046ObserverIdentitySchema = "meomeoplayer.gpu0046-native-observer-identity.v1"
    private static let gpu0046ProofBundleSchema = "meomeoplayer.gpu0046-proof-bundle.v1"
    private static let gpu0046LifecycleRunIdentitySchema = "meomeoplayer.gpu0046-lifecycle-run-identity.v1"
    private static let gpu0046DisplayRunIdentitySchema = "meomeoplayer.gpu0046-display-run-identity.v1"
    private static let gpu0046NativeProofSchema = "meomeoplayer.gpu0046-native-iosurface-proof.v1"
    private static let gpu0046IdentityObservationSchema = "meomeoplayer.gpu0046-native-identity-observation.v1"
    private static let gpu0046GraphicsObservationSchema = "meomeoplayer.gpu0046-native-graphics-observation.v1"
    private static let gpu0046TransportObservationSchema = "meomeoplayer.gpu0046-native-transport-observation.v1"
    private static let gpu0046TransportScope = "native-diagnostic-and-current-metrics"
    private static let imagePrefix = "system-images/"
    private static let imageDirectoryPath = "system-images/android-36/meomeo/arm64-v8a"
    private static let imageDigestPaths: [String: String] = [
        "kernel": "system-images/android-36/meomeo/arm64-v8a/kernel-ranchu",
        "ramdisk": "system-images/android-36/meomeo/arm64-v8a/ramdisk.img",
        "system": "system-images/android-36/meomeo/arm64-v8a/system.img",
        "vendor": "system-images/android-36/meomeo/arm64-v8a/vendor.img",
        "userdata": "system-images/android-36/meomeo/arm64-v8a/userdata.img",
    ]
    private static let guestProvenancePrefix = "provenance/guest/"
    private static let hostProvenancePath = "provenance/host/managed-host-provenance.json"

    private static let edge0018ChangedPaths: Set<String> = [
        "emulator/lib64/libgfxstream_backend.dylib",
        "provenance/host/managed-host-provenance.json",
        "provenance/host/new0018r1-iosurface-candidate-receipt.json",
        "provenance/host/new0018r1-iosurface-candidate-delta.json",
        ManagedAndroidSystem.manifestFilename,
    ]

    private static let edge0019ChangedPaths: Set<String> = [
        "emulator/lib64/gles_angle/libGLESv2.dylib",
        "provenance/host/managed-host-provenance.json",
        "provenance/host/new0019-angle-candidate-receipt.json",
        "provenance/host/new0019-angle-candidate-delta.json",
        ManagedAndroidSystem.manifestFilename,
    ]

    private static let edge0020ChangedPaths: Set<String> = [
        "emulator/lib64/gles_angle/libGLESv2.dylib",
        "provenance/host/managed-host-provenance.json",
        "provenance/host/new0020-angle-candidate-receipt.json",
        "provenance/host/new0020-angle-candidate-delta.json",
        ManagedAndroidSystem.manifestFilename,
    ]

    private static let compositionPath = "provenance/guest/managed-guest-composition.json"
    private static let compositionSchema = "meomeoplayer.managed-android-guest-composition.v1"
    private static let currentBackendPath = "emulator/lib64/libgfxstream_backend.dylib"
    private static let currentBackendRevisionKey = "current_backend_revision"
    private static let currentGPUModelLayerKey = "derived_gpu_model_0041_layer"
    private static let currentGPUModelLayerSchema = "meomeoplayer.gpu-model-candidate-reference.v1"
    private static let currentGPUModelReceiptPath = "provenance/host/new0041-gpu-model-candidate-receipt.json"
    private static let currentGPUModelReceiptSchema = "meomeoplayer.gpu-model-linked-candidate.v1"
    private static let currentGPUModelDeltaPath = "provenance/host/new0041-gpu-model-candidate-delta.json"
    private static let currentGPUModelDeltaSchema = "meomeoplayer.gpu-model-candidate-delta.v1"
    private static let gpu0042BackendPath = "emulator/lib64/libgfxstream_backend.dylib"
    private static let gpu0042LayerKey = "derived_gpu_model_0042_layer"
    private static let gpu0042LayerSchema = "meomeoplayer.managed-android-host-gpu0042-candidate-reference.v1"
    private static let gpu0042ReceiptPath = "provenance/host/new0042-gpu-model-candidate-receipt.json"
    private static let gpu0042ReceiptSchema = "meomeoplayer.android-engine.gpu0042-candidate-build.v1"
    private static let gpu0042DeltaPath = "provenance/host/new0042-gpu-model-candidate-delta.json"
    private static let gpu0042DeltaSchema = "meomeoplayer.android-engine.gpu0042-candidate-system-delta.v1"
    private static let gpu0042PatchSHA256 = "ed1b0b3ea43de0ae14f83a1010ec69e173a8f0c4df3decf127affae8479c2359"
    private static let gpu0042SourceCommit = "04d0287b04f72d908c621a919fa2ea5c563b1a66"
    private static let gpu0042ArchiveMemberCount = 23
    private static let gpu0042AffectedMemberCount = 14
    private static let gpu0042ReusedMemberCount = 9
    private static let gpu0043BackendPath = "emulator/lib64/libgfxstream_backend.dylib"
    private static let gpu0043LayerKey = "derived_gpu_model_0043_layer"
    private static let gpu0043LayerSchema = "meomeoplayer.managed-android-host-gpu0043-candidate-reference.v1"
    private static let gpu0043ReceiptPath = "provenance/host/new0043-gpu-model-candidate-receipt.json"
    private static let gpu0043ReceiptSchema = "meomeoplayer.android-engine.gpu0043-candidate-build.v1"
    private static let gpu0043DeltaPath = "provenance/host/new0043-gpu-model-candidate-delta.json"
    private static let gpu0043DeltaSchema = "meomeoplayer.android-engine.gpu0043-candidate-system-delta.v1"
    private static let gpu0046BackendPath = "emulator/lib64/libgfxstream_backend.dylib"
    private static let gpu0046LayerKey = "derived_gpu_model_0046_layer"
    private static let gpu0046LayerSchema = "meomeoplayer.managed-android-host-gpu0046-candidate-reference.v1"
    private static let gpu0046ReceiptPath = "provenance/host/new0046-empty-invalidation-candidate-receipt.json"
    private static let gpu0046ReceiptSchema = "meomeoplayer.android-engine.gpu0046-candidate-build.v1"
    private static let gpu0046DeltaPath = "provenance/host/new0046-empty-invalidation-candidate-delta.json"
    private static let gpu0046DeltaSchema = "meomeoplayer.android-engine.gpu0046-candidate-system-delta.v1"
    /// GPU0046 is the reviewed alpha3/AOSP host lineage over Android 16/API
    /// 36.  The suffix is an iteration label (v6, v17, ...), so the review
    /// binds the stable family prefix rather than a particular build number.
    private static let gpu0046ReleasePrefix = "gpu0046-alpha3-"
    private static let gpu0046GuestSourceTag = "android-16.0.0_r4"
    private static let historicalIOSurfaceLayerKey = "derived_iosurface_transport_layer"
    private static let historicalIOSurfaceLayerSchema = "meomeoplayer.managed-android-host-iosurface-reference.v1"
    private static let historicalIOSurfaceDeltaPath = "provenance/host/iosurface-transport-delta-provenance.json"

    /// A loader-verified package snapshot.  The inventory is copied from the
    /// loader result so later comparisons do not reread multi-gigabyte images.
    public struct PackageSnapshot: Equatable, Sendable {
        public let root: URL
        public let manifest: ManagedAndroidSystemManifest
        public let manifestSHA256: String
        public let inventory: [String: ManagedAndroidSystemFile]

        public init(verified: VerifiedManagedAndroidSystem) {
            self.root = verified.root.standardizedFileURL
            self.manifest = verified.manifest
            self.manifestSHA256 = verified.manifestSHA256.lowercased()
            self.inventory = Dictionary(uniqueKeysWithValues: verified.manifest.files.map { ($0.path, $0) })
        }

        /// Loads and fully verifies a managed package before taking the
        /// metadata snapshot used by this verifier.
        public static func load(from root: URL) throws -> Self {
            Self(verified: try ManagedAndroidSystem.load(from: root))
        }

        /// Test-only construction for small metadata fixtures.  Production
        /// callers must use `load(from:)` or `init(verified:)`; this initializer
        /// intentionally performs no package validation.
        internal init(
            uncheckedRoot root: URL,
            manifest: ManagedAndroidSystemManifest,
            manifestSHA256: String,
            inventory: [String: ManagedAndroidSystemFile]
        ) {
            self.root = root.standardizedFileURL
            self.manifest = manifest
            self.manifestSHA256 = manifestSHA256.lowercased()
            self.inventory = inventory
        }

        fileprivate func entry(for path: String) throws -> ManagedAndroidSystemFile {
            guard let entry = inventory[path] else {
                throw Error.missingPath(package: root.path, path: path)
            }
            return entry
        }

        fileprivate func jsonObject(at relativePath: String) throws -> [String: Any] {
            guard isSafeRelativePath(relativePath) else {
                throw Error.invalidPath(relativePath)
            }
            let url = root.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
            guard isWithin(url, root: root) else {
                throw Error.invalidPath(relativePath)
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw Error.missingPath(package: root.path, path: relativePath)
            }
            let data: Data
            do {
                data = try Data(contentsOf: url, options: [.mappedIfSafe])
            } catch {
                throw Error.unreadablePath(relativePath, error.localizedDescription)
            }
            do {
                guard let object = try JSONSerialization.jsonObject(
                    with: data,
                    options: [.fragmentsAllowed]
                ) as? [String: Any] else {
                    throw Error.invalidJSON(relativePath, "top-level value is not an object")
                }
                return object
            } catch let error as Error {
                throw error
            } catch {
                throw Error.invalidJSON(relativePath, error.localizedDescription)
            }
        }

        fileprivate func data(at relativePath: String) throws -> Data {
            guard isSafeRelativePath(relativePath) else {
                throw Error.invalidPath(relativePath)
            }
            let url = root.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
            guard isWithin(url, root: root) else {
                throw Error.invalidPath(relativePath)
            }
            do {
                return try Data(contentsOf: url, options: [.mappedIfSafe])
            } catch {
                throw Error.unreadablePath(relativePath, error.localizedDescription)
            }
        }
    }

    public struct EdgeReview: Codable, Equatable, Sendable {
        public let name: String
        public let baseManifestSHA256: String
        public let candidateManifestSHA256: String
        public let changedPaths: [String]

        fileprivate init(
            name: String,
            baseManifestSHA256: String,
            candidateManifestSHA256: String,
            changedPaths: Set<String>
        ) {
            self.name = name
            self.baseManifestSHA256 = baseManifestSHA256
            self.candidateManifestSHA256 = candidateManifestSHA256
            self.changedPaths = changedPaths.sorted()
        }
    }

    public struct RuntimeReview: Codable, Equatable, Sendable {
        public let proofPath: String
        public let proofSHA256: String
        public let manifestSHA256: String
        public let requestedSeconds: Double
        public let workloadSeconds: Double
        public let displayTransport: String

        fileprivate init(
            proofPath: String,
            proofSHA256: String,
            manifestSHA256: String,
            requestedSeconds: Double,
            workloadSeconds: Double,
            displayTransport: String
        ) {
            self.proofPath = proofPath
            self.proofSHA256 = proofSHA256
            self.manifestSHA256 = manifestSHA256
            self.requestedSeconds = requestedSeconds
            self.workloadSeconds = workloadSeconds
            self.displayTransport = displayTransport
        }
    }

    public struct Review: Codable, Equatable, Sendable {
        public let schema: String
        public let baseManifestSHA256: String
        public let iosurfaceCandidateManifestSHA256: String
        public let angleCandidateManifestSHA256: String
        public let angle0020CandidateManifestSHA256: String?
        public let composedCandidateManifestSHA256: String
        public let edgeReviews: [EdgeReview]
        public let runtime: RuntimeReview?
        public let eligible: Bool

        fileprivate init(
            baseManifestSHA256: String,
            iosurfaceCandidateManifestSHA256: String,
            angleCandidateManifestSHA256: String,
            angle0020CandidateManifestSHA256: String?,
            composedCandidateManifestSHA256: String,
            edgeReviews: [EdgeReview],
            runtime: RuntimeReview?
        ) {
            self.schema = ManagedHostPromotion.schema
            self.baseManifestSHA256 = baseManifestSHA256
            self.iosurfaceCandidateManifestSHA256 = iosurfaceCandidateManifestSHA256
            self.angleCandidateManifestSHA256 = angleCandidateManifestSHA256
            self.angle0020CandidateManifestSHA256 = angle0020CandidateManifestSHA256
            self.composedCandidateManifestSHA256 = composedCandidateManifestSHA256
            self.edgeReviews = edgeReviews
            self.runtime = runtime
            self.eligible = runtime != nil
        }
    }

    /// External review for the exact CURRENT host package.  This is kept
    /// intentionally small: the package and host provenance carry the
    /// implementation lineage, while this receipt binds the immutable
    /// package, the CURRENT backend, and (when present) the independently
    /// produced lifecycle proof.
    public struct CurrentReview: Codable, Equatable, Sendable {
        public let schema: String
        public let candidateManifestSHA256: String
        public let hostProvenanceSHA256: String
        public let backendSHA256: String
        public let backendReceiptSHA256: String
        public let backendDeltaSHA256: String
        public let runtime: RuntimeReview?
        public let eligible: Bool

        fileprivate init(
            candidateManifestSHA256: String,
            hostProvenanceSHA256: String,
            backendSHA256: String,
            backendReceiptSHA256: String,
            backendDeltaSHA256: String,
            runtime: RuntimeReview?
        ) {
            self.schema = ManagedHostPromotion.currentSchema
            self.candidateManifestSHA256 = candidateManifestSHA256
            self.hostProvenanceSHA256 = hostProvenanceSHA256
            self.backendSHA256 = backendSHA256
            self.backendReceiptSHA256 = backendReceiptSHA256
            self.backendDeltaSHA256 = backendDeltaSHA256
            self.runtime = runtime
            self.eligible = runtime != nil
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case candidateManifestSHA256 = "candidate_manifest_sha256"
            case hostProvenanceSHA256 = "host_provenance_sha256"
            case backendSHA256 = "backend_sha256"
            case backendReceiptSHA256 = "backend_receipt_sha256"
            case backendDeltaSHA256 = "backend_delta_sha256"
            case runtime
            case eligible
        }
    }

    /// Runtime evidence that is specific to the GPU0042 native transport.
    /// The ordinary lifecycle proof still carries the package, root, Metal,
    /// 900-second workload, and clean-stop gates.  This nested record adds
    /// the GPU-specific observations which the old proof schema did not
    /// describe, so a v2 receipt can never be upgraded by inference.
    public struct GPU0042NativeEvidence: Codable, Equatable, Sendable {
        public let schema: String
        public let proofManifestSHA256: String
        public let proofHostProvenanceSHA256: String
        public let proofBackendSHA256: String
        /// Hashes of the two independent artifacts emitted by the native
        /// IOSurface diagnostic helper.  Keeping these in the v3 receipt
        /// prevents an aggregate proof from turning a marker claim into an
        /// unbound boolean.
        public let nativeDiagnosticReceiptSHA256: String
        public let nativeDiagnosticVerificationSHA256: String
        public let rawCorrectnessSHA256: String
        public let hostMetalMetricsSHA256: String
        public let hostSurfaceMetricsSHA256: String
        public let executionEnvelopeSHA256: String
        public let secondNativeDiagnosticReceiptSHA256: String
        public let secondNativeDiagnosticVerificationSHA256: String
        public let secondRawCorrectnessSHA256: String
        public let secondHostMetalMetricsSHA256: String
        public let secondHostSurfaceMetricsSHA256: String
        public let pixelSampleCount: Int
        public let nonzeroPixelSampleCount: Int
        public let cpuPixelBytesCopied: Int
        public let stagingBytes: Int
        /// These counters are present only in the legacy v1 proof, whose
        /// producer explicitly emitted them.  The v2 native-v3 producer does
        /// not emit global fence lifetime counters, so the values are nil
        /// rather than fabricated zeroes.
        public let fenceFailures: Int?
        public let fenceTimeouts: Int?
        public let unsignaledSlotRecycles: Int?
        /// "unavailable" is an explicit bounded claim: the native-v3
        /// producer did not expose global fence counters.  It must not be
        /// interpreted as a zero-failure result.
        public let globalFenceCountersStatus: String?
        public let globalFenceCountersReason: String?
        public let surfaceFrames: Int
        public let acknowledgementFailures: Int
        public let identityFenceVerified: Bool
        public let sameEngineProcess: Bool
        public let samePlayerProcess: Bool
        public let restartVerified: Bool

        fileprivate init(
            schema: String,
            proofManifestSHA256: String,
            proofHostProvenanceSHA256: String,
            proofBackendSHA256: String,
            nativeDiagnosticReceiptSHA256: String,
            nativeDiagnosticVerificationSHA256: String,
            rawCorrectnessSHA256: String,
            hostMetalMetricsSHA256: String,
            hostSurfaceMetricsSHA256: String,
            executionEnvelopeSHA256: String,
            secondNativeDiagnosticReceiptSHA256: String,
            secondNativeDiagnosticVerificationSHA256: String,
            secondRawCorrectnessSHA256: String,
            secondHostMetalMetricsSHA256: String,
            secondHostSurfaceMetricsSHA256: String,
            pixelSampleCount: Int,
            nonzeroPixelSampleCount: Int,
            cpuPixelBytesCopied: Int,
            stagingBytes: Int,
            fenceFailures: Int?,
            fenceTimeouts: Int?,
            unsignaledSlotRecycles: Int?,
            globalFenceCountersStatus: String?,
            globalFenceCountersReason: String?,
            surfaceFrames: Int,
            acknowledgementFailures: Int,
            identityFenceVerified: Bool,
            sameEngineProcess: Bool,
            samePlayerProcess: Bool,
            restartVerified: Bool
        ) {
            self.schema = schema
            self.proofManifestSHA256 = proofManifestSHA256
            self.proofHostProvenanceSHA256 = proofHostProvenanceSHA256
            self.proofBackendSHA256 = proofBackendSHA256
            self.nativeDiagnosticReceiptSHA256 = nativeDiagnosticReceiptSHA256
            self.nativeDiagnosticVerificationSHA256 = nativeDiagnosticVerificationSHA256
            self.rawCorrectnessSHA256 = rawCorrectnessSHA256
            self.hostMetalMetricsSHA256 = hostMetalMetricsSHA256
            self.hostSurfaceMetricsSHA256 = hostSurfaceMetricsSHA256
            self.executionEnvelopeSHA256 = executionEnvelopeSHA256
            self.secondNativeDiagnosticReceiptSHA256 = secondNativeDiagnosticReceiptSHA256
            self.secondNativeDiagnosticVerificationSHA256 = secondNativeDiagnosticVerificationSHA256
            self.secondRawCorrectnessSHA256 = secondRawCorrectnessSHA256
            self.secondHostMetalMetricsSHA256 = secondHostMetalMetricsSHA256
            self.secondHostSurfaceMetricsSHA256 = secondHostSurfaceMetricsSHA256
            self.pixelSampleCount = pixelSampleCount
            self.nonzeroPixelSampleCount = nonzeroPixelSampleCount
            self.cpuPixelBytesCopied = cpuPixelBytesCopied
            self.stagingBytes = stagingBytes
            self.fenceFailures = fenceFailures
            self.fenceTimeouts = fenceTimeouts
            self.unsignaledSlotRecycles = unsignaledSlotRecycles
            self.globalFenceCountersStatus = globalFenceCountersStatus
            self.globalFenceCountersReason = globalFenceCountersReason
            self.surfaceFrames = surfaceFrames
            self.acknowledgementFailures = acknowledgementFailures
            self.identityFenceVerified = identityFenceVerified
            self.sameEngineProcess = sameEngineProcess
            self.samePlayerProcess = samePlayerProcess
            self.restartVerified = restartVerified
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case proofManifestSHA256 = "proof_manifest_sha256"
            case proofHostProvenanceSHA256 = "proof_host_provenance_sha256"
            case proofBackendSHA256 = "proof_backend_sha256"
            case nativeDiagnosticReceiptSHA256 = "native_diagnostic_receipt_sha256"
            case nativeDiagnosticVerificationSHA256 = "native_diagnostic_verification_sha256"
            case rawCorrectnessSHA256 = "raw_correctness_sha256"
            case hostMetalMetricsSHA256 = "host_metal_metrics_sha256"
            case hostSurfaceMetricsSHA256 = "host_surface_metrics_sha256"
            case executionEnvelopeSHA256 = "execution_envelope_sha256"
            case secondNativeDiagnosticReceiptSHA256 = "second_native_diagnostic_receipt_sha256"
            case secondNativeDiagnosticVerificationSHA256 = "second_native_diagnostic_verification_sha256"
            case secondRawCorrectnessSHA256 = "second_raw_correctness_sha256"
            case secondHostMetalMetricsSHA256 = "second_host_metal_metrics_sha256"
            case secondHostSurfaceMetricsSHA256 = "second_host_surface_metrics_sha256"
            case pixelSampleCount = "pixel_sample_count"
            case nonzeroPixelSampleCount = "nonzero_pixel_sample_count"
            case cpuPixelBytesCopied = "cpu_pixel_bytes_copied"
            case stagingBytes = "staging_bytes"
            case fenceFailures = "fence_failures"
            case fenceTimeouts = "fence_timeouts"
            case unsignaledSlotRecycles = "unsignaled_slot_recycles"
            case globalFenceCountersStatus = "global_fence_counters_status"
            case globalFenceCountersReason = "global_fence_counters_reason"
            case surfaceFrames = "surface_frames"
            case acknowledgementFailures = "acknowledgement_failures"
            case identityFenceVerified = "identity_fence_verified"
            case sameEngineProcess = "same_engine_process"
            case samePlayerProcess = "same_player_process"
            case restartVerified = "restart_verified"
        }
    }

    /// External review for the GPU0042 backend and its fresh native proof.
    /// The historical IOSurface layer is checked only as immutable lineage;
    /// its production marker and digest are never rewritten or compared as
    /// the current backend.
    public struct GPU0042Review: Codable, Equatable, Sendable {
        public let schema: String
        public let candidateManifestSHA256: String
        public let hostProvenanceSHA256: String
        public let backendSHA256: String
        public let backendReceiptSHA256: String
        public let backendDeltaSHA256: String
        public let runtime: RuntimeReview?
        public let nativeEvidence: GPU0042NativeEvidence?
        public let eligible: Bool

        fileprivate init(
            candidateManifestSHA256: String,
            hostProvenanceSHA256: String,
            backendSHA256: String,
            backendReceiptSHA256: String,
            backendDeltaSHA256: String,
            runtime: RuntimeReview?,
            nativeEvidence: GPU0042NativeEvidence?
        ) {
            self.schema = ManagedHostPromotion.gpu0042Schema
            self.candidateManifestSHA256 = candidateManifestSHA256
            self.hostProvenanceSHA256 = hostProvenanceSHA256
            self.backendSHA256 = backendSHA256
            self.backendReceiptSHA256 = backendReceiptSHA256
            self.backendDeltaSHA256 = backendDeltaSHA256
            self.runtime = runtime
            self.nativeEvidence = nativeEvidence
            self.eligible = runtime != nil && nativeEvidence != nil
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case candidateManifestSHA256 = "candidate_manifest_sha256"
            case hostProvenanceSHA256 = "host_provenance_sha256"
            case backendSHA256 = "backend_sha256"
            case backendReceiptSHA256 = "backend_receipt_sha256"
            case backendDeltaSHA256 = "backend_delta_sha256"
            case runtime
            case nativeEvidence = "native_evidence"
            case eligible
        }
    }

    /// Runtime evidence for the GPU0043 native transport.  The fields mirror
    /// the concrete observations used by the producer, but the type and
    /// schema are deliberately distinct from GPU0042 so an older receipt
    /// cannot be upgraded by decoding or field inference.
    public struct GPU0043NativeEvidence: Codable, Equatable, Sendable {
        public let schema: String
        public let proofManifestSHA256: String
        public let proofHostProvenanceSHA256: String
        public let proofBackendSHA256: String
        public let nativeDiagnosticReceiptSHA256: String
        public let nativeDiagnosticVerificationSHA256: String
        public let rawCorrectnessSHA256: String
        public let hostMetalMetricsSHA256: String
        public let hostSurfaceMetricsSHA256: String
        public let executionEnvelopeSHA256: String
        public let secondNativeDiagnosticReceiptSHA256: String
        public let secondNativeDiagnosticVerificationSHA256: String
        public let secondRawCorrectnessSHA256: String
        public let secondHostMetalMetricsSHA256: String
        public let secondHostSurfaceMetricsSHA256: String
        public let pixelSampleCount: Int
        public let nonzeroPixelSampleCount: Int
        public let cpuPixelBytesCopied: Int
        public let stagingBytes: Int
        public let fenceFailures: Int?
        public let fenceTimeouts: Int?
        public let unsignaledSlotRecycles: Int?
        public let globalFenceCountersStatus: String?
        public let globalFenceCountersReason: String?
        public let surfaceFrames: Int
        public let acknowledgementFailures: Int
        public let identityFenceVerified: Bool
        public let sameEngineProcess: Bool
        public let samePlayerProcess: Bool
        public let restartVerified: Bool

        fileprivate init(
            schema: String,
            proofManifestSHA256: String,
            proofHostProvenanceSHA256: String,
            proofBackendSHA256: String,
            nativeDiagnosticReceiptSHA256: String,
            nativeDiagnosticVerificationSHA256: String,
            rawCorrectnessSHA256: String,
            hostMetalMetricsSHA256: String,
            hostSurfaceMetricsSHA256: String,
            executionEnvelopeSHA256: String,
            secondNativeDiagnosticReceiptSHA256: String,
            secondNativeDiagnosticVerificationSHA256: String,
            secondRawCorrectnessSHA256: String,
            secondHostMetalMetricsSHA256: String,
            secondHostSurfaceMetricsSHA256: String,
            pixelSampleCount: Int,
            nonzeroPixelSampleCount: Int,
            cpuPixelBytesCopied: Int,
            stagingBytes: Int,
            fenceFailures: Int?,
            fenceTimeouts: Int?,
            unsignaledSlotRecycles: Int?,
            globalFenceCountersStatus: String?,
            globalFenceCountersReason: String?,
            surfaceFrames: Int,
            acknowledgementFailures: Int,
            identityFenceVerified: Bool,
            sameEngineProcess: Bool,
            samePlayerProcess: Bool,
            restartVerified: Bool
        ) {
            self.schema = schema
            self.proofManifestSHA256 = proofManifestSHA256
            self.proofHostProvenanceSHA256 = proofHostProvenanceSHA256
            self.proofBackendSHA256 = proofBackendSHA256
            self.nativeDiagnosticReceiptSHA256 = nativeDiagnosticReceiptSHA256
            self.nativeDiagnosticVerificationSHA256 = nativeDiagnosticVerificationSHA256
            self.rawCorrectnessSHA256 = rawCorrectnessSHA256
            self.hostMetalMetricsSHA256 = hostMetalMetricsSHA256
            self.hostSurfaceMetricsSHA256 = hostSurfaceMetricsSHA256
            self.executionEnvelopeSHA256 = executionEnvelopeSHA256
            self.secondNativeDiagnosticReceiptSHA256 = secondNativeDiagnosticReceiptSHA256
            self.secondNativeDiagnosticVerificationSHA256 = secondNativeDiagnosticVerificationSHA256
            self.secondRawCorrectnessSHA256 = secondRawCorrectnessSHA256
            self.secondHostMetalMetricsSHA256 = secondHostMetalMetricsSHA256
            self.secondHostSurfaceMetricsSHA256 = secondHostSurfaceMetricsSHA256
            self.pixelSampleCount = pixelSampleCount
            self.nonzeroPixelSampleCount = nonzeroPixelSampleCount
            self.cpuPixelBytesCopied = cpuPixelBytesCopied
            self.stagingBytes = stagingBytes
            self.fenceFailures = fenceFailures
            self.fenceTimeouts = fenceTimeouts
            self.unsignaledSlotRecycles = unsignaledSlotRecycles
            self.globalFenceCountersStatus = globalFenceCountersStatus
            self.globalFenceCountersReason = globalFenceCountersReason
            self.surfaceFrames = surfaceFrames
            self.acknowledgementFailures = acknowledgementFailures
            self.identityFenceVerified = identityFenceVerified
            self.sameEngineProcess = sameEngineProcess
            self.samePlayerProcess = samePlayerProcess
            self.restartVerified = restartVerified
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case proofManifestSHA256 = "proof_manifest_sha256"
            case proofHostProvenanceSHA256 = "proof_host_provenance_sha256"
            case proofBackendSHA256 = "proof_backend_sha256"
            case nativeDiagnosticReceiptSHA256 = "native_diagnostic_receipt_sha256"
            case nativeDiagnosticVerificationSHA256 = "native_diagnostic_verification_sha256"
            case rawCorrectnessSHA256 = "raw_correctness_sha256"
            case hostMetalMetricsSHA256 = "host_metal_metrics_sha256"
            case hostSurfaceMetricsSHA256 = "host_surface_metrics_sha256"
            case executionEnvelopeSHA256 = "execution_envelope_sha256"
            case secondNativeDiagnosticReceiptSHA256 = "second_native_diagnostic_receipt_sha256"
            case secondNativeDiagnosticVerificationSHA256 = "second_native_diagnostic_verification_sha256"
            case secondRawCorrectnessSHA256 = "second_raw_correctness_sha256"
            case secondHostMetalMetricsSHA256 = "second_host_metal_metrics_sha256"
            case secondHostSurfaceMetricsSHA256 = "second_host_surface_metrics_sha256"
            case pixelSampleCount = "pixel_sample_count"
            case nonzeroPixelSampleCount = "nonzero_pixel_sample_count"
            case cpuPixelBytesCopied = "cpu_pixel_bytes_copied"
            case stagingBytes = "staging_bytes"
            case fenceFailures = "fence_failures"
            case fenceTimeouts = "fence_timeouts"
            case unsignaledSlotRecycles = "unsignaled_slot_recycles"
            case globalFenceCountersStatus = "global_fence_counters_status"
            case globalFenceCountersReason = "global_fence_counters_reason"
            case surfaceFrames = "surface_frames"
            case acknowledgementFailures = "acknowledgement_failures"
            case identityFenceVerified = "identity_fence_verified"
            case sameEngineProcess = "same_engine_process"
            case samePlayerProcess = "same_player_process"
            case restartVerified = "restart_verified"
        }
    }

    /// Runtime evidence for the GPU0046 native transport.  This record is
    /// intentionally distinct from GPU0043: a prior family proof cannot be
    /// relabeled or upgraded into the new host-backend lineage.
    public struct GPU0046NativeEvidence: Codable, Equatable, Sendable {
        public let schema: String
        public let proofManifestSHA256: String
        public let proofHostProvenanceSHA256: String
        public let proofBackendSHA256: String
        public let nativeDiagnosticReceiptSHA256: String
        public let nativeDiagnosticVerificationSHA256: String
        public let rawCorrectnessSHA256: String
        public let hostMetalMetricsSHA256: String
        public let hostSurfaceMetricsSHA256: String
        public let executionEnvelopeSHA256: String
        public let secondNativeDiagnosticReceiptSHA256: String
        public let secondNativeDiagnosticVerificationSHA256: String
        public let secondRawCorrectnessSHA256: String
        public let secondHostMetalMetricsSHA256: String
        public let secondHostSurfaceMetricsSHA256: String
        public let pixelSampleCount: Int
        public let nonzeroPixelSampleCount: Int
        public let cpuPixelBytesCopied: Int
        public let stagingBytes: Int
        public let fenceFailures: Int?
        public let fenceTimeouts: Int?
        public let unsignaledSlotRecycles: Int?
        public let globalFenceCountersStatus: String?
        public let globalFenceCountersReason: String?
        public let surfaceFrames: Int
        public let acknowledgementFailures: Int
        public let identityFenceVerified: Bool
        public let sameEngineProcess: Bool
        public let samePlayerProcess: Bool
        public let restartVerified: Bool

        fileprivate init(
            schema: String,
            proofManifestSHA256: String,
            proofHostProvenanceSHA256: String,
            proofBackendSHA256: String,
            nativeDiagnosticReceiptSHA256: String,
            nativeDiagnosticVerificationSHA256: String,
            rawCorrectnessSHA256: String,
            hostMetalMetricsSHA256: String,
            hostSurfaceMetricsSHA256: String,
            executionEnvelopeSHA256: String,
            secondNativeDiagnosticReceiptSHA256: String,
            secondNativeDiagnosticVerificationSHA256: String,
            secondRawCorrectnessSHA256: String,
            secondHostMetalMetricsSHA256: String,
            secondHostSurfaceMetricsSHA256: String,
            pixelSampleCount: Int,
            nonzeroPixelSampleCount: Int,
            cpuPixelBytesCopied: Int,
            stagingBytes: Int,
            fenceFailures: Int?,
            fenceTimeouts: Int?,
            unsignaledSlotRecycles: Int?,
            globalFenceCountersStatus: String?,
            globalFenceCountersReason: String?,
            surfaceFrames: Int,
            acknowledgementFailures: Int,
            identityFenceVerified: Bool,
            sameEngineProcess: Bool,
            samePlayerProcess: Bool,
            restartVerified: Bool
        ) {
            self.schema = schema
            self.proofManifestSHA256 = proofManifestSHA256
            self.proofHostProvenanceSHA256 = proofHostProvenanceSHA256
            self.proofBackendSHA256 = proofBackendSHA256
            self.nativeDiagnosticReceiptSHA256 = nativeDiagnosticReceiptSHA256
            self.nativeDiagnosticVerificationSHA256 = nativeDiagnosticVerificationSHA256
            self.rawCorrectnessSHA256 = rawCorrectnessSHA256
            self.hostMetalMetricsSHA256 = hostMetalMetricsSHA256
            self.hostSurfaceMetricsSHA256 = hostSurfaceMetricsSHA256
            self.executionEnvelopeSHA256 = executionEnvelopeSHA256
            self.secondNativeDiagnosticReceiptSHA256 = secondNativeDiagnosticReceiptSHA256
            self.secondNativeDiagnosticVerificationSHA256 = secondNativeDiagnosticVerificationSHA256
            self.secondRawCorrectnessSHA256 = secondRawCorrectnessSHA256
            self.secondHostMetalMetricsSHA256 = secondHostMetalMetricsSHA256
            self.secondHostSurfaceMetricsSHA256 = secondHostSurfaceMetricsSHA256
            self.pixelSampleCount = pixelSampleCount
            self.nonzeroPixelSampleCount = nonzeroPixelSampleCount
            self.cpuPixelBytesCopied = cpuPixelBytesCopied
            self.stagingBytes = stagingBytes
            self.fenceFailures = fenceFailures
            self.fenceTimeouts = fenceTimeouts
            self.unsignaledSlotRecycles = unsignaledSlotRecycles
            self.globalFenceCountersStatus = globalFenceCountersStatus
            self.globalFenceCountersReason = globalFenceCountersReason
            self.surfaceFrames = surfaceFrames
            self.acknowledgementFailures = acknowledgementFailures
            self.identityFenceVerified = identityFenceVerified
            self.sameEngineProcess = sameEngineProcess
            self.samePlayerProcess = samePlayerProcess
            self.restartVerified = restartVerified
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case proofManifestSHA256 = "proof_manifest_sha256"
            case proofHostProvenanceSHA256 = "proof_host_provenance_sha256"
            case proofBackendSHA256 = "proof_backend_sha256"
            case nativeDiagnosticReceiptSHA256 = "native_diagnostic_receipt_sha256"
            case nativeDiagnosticVerificationSHA256 = "native_diagnostic_verification_sha256"
            case rawCorrectnessSHA256 = "raw_correctness_sha256"
            case hostMetalMetricsSHA256 = "host_metal_metrics_sha256"
            case hostSurfaceMetricsSHA256 = "host_surface_metrics_sha256"
            case executionEnvelopeSHA256 = "execution_envelope_sha256"
            case secondNativeDiagnosticReceiptSHA256 = "second_native_diagnostic_receipt_sha256"
            case secondNativeDiagnosticVerificationSHA256 = "second_native_diagnostic_verification_sha256"
            case secondRawCorrectnessSHA256 = "second_raw_correctness_sha256"
            case secondHostMetalMetricsSHA256 = "second_host_metal_metrics_sha256"
            case secondHostSurfaceMetricsSHA256 = "second_host_surface_metrics_sha256"
            case pixelSampleCount = "pixel_sample_count"
            case nonzeroPixelSampleCount = "nonzero_pixel_sample_count"
            case cpuPixelBytesCopied = "cpu_pixel_bytes_copied"
            case stagingBytes = "staging_bytes"
            case fenceFailures = "fence_failures"
            case fenceTimeouts = "fence_timeouts"
            case unsignaledSlotRecycles = "unsignaled_slot_recycles"
            case globalFenceCountersStatus = "global_fence_counters_status"
            case globalFenceCountersReason = "global_fence_counters_reason"
            case surfaceFrames = "surface_frames"
            case acknowledgementFailures = "acknowledgement_failures"
            case identityFenceVerified = "identity_fence_verified"
            case sameEngineProcess = "same_engine_process"
            case samePlayerProcess = "same_player_process"
            case restartVerified = "restart_verified"
        }
    }

    /// External review for the GPU0043 backend and its fresh native proof.
    /// The receipt is a sidecar outside the managed package; package contents
    /// remain immutable and are re-reviewed before an accepted capability is
    /// exposed to the loader.
    public struct GPU0043Review: Codable, Equatable, Sendable {
        public let schema: String
        public let candidateManifestSHA256: String
        public let hostProvenanceSHA256: String
        public let backendSHA256: String
        public let backendReceiptSHA256: String
        public let backendDeltaSHA256: String
        public let runtime: RuntimeReview?
        public let nativeEvidence: GPU0043NativeEvidence?
        public let eligible: Bool

        fileprivate init(
            candidateManifestSHA256: String,
            hostProvenanceSHA256: String,
            backendSHA256: String,
            backendReceiptSHA256: String,
            backendDeltaSHA256: String,
            runtime: RuntimeReview?,
            nativeEvidence: GPU0043NativeEvidence?
        ) {
            self.schema = ManagedHostPromotion.gpu0043Schema
            self.candidateManifestSHA256 = candidateManifestSHA256
            self.hostProvenanceSHA256 = hostProvenanceSHA256
            self.backendSHA256 = backendSHA256
            self.backendReceiptSHA256 = backendReceiptSHA256
            self.backendDeltaSHA256 = backendDeltaSHA256
            self.runtime = runtime
            self.nativeEvidence = nativeEvidence
            self.eligible = runtime != nil && nativeEvidence != nil
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case candidateManifestSHA256 = "candidate_manifest_sha256"
            case hostProvenanceSHA256 = "host_provenance_sha256"
            case backendSHA256 = "backend_sha256"
            case backendReceiptSHA256 = "backend_receipt_sha256"
            case backendDeltaSHA256 = "backend_delta_sha256"
            case runtime
            case nativeEvidence = "native_evidence"
            case eligible
        }
    }

    /// External review for the GPU0046 backend and its fresh native proof.
    /// The sidecar is external and is revalidated against the exact candidate
    /// package on every load.
    /// The receipt is a sidecar outside the managed package; package contents
    /// remain immutable and are re-reviewed before an accepted capability is
    /// exposed to the loader.
    public struct GPU0046Review: Codable, Equatable, Sendable {
        public let schema: String
        public let candidateManifestSHA256: String
        public let hostProvenanceSHA256: String
        public let backendSHA256: String
        public let backendReceiptSHA256: String
        public let backendDeltaSHA256: String
        public let runtime: RuntimeReview?
        public let nativeEvidence: GPU0046NativeEvidence?
        public let eligible: Bool

        fileprivate init(
            candidateManifestSHA256: String,
            hostProvenanceSHA256: String,
            backendSHA256: String,
            backendReceiptSHA256: String,
            backendDeltaSHA256: String,
            runtime: RuntimeReview?,
            nativeEvidence: GPU0046NativeEvidence?
        ) {
            self.schema = ManagedHostPromotion.gpu0046Schema
            self.candidateManifestSHA256 = candidateManifestSHA256
            self.hostProvenanceSHA256 = hostProvenanceSHA256
            self.backendSHA256 = backendSHA256
            self.backendReceiptSHA256 = backendReceiptSHA256
            self.backendDeltaSHA256 = backendDeltaSHA256
            self.runtime = runtime
            self.nativeEvidence = nativeEvidence
            self.eligible = runtime != nil && nativeEvidence != nil
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case candidateManifestSHA256 = "candidate_manifest_sha256"
            case hostProvenanceSHA256 = "host_provenance_sha256"
            case backendSHA256 = "backend_sha256"
            case backendReceiptSHA256 = "backend_receipt_sha256"
            case backendDeltaSHA256 = "backend_delta_sha256"
            case runtime
            case nativeEvidence = "native_evidence"
            case eligible
        }
    }

    public enum Error: Swift.Error, LocalizedError, Equatable, Sendable {
        case invalidPath(String)
        case missingPath(package: String, path: String)
        case unreadablePath(String, String)
        case invalidJSON(String, String)
        case invalidField(path: String, reason: String)
        case identityMismatch(field: String, expected: String, actual: String)
        case guestChanged(edge: String, path: String)
        case changedPathsMismatch(edge: String, expected: [String], actual: [String])
        case invalidDelta(edge: String, reason: String)
        case invalidLayer(edge: String, reason: String)
        case invalidComposition(String)
        case runtimeProof(String)
        case outputExists(URL)
        case outputWriteFailed(URL, String)

        public var errorDescription: String? {
            switch self {
            case .invalidPath(let path):
                return "Managed host promotion contains an unsafe relative path: \(path)."
            case .missingPath(let package, let path):
                return "Managed host promotion package \(package) is missing \(path)."
            case .unreadablePath(let path, let reason):
                return "Managed host promotion could not read \(path): \(reason)."
            case .invalidJSON(let path, let reason):
                return "Managed host promotion JSON is invalid at \(path): \(reason)."
            case .invalidField(let path, let reason):
                return "Managed host promotion field \(path) is invalid: \(reason)."
            case .identityMismatch(let field, let expected, let actual):
                return "Managed host promotion identity mismatch for \(field): expected \(expected), got \(actual)."
            case .guestChanged(let edge, let path):
                return "Managed host promotion \(edge) changed guest content at \(path)."
            case .changedPathsMismatch(let edge, let expected, let actual):
                return "Managed host promotion \(edge) changed-path set mismatch (expected \(expected), got \(actual))."
            case .invalidDelta(let edge, let reason):
                return "Managed host promotion \(edge) delta is invalid: \(reason)."
            case .invalidLayer(let edge, let reason):
                return "Managed host promotion \(edge) host layer is invalid: \(reason)."
            case .invalidComposition(let reason):
                return "Managed host promotion guest composition is invalid: \(reason)."
            case .runtimeProof(let reason):
                return "Managed host promotion runtime proof is invalid: \(reason)."
            case .outputExists(let url):
                return "Managed host promotion receipt already exists: \(url.path)."
            case .outputWriteFailed(let url, let reason):
                return "Managed host promotion receipt could not be written at \(url.path): \(reason)."
            }
        }
    }

    /// Review the complete 0016 -> 0018r1 -> 0019 -> guest-composed chain.
    ///
    /// When supplied, `angle0020Candidate` inserts the reviewed additive
    /// 0019 -> 0020 ANGLE edge before guest composition.  The optional form
    /// preserves the established 0019-only review contract while allowing a
    /// real 0020 receipt to be verified without a direct-base shortcut.
    ///
    /// `runtimeProof` is optional so callers can inspect package lineage before
    /// the long run finishes.  A review without a passed native lifecycle proof
    /// has `eligible == false` and cannot be written as a promotion receipt.
    public static func review(
        base: PackageSnapshot,
        iosurfaceCandidate: PackageSnapshot,
        angleCandidate: PackageSnapshot,
        composedCandidate: PackageSnapshot,
        runtimeProof: URL? = nil,
        angle0020Candidate: PackageSnapshot? = nil
    ) throws -> Review {
        var packageChain = [base, iosurfaceCandidate, angleCandidate]
        if let angle0020Candidate {
            packageChain.append(angle0020Candidate)
        }
        packageChain.append(composedCandidate)
        try requireSamePackageIdentity(packageChain)

        let edge0018 = try reviewHostEdge(
            name: "new0016_to_new0018r1",
            base: base,
            candidate: iosurfaceCandidate,
            deltaPath: "provenance/host/new0018r1-iosurface-candidate-delta.json",
            receiptPath: "provenance/host/new0018r1-iosurface-candidate-receipt.json",
            expectedDeltaSchema: "meomeoplayer.iosurface-transport-host-delta-provenance.v1",
            expectedLayerKey: "candidate_iosurface_layer",
            expectedLayerSchema: "meomeoplayer.managed-android-host-iosurface-candidate.v1",
            artifactPath: "emulator/lib64/libgfxstream_backend.dylib",
            expectedPaths: edge0018ChangedPaths
        )

        let edge0019 = try reviewHostEdge(
            name: "new0018r1_to_new0019",
            base: iosurfaceCandidate,
            candidate: angleCandidate,
            deltaPath: "provenance/host/new0019-angle-candidate-delta.json",
            receiptPath: "provenance/host/new0019-angle-candidate-receipt.json",
            expectedDeltaSchema: "meomeoplayer.android-engine.angle-new0019-candidate-delta.v1",
            expectedLayerKey: "derived_angle_0019_layer",
            expectedLayerSchema: "meomeoplayer.managed-android-host-angle-0019-reference.v1",
            artifactPath: "emulator/lib64/gles_angle/libGLESv2.dylib",
            expectedPaths: edge0019ChangedPaths
        )

        let finalHostCandidate: PackageSnapshot
        let edge0020: EdgeReview?
        if let angle0020Candidate {
            edge0020 = try reviewHostEdge(
                name: "new0019_to_new0020",
                base: angleCandidate,
                candidate: angle0020Candidate,
                deltaPath: "provenance/host/new0020-angle-candidate-delta.json",
                receiptPath: "provenance/host/new0020-angle-candidate-receipt.json",
                expectedDeltaSchema: "meomeoplayer.android-engine.angle-new0020-candidate-delta.v1",
                expectedLayerKey: "derived_angle_0020_layer",
                expectedLayerSchema: "meomeoplayer.managed-android-host-angle-0020-reference.v1",
                artifactPath: "emulator/lib64/gles_angle/libGLESv2.dylib",
                expectedPaths: edge0020ChangedPaths,
                expectedParentLayerKey: "derived_angle_0019_layer"
            )
            finalHostCandidate = angle0020Candidate
        } else {
            edge0020 = nil
            finalHostCandidate = angleCandidate
        }

        let composition = try reviewGuestComposition(
            hostCandidate: finalHostCandidate,
            composedCandidate: composedCandidate,
            edgeName: edge0020 == nil ? "new0019_to_guest_composed" : "new0020_to_guest_composed"
        )

        let runtime = try runtimeProof.map {
            try reviewNativeLifecycleProof(at: $0, candidate: composedCandidate)
        }

        var edges = [edge0018, edge0019]
        if let edge0020 {
            edges.append(edge0020)
        }
        edges.append(composition)

        return Review(
            baseManifestSHA256: base.manifestSHA256,
            iosurfaceCandidateManifestSHA256: iosurfaceCandidate.manifestSHA256,
            angleCandidateManifestSHA256: angleCandidate.manifestSHA256,
            angle0020CandidateManifestSHA256: angle0020Candidate?.manifestSHA256,
            composedCandidateManifestSHA256: composedCandidate.manifestSHA256,
            edgeReviews: edges,
            runtime: runtime
        )
    }

    /// Load an external acceptance receipt and bind it to one exact composed
    /// package.  This is the explicit boundary used by a later production
    /// adoption path; ordinary `ManagedAndroidSystem.load(from:)` never reads
    /// an acceptance receipt and therefore remains fail-closed for candidates.
    ///
    /// The receipt is deliberately required to live outside the package.  A
    /// candidate cannot make itself production-ready by adding a JSON marker
    /// to its own inventory.  The receipt's native lifecycle proof is read and
    /// revalidated here, so a receipt whose proof was replaced after review is
    /// rejected before the loader can expose the native IOSurface capability.
    public static func loadAcceptedReview(
        at url: URL,
        for candidate: PackageSnapshot
    ) throws -> Review {
        let receiptURL = url.standardizedFileURL
        let resolvedReceiptURL = receiptURL.resolvingSymlinksInPath().standardizedFileURL
        guard !isWithin(resolvedReceiptURL, root: candidate.root) else {
            throw Error.runtimeProof("acceptance receipt must live outside the managed package")
        }
        guard !isSymbolicLink(receiptURL), isRegularFile(receiptURL) else {
            throw Error.runtimeProof("acceptance receipt must be a regular non-symlink file")
        }

        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: receiptURL.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size <= 16 * 1024 * 1024 else {
                throw Error.runtimeProof("acceptance receipt exceeds the 16 MiB bound")
            }
            data = try Data(contentsOf: receiptURL, options: [.mappedIfSafe])
        } catch let error as Error {
            throw error
        } catch {
            throw Error.runtimeProof("acceptance receipt could not be read: \(error.localizedDescription)")
        }

        let review: Review
        do {
            review = try JSONDecoder().decode(Review.self, from: data)
        } catch {
            throw Error.runtimeProof("acceptance receipt is not a valid managed-host review: \(error.localizedDescription)")
        }
        guard review.schema == schema else {
            throw Error.runtimeProof("acceptance receipt has an unsupported schema")
        }
        guard review.eligible, let runtime = review.runtime else {
            throw Error.runtimeProof("acceptance receipt is not eligible")
        }
        guard review.composedCandidateManifestSHA256.caseInsensitiveCompare(candidate.manifestSHA256) == .orderedSame else {
            throw Error.identityMismatch(
                field: "composed_candidate_manifest_sha256",
                expected: candidate.manifestSHA256,
                actual: review.composedCandidateManifestSHA256
            )
        }
        guard runtime.manifestSHA256.caseInsensitiveCompare(candidate.manifestSHA256) == .orderedSame else {
            throw Error.identityMismatch(
                field: "runtime.manifest_sha256",
                expected: candidate.manifestSHA256,
                actual: runtime.manifestSHA256
            )
        }

        let host = try candidate.jsonObject(at: candidate.manifest.hostSourceProvenance.path)
        let hasAngle0020Layer = host["derived_angle_0020_layer"] != nil
        let expectedEdges = hasAngle0020Layer
            ? [
                "new0016_to_new0018r1",
                "new0018r1_to_new0019",
                "new0019_to_new0020",
                "new0020_to_guest_composed",
            ]
            : [
                "new0016_to_new0018r1",
                "new0018r1_to_new0019",
                "new0019_to_guest_composed",
            ]
        guard review.edgeReviews.map(\.name) == expectedEdges else {
            throw Error.runtimeProof("acceptance receipt does not contain the required ordered host/guest chain")
        }
        if hasAngle0020Layer {
            guard review.angle0020CandidateManifestSHA256 != nil else {
                throw Error.runtimeProof("0020 candidate layer is present but the acceptance receipt has no 0020 manifest binding")
            }
        } else if review.angle0020CandidateManifestSHA256 != nil {
            throw Error.runtimeProof("acceptance receipt contains a 0020 edge for a package without the 0020 layer")
        }

        var previousManifest = review.baseManifestSHA256
        for edge in review.edgeReviews {
            guard edge.baseManifestSHA256.caseInsensitiveCompare(previousManifest) == .orderedSame else {
                throw Error.runtimeProof("acceptance receipt edge order is not manifest-bound")
            }
            previousManifest = edge.candidateManifestSHA256
        }
        guard previousManifest.caseInsensitiveCompare(candidate.manifestSHA256) == .orderedSame else {
            throw Error.runtimeProof("acceptance receipt final edge is not bound to the composed candidate")
        }
        guard runtime.requestedSeconds >= 900,
              runtime.workloadSeconds >= 900,
              runtime.displayTransport == "iosurface" else {
            throw Error.runtimeProof("acceptance receipt does not describe the required native 900-second IOSurface run")
        }

        let proof = try reviewNativeLifecycleProof(
            at: URL(fileURLWithPath: runtime.proofPath),
            candidate: candidate
        )
        guard proof == runtime else {
            throw Error.runtimeProof("native lifecycle proof no longer matches the acceptance receipt")
        }
        return review
    }

    /// Review the exact CURRENT host package that is shipped in the current
    /// 0041 distribution.  The CURRENT receipt/delta are deliberately
    /// checked directly against the package inventory; the historical
    /// IOSurface layer is checked only as lineage and its old backend digest
    /// is never compared with the CURRENT backend.
    ///
    /// A package review without the independently produced native lifecycle
    /// proof is useful for inspection but is never eligible for promotion.
    /// No host marker, environment variable, or receipt boolean can make it
    /// eligible in the absence of that proof.
    public static func reviewCurrent(
        candidate: PackageSnapshot,
        runtimeProof: URL? = nil
    ) throws -> CurrentReview {
        let hostPath = candidate.manifest.hostSourceProvenance.path
        try requireRelativePath(
            hostPath,
            equals: "provenance/host/managed-host-provenance.json",
            field: "manifest.host_source_provenance.path"
        )
        let hostEntry = try requireRegularInventoryEntry(
            hostPath,
            in: candidate,
            field: "host_provenance"
        )
        let hostData = try candidate.data(at: hostPath)
        try requireDigest(
            digest(hostData),
            equals: hostEntry.sha256,
            field: "\(hostPath).sha256"
        )
        try requireDigest(
            digest(hostData),
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "manifest.host_source_provenance.sha256"
        )
        let host = try candidate.jsonObject(at: hostPath)

        try validateHistoricalIOSurfaceLineage(host, candidate: candidate)

        guard let rawCurrentLayer = host[currentGPUModelLayerKey] as? [String: Any] else {
            throw Error.invalidLayer(edge: "current", reason: "missing \(currentGPUModelLayerKey)")
        }
        try requireString(
            rawCurrentLayer,
            key: "schema",
            equals: currentGPUModelLayerSchema,
            path: "host.\(currentGPUModelLayerKey).schema"
        )
        try requireBool(
            rawCurrentLayer,
            key: "runtime_verified",
            equals: false,
            path: "host.\(currentGPUModelLayerKey).runtime_verified"
        )
        try requireBool(
            rawCurrentLayer,
            key: "production_rollout_accepted",
            equals: false,
            path: "host.\(currentGPUModelLayerKey).production_rollout_accepted"
        )

        let backendEntry = try requireRegularInventoryEntry(
            currentBackendPath,
            in: candidate,
            field: "current_backend"
        )
        let backendData = try candidate.data(at: currentBackendPath)
        guard UInt64(backendData.count) == backendEntry.size else {
            throw Error.invalidField(
                path: "current_backend.bytes",
                reason: "backend bytes do not match the package inventory"
            )
        }
        try requireDigest(
            digest(backendData),
            equals: backendEntry.sha256,
            field: "current_backend.sha256"
        )
        let backendSHA256 = backendEntry.sha256.lowercased()
        try requireDigest(
            try string(rawCurrentLayer, key: "backend_sha256", path: "host.\(currentGPUModelLayerKey).backend_sha256"),
            equals: backendSHA256,
            field: "host.\(currentGPUModelLayerKey).backend_sha256"
        )
        try requireRelativePath(
            try string(rawCurrentLayer, key: "receipt_path", path: "host.\(currentGPUModelLayerKey).receipt_path"),
            equals: currentGPUModelReceiptPath,
            field: "host.\(currentGPUModelLayerKey).receipt_path"
        )
        try requireRelativePath(
            try string(rawCurrentLayer, key: "delta_path", path: "host.\(currentGPUModelLayerKey).delta_path"),
            equals: currentGPUModelDeltaPath,
            field: "host.\(currentGPUModelLayerKey).delta_path"
        )

        let receiptEntry = try requireRegularInventoryEntry(
            currentGPUModelReceiptPath,
            in: candidate,
            field: "current_backend_receipt"
        )
        let deltaEntry = try requireRegularInventoryEntry(
            currentGPUModelDeltaPath,
            in: candidate,
            field: "current_backend_delta"
        )
        let receiptData = try candidate.data(at: currentGPUModelReceiptPath)
        let deltaData = try candidate.data(at: currentGPUModelDeltaPath)
        try requireDigest(
            digest(receiptData),
            equals: receiptEntry.sha256,
            field: "\(currentGPUModelReceiptPath).sha256"
        )
        try requireDigest(
            digest(deltaData),
            equals: deltaEntry.sha256,
            field: "\(currentGPUModelDeltaPath).sha256"
        )
        try requireDigest(
            try string(rawCurrentLayer, key: "receipt_sha256", path: "host.\(currentGPUModelLayerKey).receipt_sha256"),
            equals: receiptEntry.sha256,
            field: "host.\(currentGPUModelLayerKey).receipt_sha256"
        )
        try requireDigest(
            try string(rawCurrentLayer, key: "delta_sha256", path: "host.\(currentGPUModelLayerKey).delta_sha256"),
            equals: deltaEntry.sha256,
            field: "host.\(currentGPUModelLayerKey).delta_sha256"
        )

        let receipt = try candidate.jsonObject(at: currentGPUModelReceiptPath)
        try requireString(receipt, key: "schema", equals: currentGPUModelReceiptSchema, path: "\(currentGPUModelReceiptPath).schema")
        try requireString(receipt, key: "status", equals: "strict_link_signed_guest_unverified", path: "\(currentGPUModelReceiptPath).status")
        try requireString(receipt, key: "asg_provider", equals: "gfxstream::host::AddressSpaceGraphicsContext", path: "\(currentGPUModelReceiptPath).asg_provider")
        try requireBool(receipt, key: "rtld_now_all_exports", equals: true, path: "\(currentGPUModelReceiptPath).rtld_now_all_exports")
        try requireBool(receipt, key: "runtime_verified", equals: false, path: "\(currentGPUModelReceiptPath).runtime_verified")
        _ = try string(receipt, key: "backend", path: "\(currentGPUModelReceiptPath).backend")
        try requireDigest(
            try string(receipt, key: "backend_sha256", path: "\(currentGPUModelReceiptPath).backend_sha256"),
            equals: backendSHA256,
            field: "\(currentGPUModelReceiptPath).backend_sha256"
        )
        try requireInteger(
            receipt,
            key: "backend_bytes",
            equals: Int(backendEntry.size),
            path: "\(currentGPUModelReceiptPath).backend_bytes"
        )

        let currentRevision = try object(host, key: currentBackendRevisionKey, path: "host.\(currentBackendRevisionKey)")
        try requireString(currentRevision, key: "status", equals: "guest_unverified", path: "host.\(currentBackendRevisionKey).status")
        try requireRelativePath(
            try string(currentRevision, key: "receipt_path", path: "host.\(currentBackendRevisionKey).receipt_path"),
            equals: currentGPUModelReceiptPath,
            field: "host.\(currentBackendRevisionKey).receipt_path"
        )
        try requireDigest(
            try string(currentRevision, key: "sha256", path: "host.\(currentBackendRevisionKey).sha256"),
            equals: backendSHA256,
            field: "host.\(currentBackendRevisionKey).sha256"
        )
        try requireInteger(
            currentRevision,
            key: "bytes",
            equals: Int(backendEntry.size),
            path: "host.\(currentBackendRevisionKey).bytes"
        )
        let requiredExports = try integer(
            currentRevision,
            key: "required_backend_exports",
            path: "host.\(currentBackendRevisionKey).required_backend_exports"
        )
        guard requiredExports > 0 else {
            throw Error.invalidField(path: "host.\(currentBackendRevisionKey).required_backend_exports", reason: "must be positive")
        }
        let exports = try stringArray(receipt, key: "exports", path: "\(currentGPUModelReceiptPath).exports")
        guard exports.count == requiredExports, Set(exports).count == exports.count else {
            throw Error.invalidField(
                path: "\(currentGPUModelReceiptPath).exports",
                reason: "export set does not match current_backend_revision.required_backend_exports"
            )
        }

        let donorGL = try object(receipt, key: "donor_GL_server", path: "\(currentGPUModelReceiptPath).donor_GL_server")
        let donorGLES = try object(receipt, key: "donor_GLES_V2", path: "\(currentGPUModelReceiptPath).donor_GLES_V2")
        let donorGLPath = try string(donorGL, key: "path", path: "\(currentGPUModelReceiptPath).donor_GL_server.path")
        let donorGLESPath = try string(donorGLES, key: "path", path: "\(currentGPUModelReceiptPath).donor_GLES_V2.path")
        let donorGLSHA = try string(donorGL, key: "sha256", path: "\(currentGPUModelReceiptPath).donor_GL_server.sha256")
        let donorGLESSHA = try string(donorGLES, key: "sha256", path: "\(currentGPUModelReceiptPath).donor_GLES_V2.sha256")
        try requireDigest(donorGLSHA, equals: donorGLSHA, field: "\(currentGPUModelReceiptPath).donor_GL_server.sha256")
        try requireDigest(donorGLESSHA, equals: donorGLESSHA, field: "\(currentGPUModelReceiptPath).donor_GLES_V2.sha256")

        let delta = try candidate.jsonObject(at: currentGPUModelDeltaPath)
        try requireString(delta, key: "schema", equals: currentGPUModelDeltaSchema, path: "\(currentGPUModelDeltaPath).schema")
        try requireDigest(
            try string(delta, key: "backend_sha256", path: "\(currentGPUModelDeltaPath).backend_sha256"),
            equals: backendSHA256,
            field: "\(currentGPUModelDeltaPath).backend_sha256"
        )
        try requireBool(delta, key: "angle_unchanged", equals: true, path: "\(currentGPUModelDeltaPath).angle_unchanged")
        try requireBool(delta, key: "release_qualified", equals: false, path: "\(currentGPUModelDeltaPath).release_qualified")
        try requireBool(delta, key: "runtime_verified", equals: false, path: "\(currentGPUModelDeltaPath).runtime_verified")
        let sourceBackendSHA = try string(delta, key: "source_backend_sha256", path: "\(currentGPUModelDeltaPath).source_backend_sha256")
        try requireDigest(sourceBackendSHA, equals: sourceBackendSHA, field: "\(currentGPUModelDeltaPath).source_backend_sha256")
        let changes = try stringArray(delta, key: "changes", path: "\(currentGPUModelDeltaPath).changes")
        guard !changes.isEmpty else {
            throw Error.invalidDelta(edge: "current", reason: "changes must not be empty")
        }

        let retainedGL = try object(delta, key: "retained_GL_server", path: "\(currentGPUModelDeltaPath).retained_GL_server")
        let retainedGLES = try object(delta, key: "retained_GLES_V2", path: "\(currentGPUModelDeltaPath).retained_GLES_V2")
        try requireString(retainedGL, key: "path", equals: donorGLPath, path: "\(currentGPUModelDeltaPath).retained_GL_server.path")
        try requireString(retainedGLES, key: "path", equals: donorGLESPath, path: "\(currentGPUModelDeltaPath).retained_GLES_V2.path")
        try requireDigest(
            try string(retainedGL, key: "sha256", path: "\(currentGPUModelDeltaPath).retained_GL_server.sha256"),
            equals: donorGLSHA,
            field: "\(currentGPUModelDeltaPath).retained_GL_server.sha256"
        )
        try requireDigest(
            try string(retainedGLES, key: "sha256", path: "\(currentGPUModelDeltaPath).retained_GLES_V2.sha256"),
            equals: donorGLESSHA,
            field: "\(currentGPUModelDeltaPath).retained_GLES_V2.sha256"
        )

        // The lifecycle runner may have produced the proof in a staging copy
        // before the immutable package was installed.  The proof validator
        // therefore binds path relationships to the proof's observed package
        // root while still comparing every manifest/inventory digest against
        // this fully verified candidate.
        let runtime = try runtimeProof.map {
            try reviewNativeLifecycleProof(
                at: $0,
                candidate: candidate,
                allowIdenticalPackageRelocation: true
            )
        }
        return CurrentReview(
            candidateManifestSHA256: candidate.manifestSHA256,
            hostProvenanceSHA256: candidate.manifest.hostSourceProvenance.sha256,
            backendSHA256: backendSHA256,
            backendReceiptSHA256: receiptEntry.sha256.lowercased(),
            backendDeltaSHA256: deltaEntry.sha256.lowercased(),
            runtime: runtime
        )
    }

    /// Validate the complete GPU0042 package boundary.  The candidate delta
    /// records the exact GPU0041 package it was derived from; we load that
    /// package through the normal managed-system verifier and then reuse the
    /// host-update validator.  This keeps the 23-member/14-rebuilt/9-reused
    /// receipt contract in one place instead of maintaining a second,
    /// weaker copy here.  The base package is an input to static provenance
    /// review only; this method never mutates or installs it.
    private static func reviewGPU0042Package(
        _ candidate: PackageSnapshot,
        verification: inout GPU0042VerificationTransaction
    ) throws -> (
        backendSHA256: String,
        backendReceiptSHA256: String,
        backendDeltaSHA256: String
    ) {
        let hostPath = candidate.manifest.hostSourceProvenance.path
        try requireRelativePath(
            hostPath,
            equals: hostProvenancePath,
            field: "manifest.host_source_provenance.path"
        )
        let hostEntry = try requireRegularInventoryEntry(
            hostPath,
            in: candidate,
            field: "gpu0042.host_provenance"
        )
        let hostData = try candidate.data(at: hostPath)
        try requireDigest(digest(hostData), equals: hostEntry.sha256, field: "\(hostPath).sha256")
        try requireDigest(
            digest(hostData),
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "manifest.host_source_provenance.sha256"
        )
        let host = try candidate.jsonObject(at: hostPath)
        try validateHistoricalIOSurfaceLineage(host, candidate: candidate)

        guard candidate.manifest.releaseID.hasPrefix("gpu0042-") else {
            throw Error.invalidLayer(edge: "gpu0042", reason: "candidate release_id must use the reviewed gpu0042- prefix")
        }
        guard let layer = host[gpu0042LayerKey] as? [String: Any] else {
            throw Error.invalidLayer(edge: "gpu0042", reason: "missing \(gpu0042LayerKey)")
        }
        try requireString(
            layer,
            key: "schema",
            equals: gpu0042LayerSchema,
            path: "host.\(gpu0042LayerKey).schema"
        )
        try requireRelativePath(
            try string(layer, key: "derived_backend_path", path: "host.\(gpu0042LayerKey).derived_backend_path"),
            equals: gpu0042BackendPath,
            field: "host.\(gpu0042LayerKey).derived_backend_path"
        )
        try requireRelativePath(
            try string(layer, key: "candidate_receipt_path", path: "host.\(gpu0042LayerKey).candidate_receipt_path"),
            equals: gpu0042ReceiptPath,
            field: "host.\(gpu0042LayerKey).candidate_receipt_path"
        )
        try requireRelativePath(
            try string(layer, key: "delta_provenance_path", path: "host.\(gpu0042LayerKey).delta_provenance_path"),
            equals: gpu0042DeltaPath,
            field: "host.\(gpu0042LayerKey).delta_provenance_path"
        )

        let backendEntry = try requireRegularInventoryEntry(
            gpu0042BackendPath,
            in: candidate,
            field: "gpu0042.backend"
        )
        let receiptEntry = try requireRegularInventoryEntry(
            gpu0042ReceiptPath,
            in: candidate,
            field: "gpu0042.receipt"
        )
        let deltaEntry = try requireRegularInventoryEntry(
            gpu0042DeltaPath,
            in: candidate,
            field: "gpu0042.delta"
        )
        try requireDigest(
            try string(layer, key: "derived_backend_sha256", path: "host.\(gpu0042LayerKey).derived_backend_sha256"),
            equals: backendEntry.sha256,
            field: "host.\(gpu0042LayerKey).derived_backend_sha256"
        )
        try requireDigest(
            try string(layer, key: "candidate_receipt_sha256", path: "host.\(gpu0042LayerKey).candidate_receipt_sha256"),
            equals: receiptEntry.sha256,
            field: "host.\(gpu0042LayerKey).candidate_receipt_sha256"
        )

        let delta = try candidate.jsonObject(at: gpu0042DeltaPath)
        let baseSystem = try object(delta, key: "base_system", path: "\(gpu0042DeltaPath).base_system")
        let basePath = try string(baseSystem, key: "path", path: "\(gpu0042DeltaPath).base_system.path")
        guard basePath.hasPrefix("/") else {
            throw Error.invalidDelta(edge: "gpu0042", reason: "base_system.path must be an absolute local package path")
        }
        let baseURL = URL(fileURLWithPath: basePath).standardizedFileURL
        guard baseURL != candidate.root.standardizedFileURL,
              !isSymbolicLink(baseURL),
              FileManager.default.fileExists(atPath: baseURL.path) else {
            throw Error.invalidDelta(edge: "gpu0042", reason: "base_system.path must identify a distinct existing managed package")
        }

        // Re-run the normal package verifier on both sides.  This proves the
        // inventory bytes used by the host-update review are current, rather
        // than trusting the candidate's copied metadata alone.
        let verifiedCandidateSystem = try verification.system(root: candidate.root)
        let verifiedBaseSystem = try verification.system(root: baseURL)
        let verifiedBase = try verification.load(root: baseURL)
        try requireDigest(
            verifiedBase.manifestSHA256,
            equals: try string(baseSystem, key: "manifest_sha256", path: "\(gpu0042DeltaPath).base_system.manifest_sha256"),
            field: "\(gpu0042DeltaPath).base_system.manifest_sha256"
        )
        try requireString(
            baseSystem,
            key: "backend_path",
            equals: gpu0042BackendPath,
            path: "\(gpu0042DeltaPath).base_system.backend_path"
        )
        guard let verifiedBaseBackend = verifiedBase.manifest.files.first(where: {
            $0.path == gpu0042BackendPath && $0.kind == .regular
        }) else {
            throw Error.missingPath(package: baseURL.path, path: gpu0042BackendPath)
        }
        try requireDigest(
            try string(baseSystem, key: "backend_sha256", path: "\(gpu0042DeltaPath).base_system.backend_sha256"),
            equals: verifiedBaseBackend.sha256,
            field: "\(gpu0042DeltaPath).base_system.backend_sha256"
        )
        _ = try AndroidHostUpdateCompatibility.review(
            existing: verifiedBaseSystem.runtimeDistributionIdentity,
            base: verifiedBaseSystem,
            candidate: verifiedCandidateSystem
        )

        // The static host-update review validates every receipt and delta
        // field, including archive member counts, dependency closure,
        // post-image fence, signature/RTLD gates, and the exact five changed
        // paths.  Rebind the bytes one final time for the v3 receipt.
        try requireDigest(
            digest(try candidate.data(at: gpu0042BackendPath)),
            equals: backendEntry.sha256,
            field: "\(gpu0042BackendPath).sha256"
        )
        try requireDigest(
            digest(try candidate.data(at: gpu0042ReceiptPath)),
            equals: receiptEntry.sha256,
            field: "\(gpu0042ReceiptPath).sha256"
        )
        try requireDigest(
            digest(try candidate.data(at: gpu0042DeltaPath)),
            equals: deltaEntry.sha256,
            field: "\(gpu0042DeltaPath).sha256"
        )
        return (
            backendSHA256: backendEntry.sha256.lowercased(),
            backendReceiptSHA256: receiptEntry.sha256.lowercased(),
            backendDeltaSHA256: deltaEntry.sha256.lowercased()
        )
    }

    /// Review the GPU0043 package and its fresh host-update evidence.  This
    /// intentionally has its own candidate paths and release family; the
    /// compatibility layer validates the GPU0042 lineage as part of the
    /// candidate delta, but no GPU0042 receipt is treated as current.
    private static func reviewGPU0043Package(
        _ candidate: PackageSnapshot,
        verification: inout GPU0042VerificationTransaction
    ) throws -> (
        backendSHA256: String,
        backendReceiptSHA256: String,
        backendDeltaSHA256: String
    ) {
        let hostPath = candidate.manifest.hostSourceProvenance.path
        try requireRelativePath(
            hostPath,
            equals: hostProvenancePath,
            field: "manifest.host_source_provenance.path"
        )
        let hostEntry = try requireRegularInventoryEntry(
            hostPath,
            in: candidate,
            field: "gpu0043.host_provenance"
        )
        let hostData = try candidate.data(at: hostPath)
        try requireDigest(digest(hostData), equals: hostEntry.sha256, field: "(hostPath).sha256")
        try requireDigest(
            digest(hostData),
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "manifest.host_source_provenance.sha256"
        )
        let host = try candidate.jsonObject(at: hostPath)
        try validateHistoricalIOSurfaceLineage(host, candidate: candidate)

        guard candidate.manifest.releaseID.hasPrefix("gpu0043-") else {
            throw Error.invalidLayer(edge: "gpu0043", reason: "candidate release_id must use the reviewed gpu0043- prefix")
        }
        guard let layer = host[gpu0043LayerKey] as? [String: Any] else {
            throw Error.invalidLayer(edge: "gpu0043", reason: "missing \(gpu0043LayerKey)")
        }
        try requireString(
            layer,
            key: "schema",
            equals: gpu0043LayerSchema,
            path: "host.\(gpu0043LayerKey).schema"
        )
        try requireRelativePath(
            try string(layer, key: "derived_backend_path", path: "host.\(gpu0043LayerKey).derived_backend_path"),
            equals: gpu0043BackendPath,
            field: "host.\(gpu0043LayerKey).derived_backend_path"
        )
        try requireRelativePath(
            try string(layer, key: "candidate_receipt_path", path: "host.\(gpu0043LayerKey).candidate_receipt_path"),
            equals: gpu0043ReceiptPath,
            field: "host.\(gpu0043LayerKey).candidate_receipt_path"
        )
        try requireRelativePath(
            try string(layer, key: "delta_provenance_path", path: "host.\(gpu0043LayerKey).delta_provenance_path"),
            equals: gpu0043DeltaPath,
            field: "host.\(gpu0043LayerKey).delta_provenance_path"
        )

        let backendEntry = try requireRegularInventoryEntry(
            gpu0043BackendPath,
            in: candidate,
            field: "gpu0043.backend"
        )
        let receiptEntry = try requireRegularInventoryEntry(
            gpu0043ReceiptPath,
            in: candidate,
            field: "gpu0043.receipt"
        )
        let deltaEntry = try requireRegularInventoryEntry(
            gpu0043DeltaPath,
            in: candidate,
            field: "gpu0043.delta"
        )
        try requireDigest(
            try string(layer, key: "derived_backend_sha256", path: "host.\(gpu0043LayerKey).derived_backend_sha256"),
            equals: backendEntry.sha256,
            field: "host.\(gpu0043LayerKey).derived_backend_sha256"
        )
        try requireDigest(
            try string(layer, key: "candidate_receipt_sha256", path: "host.\(gpu0043LayerKey).candidate_receipt_sha256"),
            equals: receiptEntry.sha256,
            field: "host.\(gpu0043LayerKey).candidate_receipt_sha256"
        )

        let delta = try candidate.jsonObject(at: gpu0043DeltaPath)
        let baseSystem = try object(delta, key: "base_system", path: "\(gpu0043DeltaPath).base_system")
        let basePath = try string(baseSystem, key: "path", path: "\(gpu0043DeltaPath).base_system.path")
        guard basePath.hasPrefix("/") else {
            throw Error.invalidDelta(edge: "gpu0043", reason: "base_system.path must be an absolute local package path")
        }
        let baseURL = URL(fileURLWithPath: basePath).standardizedFileURL
        guard baseURL != candidate.root.standardizedFileURL,
              !isSymbolicLink(baseURL),
              FileManager.default.fileExists(atPath: baseURL.path) else {
            throw Error.invalidDelta(edge: "gpu0043", reason: "base_system.path must identify a distinct existing managed package")
        }

        let verifiedCandidateSystem = try verification.system(root: candidate.root)
        let verifiedBaseSystem = try verification.system(root: baseURL)
        let verifiedBase = try verification.load(root: baseURL)
        try requireDigest(
            verifiedBase.manifestSHA256,
            equals: try string(baseSystem, key: "manifest_sha256", path: "\(gpu0043DeltaPath).base_system.manifest_sha256"),
            field: "\(gpu0043DeltaPath).base_system.manifest_sha256"
        )
        try requireString(
            baseSystem,
            key: "backend_path",
            equals: gpu0043BackendPath,
            path: "\(gpu0043DeltaPath).base_system.backend_path"
        )
        guard let verifiedBaseBackend = verifiedBase.manifest.files.first(where: {
            $0.path == gpu0043BackendPath && $0.kind == .regular
        }) else {
            throw Error.missingPath(package: baseURL.path, path: gpu0043BackendPath)
        }
        try requireDigest(
            try string(baseSystem, key: "backend_sha256", path: "\(gpu0043DeltaPath).base_system.backend_sha256"),
            equals: verifiedBaseBackend.sha256,
            field: "\(gpu0043DeltaPath).base_system.backend_sha256"
        )
        _ = try AndroidHostUpdateCompatibility.review(
            existing: verifiedBaseSystem.runtimeDistributionIdentity,
            base: verifiedBaseSystem,
            candidate: verifiedCandidateSystem
        )

        try requireDigest(
            digest(try candidate.data(at: gpu0043BackendPath)),
            equals: backendEntry.sha256,
            field: "\(gpu0043BackendPath).sha256"
        )
        try requireDigest(
            digest(try candidate.data(at: gpu0043ReceiptPath)),
            equals: receiptEntry.sha256,
            field: "\(gpu0043ReceiptPath).sha256"
        )
        try requireDigest(
            digest(try candidate.data(at: gpu0043DeltaPath)),
            equals: deltaEntry.sha256,
            field: "\(gpu0043DeltaPath).sha256"
        )
        return (
            backendSHA256: backendEntry.sha256.lowercased(),
            backendReceiptSHA256: receiptEntry.sha256.lowercased(),
            backendDeltaSHA256: deltaEntry.sha256.lowercased()
        )
    }

    /// Bind the GPU0046 package to the reviewed AOSP alpha3 Android 16
    /// lineage.  `ManagedAndroidSystem.load` already validates the complete
    /// distribution audit and inventory hash; this narrow check makes the
    /// family decision explicit at the GPU0046 boundary instead of accepting
    /// an arbitrary AOSP package or an unrelated release iteration.
    private static func validateGPU0046GuestLineage(_ candidate: PackageSnapshot) throws {
        let guestPath = candidate.manifest.guestSourceProvenance.path
        let guest = try candidate.jsonObject(at: guestPath)
        try requireString(
            guest,
            key: "source_tag",
            equals: gpu0046GuestSourceTag,
            path: "manifest.guest_source_provenance.source_tag"
        )
        try requireString(
            guest,
            key: "distribution_mode",
            equals: ManagedAndroidSystem.aospOnlyDistributionMode,
            path: "manifest.guest_source_provenance.distribution_mode"
        )
        try requireString(
            guest,
            key: "google_bundle_status",
            equals: ManagedAndroidSystem.aospOnlyGoogleBundleStatus,
            path: "manifest.guest_source_provenance.google_bundle_status"
        )
        guard guest["google_bundle_sha256"] is NSNull else {
            throw Error.invalidLayer(
                edge: "gpu0046",
                reason: "candidate guest must exclude the Google bundle"
            )
        }
    }

    /// Review the GPU0046 package and its fresh host-update evidence.  This
    /// is a host-only successor of the reviewed GPU0045 candidate and has
    /// its own candidate paths and release family.  AndroidHostUpdateCompatibility
    /// revalidates the GPU0045 parent delta; no older receipt is treated as
    /// current proof.
    private static func reviewGPU0046Package(
        _ candidate: PackageSnapshot,
        verification: inout GPU0042VerificationTransaction
    ) throws -> (
        backendSHA256: String,
        backendReceiptSHA256: String,
        backendDeltaSHA256: String
    ) {
        let hostPath = candidate.manifest.hostSourceProvenance.path
        try requireRelativePath(
            hostPath,
            equals: hostProvenancePath,
            field: "manifest.host_source_provenance.path"
        )
        let hostEntry = try requireRegularInventoryEntry(
            hostPath,
            in: candidate,
            field: "gpu0046.host_provenance"
        )
        let hostData = try candidate.data(at: hostPath)
        try requireDigest(digest(hostData), equals: hostEntry.sha256, field: "(hostPath).sha256")
        try requireDigest(
            digest(hostData),
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "manifest.host_source_provenance.sha256"
        )
        let host = try candidate.jsonObject(at: hostPath)
        try validateHistoricalIOSurfaceLineage(host, candidate: candidate)

        guard candidate.manifest.releaseID.hasPrefix(gpu0046ReleasePrefix) else {
            throw Error.invalidLayer(
                edge: "gpu0046",
                reason: "candidate release_id must use the reviewed \(gpu0046ReleasePrefix) family prefix"
            )
        }
        try validateGPU0046GuestLineage(candidate)
        guard let layer = host[gpu0046LayerKey] as? [String: Any] else {
            throw Error.invalidLayer(edge: "gpu0046", reason: "missing \(gpu0046LayerKey)")
        }
        try requireString(
            layer,
            key: "schema",
            equals: gpu0046LayerSchema,
            path: "host.\(gpu0046LayerKey).schema"
        )
        try requireRelativePath(
            try string(layer, key: "derived_backend_path", path: "host.\(gpu0046LayerKey).derived_backend_path"),
            equals: gpu0046BackendPath,
            field: "host.\(gpu0046LayerKey).derived_backend_path"
        )
        try requireRelativePath(
            try string(layer, key: "candidate_receipt_path", path: "host.\(gpu0046LayerKey).candidate_receipt_path"),
            equals: gpu0046ReceiptPath,
            field: "host.\(gpu0046LayerKey).candidate_receipt_path"
        )
        try requireRelativePath(
            try string(layer, key: "delta_provenance_path", path: "host.\(gpu0046LayerKey).delta_provenance_path"),
            equals: gpu0046DeltaPath,
            field: "host.\(gpu0046LayerKey).delta_provenance_path"
        )

        let backendEntry = try requireRegularInventoryEntry(
            gpu0046BackendPath,
            in: candidate,
            field: "gpu0046.backend"
        )
        let receiptEntry = try requireRegularInventoryEntry(
            gpu0046ReceiptPath,
            in: candidate,
            field: "gpu0046.receipt"
        )
        let deltaEntry = try requireRegularInventoryEntry(
            gpu0046DeltaPath,
            in: candidate,
            field: "gpu0046.delta"
        )
        try requireDigest(
            try string(layer, key: "derived_backend_sha256", path: "host.\(gpu0046LayerKey).derived_backend_sha256"),
            equals: backendEntry.sha256,
            field: "host.\(gpu0046LayerKey).derived_backend_sha256"
        )
        try requireDigest(
            try string(layer, key: "candidate_receipt_sha256", path: "host.\(gpu0046LayerKey).candidate_receipt_sha256"),
            equals: receiptEntry.sha256,
            field: "host.\(gpu0046LayerKey).candidate_receipt_sha256"
        )

        let delta = try candidate.jsonObject(at: gpu0046DeltaPath)
        let baseSystem = try object(delta, key: "base_system", path: "\(gpu0046DeltaPath).base_system")
        let basePath = try string(baseSystem, key: "path", path: "\(gpu0046DeltaPath).base_system.path")
        guard basePath.hasPrefix("/") else {
            throw Error.invalidDelta(edge: "gpu0046", reason: "base_system.path must be an absolute local package path")
        }
        let baseURL = URL(fileURLWithPath: basePath).standardizedFileURL
        guard baseURL != candidate.root.standardizedFileURL,
              !isSymbolicLink(baseURL),
              FileManager.default.fileExists(atPath: baseURL.path) else {
            throw Error.invalidDelta(edge: "gpu0046", reason: "base_system.path must identify a distinct existing managed package")
        }

        let verifiedCandidateSystem = try verification.system(root: candidate.root)
        let verifiedBaseSystem = try verification.system(root: baseURL)
        let verifiedBase = try verification.load(root: baseURL)
        try requireDigest(
            verifiedBase.manifestSHA256,
            equals: try string(baseSystem, key: "manifest_sha256", path: "\(gpu0046DeltaPath).base_system.manifest_sha256"),
            field: "\(gpu0046DeltaPath).base_system.manifest_sha256"
        )
        try requireString(
            baseSystem,
            key: "backend_path",
            equals: gpu0046BackendPath,
            path: "\(gpu0046DeltaPath).base_system.backend_path"
        )
        guard let verifiedBaseBackend = verifiedBase.manifest.files.first(where: {
            $0.path == gpu0046BackendPath && $0.kind == .regular
        }) else {
            throw Error.missingPath(package: baseURL.path, path: gpu0046BackendPath)
        }
        try requireDigest(
            try string(baseSystem, key: "backend_sha256", path: "\(gpu0046DeltaPath).base_system.backend_sha256"),
            equals: verifiedBaseBackend.sha256,
            field: "\(gpu0046DeltaPath).base_system.backend_sha256"
        )
        _ = try AndroidHostUpdateCompatibility.review(
            existing: verifiedBaseSystem.runtimeDistributionIdentity,
            base: verifiedBaseSystem,
            candidate: verifiedCandidateSystem
        )

        try requireDigest(
            digest(try candidate.data(at: gpu0046BackendPath)),
            equals: backendEntry.sha256,
            field: "\(gpu0046BackendPath).sha256"
        )
        try requireDigest(
            digest(try candidate.data(at: gpu0046ReceiptPath)),
            equals: receiptEntry.sha256,
            field: "\(gpu0046ReceiptPath).sha256"
        )
        try requireDigest(
            digest(try candidate.data(at: gpu0046DeltaPath)),
            equals: deltaEntry.sha256,
            field: "\(gpu0046DeltaPath).sha256"
        )
        return (
            backendSHA256: backendEntry.sha256.lowercased(),
            backendReceiptSHA256: receiptEntry.sha256.lowercased(),
            backendDeltaSHA256: deltaEntry.sha256.lowercased()
        )
    }

    /// Review the GPU0042 proof bundle.  The 900-second managed lifecycle and
    /// the native IOSurface diagnostic are intentionally separate component
    /// runs: the former proves Android/root/clean-stop behavior and the latter
    /// proves native pixels, leases, and host Metal metrics.  They are joined
    /// only by explicit run IDs, external artifact hashes, and the exact
    /// immutable package/backend inputs.  No PID or frame result from one run
    /// is treated as evidence from the other.
    private static func reviewGPU0042ProofBundle(
        at url: URL,
        candidate: PackageSnapshot,
        backendSHA256: String,
        verification: inout GPU0042VerificationTransaction,
        validatePackageContents: Bool = true
    ) throws -> (runtime: RuntimeReview, nativeEvidence: GPU0042NativeEvidence) {
        let bundleURL = try validatedExternalArtifactURL(
            url.path,
            candidate: candidate,
            label: "GPU0042 proof bundle"
        )
        let bundleData = try boundedData(at: bundleURL, label: "GPU0042 proof bundle")
        let bundle = try jsonObject(bundleData, label: "GPU0042 proof bundle")
        try requireString(
            bundle,
            key: "schema",
            equals: gpu0042ProofBundleSchema,
            path: "gpu0042_proof_bundle.schema"
        )
        try requireDigest(
            try string(bundle, key: "candidate_manifest_sha256", path: "gpu0042_proof_bundle.candidate_manifest_sha256"),
            equals: candidate.manifestSHA256,
            field: "gpu0042_proof_bundle.candidate_manifest_sha256"
        )
        try requireDigest(
            try string(bundle, key: "host_provenance_sha256", path: "gpu0042_proof_bundle.host_provenance_sha256"),
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "gpu0042_proof_bundle.host_provenance_sha256"
        )
        try requireDigest(
            try string(bundle, key: "backend_sha256", path: "gpu0042_proof_bundle.backend_sha256"),
            equals: backendSHA256,
            field: "gpu0042_proof_bundle.backend_sha256"
        )

        let relationship = try object(
            bundle,
            key: "relationship",
            path: "gpu0042_proof_bundle.relationship"
        )
        try requireString(
            relationship,
            key: "identity_scope",
            equals: "separate_component_runs",
            path: "gpu0042_proof_bundle.relationship.identity_scope"
        )
        for key in ["candidate_bound", "host_provenance_bound", "backend_bound", "no_shared_process_identity_join"] {
            try requireBool(
                relationship,
                key: key,
                equals: true,
                path: "gpu0042_proof_bundle.relationship.\(key)"
            )
        }

        let lifecycleRun = try object(
            bundle,
            key: "lifecycle_run",
            path: "gpu0042_proof_bundle.lifecycle_run"
        )
        try requireString(
            lifecycleRun,
            key: "component",
            equals: "managed-android-long-lifecycle",
            path: "gpu0042_proof_bundle.lifecycle_run.component"
        )
        let lifecycleRunID = try string(
            lifecycleRun,
            key: "run_id",
            path: "gpu0042_proof_bundle.lifecycle_run.run_id"
        )
        let lifecycleDescriptor = try object(
            lifecycleRun,
            key: "proof",
            path: "gpu0042_proof_bundle.lifecycle_run.proof"
        )
        let lifecycleProofArtifact = try validatedGPU0042ProofDescriptor(
            lifecycleDescriptor,
            candidate: candidate,
            label: "GPU0042 lifecycle proof"
        )
        let lifecycleProofURL = lifecycleProofArtifact.url
        let lifecycleProofData = lifecycleProofArtifact.data
        let lifecycleProof = try jsonObject(lifecycleProofData, label: "GPU0042 lifecycle proof")
        let lifecycle: RuntimeReview
        let lifecycleObserved: PackageSnapshot?
        if validatePackageContents {
            let observed = try loadGPU0042ObservedPackage(
                from: lifecycleProof,
                candidate: candidate,
                label: "GPU0042 lifecycle proof",
                verification: &verification
            )
            lifecycle = try reviewNativeLifecycleProof(
                at: lifecycleProofURL,
                candidate: candidate,
                allowIdenticalPackageRelocation: true,
                verifyRelocatedPackage: true,
                verifiedRelocatedPackage: observed,
                preloadedData: lifecycleProofData,
                preloadedProof: lifecycleProof
            )
            lifecycleObserved = observed
        } else {
            // The DEBUG contract hook below deliberately exercises the outer
            // bundle and native display evidence with a small synthetic
            // lifecycle envelope.  The production path above always runs the
            // complete 900-second lifecycle verifier and package relocation
            // loader; this placeholder is never used by a shipped loader.
            lifecycle = RuntimeReview(
                proofPath: lifecycleProofURL.path,
                proofSHA256: digest(lifecycleProofData),
                manifestSHA256: candidate.manifestSHA256,
                requestedSeconds: 0,
                workloadSeconds: 0,
                displayTransport: "iosurface"
            )
            lifecycleObserved = nil
        }
        let lifecycleIdentity = try parseNativeLifecycleRunIdentity(
            from: lifecycleRun,
            proof: lifecycleProof,
            path: "gpu0042_proof_bundle.lifecycle_run"
        )
        guard lifecycleIdentity.runID == lifecycleRunID else {
            throw Error.runtimeProof("GPU0042 lifecycle run identity is not bound to lifecycle_run.run_id")
        }

        let displayRun = try object(
            bundle,
            key: "display_run",
            path: "gpu0042_proof_bundle.display_run"
        )
        try requireString(
            displayRun,
            key: "component",
            equals: "native-iosurface-diagnostic",
            path: "gpu0042_proof_bundle.display_run.component"
        )
        let displayRunID = try string(
            displayRun,
            key: "run_id",
            path: "gpu0042_proof_bundle.display_run.run_id"
        )
        guard displayRunID != lifecycleRunID else {
            throw Error.runtimeProof("GPU0042 lifecycle and display runs must have distinct run IDs")
        }
        try requireBool(
            displayRun,
            key: "identity_fence_verified",
            equals: true,
            path: "gpu0042_proof_bundle.display_run.identity_fence_verified"
        )
        let displayDescriptor = try object(
            displayRun,
            key: "proof",
            path: "gpu0042_proof_bundle.display_run.proof"
        )
        let displayProofArtifact = try validatedGPU0042ProofDescriptor(
            displayDescriptor,
            candidate: candidate,
            label: "GPU0042 display proof"
        )
        let displayProofURL = displayProofArtifact.url
        guard displayProofURL.standardizedFileURL.path != lifecycleProofURL.standardizedFileURL.path else {
            throw Error.runtimeProof("GPU0042 lifecycle and display proofs must be separate artifacts")
        }
        let displayProofData = displayProofArtifact.data
        let displayProof = try jsonObject(displayProofData, label: "GPU0042 display proof")
        if validatePackageContents {
            let displayObserved = try loadGPU0042ObservedPackage(
                from: displayProof,
                candidate: candidate,
                label: "GPU0042 display proof",
                verification: &verification
            )
            guard let lifecycleObserved,
                  lifecycleObserved.manifestSHA256.caseInsensitiveCompare(displayObserved.manifestSHA256) == .orderedSame,
                  lifecycleObserved.manifest == displayObserved.manifest,
                  lifecycleObserved.inventory == displayObserved.inventory else {
                throw Error.runtimeProof("GPU0042 lifecycle and display proofs observed different package contents")
            }
        }

        let nativeReview = try reviewGPU0042NativeProof(
            at: displayProofURL,
            data: displayProofData,
            proof: displayProof,
            candidate: candidate,
            backendSHA256: backendSHA256
        )
        let nativeEvidence = nativeReview.evidence
        let displayFirstIdentity = nativeReview.firstIdentity
        let displayFirst = try object(
            displayRun,
            key: "first",
            path: "gpu0042_proof_bundle.display_run.first"
        )
        try requireNativeExecutionIdentity(
            displayFirst,
            equals: displayFirstIdentity,
            runID: displayRunID,
            path: "gpu0042_proof_bundle.display_run.first"
        )
        let displayEnvelope = nativeReview.executionEnvelope
        let displaySecond = try object(
            displayRun,
            key: "second",
            path: "gpu0042_proof_bundle.display_run.second"
        )
        try requireNativeExecutionIdentity(
            displaySecond,
            equals: displayEnvelope.secondIdentity,
            runID: displayRunID,
            path: "gpu0042_proof_bundle.display_run.second"
        )
        guard displayEnvelope.firstIdentity == displayFirstIdentity else {
            throw Error.runtimeProof("GPU0042 display proof first identity is not envelope-bound")
        }

        // RuntimeReview retains the lifecycle measurements, but its proof path
        // is the bundle so the external acceptance loader revalidates both
        // component runs on every load.
        let bundleRuntime = RuntimeReview(
            proofPath: bundleURL.path,
            proofSHA256: digest(bundleData),
            manifestSHA256: lifecycle.manifestSHA256,
            requestedSeconds: lifecycle.requestedSeconds,
            workloadSeconds: lifecycle.workloadSeconds,
            displayTransport: lifecycle.displayTransport
        )
        return (runtime: bundleRuntime, nativeEvidence: nativeEvidence)
    }

    /// Review the GPU0043 proof bundle.  GPU0043 uses the same managed
    /// lifecycle verifier and native diagnostic artifact checks, but all
    /// outer schemas, run identities, and native envelope bindings are new.
    /// This keeps a GPU0042 receipt from becoming GPU0043 evidence through a
    /// field-preserving decode.
    private static func reviewGPU0043ProofBundle(
        at url: URL,
        candidate: PackageSnapshot,
        backendSHA256: String,
        verification: inout GPU0042VerificationTransaction,
        validatePackageContents: Bool = true
    ) throws -> (runtime: RuntimeReview, nativeEvidence: GPU0043NativeEvidence) {
        let bundleURL = try validatedExternalArtifactURL(
            url.path,
            candidate: candidate,
            label: "GPU0043 proof bundle"
        )
        let bundleData = try boundedData(at: bundleURL, label: "GPU0043 proof bundle")
        let bundle = try jsonObject(bundleData, label: "GPU0043 proof bundle")
        try requireString(
            bundle,
            key: "schema",
            equals: gpu0043ProofBundleSchema,
            path: "gpu0043_proof_bundle.schema"
        )
        try requireDigest(
            try string(bundle, key: "candidate_manifest_sha256", path: "gpu0043_proof_bundle.candidate_manifest_sha256"),
            equals: candidate.manifestSHA256,
            field: "gpu0043_proof_bundle.candidate_manifest_sha256"
        )
        try requireDigest(
            try string(bundle, key: "host_provenance_sha256", path: "gpu0043_proof_bundle.host_provenance_sha256"),
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "gpu0043_proof_bundle.host_provenance_sha256"
        )
        try requireDigest(
            try string(bundle, key: "backend_sha256", path: "gpu0043_proof_bundle.backend_sha256"),
            equals: backendSHA256,
            field: "gpu0043_proof_bundle.backend_sha256"
        )

        let relationship = try object(bundle, key: "relationship", path: "gpu0043_proof_bundle.relationship")
        try requireString(
            relationship,
            key: "identity_scope",
            equals: "separate_component_runs",
            path: "gpu0043_proof_bundle.relationship.identity_scope"
        )
        for key in ["candidate_bound", "host_provenance_bound", "backend_bound", "no_shared_process_identity_join"] {
            try requireBool(relationship, key: key, equals: true, path: "gpu0043_proof_bundle.relationship.\(key)")
        }

        let lifecycleRun = try object(bundle, key: "lifecycle_run", path: "gpu0043_proof_bundle.lifecycle_run")
        try requireString(
            lifecycleRun,
            key: "component",
            equals: "managed-android-long-lifecycle",
            path: "gpu0043_proof_bundle.lifecycle_run.component"
        )
        let lifecycleRunID = try string(lifecycleRun, key: "run_id", path: "gpu0043_proof_bundle.lifecycle_run.run_id")
        let lifecycleDescriptor = try object(lifecycleRun, key: "proof", path: "gpu0043_proof_bundle.lifecycle_run.proof")
        let lifecycleArtifact = try validatedGPU0042ProofDescriptor(
            lifecycleDescriptor,
            candidate: candidate,
            label: "GPU0043 lifecycle proof"
        )
        let lifecycleProof = try jsonObject(lifecycleArtifact.data, label: "GPU0043 lifecycle proof")
        let lifecycle: RuntimeReview
        let lifecycleObserved: PackageSnapshot?
        if validatePackageContents {
            let observed = try loadGPU0042ObservedPackage(
                from: lifecycleProof,
                candidate: candidate,
                label: "GPU0043 lifecycle proof",
                verification: &verification
            )
            lifecycle = try reviewNativeLifecycleProof(
                at: lifecycleArtifact.url,
                candidate: candidate,
                allowIdenticalPackageRelocation: true,
                verifyRelocatedPackage: true,
                verifiedRelocatedPackage: observed,
                preloadedData: lifecycleArtifact.data,
                preloadedProof: lifecycleProof
            )
            lifecycleObserved = observed
        } else {
            lifecycle = RuntimeReview(
                proofPath: lifecycleArtifact.url.path,
                proofSHA256: digest(lifecycleArtifact.data),
                manifestSHA256: candidate.manifestSHA256,
                requestedSeconds: 0,
                workloadSeconds: 0,
                displayTransport: "iosurface"
            )
            lifecycleObserved = nil
        }
        let lifecycleIdentity = try parseNativeLifecycleRunIdentity(
            from: lifecycleRun,
            proof: lifecycleProof,
            path: "gpu0043_proof_bundle.lifecycle_run",
            family: .gpu0043
        )
        guard lifecycleIdentity.runID == lifecycleRunID else {
            throw Error.runtimeProof("GPU0043 lifecycle run identity is not bound to lifecycle_run.run_id")
        }

        let displayRun = try object(bundle, key: "display_run", path: "gpu0043_proof_bundle.display_run")
        try requireString(
            displayRun,
            key: "component",
            equals: "native-iosurface-diagnostic-gpu0043",
            path: "gpu0043_proof_bundle.display_run.component"
        )
        let displayRunID = try string(displayRun, key: "run_id", path: "gpu0043_proof_bundle.display_run.run_id")
        guard displayRunID != lifecycleRunID else {
            throw Error.runtimeProof("GPU0043 lifecycle and display runs must have distinct run IDs")
        }
        try requireBool(displayRun, key: "identity_fence_verified", equals: true, path: "gpu0043_proof_bundle.display_run.identity_fence_verified")
        let displayDescriptor = try object(displayRun, key: "proof", path: "gpu0043_proof_bundle.display_run.proof")
        let displayArtifact = try validatedGPU0042ProofDescriptor(
            displayDescriptor,
            candidate: candidate,
            label: "GPU0043 display proof"
        )
        guard displayArtifact.url.standardizedFileURL.path != lifecycleArtifact.url.standardizedFileURL.path else {
            throw Error.runtimeProof("GPU0043 lifecycle and display proofs must be separate artifacts")
        }
        let displayProof = try jsonObject(displayArtifact.data, label: "GPU0043 display proof")
        if validatePackageContents {
            let displayObserved = try loadGPU0042ObservedPackage(
                from: displayProof,
                candidate: candidate,
                label: "GPU0043 display proof",
                verification: &verification
            )
            guard let lifecycleObserved,
                  lifecycleObserved.manifestSHA256.caseInsensitiveCompare(displayObserved.manifestSHA256) == .orderedSame,
                  lifecycleObserved.manifest == displayObserved.manifest,
                  lifecycleObserved.inventory == displayObserved.inventory else {
                throw Error.runtimeProof("GPU0043 lifecycle and display proofs observed different package contents")
            }
        }

        let nativeReview = try reviewGPU0043NativeProof(
            at: displayArtifact.url,
            data: displayArtifact.data,
            proof: displayProof,
            candidate: candidate,
            backendSHA256: backendSHA256
        )
        let displayFirst = try object(displayRun, key: "first", path: "gpu0043_proof_bundle.display_run.first")
        try requireNativeExecutionIdentity(
            displayFirst,
            equals: nativeReview.firstIdentity,
            runID: displayRunID,
            path: "gpu0043_proof_bundle.display_run.first",
            family: .gpu0043
        )
        let displaySecond = try object(displayRun, key: "second", path: "gpu0043_proof_bundle.display_run.second")
        try requireNativeExecutionIdentity(
            displaySecond,
            equals: nativeReview.executionEnvelope.secondIdentity,
            runID: displayRunID,
            path: "gpu0043_proof_bundle.display_run.second",
            family: .gpu0043
        )
        guard nativeReview.executionEnvelope.firstIdentity == nativeReview.firstIdentity else {
            throw Error.runtimeProof("GPU0043 display proof first identity is not envelope-bound")
        }

        let bundleRuntime = RuntimeReview(
            proofPath: bundleURL.path,
            proofSHA256: digest(bundleData),
            manifestSHA256: lifecycle.manifestSHA256,
            requestedSeconds: lifecycle.requestedSeconds,
            workloadSeconds: lifecycle.workloadSeconds,
            displayTransport: lifecycle.displayTransport
        )
        return (runtime: bundleRuntime, nativeEvidence: nativeReview.evidence)
    }

    private static func reviewGPU0043NativeProof(
        at url: URL,
        data: Data,
        proof: [String: Any],
        candidate: PackageSnapshot,
        backendSHA256: String
    ) throws -> (
        evidence: GPU0043NativeEvidence,
        firstIdentity: GPU0042ExecutionIdentity,
        executionEnvelope: GPU0042ExecutionEnvelope
    ) {
        let proofURL = url.standardizedFileURL
        guard data.count <= 16 * 1024 * 1024 else {
            throw Error.runtimeProof("GPU0043 native proof exceeds the 16 MiB bound")
        }
        let native = try object(proof, key: NativeProofFamily.gpu0043.nativeKey, path: NativeProofFamily.gpu0043.nativeKey)
        try requireString(
            native,
            key: "schema",
            equals: gpu0043NativeProofSchema,
            path: "gpu0043_native.schema"
        )
        let proofManifestSHA256 = try string(native, key: "proof_manifest_sha256", path: "gpu0043_native.proof_manifest_sha256")
        try requireDigest(proofManifestSHA256, equals: candidate.manifestSHA256, field: "gpu0043_native.proof_manifest_sha256")
        let proofHostProvenanceSHA256 = try string(native, key: "proof_host_provenance_sha256", path: "gpu0043_native.proof_host_provenance_sha256")
        try requireDigest(proofHostProvenanceSHA256, equals: candidate.manifest.hostSourceProvenance.sha256, field: "gpu0043_native.proof_host_provenance_sha256")
        let proofBackendSHA256 = try string(native, key: "proof_backend_sha256", path: "gpu0043_native.proof_backend_sha256")
        try requireDigest(proofBackendSHA256, equals: backendSHA256, field: "gpu0043_native.proof_backend_sha256")
        try requireBool(native, key: "host_gpu", equals: true, path: "gpu0043_native.host_gpu")
        try requireBool(native, key: "angle_metal", equals: true, path: "gpu0043_native.angle_metal")

        let nativeDiagnostic = try loadGPU0042NativeDiagnosticArtifacts(from: native, candidate: candidate)
        let iosurface = try object(native, key: "iosurface", path: "gpu0043_native.iosurface")
        let transportMetrics = try reviewNativeIOSurfaceMetrics(iosurface)
        let pixelSampleCount = transportMetrics.pixelSampleCount
        let nonzeroPixelSampleCount = transportMetrics.nonzeroPixelSampleCount
        let cpuPixelBytesCopied = transportMetrics.cpuPixelBytesCopied
        let stagingBytes = transportMetrics.stagingBytes
        let fenceFailures = transportMetrics.fenceFailures
        let fenceTimeouts = transportMetrics.fenceTimeouts
        let unsignaledSlotRecycles = transportMetrics.unsignaledSlotRecycles
        let globalFenceCountersStatus = transportMetrics.globalFenceCountersStatus
        let globalFenceCountersReason = transportMetrics.globalFenceCountersReason
        let surfaceFrames = transportMetrics.surfaceFrames
        let acknowledgementFailures = transportMetrics.acknowledgementFailures
        let firstRawFrameCount = try array(nativeDiagnostic.rawCorrectness, key: "frames", path: "gpu0043_native.raw_correctness.frames").count
        guard pixelSampleCount == firstRawFrameCount else {
            throw Error.runtimeProof("GPU0043 pixel sample count is not bound to the first raw diagnostic")
        }

        let identity = try object(native, key: "identity", path: "gpu0043_native.identity")
        try requireBool(identity, key: "identity_fence_verified", equals: true, path: "gpu0043_native.identity.identity_fence_verified")
        try requireBool(identity, key: "same_engine_process", equals: true, path: "gpu0043_native.identity.same_engine_process")
        try requireBool(identity, key: "same_player_process", equals: true, path: "gpu0043_native.identity.same_player_process")
        let displayRunID = try string(identity, key: "run_id", path: "gpu0043_native.identity.run_id")
        let firstIdentity = try parseGPU0042ExecutionIdentity(
            identity,
            path: "gpu0043_native.identity",
            family: .gpu0043,
            expectedRunID: displayRunID
        )
        try validateGPU0042NativeDiagnosticArtifacts(
            nativeDiagnostic,
            expectedServerPID: firstIdentity.enginePID,
            expectedServiceName: firstIdentity.surfaceServiceName
        )
        let executionEnvelope = try loadNativeExecutionEnvelope(
            from: native,
            proof: proof,
            proofPath: proofURL.path,
            candidate: candidate,
            firstArtifacts: nativeDiagnostic,
            family: .gpu0043,
            expectedRunID: displayRunID
        )
        guard executionEnvelope.firstIdentity == firstIdentity else {
            throw Error.runtimeProof("GPU0043 execution envelope first identity does not match gpu0043_native.identity")
        }

        let restart = try object(native, key: "restart", path: "gpu0043_native.restart")
        for key in ["restart_verified", "attempted", "clean_stop", "second_boot_fence_verified", "second_iosurface_frame_progressed", "session_epochs_distinct"] {
            try requireBool(restart, key: key, equals: true, path: "gpu0043_native.restart.\(key)")
        }
        try requireInteger(restart, key: "first_exit_status", equals: 0, path: "gpu0043_native.restart.first_exit_status")
        try requireInteger(restart, key: "second_exit_status", equals: 0, path: "gpu0043_native.restart.second_exit_status")
        let secondPixelSampleCount = try integer(restart, key: "second_pixel_sample_count", path: "gpu0043_native.restart.second_pixel_sample_count")
        let secondNonzeroPixelSampleCount = try integer(restart, key: "second_nonzero_pixel_sample_count", path: "gpu0043_native.restart.second_nonzero_pixel_sample_count")
        guard secondPixelSampleCount > 0, secondNonzeroPixelSampleCount > 0, secondNonzeroPixelSampleCount <= secondPixelSampleCount else {
            throw Error.runtimeProof("GPU0043 restart proof did not observe nonzero IOSurface pixels")
        }
        let secondRawFrameCount = try array(executionEnvelope.secondArtifacts.rawCorrectness, key: "frames", path: "gpu0043_native.execution_envelope.second.diagnostics.raw_correctness.frames").count
        guard secondPixelSampleCount == secondRawFrameCount else {
            throw Error.runtimeProof("GPU0043 restart pixel sample count is not bound to the second raw diagnostic")
        }
        let secondIdentity = executionEnvelope.secondIdentity
        try requireInteger(restart, key: "second_engine_pid", equals: secondIdentity.enginePID, path: "gpu0043_native.restart.second_engine_pid")
        try requireInteger(restart, key: "second_engine_pidversion", equals: secondIdentity.enginePIDVersion, path: "gpu0043_native.restart.second_engine_pidversion")
        try requireInteger(restart, key: "second_player_pid", equals: secondIdentity.playerPID, path: "gpu0043_native.restart.second_player_pid")
        try requireInteger(restart, key: "second_player_pidversion", equals: secondIdentity.playerPIDVersion, path: "gpu0043_native.restart.second_player_pidversion")
        try requireString(restart, key: "second_session_epoch", equals: secondIdentity.sessionEpoch, path: "gpu0043_native.restart.second_session_epoch")
        try requireString(restart, key: "second_boot_id", equals: secondIdentity.bootID, path: "gpu0043_native.restart.second_boot_id")
        try requireString(restart, key: "second_surface_service_name", equals: secondIdentity.surfaceServiceName, path: "gpu0043_native.restart.second_surface_service_name")

        return (
            evidence: GPU0043NativeEvidence(
                schema: gpu0043NativeProofSchema,
                proofManifestSHA256: proofManifestSHA256.lowercased(),
                proofHostProvenanceSHA256: proofHostProvenanceSHA256.lowercased(),
                proofBackendSHA256: proofBackendSHA256.lowercased(),
                nativeDiagnosticReceiptSHA256: nativeDiagnostic.receiptSHA256,
                nativeDiagnosticVerificationSHA256: nativeDiagnostic.verificationSHA256,
                rawCorrectnessSHA256: nativeDiagnostic.rawCorrectnessSHA256,
                hostMetalMetricsSHA256: nativeDiagnostic.metalMetricsSHA256,
                hostSurfaceMetricsSHA256: nativeDiagnostic.surfaceMetricsSHA256,
                executionEnvelopeSHA256: executionEnvelope.sha256,
                secondNativeDiagnosticReceiptSHA256: executionEnvelope.secondArtifacts.receiptSHA256,
                secondNativeDiagnosticVerificationSHA256: executionEnvelope.secondArtifacts.verificationSHA256,
                secondRawCorrectnessSHA256: executionEnvelope.secondArtifacts.rawCorrectnessSHA256,
                secondHostMetalMetricsSHA256: executionEnvelope.secondArtifacts.metalMetricsSHA256,
                secondHostSurfaceMetricsSHA256: executionEnvelope.secondArtifacts.surfaceMetricsSHA256,
                pixelSampleCount: pixelSampleCount,
                nonzeroPixelSampleCount: nonzeroPixelSampleCount,
                cpuPixelBytesCopied: cpuPixelBytesCopied,
                stagingBytes: stagingBytes,
                fenceFailures: fenceFailures,
                fenceTimeouts: fenceTimeouts,
                unsignaledSlotRecycles: unsignaledSlotRecycles,
                globalFenceCountersStatus: globalFenceCountersStatus,
                globalFenceCountersReason: globalFenceCountersReason,
                surfaceFrames: surfaceFrames,
                acknowledgementFailures: acknowledgementFailures,
                identityFenceVerified: true,
                sameEngineProcess: true,
                samePlayerProcess: true,
                restartVerified: true
            ),
            firstIdentity: firstIdentity,
            executionEnvelope: executionEnvelope
        )
    }

    /// Review the GPU0046 proof bundle.  GPU0046 uses the same managed
    /// lifecycle verifier and native diagnostic artifact checks, but all
    /// outer schemas, run identities, and native envelope bindings are new.
    /// This keeps a GPU0042 receipt from becoming GPU0046 evidence through a
    /// field-preserving decode.
    private static func reviewGPU0046ProofBundle(
        at url: URL,
        candidate: PackageSnapshot,
        backendSHA256: String,
        verification: inout GPU0042VerificationTransaction,
        validatePackageContents: Bool = true
    ) throws -> (runtime: RuntimeReview, nativeEvidence: GPU0046NativeEvidence) {
        let bundleURL = try validatedExternalArtifactURL(
            url.path,
            candidate: candidate,
            label: "GPU0046 proof bundle"
        )
        let bundleData = try boundedData(at: bundleURL, label: "GPU0046 proof bundle")
        let bundle = try jsonObject(bundleData, label: "GPU0046 proof bundle")
        try requireString(
            bundle,
            key: "schema",
            equals: gpu0046ProofBundleSchema,
            path: "gpu0046_proof_bundle.schema"
        )
        try requireDigest(
            try string(bundle, key: "candidate_manifest_sha256", path: "gpu0046_proof_bundle.candidate_manifest_sha256"),
            equals: candidate.manifestSHA256,
            field: "gpu0046_proof_bundle.candidate_manifest_sha256"
        )
        try requireDigest(
            try string(bundle, key: "host_provenance_sha256", path: "gpu0046_proof_bundle.host_provenance_sha256"),
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "gpu0046_proof_bundle.host_provenance_sha256"
        )
        try requireDigest(
            try string(bundle, key: "backend_sha256", path: "gpu0046_proof_bundle.backend_sha256"),
            equals: backendSHA256,
            field: "gpu0046_proof_bundle.backend_sha256"
        )

        let relationship = try object(bundle, key: "relationship", path: "gpu0046_proof_bundle.relationship")
        try requireString(
            relationship,
            key: "identity_scope",
            equals: "separate_component_runs",
            path: "gpu0046_proof_bundle.relationship.identity_scope"
        )
        for key in ["candidate_bound", "host_provenance_bound", "backend_bound", "no_shared_process_identity_join"] {
            try requireBool(relationship, key: key, equals: true, path: "gpu0046_proof_bundle.relationship.\(key)")
        }

        let lifecycleRun = try object(bundle, key: "lifecycle_run", path: "gpu0046_proof_bundle.lifecycle_run")
        try requireString(
            lifecycleRun,
            key: "component",
            equals: "managed-android-long-lifecycle",
            path: "gpu0046_proof_bundle.lifecycle_run.component"
        )
        let lifecycleRunID = try string(lifecycleRun, key: "run_id", path: "gpu0046_proof_bundle.lifecycle_run.run_id")
        let lifecycleDescriptor = try object(lifecycleRun, key: "proof", path: "gpu0046_proof_bundle.lifecycle_run.proof")
        let lifecycleArtifact = try validatedGPU0042ProofDescriptor(
            lifecycleDescriptor,
            candidate: candidate,
            label: "GPU0046 lifecycle proof"
        )
        let lifecycleProof = try jsonObject(lifecycleArtifact.data, label: "GPU0046 lifecycle proof")
        let lifecycle: RuntimeReview
        let lifecycleObserved: PackageSnapshot?
        if validatePackageContents {
            let observed = try loadGPU0042ObservedPackage(
                from: lifecycleProof,
                candidate: candidate,
                label: "GPU0046 lifecycle proof",
                verification: &verification
            )
            lifecycle = try reviewNativeLifecycleProof(
                at: lifecycleArtifact.url,
                candidate: candidate,
                allowIdenticalPackageRelocation: true,
                verifyRelocatedPackage: true,
                verifiedRelocatedPackage: observed,
                preloadedData: lifecycleArtifact.data,
                preloadedProof: lifecycleProof
            )
            lifecycleObserved = observed
        } else {
            lifecycle = RuntimeReview(
                proofPath: lifecycleArtifact.url.path,
                proofSHA256: digest(lifecycleArtifact.data),
                manifestSHA256: candidate.manifestSHA256,
                requestedSeconds: 0,
                workloadSeconds: 0,
                displayTransport: "iosurface"
            )
            lifecycleObserved = nil
        }
        let lifecycleIdentity = try parseNativeLifecycleRunIdentity(
            from: lifecycleRun,
            proof: lifecycleProof,
            path: "gpu0046_proof_bundle.lifecycle_run",
            family: .gpu0046
        )
        guard lifecycleIdentity.runID == lifecycleRunID else {
            throw Error.runtimeProof("GPU0046 lifecycle run identity is not bound to lifecycle_run.run_id")
        }

        let displayRun = try object(bundle, key: "display_run", path: "gpu0046_proof_bundle.display_run")
        try requireString(
            displayRun,
            key: "component",
            equals: "native-iosurface-diagnostic-gpu0046",
            path: "gpu0046_proof_bundle.display_run.component"
        )
        let displayRunID = try string(displayRun, key: "run_id", path: "gpu0046_proof_bundle.display_run.run_id")
        guard displayRunID != lifecycleRunID else {
            throw Error.runtimeProof("GPU0046 lifecycle and display runs must have distinct run IDs")
        }
        try requireBool(displayRun, key: "identity_fence_verified", equals: true, path: "gpu0046_proof_bundle.display_run.identity_fence_verified")
        let displayDescriptor = try object(displayRun, key: "proof", path: "gpu0046_proof_bundle.display_run.proof")
        let displayArtifact = try validatedGPU0042ProofDescriptor(
            displayDescriptor,
            candidate: candidate,
            label: "GPU0046 display proof"
        )
        guard displayArtifact.url.standardizedFileURL.path != lifecycleArtifact.url.standardizedFileURL.path else {
            throw Error.runtimeProof("GPU0046 lifecycle and display proofs must be separate artifacts")
        }
        let displayProof = try jsonObject(displayArtifact.data, label: "GPU0046 display proof")
        if validatePackageContents {
            let displayObserved = try loadGPU0042ObservedPackage(
                from: displayProof,
                candidate: candidate,
                label: "GPU0046 display proof",
                verification: &verification
            )
            guard let lifecycleObserved,
                  lifecycleObserved.manifestSHA256.caseInsensitiveCompare(displayObserved.manifestSHA256) == .orderedSame,
                  lifecycleObserved.manifest == displayObserved.manifest,
                  lifecycleObserved.inventory == displayObserved.inventory else {
                throw Error.runtimeProof("GPU0046 lifecycle and display proofs observed different package contents")
            }
        }

        let nativeReview = try reviewGPU0046NativeProof(
            at: displayArtifact.url,
            data: displayArtifact.data,
            proof: displayProof,
            candidate: candidate,
            backendSHA256: backendSHA256
        )
        let displayFirst = try object(displayRun, key: "first", path: "gpu0046_proof_bundle.display_run.first")
        try requireNativeExecutionIdentity(
            displayFirst,
            equals: nativeReview.firstIdentity,
            runID: displayRunID,
            path: "gpu0046_proof_bundle.display_run.first",
            family: .gpu0046
        )
        let displaySecond = try object(displayRun, key: "second", path: "gpu0046_proof_bundle.display_run.second")
        try requireNativeExecutionIdentity(
            displaySecond,
            equals: nativeReview.executionEnvelope.secondIdentity,
            runID: displayRunID,
            path: "gpu0046_proof_bundle.display_run.second",
            family: .gpu0046
        )
        guard nativeReview.executionEnvelope.firstIdentity == nativeReview.firstIdentity else {
            throw Error.runtimeProof("GPU0046 display proof first identity is not envelope-bound")
        }

        let bundleRuntime = RuntimeReview(
            proofPath: bundleURL.path,
            proofSHA256: digest(bundleData),
            manifestSHA256: lifecycle.manifestSHA256,
            requestedSeconds: lifecycle.requestedSeconds,
            workloadSeconds: lifecycle.workloadSeconds,
            displayTransport: lifecycle.displayTransport
        )
        return (runtime: bundleRuntime, nativeEvidence: nativeReview.evidence)
    }

    private static func reviewGPU0046NativeProof(
        at url: URL,
        data: Data,
        proof: [String: Any],
        candidate: PackageSnapshot,
        backendSHA256: String
    ) throws -> (
        evidence: GPU0046NativeEvidence,
        firstIdentity: GPU0042ExecutionIdentity,
        executionEnvelope: GPU0042ExecutionEnvelope
    ) {
        let proofURL = url.standardizedFileURL
        guard data.count <= 16 * 1024 * 1024 else {
            throw Error.runtimeProof("GPU0046 native proof exceeds the 16 MiB bound")
        }
        let native = try object(proof, key: NativeProofFamily.gpu0046.nativeKey, path: NativeProofFamily.gpu0046.nativeKey)
        try requireString(
            native,
            key: "schema",
            equals: gpu0046NativeProofSchema,
            path: "gpu0046_native.schema"
        )
        let proofManifestSHA256 = try string(native, key: "proof_manifest_sha256", path: "gpu0046_native.proof_manifest_sha256")
        try requireDigest(proofManifestSHA256, equals: candidate.manifestSHA256, field: "gpu0046_native.proof_manifest_sha256")
        let proofHostProvenanceSHA256 = try string(native, key: "proof_host_provenance_sha256", path: "gpu0046_native.proof_host_provenance_sha256")
        try requireDigest(proofHostProvenanceSHA256, equals: candidate.manifest.hostSourceProvenance.sha256, field: "gpu0046_native.proof_host_provenance_sha256")
        let proofBackendSHA256 = try string(native, key: "proof_backend_sha256", path: "gpu0046_native.proof_backend_sha256")
        try requireDigest(proofBackendSHA256, equals: backendSHA256, field: "gpu0046_native.proof_backend_sha256")
        try requireBool(native, key: "host_gpu", equals: true, path: "gpu0046_native.host_gpu")
        try requireBool(native, key: "angle_metal", equals: true, path: "gpu0046_native.angle_metal")

        let nativeDiagnostic = try loadGPU0042NativeDiagnosticArtifacts(from: native, candidate: candidate)
        let iosurface = try object(native, key: "iosurface", path: "gpu0046_native.iosurface")
        let transportMetrics = try reviewNativeIOSurfaceMetrics(iosurface, family: .gpu0046)
        let pixelSampleCount = transportMetrics.pixelSampleCount
        let nonzeroPixelSampleCount = transportMetrics.nonzeroPixelSampleCount
        let cpuPixelBytesCopied = transportMetrics.cpuPixelBytesCopied
        let stagingBytes = transportMetrics.stagingBytes
        let fenceFailures = transportMetrics.fenceFailures
        let fenceTimeouts = transportMetrics.fenceTimeouts
        let unsignaledSlotRecycles = transportMetrics.unsignaledSlotRecycles
        let globalFenceCountersStatus = transportMetrics.globalFenceCountersStatus
        let globalFenceCountersReason = transportMetrics.globalFenceCountersReason
        let surfaceFrames = transportMetrics.surfaceFrames
        let acknowledgementFailures = transportMetrics.acknowledgementFailures
        let firstRawFrameCount = try array(nativeDiagnostic.rawCorrectness, key: "frames", path: "gpu0046_native.raw_correctness.frames").count
        guard pixelSampleCount == firstRawFrameCount else {
            throw Error.runtimeProof("GPU0046 pixel sample count is not bound to the first raw diagnostic")
        }

        let identity = try object(native, key: "identity", path: "gpu0046_native.identity")
        try requireBool(identity, key: "identity_fence_verified", equals: true, path: "gpu0046_native.identity.identity_fence_verified")
        try requireBool(identity, key: "same_engine_process", equals: true, path: "gpu0046_native.identity.same_engine_process")
        try requireBool(identity, key: "same_player_process", equals: true, path: "gpu0046_native.identity.same_player_process")
        let displayRunID = try string(identity, key: "run_id", path: "gpu0046_native.identity.run_id")
        let firstIdentity = try parseGPU0042ExecutionIdentity(
            identity,
            path: "gpu0046_native.identity",
            family: .gpu0046,
            expectedRunID: displayRunID
        )
        try validateGPU0042NativeDiagnosticArtifacts(
            nativeDiagnostic,
            expectedServerPID: firstIdentity.enginePID,
            expectedServiceName: firstIdentity.surfaceServiceName
        )
        let executionEnvelope = try loadNativeExecutionEnvelope(
            from: native,
            proof: proof,
            proofPath: proofURL.path,
            candidate: candidate,
            firstArtifacts: nativeDiagnostic,
            family: .gpu0046,
            expectedRunID: displayRunID
        )
        guard executionEnvelope.firstIdentity == firstIdentity else {
            throw Error.runtimeProof("GPU0046 execution envelope first identity does not match gpu0046_native.identity")
        }

        let restart = try object(native, key: "restart", path: "gpu0046_native.restart")
        for key in ["restart_verified", "attempted", "clean_stop", "second_boot_fence_verified", "second_iosurface_frame_progressed", "session_epochs_distinct"] {
            try requireBool(restart, key: key, equals: true, path: "gpu0046_native.restart.\(key)")
        }
        try requireInteger(restart, key: "first_exit_status", equals: 0, path: "gpu0046_native.restart.first_exit_status")
        try requireInteger(restart, key: "second_exit_status", equals: 0, path: "gpu0046_native.restart.second_exit_status")
        let secondPixelSampleCount = try integer(restart, key: "second_pixel_sample_count", path: "gpu0046_native.restart.second_pixel_sample_count")
        let secondNonzeroPixelSampleCount = try integer(restart, key: "second_nonzero_pixel_sample_count", path: "gpu0046_native.restart.second_nonzero_pixel_sample_count")
        guard secondPixelSampleCount > 0, secondNonzeroPixelSampleCount > 0, secondNonzeroPixelSampleCount <= secondPixelSampleCount else {
            throw Error.runtimeProof("GPU0046 restart proof did not observe nonzero IOSurface pixels")
        }
        let secondRawFrameCount = try array(executionEnvelope.secondArtifacts.rawCorrectness, key: "frames", path: "gpu0046_native.execution_envelope.second.diagnostics.raw_correctness.frames").count
        guard secondPixelSampleCount == secondRawFrameCount else {
            throw Error.runtimeProof("GPU0046 restart pixel sample count is not bound to the second raw diagnostic")
        }
        let secondIdentity = executionEnvelope.secondIdentity
        try requireInteger(restart, key: "second_engine_pid", equals: secondIdentity.enginePID, path: "gpu0046_native.restart.second_engine_pid")
        try requireInteger(restart, key: "second_engine_pidversion", equals: secondIdentity.enginePIDVersion, path: "gpu0046_native.restart.second_engine_pidversion")
        try requireInteger(restart, key: "second_player_pid", equals: secondIdentity.playerPID, path: "gpu0046_native.restart.second_player_pid")
        try requireInteger(restart, key: "second_player_pidversion", equals: secondIdentity.playerPIDVersion, path: "gpu0046_native.restart.second_player_pidversion")
        try requireString(restart, key: "second_session_epoch", equals: secondIdentity.sessionEpoch, path: "gpu0046_native.restart.second_session_epoch")
        try requireString(restart, key: "second_boot_id", equals: secondIdentity.bootID, path: "gpu0046_native.restart.second_boot_id")
        try requireString(restart, key: "second_surface_service_name", equals: secondIdentity.surfaceServiceName, path: "gpu0046_native.restart.second_surface_service_name")

        return (
            evidence: GPU0046NativeEvidence(
                schema: gpu0046NativeProofSchema,
                proofManifestSHA256: proofManifestSHA256.lowercased(),
                proofHostProvenanceSHA256: proofHostProvenanceSHA256.lowercased(),
                proofBackendSHA256: proofBackendSHA256.lowercased(),
                nativeDiagnosticReceiptSHA256: nativeDiagnostic.receiptSHA256,
                nativeDiagnosticVerificationSHA256: nativeDiagnostic.verificationSHA256,
                rawCorrectnessSHA256: nativeDiagnostic.rawCorrectnessSHA256,
                hostMetalMetricsSHA256: nativeDiagnostic.metalMetricsSHA256,
                hostSurfaceMetricsSHA256: nativeDiagnostic.surfaceMetricsSHA256,
                executionEnvelopeSHA256: executionEnvelope.sha256,
                secondNativeDiagnosticReceiptSHA256: executionEnvelope.secondArtifacts.receiptSHA256,
                secondNativeDiagnosticVerificationSHA256: executionEnvelope.secondArtifacts.verificationSHA256,
                secondRawCorrectnessSHA256: executionEnvelope.secondArtifacts.rawCorrectnessSHA256,
                secondHostMetalMetricsSHA256: executionEnvelope.secondArtifacts.metalMetricsSHA256,
                secondHostSurfaceMetricsSHA256: executionEnvelope.secondArtifacts.surfaceMetricsSHA256,
                pixelSampleCount: pixelSampleCount,
                nonzeroPixelSampleCount: nonzeroPixelSampleCount,
                cpuPixelBytesCopied: cpuPixelBytesCopied,
                stagingBytes: stagingBytes,
                fenceFailures: fenceFailures,
                fenceTimeouts: fenceTimeouts,
                unsignaledSlotRecycles: unsignaledSlotRecycles,
                globalFenceCountersStatus: globalFenceCountersStatus,
                globalFenceCountersReason: globalFenceCountersReason,
                surfaceFrames: surfaceFrames,
                acknowledgementFailures: acknowledgementFailures,
                identityFenceVerified: true,
                sameEngineProcess: true,
                samePlayerProcess: true,
                restartVerified: true
            ),
            firstIdentity: firstIdentity,
            executionEnvelope: executionEnvelope
        )
    }

    /// Review the native evidence that is specific to GPU0042.  The ordinary
    /// lifecycle proof is deliberately reviewed separately: this nested
    /// record must provide direct native IOSurface observations, rather than
    /// deriving a promotion decision from a host callback or a requested
    /// render mode.  The producer contract is intentionally strict and
    /// versioned so a future proof cannot silently reinterpret these fields.
    private static func reviewGPU0042NativeProof(
        at url: URL,
        data: Data,
        proof: [String: Any],
        candidate: PackageSnapshot,
        backendSHA256: String
    ) throws -> GPU0042NativeProofReview {
        let proofURL = url.standardizedFileURL
        guard data.count <= 16 * 1024 * 1024 else {
            throw Error.runtimeProof("GPU0042 native proof exceeds the 16 MiB bound")
        }

        let native = try object(proof, key: "gpu0042_native", path: "gpu0042_native")
        let nativeSchema = try string(native, key: "schema", path: "gpu0042_native.schema")
        guard nativeSchema == "meomeoplayer.gpu0042-native-iosurface-proof.v1" ||
                nativeSchema == "meomeoplayer.gpu0042-native-iosurface-proof.v2" else {
            throw Error.runtimeProof("GPU0042 native proof has an unsupported schema")
        }
        let proofManifestSHA256 = try string(
            native,
            key: "proof_manifest_sha256",
            path: "gpu0042_native.proof_manifest_sha256"
        )
        try requireDigest(
            proofManifestSHA256,
            equals: candidate.manifestSHA256,
            field: "gpu0042_native.proof_manifest_sha256"
        )
        let proofHostProvenanceSHA256 = try string(
            native,
            key: "proof_host_provenance_sha256",
            path: "gpu0042_native.proof_host_provenance_sha256"
        )
        try requireDigest(
            proofHostProvenanceSHA256,
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "gpu0042_native.proof_host_provenance_sha256"
        )
        let proofBackendSHA256 = try string(
            native,
            key: "proof_backend_sha256",
            path: "gpu0042_native.proof_backend_sha256"
        )
        try requireDigest(
            proofBackendSHA256,
            equals: backendSHA256,
            field: "gpu0042_native.proof_backend_sha256"
        )
        try requireBool(native, key: "host_gpu", equals: true, path: "gpu0042_native.host_gpu")
        try requireBool(native, key: "angle_metal", equals: true, path: "gpu0042_native.angle_metal")
        let nativeDiagnostic = try loadGPU0042NativeDiagnosticArtifacts(
            from: native,
            candidate: candidate
        )

        let iosurface = try object(native, key: "iosurface", path: "gpu0042_native.iosurface")
        try requireString(
            iosurface,
            key: "transport",
            equals: "iosurface",
            path: "gpu0042_native.iosurface.transport"
        )
        try requireBool(iosurface, key: "native", equals: true, path: "gpu0042_native.iosurface.native")
        let pixelSampleCount = try integer(
            iosurface,
            key: "pixel_sample_count",
            path: "gpu0042_native.iosurface.pixel_sample_count"
        )
        let nonzeroPixelSampleCount = try integer(
            iosurface,
            key: "nonzero_pixel_sample_count",
            path: "gpu0042_native.iosurface.nonzero_pixel_sample_count"
        )
        guard pixelSampleCount > 0,
              nonzeroPixelSampleCount > 0,
              nonzeroPixelSampleCount <= pixelSampleCount else {
            throw Error.runtimeProof("GPU0042 native proof did not observe nonzero IOSurface pixels")
        }
        let cpuPixelBytesCopied = try integer(
            iosurface,
            key: "cpu_pixel_bytes_copied",
            path: "gpu0042_native.iosurface.cpu_pixel_bytes_copied"
        )
        let stagingBytes = try integer(
            iosurface,
            key: "staging_bytes",
            path: "gpu0042_native.iosurface.staging_bytes"
        )
        let fenceFailures: Int?
        let fenceTimeouts: Int?
        let unsignaledSlotRecycles: Int?
        let globalFenceCountersStatus: String?
        let globalFenceCountersReason: String?
        if nativeSchema == "meomeoplayer.gpu0042-native-iosurface-proof.v1" {
            fenceFailures = try integer(
                iosurface,
                key: "fence_failures",
                path: "gpu0042_native.iosurface.fence_failures"
            )
            fenceTimeouts = try integer(
                iosurface,
                key: "fence_timeouts",
                path: "gpu0042_native.iosurface.fence_timeouts"
            )
            unsignaledSlotRecycles = try integer(
                iosurface,
                key: "unsignaled_slot_recycles",
                path: "gpu0042_native.iosurface.unsignaled_slot_recycles"
            )
            globalFenceCountersStatus = nil
            globalFenceCountersReason = nil
        } else {
            guard iosurface["fence_failures"] == nil,
                  iosurface["fence_timeouts"] == nil,
                  iosurface["unsignaled_slot_recycles"] == nil else {
                throw Error.runtimeProof(
                    "GPU0042 v2 must not include unobserved global fence counters"
                )
            }
            let globalCounters = try object(
                iosurface,
                key: "global_fence_counters",
                path: "gpu0042_native.iosurface.global_fence_counters"
            )
            try requireString(
                globalCounters,
                key: "status",
                equals: "unavailable",
                path: "gpu0042_native.iosurface.global_fence_counters.status"
            )
            try requireString(
                globalCounters,
                key: "scope",
                equals: "native-diagnostic-and-current-metrics",
                path: "gpu0042_native.iosurface.global_fence_counters.scope"
            )
            let reason = try string(
                globalCounters,
                key: "reason",
                path: "gpu0042_native.iosurface.global_fence_counters.reason"
            )
            guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Error.runtimeProof(
                    "GPU0042 v2 global fence counter limitation must have a reason"
                )
            }
            globalFenceCountersStatus = "unavailable"
            globalFenceCountersReason = reason
            fenceFailures = nil
            fenceTimeouts = nil
            unsignaledSlotRecycles = nil
        }
        let surfaceFrames = try integer(
            iosurface,
            key: "surface_frames",
            path: "gpu0042_native.iosurface.surface_frames"
        )
        let acknowledgementFailures = try integer(
            iosurface,
            key: "acknowledgement_failures",
            path: "gpu0042_native.iosurface.acknowledgement_failures"
        )
        var zeroOnlyMetrics: [(String, Int)] = [
            ("cpu_pixel_bytes_copied", cpuPixelBytesCopied),
            ("staging_bytes", stagingBytes),
            ("acknowledgement_failures", acknowledgementFailures),
        ]
        if nativeSchema == "meomeoplayer.gpu0042-native-iosurface-proof.v1" {
            zeroOnlyMetrics.append(("fence_failures", fenceFailures ?? -1))
            zeroOnlyMetrics.append(("fence_timeouts", fenceTimeouts ?? -1))
            zeroOnlyMetrics.append(("unsignaled_slot_recycles", unsignaledSlotRecycles ?? -1))
        }
        for (key, value) in zeroOnlyMetrics {
            guard value == 0 else {
                throw Error.runtimeProof(
                    "GPU0042 native proof requires \(key)=0, got \(value)"
                )
            }
        }
        guard surfaceFrames > 0 else {
            throw Error.runtimeProof("GPU0042 native proof did not observe an IOSurface frame")
        }
        let firstRawFrameCount = try array(
            nativeDiagnostic.rawCorrectness,
            key: "frames",
            path: "gpu0042_native.raw_correctness.frames"
        ).count
        guard pixelSampleCount == firstRawFrameCount else {
            throw Error.runtimeProof("GPU0042 pixel sample count is not bound to the first raw diagnostic")
        }

        let identity = try object(native, key: "identity", path: "gpu0042_native.identity")
        try requireBool(
            identity,
            key: "identity_fence_verified",
            equals: true,
            path: "gpu0042_native.identity.identity_fence_verified"
        )
        try requireBool(
            identity,
            key: "same_engine_process",
            equals: true,
            path: "gpu0042_native.identity.same_engine_process"
        )
        try requireBool(
            identity,
            key: "same_player_process",
            equals: true,
            path: "gpu0042_native.identity.same_player_process"
        )
        let firstIdentity = try parseGPU0042ExecutionIdentity(
            identity,
            path: "gpu0042_native.identity"
        )
        let enginePID = firstIdentity.enginePID
        let surfaceServiceName = firstIdentity.surfaceServiceName
        try validateGPU0042NativeDiagnosticArtifacts(
            nativeDiagnostic,
            expectedServerPID: enginePID,
            expectedServiceName: surfaceServiceName
        )

        let executionEnvelope = try loadNativeExecutionEnvelope(
            from: native,
            proof: proof,
            proofPath: proofURL.path,
            candidate: candidate,
            firstArtifacts: nativeDiagnostic
        )
        guard executionEnvelope.firstIdentity == firstIdentity else {
            throw Error.runtimeProof("GPU0042 execution envelope first identity does not match gpu0042_native.identity")
        }

        let restart = try object(native, key: "restart", path: "gpu0042_native.restart")
        try requireBool(restart, key: "restart_verified", equals: true, path: "gpu0042_native.restart.restart_verified")
        try requireBool(restart, key: "attempted", equals: true, path: "gpu0042_native.restart.attempted")
        try requireBool(restart, key: "clean_stop", equals: true, path: "gpu0042_native.restart.clean_stop")
        try requireBool(
            restart,
            key: "second_boot_fence_verified",
            equals: true,
            path: "gpu0042_native.restart.second_boot_fence_verified"
        )
        try requireBool(
            restart,
            key: "second_iosurface_frame_progressed",
            equals: true,
            path: "gpu0042_native.restart.second_iosurface_frame_progressed"
        )
        try requireBool(
            restart,
            key: "session_epochs_distinct",
            equals: true,
            path: "gpu0042_native.restart.session_epochs_distinct"
        )
        try requireInteger(restart, key: "first_exit_status", equals: 0, path: "gpu0042_native.restart.first_exit_status")
        try requireInteger(restart, key: "second_exit_status", equals: 0, path: "gpu0042_native.restart.second_exit_status")
        let secondPixelSampleCount = try integer(
            restart,
            key: "second_pixel_sample_count",
            path: "gpu0042_native.restart.second_pixel_sample_count"
        )
        let secondNonzeroPixelSampleCount = try integer(
            restart,
            key: "second_nonzero_pixel_sample_count",
            path: "gpu0042_native.restart.second_nonzero_pixel_sample_count"
        )
        guard secondPixelSampleCount > 0,
              secondNonzeroPixelSampleCount > 0,
              secondNonzeroPixelSampleCount <= secondPixelSampleCount else {
            throw Error.runtimeProof("GPU0042 restart proof did not observe nonzero IOSurface pixels")
        }
        let secondRawFrameCount = try array(
            executionEnvelope.secondArtifacts.rawCorrectness,
            key: "frames",
            path: "gpu0042_native.execution_envelope.second.diagnostics.raw_correctness.frames"
        ).count
        guard secondPixelSampleCount == secondRawFrameCount else {
            throw Error.runtimeProof("GPU0042 restart pixel sample count is not bound to the second raw diagnostic")
        }
        let secondIdentity = executionEnvelope.secondIdentity
        try requireInteger(
            restart,
            key: "second_engine_pid",
            equals: secondIdentity.enginePID,
            path: "gpu0042_native.restart.second_engine_pid"
        )
        try requireInteger(
            restart,
            key: "second_engine_pidversion",
            equals: secondIdentity.enginePIDVersion,
            path: "gpu0042_native.restart.second_engine_pidversion"
        )
        try requireInteger(
            restart,
            key: "second_player_pid",
            equals: secondIdentity.playerPID,
            path: "gpu0042_native.restart.second_player_pid"
        )
        try requireInteger(
            restart,
            key: "second_player_pidversion",
            equals: secondIdentity.playerPIDVersion,
            path: "gpu0042_native.restart.second_player_pidversion"
        )
        try requireString(
            restart,
            key: "second_session_epoch",
            equals: secondIdentity.sessionEpoch,
            path: "gpu0042_native.restart.second_session_epoch"
        )
        try requireString(
            restart,
            key: "second_boot_id",
            equals: secondIdentity.bootID,
            path: "gpu0042_native.restart.second_boot_id"
        )
        try requireString(
            restart,
            key: "second_surface_service_name",
            equals: secondIdentity.surfaceServiceName,
            path: "gpu0042_native.restart.second_surface_service_name"
        )

        return GPU0042NativeProofReview(
            evidence: GPU0042NativeEvidence(
                schema: nativeSchema,
                proofManifestSHA256: proofManifestSHA256.lowercased(),
                proofHostProvenanceSHA256: proofHostProvenanceSHA256.lowercased(),
                proofBackendSHA256: proofBackendSHA256.lowercased(),
                nativeDiagnosticReceiptSHA256: nativeDiagnostic.receiptSHA256,
                nativeDiagnosticVerificationSHA256: nativeDiagnostic.verificationSHA256,
                rawCorrectnessSHA256: nativeDiagnostic.rawCorrectnessSHA256,
                hostMetalMetricsSHA256: nativeDiagnostic.metalMetricsSHA256,
                hostSurfaceMetricsSHA256: nativeDiagnostic.surfaceMetricsSHA256,
                executionEnvelopeSHA256: executionEnvelope.sha256,
                secondNativeDiagnosticReceiptSHA256: executionEnvelope.secondArtifacts.receiptSHA256,
                secondNativeDiagnosticVerificationSHA256: executionEnvelope.secondArtifacts.verificationSHA256,
                secondRawCorrectnessSHA256: executionEnvelope.secondArtifacts.rawCorrectnessSHA256,
                secondHostMetalMetricsSHA256: executionEnvelope.secondArtifacts.metalMetricsSHA256,
                secondHostSurfaceMetricsSHA256: executionEnvelope.secondArtifacts.surfaceMetricsSHA256,
                pixelSampleCount: pixelSampleCount,
                nonzeroPixelSampleCount: nonzeroPixelSampleCount,
                cpuPixelBytesCopied: cpuPixelBytesCopied,
                stagingBytes: stagingBytes,
                fenceFailures: fenceFailures,
                fenceTimeouts: fenceTimeouts,
                unsignaledSlotRecycles: unsignaledSlotRecycles,
                globalFenceCountersStatus: globalFenceCountersStatus,
                globalFenceCountersReason: globalFenceCountersReason,
                surfaceFrames: surfaceFrames,
                acknowledgementFailures: acknowledgementFailures,
                identityFenceVerified: true,
                sameEngineProcess: true,
                samePlayerProcess: true,
                restartVerified: true
            ),
            firstIdentity: firstIdentity,
            executionEnvelope: executionEnvelope
        )
    }

    /// Review the GPU0042 package without treating the historical 0041
    /// backend revision as current.  A package can be inspected without a
    /// runtime proof, but it remains ineligible until the strict native
    /// IOSurface proof is supplied.
    public static func reviewGPU0042(
        candidate: PackageSnapshot,
        runtimeProof: URL? = nil
    ) throws -> GPU0042Review {
        var verification = GPU0042VerificationTransaction()
        let verifiedCandidate = try verification.verify(candidate: candidate)
        let package = try reviewGPU0042Package(
            verifiedCandidate,
            verification: &verification
        )
        let runtime: RuntimeReview?
        let nativeEvidence: GPU0042NativeEvidence?
        if let runtimeProof {
            let bundle = try reviewGPU0042ProofBundle(
                at: runtimeProof,
                candidate: verifiedCandidate,
                backendSHA256: package.backendSHA256,
                verification: &verification
            )
            runtime = bundle.runtime
            nativeEvidence = bundle.nativeEvidence
        } else {
            runtime = nil
            nativeEvidence = nil
        }
        return GPU0042Review(
            candidateManifestSHA256: verifiedCandidate.manifestSHA256,
            hostProvenanceSHA256: verifiedCandidate.manifest.hostSourceProvenance.sha256,
            backendSHA256: package.backendSHA256,
            backendReceiptSHA256: package.backendReceiptSHA256,
            backendDeltaSHA256: package.backendDeltaSHA256,
            runtime: runtime,
            nativeEvidence: nativeEvidence
        )
    }

    /// Load a v3 GPU0042 receipt only when its schema is recognized.  An
    /// unknown schema returns nil so the caller can continue to the v2/v1
    /// loaders; a recognized but invalid receipt fails closed.
    public static func loadAcceptedGPU0042ReviewIfApplicable(
        at url: URL,
        for candidate: PackageSnapshot
    ) throws -> GPU0042Review? {
        let receiptURL = try validatedExternalReceiptURL(url, candidate: candidate)
        let data = try boundedData(at: receiptURL, label: "GPU0042 acceptance receipt")
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw Error.runtimeProof("GPU0042 acceptance receipt top-level value is not an object")
            }
            object = value
        } catch let error as Error {
            throw error
        } catch {
            throw Error.runtimeProof("GPU0042 acceptance receipt JSON is invalid: \(error.localizedDescription)")
        }
        guard let receiptSchema = object["schema"] as? String, receiptSchema == gpu0042Schema else {
            return nil
        }

        let review: GPU0042Review
        do {
            review = try JSONDecoder().decode(GPU0042Review.self, from: data)
        } catch {
            throw Error.runtimeProof("GPU0042 acceptance receipt is not a valid v3 review: \(error.localizedDescription)")
        }
        guard review.schema == gpu0042Schema else {
            throw Error.runtimeProof("GPU0042 acceptance receipt has an unsupported v3 schema")
        }
        guard review.eligible, let runtime = review.runtime, review.nativeEvidence != nil else {
            throw Error.runtimeProof("GPU0042 acceptance receipt is not eligible")
        }
        try requireDigest(
            review.candidateManifestSHA256,
            equals: candidate.manifestSHA256,
            field: "candidate_manifest_sha256"
        )
        try requireDigest(
            review.hostProvenanceSHA256,
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "host_provenance_sha256"
        )
        try requireAbsoluteExternalProofURL(runtime.proofPath, candidate: candidate)
        let fresh = try reviewGPU0042(
            candidate: candidate,
            runtimeProof: URL(fileURLWithPath: runtime.proofPath)
        )
        guard fresh == review else {
            throw Error.runtimeProof("GPU0042 acceptance receipt no longer matches the package or native proof")
        }
        return fresh
    }

    /// Write a create-only v3 receipt.  The output is never placed inside
    /// the managed package and can never replace an existing file or a
    /// dangling symlink.
    public static func writeGPU0042PromotionReceipt(_ review: GPU0042Review, to url: URL) throws {
        guard review.schema == gpu0042Schema,
              review.eligible,
              review.runtime != nil,
              review.nativeEvidence != nil else {
            throw Error.runtimeProof("a passed GPU0042 native IOSurface proof is required before promotion")
        }
        let destination = url.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw Error.outputExists(destination)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(review).write(to: destination, options: [.withoutOverwriting])
        } catch {
            throw Error.outputWriteFailed(destination, error.localizedDescription)
        }
    }

    /// Review GPU0043 independently from GPU0042/CURRENT.  Static package
    /// evidence is useful for inspection, but eligibility remains false until
    /// a fresh GPU0043 proof bundle passes both the 900-second lifecycle and
    /// the native IOSurface/restart gates.
    public static func reviewGPU0043(
        candidate: PackageSnapshot,
        runtimeProof: URL? = nil
    ) throws -> GPU0043Review {
        var verification = GPU0042VerificationTransaction()
        let verifiedCandidate = try verification.verify(candidate: candidate)
        let package = try reviewGPU0043Package(
            verifiedCandidate,
            verification: &verification
        )
        let runtime: RuntimeReview?
        let nativeEvidence: GPU0043NativeEvidence?
        if let runtimeProof {
            let bundle = try reviewGPU0043ProofBundle(
                at: runtimeProof,
                candidate: verifiedCandidate,
                backendSHA256: package.backendSHA256,
                verification: &verification
            )
            runtime = bundle.runtime
            nativeEvidence = bundle.nativeEvidence
        } else {
            runtime = nil
            nativeEvidence = nil
        }
        return GPU0043Review(
            candidateManifestSHA256: verifiedCandidate.manifestSHA256,
            hostProvenanceSHA256: verifiedCandidate.manifest.hostSourceProvenance.sha256,
            backendSHA256: package.backendSHA256,
            backendReceiptSHA256: package.backendReceiptSHA256,
            backendDeltaSHA256: package.backendDeltaSHA256,
            runtime: runtime,
            nativeEvidence: nativeEvidence
        )
    }

    /// Load a GPU0043 acceptance receipt when the sidecar explicitly names
    /// this family.  Unknown schemas return nil so older loaders can inspect
    /// their own receipts; a recognized malformed or ineligible GPU0043
    /// receipt fails closed and cannot fall through to GPU0042/CURRENT.
    public static func loadAcceptedGPU0043ReviewIfApplicable(
        at url: URL,
        for candidate: PackageSnapshot
    ) throws -> GPU0043Review? {
        let receiptURL = try validatedExternalReceiptURL(url, candidate: candidate)
        let data = try boundedData(at: receiptURL, label: "GPU0043 acceptance receipt")
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw Error.runtimeProof("GPU0043 acceptance receipt top-level value is not an object")
            }
            object = value
        } catch let error as Error {
            throw error
        } catch {
            throw Error.runtimeProof("GPU0043 acceptance receipt JSON is invalid: \(error.localizedDescription)")
        }
        guard let receiptSchema = object["schema"] as? String, receiptSchema == gpu0043Schema else {
            return nil
        }

        let review: GPU0043Review
        do {
            review = try JSONDecoder().decode(GPU0043Review.self, from: data)
        } catch {
            throw Error.runtimeProof("GPU0043 acceptance receipt is not a valid review: \(error.localizedDescription)")
        }
        guard review.schema == gpu0043Schema else {
            throw Error.runtimeProof("GPU0043 acceptance receipt has an unsupported schema")
        }
        guard review.eligible, let runtime = review.runtime, review.nativeEvidence != nil else {
            throw Error.runtimeProof("GPU0043 acceptance receipt is not eligible")
        }
        try requireDigest(review.candidateManifestSHA256, equals: candidate.manifestSHA256, field: "candidate_manifest_sha256")
        try requireDigest(review.hostProvenanceSHA256, equals: candidate.manifest.hostSourceProvenance.sha256, field: "host_provenance_sha256")
        try requireAbsoluteExternalProofURL(runtime.proofPath, candidate: candidate)
        let fresh = try reviewGPU0043(
            candidate: candidate,
            runtimeProof: URL(fileURLWithPath: runtime.proofPath)
        )
        guard fresh == review else {
            throw Error.runtimeProof("GPU0043 acceptance receipt no longer matches the package or native proof")
        }
        return fresh
    }

    /// Write a create-only GPU0043 sidecar.  No production marker, package
    /// manifest, or native transport boolean is written by this method.
    public static func writeGPU0043PromotionReceipt(_ review: GPU0043Review, to url: URL) throws {
        guard review.schema == gpu0043Schema,
              review.eligible,
              review.runtime != nil,
              review.nativeEvidence != nil else {
            throw Error.runtimeProof("a passed GPU0043 native IOSurface proof is required before promotion")
        }
        let destination = url.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw Error.outputExists(destination)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(review).write(to: destination, options: [.withoutOverwriting])
        } catch {
            throw Error.outputWriteFailed(destination, error.localizedDescription)
        }
    }

    /// Review GPU0046 independently from GPU0042/CURRENT.  Static package
    /// evidence is useful for inspection, but eligibility remains false until
    /// a fresh GPU0046 proof bundle passes both the 900-second lifecycle and
    /// the native IOSurface/restart gates.
    public static func reviewGPU0046(
        candidate: PackageSnapshot,
        runtimeProof: URL? = nil
    ) throws -> GPU0046Review {
        var verification = GPU0042VerificationTransaction()
        let verifiedCandidate = try verification.verify(candidate: candidate)
        let package = try reviewGPU0046Package(
            verifiedCandidate,
            verification: &verification
        )
        let runtime: RuntimeReview?
        let nativeEvidence: GPU0046NativeEvidence?
        if let runtimeProof {
            let bundle = try reviewGPU0046ProofBundle(
                at: runtimeProof,
                candidate: verifiedCandidate,
                backendSHA256: package.backendSHA256,
                verification: &verification
            )
            runtime = bundle.runtime
            nativeEvidence = bundle.nativeEvidence
        } else {
            runtime = nil
            nativeEvidence = nil
        }
        return GPU0046Review(
            candidateManifestSHA256: verifiedCandidate.manifestSHA256,
            hostProvenanceSHA256: verifiedCandidate.manifest.hostSourceProvenance.sha256,
            backendSHA256: package.backendSHA256,
            backendReceiptSHA256: package.backendReceiptSHA256,
            backendDeltaSHA256: package.backendDeltaSHA256,
            runtime: runtime,
            nativeEvidence: nativeEvidence
        )
    }

    /// Load a GPU0046 acceptance receipt when the sidecar explicitly names
    /// this family.  Unknown schemas return nil so older loaders can inspect
    /// their own receipts; a recognized malformed or ineligible GPU0046
    /// receipt fails closed and cannot fall through to GPU0042/CURRENT.
    public static func loadAcceptedGPU0046ReviewIfApplicable(
        at url: URL,
        for candidate: PackageSnapshot
    ) throws -> GPU0046Review? {
        let receiptURL = try validatedExternalReceiptURL(url, candidate: candidate)
        let data = try boundedData(at: receiptURL, label: "GPU0046 acceptance receipt")
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw Error.runtimeProof("GPU0046 acceptance receipt top-level value is not an object")
            }
            object = value
        } catch let error as Error {
            throw error
        } catch {
            throw Error.runtimeProof("GPU0046 acceptance receipt JSON is invalid: \(error.localizedDescription)")
        }
        guard let receiptSchema = object["schema"] as? String, receiptSchema == gpu0046Schema else {
            return nil
        }

        let review: GPU0046Review
        do {
            review = try JSONDecoder().decode(GPU0046Review.self, from: data)
        } catch {
            throw Error.runtimeProof("GPU0046 acceptance receipt is not a valid review: \(error.localizedDescription)")
        }
        guard review.schema == gpu0046Schema else {
            throw Error.runtimeProof("GPU0046 acceptance receipt has an unsupported schema")
        }
        guard review.eligible, let runtime = review.runtime, review.nativeEvidence != nil else {
            throw Error.runtimeProof("GPU0046 acceptance receipt is not eligible")
        }
        try requireDigest(review.candidateManifestSHA256, equals: candidate.manifestSHA256, field: "candidate_manifest_sha256")
        try requireDigest(review.hostProvenanceSHA256, equals: candidate.manifest.hostSourceProvenance.sha256, field: "host_provenance_sha256")
        try requireAbsoluteExternalProofURL(runtime.proofPath, candidate: candidate)
        let fresh = try reviewGPU0046(
            candidate: candidate,
            runtimeProof: URL(fileURLWithPath: runtime.proofPath)
        )
        guard fresh == review else {
            throw Error.runtimeProof("GPU0046 acceptance receipt no longer matches the package or native proof")
        }
        return fresh
    }

    /// Write a create-only GPU0046 sidecar.  No production marker, package
    /// manifest, or native transport boolean is written by this method.
    public static func writeGPU0046PromotionReceipt(_ review: GPU0046Review, to url: URL) throws {
        guard review.schema == gpu0046Schema,
              review.eligible,
              review.runtime != nil,
              review.nativeEvidence != nil else {
            throw Error.runtimeProof("a passed GPU0046 native IOSurface proof is required before promotion")
        }
        let destination = url.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw Error.outputExists(destination)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(review).write(to: destination, options: [.withoutOverwriting])
        } catch {
            throw Error.outputWriteFailed(destination, error.localizedDescription)
        }
    }

    /// Load a v2 CURRENT receipt when the external file is one.  A receipt
    /// for the historical v1 schema returns nil so the caller can preserve
    /// the legacy loader path.  A recognized v2 receipt is fail-closed: the
    /// package and proof are re-reviewed and the complete receipt must match
    /// the fresh result.
    public static func loadAcceptedCurrentReviewIfApplicable(
        at url: URL,
        for candidate: PackageSnapshot
    ) throws -> CurrentReview? {
        let receiptURL = try validatedExternalReceiptURL(url, candidate: candidate)
        let data = try boundedData(at: receiptURL, label: "current acceptance receipt")
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw Error.runtimeProof("current acceptance receipt top-level value is not an object")
            }
            object = value
        } catch let error as Error {
            throw error
        } catch {
            throw Error.runtimeProof("current acceptance receipt JSON is invalid: \(error.localizedDescription)")
        }
        guard let receiptSchema = object["schema"] as? String, receiptSchema == currentSchema else {
            return nil
        }

        let review: CurrentReview
        do {
            review = try JSONDecoder().decode(CurrentReview.self, from: data)
        } catch {
            throw Error.runtimeProof("current acceptance receipt is not a valid v2 review: \(error.localizedDescription)")
        }
        guard review.schema == currentSchema else {
            throw Error.runtimeProof("current acceptance receipt has an unsupported v2 schema")
        }
        guard review.eligible, let runtime = review.runtime else {
            throw Error.runtimeProof("current acceptance receipt is not eligible")
        }
        try requireDigest(
            review.candidateManifestSHA256,
            equals: candidate.manifestSHA256,
            field: "candidate_manifest_sha256"
        )
        try requireDigest(
            review.hostProvenanceSHA256,
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "host_provenance_sha256"
        )
        try requireAbsoluteExternalProofURL(runtime.proofPath, candidate: candidate)
        let fresh = try reviewCurrent(
            candidate: candidate,
            runtimeProof: URL(fileURLWithPath: runtime.proofPath)
        )
        guard fresh == review else {
            throw Error.runtimeProof("current acceptance receipt no longer matches the package or lifecycle proof")
        }
        return fresh
    }

    /// Write a create-only external receipt for the CURRENT package review.
    public static func writeCurrentPromotionReceipt(_ review: CurrentReview, to url: URL) throws {
        guard review.schema == currentSchema, review.eligible, review.runtime != nil else {
            throw Error.runtimeProof("a passed native lifecycle proof is required before current promotion")
        }
        let destination = url.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw Error.outputExists(destination)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            // `.withoutOverwriting` is deliberately used without `.atomic`:
            // Foundation maps it to O_EXCL, so even a dangling symlink or a
            // concurrent creator cannot be silently replaced by this receipt.
            try encoder.encode(review).write(to: destination, options: [.withoutOverwriting])
        } catch {
            throw Error.outputWriteFailed(destination, error.localizedDescription)
        }
    }

    /// Write a create-only proof outside the managed package.  This helper
    /// never sets an existing production marker or rewrites `system.json`.
    public static func writePromotionReceipt(_ review: Review, to url: URL) throws {
        guard review.eligible, review.runtime != nil else {
            throw Error.runtimeProof("a passed native lifecycle proof is required before promotion")
        }
        let destination = url.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw Error.outputExists(destination)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(review)
            try data.write(to: destination, options: [.atomic])
        } catch {
            throw Error.outputWriteFailed(destination, error.localizedDescription)
        }
    }

    private static func reviewHostEdge(
        name: String,
        base: PackageSnapshot,
        candidate: PackageSnapshot,
        deltaPath: String,
        receiptPath: String,
        expectedDeltaSchema: String,
        expectedLayerKey: String,
        expectedLayerSchema: String,
        artifactPath: String,
        expectedPaths: Set<String>,
        expectedParentLayerKey: String? = nil
    ) throws -> EdgeReview {
        guard base.manifest.guestSourceProvenance == candidate.manifest.guestSourceProvenance else {
            throw Error.guestChanged(edge: name, path: candidate.manifest.guestSourceProvenance.path)
        }

        let actualPaths = changedPaths(from: base, to: candidate)
        guard actualPaths == expectedPaths else {
            throw Error.changedPathsMismatch(edge: name, expected: expectedPaths.sorted(), actual: actualPaths.sorted())
        }

        let delta = try candidate.jsonObject(at: deltaPath)
        try requireString(delta, key: "schema", equals: expectedDeltaSchema, path: "\(deltaPath).schema")
        try requireString(delta, key: "base_release_id", equals: base.manifest.releaseID, path: "\(deltaPath).base_release_id")
        let baseManifest = try firstString(
            delta,
            paths: [["base_manifest_sha256"], ["base_system", "manifest_sha256"]],
            field: "\(deltaPath).base_manifest_sha256"
        )
        try requireDigest(baseManifest, equals: base.manifestSHA256, field: "\(deltaPath).base_manifest_sha256")
        let baseHost = try firstString(
            delta,
            paths: [["base_host_provenance_sha256"], ["base_system", "host_provenance_sha256"]],
            field: "\(deltaPath).base_host_provenance_sha256"
        )
        try requireDigest(baseHost, equals: base.manifest.hostSourceProvenance.sha256, field: "\(deltaPath).base_host_provenance_sha256")

        let declaredPaths = try stringArray(delta, key: "changed_paths", path: "\(deltaPath).changed_paths")
        guard Set(declaredPaths) == expectedPaths, declaredPaths.count == Set(declaredPaths).count else {
            throw Error.changedPathsMismatch(edge: name, expected: expectedPaths.sorted(), actual: declaredPaths.sorted())
        }

        let policy = try optionalObject(delta, key: "policy", path: "\(deltaPath).policy")
        try requireOptionalBool(policy, key: "base_guest_preserved", equals: true, path: "\(deltaPath).policy.base_guest_preserved")
        try requireOptionalBool(policy, key: "guest_files_changed", equals: false, path: "\(deltaPath).policy.guest_files_changed")
        try requireOptionalBool(policy, key: "host_gpu_required", equals: true, path: "\(deltaPath).policy.host_gpu_required")
        try requireOptionalBool(policy, key: "software_rendering_fallback", equals: false, path: "\(deltaPath).policy.software_rendering_fallback")
        try requireOptionalBool(policy, key: "software_rendering_fallback_added", equals: false, path: "\(deltaPath).policy.software_rendering_fallback_added")
        try requireOptionalBool(policy, key: "production_rollout_accepted", equals: false, path: "\(deltaPath).policy.production_rollout_accepted")
        try requireOptionalBool(policy, key: "installation_performed", equals: false, path: "\(deltaPath).policy.installation_performed")
        try requireOptionalBool(policy, key: "runtime_launch", equals: false, path: "\(deltaPath).policy.runtime_launch")
        try requireOptionalBool(policy, key: "runtime_launched", equals: false, path: "\(deltaPath).policy.runtime_launched")
        try requireOptionalBool(policy, key: "canonical_system_mutated", equals: false, path: "\(deltaPath).policy.canonical_system_mutated")
        try requireOptionalBool(policy, key: "user_data_changed", equals: false, path: "\(deltaPath).policy.user_data_changed")

        let artifact = try artifactObject(delta)
        let actualBaseArtifact = try base.entry(for: artifactPath).sha256
        let actualCandidateArtifact = try candidate.entry(for: artifactPath).sha256
        // The 0018 candidate delta records the base backend under
        // `base_system.backend_sha256` because `candidate_backend` is a
        // standalone artifact object.  Later deltas use the flatter
        // `artifact.base_sha256` spelling.  Accept both representations while
        // still requiring the digest to bind to the previous package.
        let artifactBase = try firstString(
            delta,
            paths: [["artifact", "base_sha256"], ["artifact", "before_sha256"], ["base_system", "backend_sha256"]],
            field: "\(deltaPath).artifact.base_sha256"
        )
        let artifactDerived = try firstString(artifact, paths: [["derived_sha256"], ["sha256"]], field: "\(deltaPath).artifact.derived_sha256")
        try requireDigest(artifactBase, equals: actualBaseArtifact, field: "\(deltaPath).artifact.base_sha256")
        try requireDigest(artifactDerived, equals: actualCandidateArtifact, field: "\(deltaPath).artifact.derived_sha256")
        if let path = artifact["path"] as? String, path != artifactPath {
            throw Error.invalidDelta(edge: name, reason: "artifact.path does not match the allowlisted artifact")
        }

        let receiptEntry = try candidate.entry(for: receiptPath)
        if let candidateReceipt = delta["candidate_receipt"] as? [String: Any],
           let declaredPath = candidateReceipt["path"] as? String,
           declaredPath != receiptPath {
            throw Error.invalidDelta(edge: name, reason: "candidate_receipt.path does not match the reviewed receipt")
        }
        let receiptSHA: String
        if let candidateReceipt = delta["candidate_receipt"] as? [String: Any] {
            receiptSHA = try firstString(
                candidateReceipt,
                paths: [["sha256"]],
                field: "\(deltaPath).candidate_receipt.sha256"
            )
        } else if artifact["receipt_sha256"] != nil {
            receiptSHA = try firstString(
                artifact,
                paths: [["receipt_sha256"]],
                field: "\(deltaPath).artifact.receipt_sha256"
            )
        } else {
            // Every reviewed edge must bind the on-disk receipt.  A missing
            // digest would let a candidate replace the receipt after the
            // delta was reviewed, so it is a hard rejection rather than an
            // optional compatibility field.
            throw Error.invalidDelta(edge: name, reason: "missing candidate receipt digest")
        }
        try requireDigest(receiptSHA, equals: receiptEntry.sha256, field: "\(deltaPath).candidate_receipt_sha256")
        let receiptData = try candidate.data(at: receiptPath)
        try requireDigest(digest(receiptData), equals: receiptEntry.sha256, field: "\(receiptPath).sha256")

        let host = try candidate.jsonObject(at: candidate.manifest.hostSourceProvenance.path)
        guard let layer = host[expectedLayerKey] as? [String: Any] else {
            throw Error.invalidLayer(edge: name, reason: "missing \(expectedLayerKey)")
        }
        try requireString(layer, key: "schema", equals: expectedLayerSchema, path: "host.\(expectedLayerKey).schema")
        try requireOptionalString(layer, key: "base_release_id", equals: base.manifest.releaseID, path: "host.\(expectedLayerKey).base_release_id")
        try requireOptionalDigest(layer, key: "base_manifest_sha256", equals: base.manifestSHA256, path: "host.\(expectedLayerKey).base_manifest_sha256")
        try requireOptionalDigest(layer, key: "base_host_provenance_sha256", equals: base.manifest.hostSourceProvenance.sha256, path: "host.\(expectedLayerKey).base_host_provenance_sha256")
        try requireOptionalBool(layer, key: "host_gpu_required", equals: true, path: "host.\(expectedLayerKey).host_gpu_required")
        try requireOptionalBool(layer, key: "software_rendering_fallback", equals: false, path: "host.\(expectedLayerKey).software_rendering_fallback")
        try requireOptionalBool(layer, key: "production_rollout_accepted", equals: false, path: "host.\(expectedLayerKey).production_rollout_accepted")
        try requireOptionalBool(layer, key: "guest_preserved", equals: true, path: "host.\(expectedLayerKey).guest_preserved")
        try requireOptionalBool(layer, key: "base_guest_preserved", equals: true, path: "host.\(expectedLayerKey).base_guest_preserved")

        let layerArtifactPath = (layer["artifact_path"] as? String) ?? (layer["candidate_backend_path"] as? String)
        if let layerArtifactPath, layerArtifactPath != artifactPath {
            throw Error.invalidLayer(edge: name, reason: "artifact path is not the reviewed path")
        }
        let layerDerived = (layer["derived_artifact_sha256"] as? String) ?? (layer["candidate_backend_sha256"] as? String)
        if let layerDerived {
            try requireDigest(layerDerived, equals: actualCandidateArtifact, field: "host.\(expectedLayerKey).derived_artifact_sha256")
        }

        if let expectedParentLayerKey {
            guard let parentLayer = host[expectedParentLayerKey] as? [String: Any] else {
                throw Error.invalidLayer(edge: name, reason: "missing parent \(expectedParentLayerKey)")
            }
            try requireOptionalBool(
                parentLayer,
                key: "production_rollout_accepted",
                equals: false,
                path: "host.\(expectedParentLayerKey).production_rollout_accepted"
            )
            if let parentArtifact = parentLayer["derived_artifact_sha256"] as? String {
                try requireDigest(
                    parentArtifact,
                    equals: actualBaseArtifact,
                    field: "host.\(expectedParentLayerKey).derived_artifact_sha256"
                )
            } else {
                throw Error.invalidLayer(edge: name, reason: "parent layer has no derived artifact digest")
            }
            if let parent = delta["parent_angle_layer"] as? [String: Any] {
                try requireString(parent, key: "name", equals: expectedParentLayerKey, path: "\(deltaPath).parent_angle_layer.name")
                try requireDigest(
                    try string(parent, key: "artifact_sha256", path: "\(deltaPath).parent_angle_layer.artifact_sha256"),
                    equals: actualBaseArtifact,
                    field: "\(deltaPath).parent_angle_layer.artifact_sha256"
                )
            } else {
                throw Error.invalidDelta(edge: name, reason: "missing parent_angle_layer binding")
            }
        }

        return EdgeReview(
            name: name,
            baseManifestSHA256: base.manifestSHA256,
            candidateManifestSHA256: candidate.manifestSHA256,
            changedPaths: actualPaths
        )
    }

    private static func reviewGuestComposition(
        hostCandidate: PackageSnapshot,
        composedCandidate: PackageSnapshot,
        edgeName: String
    ) throws -> EdgeReview {
        let actualPaths = changedPaths(from: hostCandidate, to: composedCandidate)
        let allowed = actualPaths.filter {
            $0 == ManagedAndroidSystem.manifestFilename
                || $0.hasPrefix(imagePrefix)
                || $0.hasPrefix(guestProvenancePrefix)
        }
        guard allowed.count == actualPaths.count else {
            let unexpected = actualPaths.subtracting(Set(allowed)).sorted()
            throw Error.invalidComposition("host bytes changed outside guest prefixes: \(unexpected)")
        }
        guard !actualPaths.isEmpty else {
            throw Error.invalidComposition("composition did not change any guest or manifest path")
        }

        let composition = try composedCandidate.jsonObject(at: compositionPath)
        try requireString(composition, key: "schema", equals: compositionSchema, path: "\(compositionPath).schema")
        try requireOptionalBool(composition, key: "sources_before_after_unchanged", equals: true, path: "\(compositionPath).sources_before_after_unchanged")

        let policy = try object(composition, key: "policy", path: "\(compositionPath).policy")
        try requireBool(policy, key: "fresh_guest_composition", equals: true, path: "\(compositionPath).policy.fresh_guest_composition")
        try requireBool(policy, key: "canonical_system_mutated", equals: false, path: "\(compositionPath).policy.canonical_system_mutated")
        try requireBool(policy, key: "installation_performed", equals: false, path: "\(compositionPath).policy.installation_performed")
        try requireBool(policy, key: "production_rollout_accepted", equals: false, path: "\(compositionPath).policy.production_rollout_accepted")
        try requireBool(policy, key: "runtime_launched", equals: false, path: "\(compositionPath).policy.runtime_launched")
        try requireBool(policy, key: "software_rendering_fallback_added", equals: false, path: "\(compositionPath).policy.software_rendering_fallback_added")

        let hostPreservation = try object(composition, key: "host_preservation", path: "\(compositionPath).host_preservation")
        try requireBool(hostPreservation, key: "unchanged", equals: true, path: "\(compositionPath).host_preservation.unchanged")
        try requireString(hostPreservation, key: "host_provenance_path", equals: composedCandidate.manifest.hostSourceProvenance.path, path: "\(compositionPath).host_preservation.host_provenance_path")
        try requireDigest(
            try string(hostPreservation, key: "host_provenance_sha256", path: "\(compositionPath).host_preservation.host_provenance_sha256"),
            equals: composedCandidate.manifest.hostSourceProvenance.sha256,
            field: "\(compositionPath).host_preservation.host_provenance_sha256"
        )
        try requireOptionalBool(hostPreservation, key: "derived_iosurface_transport_layer_production_rollout_accepted", equals: false, path: "\(compositionPath).host_preservation.derived_iosurface_transport_layer_production_rollout_accepted")

        let prefixes = try stringArray(
            object(composition, key: "replacement", path: "\(compositionPath).replacement"),
            key: "prefixes",
            path: "\(compositionPath).replacement.prefixes"
        )
        guard prefixes.contains(imagePrefix), prefixes.contains(guestProvenancePrefix) else {
            throw Error.invalidComposition("guest replacement prefixes do not cover system-images/ and provenance/guest/")
        }
        let declaredPaths = try stringArray(composition, key: "changed_paths", path: "\(compositionPath).changed_paths")
        guard Set(declaredPaths) == actualPaths, declaredPaths.count == Set(declaredPaths).count else {
            throw Error.changedPathsMismatch(edge: edgeName, expected: actualPaths.sorted(), actual: declaredPaths.sorted())
        }

        let inputManifests = try object(composition, key: "input_manifests", path: "\(compositionPath).input_manifests")
        let hostInput = try object(inputManifests, key: "host_system", path: "\(compositionPath).input_manifests.host_system")
        try requireDigest(
            try string(hostInput, key: "sha256", path: "\(compositionPath).input_manifests.host_system.sha256"),
            equals: hostCandidate.manifestSHA256,
            field: "\(compositionPath).input_manifests.host_system.sha256"
        )
        try requireString(hostInput, key: "release_id", equals: hostCandidate.manifest.releaseID, path: "\(compositionPath).input_manifests.host_system.release_id")

        let recomputed = try object(composition, key: "recomputed_inventory", path: "\(compositionPath).recomputed_inventory")
        try requireBool(recomputed, key: "bound_by_output_system_json", equals: true, path: "\(compositionPath).recomputed_inventory.bound_by_output_system_json")
        if let count = recomputed["entry_count"] as? NSNumber, count.intValue != composedCandidate.inventory.count {
            throw Error.invalidComposition("recomputed inventory entry count does not match system.json")
        }

        let hostNonGuest = hostCandidate.inventory.filter { !isGuestPath($0.key) }
        let composedNonGuest = composedCandidate.inventory.filter { !isGuestPath($0.key) }
        guard hostNonGuest == composedNonGuest else {
            throw Error.invalidComposition("non-guest inventory differs after composition")
        }

        return EdgeReview(
            name: edgeName,
            baseManifestSHA256: hostCandidate.manifestSHA256,
            candidateManifestSHA256: composedCandidate.manifestSHA256,
            changedPaths: actualPaths
        )
    }

    private static func reviewNativeLifecycleProof(
        at url: URL,
        candidate: PackageSnapshot,
        allowIdenticalPackageRelocation: Bool = false,
        verifyRelocatedPackage: Bool = false,
        verifiedRelocatedPackage: PackageSnapshot? = nil,
        preloadedData: Data? = nil,
        preloadedProof: [String: Any]? = nil
    ) throws -> RuntimeReview {
        let proofURL = url.standardizedFileURL
        let data: Data
        let proof: [String: Any]
        if let preloadedData, let preloadedProof {
            guard preloadedData.count <= 16 * 1024 * 1024 else {
                throw Error.runtimeProof("proof file exceeds the 16 MiB bound")
            }
            data = preloadedData
            proof = preloadedProof
        } else {
            guard FileManager.default.fileExists(atPath: proofURL.path) else {
                throw Error.runtimeProof("proof file does not exist")
            }
            do {
                data = try Data(contentsOf: proofURL, options: [.mappedIfSafe])
            } catch {
                throw Error.runtimeProof("proof file could not be read: \(error.localizedDescription)")
            }
            guard data.count <= 16 * 1024 * 1024 else {
                throw Error.runtimeProof("proof file exceeds the 16 MiB bound")
            }
            do {
                guard let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                    throw Error.runtimeProof("top-level value is not an object")
                }
                proof = object
            } catch let error as Error {
                throw error
            } catch {
                throw Error.runtimeProof("proof JSON is invalid: \(error.localizedDescription)")
            }
        }

        guard proof["schema"] as? String == nativeLifecycleSchema else {
            throw Error.runtimeProof("unsupported native lifecycle schema")
        }
        guard proof["status"] as? String == "passed", proof["stage"] as? String == "complete" else {
            throw Error.runtimeProof("native lifecycle proof is not a final passed/complete report")
        }
        if let errors = proof["errors"] as? [Any], !errors.isEmpty {
            throw Error.runtimeProof("native lifecycle proof contains errors")
        }

        guard let packagePath = proof["package_path"] as? String,
              packagePath.hasPrefix("/") else {
            throw Error.runtimeProof("package_path must be an absolute package root")
        }
        let expectedRoot = candidate.root.standardizedFileURL.path
        let observedRoot = URL(fileURLWithPath: packagePath).standardizedFileURL.path
        if !allowIdenticalPackageRelocation, observedRoot != expectedRoot {
            throw Error.runtimeProof("package_path is not bound to the composed candidate")
        }
        // A relocated proof is accepted only as an observation of the exact
        // same immutable package contents.  All digest and inventory checks
        // below continue to use `candidate`; this root exists only for the
        // absolute path relationships emitted by the runner.
        let proofRoot = allowIdenticalPackageRelocation ? observedRoot : expectedRoot
        if verifyRelocatedPackage {
            guard allowIdenticalPackageRelocation else {
                throw Error.runtimeProof("relocated package verification requires the relocation mode")
            }
            let relocated: PackageSnapshot
            if let verifiedRelocatedPackage {
                let observedCanonicalRoot = URL(fileURLWithPath: observedRoot)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                    .path
                guard verifiedRelocatedPackage.root.resolvingSymlinksInPath().standardizedFileURL.path == observedCanonicalRoot else {
                    throw Error.runtimeProof("preverified relocated package root does not match proof.package_path")
                }
                relocated = verifiedRelocatedPackage
            } else {
                relocated = PackageSnapshot(verified: try ManagedAndroidSystem.load(
                    from: URL(fileURLWithPath: observedRoot)
                ))
            }
            guard relocated.manifestSHA256.caseInsensitiveCompare(candidate.manifestSHA256) == .orderedSame,
                  relocated.manifest == candidate.manifest else {
                throw Error.runtimeProof("proof package root does not contain the candidate manifest")
            }
            guard relocated.inventory == candidate.inventory else {
                throw Error.runtimeProof("proof package root inventory differs from the candidate")
            }
        }
        let managed = try object(proof, key: "managed_system", path: "managed_system")
        try requirePath(managed, key: "engine_path", equals: URL(fileURLWithPath: proofRoot).appendingPathComponent("emulator/emulator").path, path: "managed_system.engine_path")
        try requirePath(managed, key: "image_path", equals: URL(fileURLWithPath: proofRoot).appendingPathComponent("system-images/android-36/meomeo/arm64-v8a").path, path: "managed_system.image_path")
        try requireOptionalPath(managed, key: "adb_path", equals: URL(fileURLWithPath: proofRoot).appendingPathComponent("platform-tools/adb").path, path: "managed_system.adb_path")
        try requireString(managed, key: "release_id", equals: candidate.manifest.releaseID, path: "managed_system.release_id")
        try requireDigest(try string(managed, key: "manifest_sha256", path: "managed_system.manifest_sha256"), equals: candidate.manifestSHA256, field: "managed_system.manifest_sha256")
        try requireDigest(try string(managed, key: "engine_sha256", path: "managed_system.engine_sha256"), equals: try candidate.entry(for: "emulator/emulator").sha256, field: "managed_system.engine_sha256")

        // The native report historically placed the complete ADB/image
        // fingerprint in canonical_before/after.  If a newer producer also
        // projects those fields into managed_system, validate them rather
        // than silently accepting a second identity.
        try requireOptionalDigest(
            managed,
            key: "adb_sha256",
            equals: try candidate.entry(for: "platform-tools/adb").sha256,
            path: "managed_system.adb_sha256"
        )
        try requireOptionalDigest(
            managed,
            key: "image_sha256",
            equals: imageInventorySHA256(candidate),
            path: "managed_system.image_sha256"
        )
        if managed["inventory_count"] != nil {
            try requireInteger(managed, key: "inventory_count", equals: candidate.inventory.count, path: "managed_system.inventory_count")
        }
        try requireOptionalImageDigests(managed, candidate: candidate, path: "managed_system.image_digests")

        let before = try object(proof, key: "canonical_before", path: "canonical_before")
        let after = try object(proof, key: "canonical_after", path: "canonical_after")
        try requirePath(before, key: "root", equals: proofRoot, path: "canonical_before.root")
        try requirePath(after, key: "root", equals: proofRoot, path: "canonical_after.root")
        guard NSDictionary(dictionary: before).isEqual(to: after) else {
            throw Error.runtimeProof("canonical before/after fingerprints differ")
        }
        try requireCanonicalFingerprint(before, candidate: candidate, path: "canonical_before")
        try requireCanonicalFingerprint(after, candidate: candidate, path: "canonical_after")

        let claims = try object(proof, key: "claims", path: "claims")
        for key in [
            "managed_package_verified",
            "canonical_package_unchanged",
            "boot_fence_verified",
            "root_uid_zero",
            "display_iosurface_verified",
            "frame_sequence_progressed",
            "angle_metal_hardware_verified",
            "no_software_renderer_observed",
            "runtime_exit_status_zero",
            "netsim_process_gone",
            "netsim_ini_removed",
        ] {
            try requireBool(claims, key: key, equals: true, path: "claims.\(key)")
        }

        let root = try object(proof, key: "root", path: "root")
        try requireBool(root, key: "is_root", equals: true, path: "root.is_root")
        if let uid = root["adb_uid"] as? NSNumber, uid.intValue != 0 {
            throw Error.runtimeProof("root.adb_uid is not zero")
        } else if root["adb_uid"] == nil {
            throw Error.runtimeProof("root.adb_uid is missing")
        }

        let configuration = try object(proof, key: "configuration", path: "configuration")
        try requireString(configuration, key: "graphics", equals: "host", path: "configuration.graphics")
        _ = try positiveNumber(configuration, key: "display_width", path: "configuration.display_width")
        _ = try positiveNumber(configuration, key: "display_height", path: "configuration.display_height")

        let display = try object(proof, key: "display", path: "display")
        try requireString(display, key: "transport", equals: "iosurface", path: "display.transport")
        try requireBool(display, key: "uses_iosurface", equals: true, path: "display.uses_iosurface")
        let configurationWidth = try integer(configuration, key: "display_width", path: "configuration.display_width")
        let configurationHeight = try integer(configuration, key: "display_height", path: "configuration.display_height")
        let displayWidth = try integer(display, key: "width", path: "display.width")
        let displayHeight = try integer(display, key: "height", path: "display.height")
        guard configurationWidth > 0, configurationHeight > 0,
              displayWidth == configurationWidth, displayHeight == configurationHeight else {
            throw Error.runtimeProof("IOSurface display dimensions do not match the configured display")
        }
        _ = try positiveNumber(display, key: "frame_sequence", path: "display.frame_sequence")
        _ = try positiveNumber(display, key: "fps", path: "display.fps")
        _ = try positiveNumber(display, key: "last_frame_arrival_uptime", path: "display.last_frame_arrival_uptime")

        let graphics = try object(proof, key: "graphics_declaration", path: "graphics_declaration")
        try requireString(graphics, key: "backend", equals: "angle-metal", path: "graphics_declaration.backend")
        let environment = try object(graphics, key: "environment", path: "graphics_declaration.environment")
        try requireString(environment, key: "ANGLE_DEFAULT_PLATFORM", equals: "metal", path: "graphics_declaration.environment.ANGLE_DEFAULT_PLATFORM")
        try requireString(environment, key: "ANDROID_EGL_ON_EGL", equals: "1", path: "graphics_declaration.environment.ANDROID_EGL_ON_EGL")

        let renderer = try object(proof, key: "renderer_proof", path: "renderer_proof")
        for key in ["hardware_evidence", "angle_evidence", "metal_evidence"] {
            try requireBool(renderer, key: key, equals: true, path: "renderer_proof.\(key)")
        }
        if let softwareMarkers = renderer["software_markers"] as? [Any], !softwareMarkers.isEmpty {
            throw Error.runtimeProof("software renderer markers were observed")
        }

        let requested = try number(proof, key: "duration_requested_seconds", path: "duration_requested_seconds")
        guard requested >= 900 else {
            throw Error.runtimeProof("requested runtime is shorter than 900 seconds")
        }
        if let elapsed = proof["elapsed_seconds"] as? NSNumber, elapsed.doubleValue < requested {
            throw Error.runtimeProof("total elapsed runtime is shorter than requested")
        }

        let workload = try object(proof, key: "workload", path: "workload")
        let workloadRequested = try number(workload, key: "requested_duration_seconds", path: "workload.requested_duration_seconds")
        let workloadElapsed = try number(workload, key: "duration_seconds", path: "workload.duration_seconds")
        guard workloadRequested >= 900, workloadElapsed >= 900, workloadElapsed >= workloadRequested, workloadRequested >= requested else {
            throw Error.runtimeProof("completed workload is shorter than the requested 900-second run")
        }
        try requireString(workload, key: "transport", equals: "native DisplayBridge IOSurface", path: "workload.transport")
        try requireBool(workload, key: "online_games", equals: false, path: "workload.online_games")
        let contexts = try array(workload, key: "contexts", path: "workload.contexts")
        let contextNames = Set(contexts.compactMap { ($0 as? [String: Any])?["name"] as? String })
        guard contextNames.isSuperset(of: ["home", "settings"]) else {
            throw Error.runtimeProof("workload did not visit Home and Settings")
        }
        try requireFrameProgress(try object(workload, key: "frame_arrival", path: "workload.frame_arrival"), path: "workload.frame_arrival")
        let pixelProbe = try object(workload, key: "pixel_probe", path: "workload.pixel_probe")
        let sampleCount = try integer(pixelProbe, key: "sample_count", path: "workload.pixel_probe.sample_count")
        let nonzeroCount = try integer(pixelProbe, key: "nonzero_sample_count", path: "workload.pixel_probe.nonzero_sample_count")
        guard sampleCount >= 1, nonzeroCount >= 1, nonzeroCount <= sampleCount else {
            throw Error.runtimeProof("IOSurface pixel probe did not observe nonzero content")
        }

        let progress = try object(proof, key: "progress", path: "progress")
        let progressElapsed = try number(progress, key: "elapsed_seconds", path: "progress.elapsed_seconds")
        let progressRequested = try number(progress, key: "requested_duration_seconds", path: "progress.requested_duration_seconds")
        guard progressElapsed >= 900, progressRequested >= 900 else {
            throw Error.runtimeProof("progress receipt is shorter than 900 seconds")
        }
        try requireBool(progress, key: "online_games", equals: false, path: "progress.online_games")
        try requireFrameProgress(try object(progress, key: "frame_arrival", path: "progress.frame_arrival"), path: "progress.frame_arrival")

        let cleanup = try object(proof, key: "cleanup", path: "cleanup")
        if let errors = cleanup["errors"] as? [Any], !errors.isEmpty {
            throw Error.runtimeProof("cleanup contains errors")
        }
        for key in ["runtime_stopped", "runtime_reset", "runtime_removed", "runtime_log_preserved"] {
            try requireBool(cleanup, key: key, equals: true, path: "cleanup.\(key)")
        }
        try requireInteger(cleanup, key: "runtime_exit_status", equals: 0, path: "cleanup.runtime_exit_status")
        let netsim = try object(cleanup, key: "netsim_cleanup", path: "cleanup.netsim_cleanup")
        try requireBool(netsim, key: "observed", equals: true, path: "cleanup.netsim_cleanup.observed")
        try requireBool(netsim, key: "process_gone", equals: true, path: "cleanup.netsim_cleanup.process_gone")
        try requireBool(netsim, key: "ini_removed", equals: true, path: "cleanup.netsim_cleanup.ini_removed")
        try requireBool(netsim, key: "forced", equals: false, path: "cleanup.netsim_cleanup.forced")
        _ = try string(netsim, key: "ini_path", path: "cleanup.netsim_cleanup.ini_path")

        let diagnostics = try object(proof, key: "diagnostics_after_stop", path: "diagnostics_after_stop")
        try requireEmptyArray(diagnostics, key: "new_engine_reports", path: "diagnostics_after_stop.new_engine_reports")
        try requireEmptyArray(diagnostics, key: "new_runtime_artifacts", path: "diagnostics_after_stop.new_runtime_artifacts")

        return RuntimeReview(
            proofPath: proofURL.path,
            proofSHA256: digest(data),
            manifestSHA256: candidate.manifestSHA256,
            requestedSeconds: requested,
            workloadSeconds: workloadElapsed,
            displayTransport: "iosurface"
        )
    }

    private static func requireSamePackageIdentity(_ packages: [PackageSnapshot]) throws {
        guard let first = packages.first else { return }
        for package in packages.dropFirst() {
            for (field, expected, actual) in [
                ("package_id", first.manifest.packageID, package.manifest.packageID),
                ("product", first.manifest.product, package.manifest.product),
                ("product_id", first.manifest.productID, package.manifest.productID),
                ("variant", first.manifest.variant, package.manifest.variant),
                ("abi", first.manifest.abi, package.manifest.abi),
                ("api_level", String(first.manifest.apiLevel), String(package.manifest.apiLevel)),
            ] where expected != actual {
                throw Error.identityMismatch(field: field, expected: expected, actual: actual)
            }
        }
    }

    private static func changedPaths(from base: PackageSnapshot, to candidate: PackageSnapshot) -> Set<String> {
        var paths = Set<String>()
        let allPaths = Set(base.inventory.keys).union(candidate.inventory.keys)
        for path in allPaths where base.inventory[path] != candidate.inventory[path] {
            paths.insert(path)
        }
        if base.manifestSHA256 != candidate.manifestSHA256 {
            paths.insert(ManagedAndroidSystem.manifestFilename)
        }
        return paths
    }

    private static func artifactObject(_ delta: [String: Any]) throws -> [String: Any] {
        if let artifact = delta["artifact"] as? [String: Any] { return artifact }
        if let backend = delta["candidate_backend"] as? [String: Any] { return backend }
        throw Error.invalidDelta(edge: "unknown", reason: "missing artifact/candidate_backend object")
    }

    private static func imageInventorySHA256(_ candidate: PackageSnapshot) -> String {
        let prefix = imageDirectoryPath.hasSuffix("/") ? imageDirectoryPath : imageDirectoryPath + "/"
        let records = candidate.inventory.values
            .filter { $0.path == imageDirectoryPath || $0.path.hasPrefix(prefix) }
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
        return digest(Data(records.utf8))
    }

    private static func imageDigests(_ candidate: PackageSnapshot) throws -> [String: String] {
        var result: [String: String] = [:]
        for (name, path) in imageDigestPaths {
            result[name] = try candidate.entry(for: path).sha256.lowercased()
        }
        return result
    }

    private static func requireOptionalImageDigests(
        _ root: [String: Any],
        candidate: PackageSnapshot,
        path: String
    ) throws {
        guard let value = root["image_digests"] else { return }
        guard let object = value as? [String: Any] else {
            throw Error.invalidField(path: path, reason: "expected an object")
        }
        let expected = try imageDigests(candidate)
        guard object.count == expected.count else {
            throw Error.invalidField(path: path, reason: "image digest set does not match the candidate image inventory")
        }
        for (name, digestValue) in expected {
            guard let actual = object[name] as? String else {
                throw Error.invalidField(path: "\(path).\(name)", reason: "expected a SHA-256 digest")
            }
            try requireDigest(actual, equals: digestValue, field: "\(path).\(name)")
        }
    }

    private static func requireCanonicalFingerprint(
        _ snapshot: [String: Any],
        candidate: PackageSnapshot,
        path: String
    ) throws {
        try requireDigest(
            try string(snapshot, key: "manifest_sha256", path: "\(path).manifest_sha256"),
            equals: candidate.manifestSHA256,
            field: "\(path).manifest_sha256"
        )
        try requireDigest(
            try string(snapshot, key: "engine_sha256", path: "\(path).engine_sha256"),
            equals: try candidate.entry(for: "emulator/emulator").sha256,
            field: "\(path).engine_sha256"
        )
        try requireDigest(
            try string(snapshot, key: "adb_sha256", path: "\(path).adb_sha256"),
            equals: try candidate.entry(for: "platform-tools/adb").sha256,
            field: "\(path).adb_sha256"
        )
        try requireDigest(
            try string(snapshot, key: "image_sha256", path: "\(path).image_sha256"),
            equals: imageInventorySHA256(candidate),
            field: "\(path).image_sha256"
        )
        try requireInteger(
            snapshot,
            key: "inventory_count",
            equals: candidate.inventory.count,
            path: "\(path).inventory_count"
        )
        try requireOptionalImageDigests(snapshot, candidate: candidate, path: "\(path).image_digests")
    }

    private static func requireFrameProgress(_ object: [String: Any], path: String) throws {
        let published = try integer(object, key: "published_frame_count", path: "\(path).published_frame_count")
        let sequenceStart = try integer(object, key: "sequence_start", path: "\(path).sequence_start")
        let sequenceEnd = try integer(object, key: "sequence_end", path: "\(path).sequence_end")
        let sequenceDelta = try integer(object, key: "sequence_delta", path: "\(path).sequence_delta")
        let sequenceGaps = try integer(object, key: "sequence_gap_count", path: "\(path).sequence_gap_count")
        let intervalSamples = try integer(object, key: "interval_sample_count", path: "\(path).interval_sample_count")
        let first = try number(object, key: "first_arrival_uptime", path: "\(path).first_arrival_uptime")
        let last = try number(object, key: "last_arrival_uptime", path: "\(path).last_arrival_uptime")
        guard published > 0,
              sequenceStart >= 0,
              sequenceEnd > sequenceStart,
              sequenceDelta > 0,
              sequenceEnd - sequenceStart == sequenceDelta,
              sequenceGaps >= 0,
              sequenceGaps == sequenceDelta - published,
              intervalSamples > 0,
              first > 0,
              last >= first else {
            throw Error.runtimeProof("\(path) does not show frame progress")
        }
    }

    /// The native helper and its checker are deliberately kept as separate
    /// artifacts.  A lifecycle runner may summarize them in its proof, but it
    /// must bind the exact bytes here so a summary cannot manufacture the
    /// native pixel/lease result with booleans alone.
    private struct GPU0042NativeDiagnosticArtifacts {
        let receipt: [String: Any]
        let verification: [String: Any]
        let rawCorrectness: [String: Any]
        let receiptPath: String
        let verificationPath: String
        let rawCorrectnessPath: String
        let metalMetricsPath: String
        let surfaceMetricsPath: String
        let receiptSHA256: String
        let verificationSHA256: String
        let rawCorrectnessSHA256: String
        let metalMetrics: [String: Any]
        let surfaceMetrics: [String: Any]
        let metalMetricsSHA256: String
        let surfaceMetricsSHA256: String
    }

    private struct GPU0042ExecutionIdentity: Equatable {
        let enginePID: Int
        let enginePIDVersion: Int
        let playerPID: Int
        let playerPIDVersion: Int
        let sessionEpoch: String
        let bootID: String
        let surfaceServiceName: String
    }

    private struct GPU0042ExecutionEnvelope {
        let sha256: String
        let firstIdentity: GPU0042ExecutionIdentity
        let secondIdentity: GPU0042ExecutionIdentity
        let firstArtifacts: GPU0042NativeDiagnosticArtifacts
        let secondArtifacts: GPU0042NativeDiagnosticArtifacts
    }

    private struct NativeIOSurfaceMetrics {
        let pixelSampleCount: Int
        let nonzeroPixelSampleCount: Int
        let cpuPixelBytesCopied: Int
        let stagingBytes: Int
        let fenceFailures: Int?
        let fenceTimeouts: Int?
        let unsignaledSlotRecycles: Int?
        let globalFenceCountersStatus: String?
        let globalFenceCountersReason: String?
        let surfaceFrames: Int
        let acknowledgementFailures: Int
    }

    /// The GPU0043 assembler records three per-run observer files alongside
    /// the five native diagnostic artifacts.  Keep their parsed bytes and
    /// descriptors together so the execution-envelope review cannot validate
    /// only a path or a summary value while ignoring the external observation.
    private struct NativeObservationArtifacts {
        let identity: [String: Any]
        let graphics: [String: Any]
        let transport: [String: Any]
        let transportValues: [String: Any]
        let identityPath: String
        let identitySHA256: String
        let graphicsPath: String
        let graphicsSHA256: String
        let transportPath: String
        let transportSHA256: String
    }

    private struct GPU0042NativeProofReview {
        let evidence: GPU0042NativeEvidence
        let firstIdentity: GPU0042ExecutionIdentity
        let executionEnvelope: GPU0042ExecutionEnvelope
    }

    private struct GPU0042ProofArtifact {
        let url: URL
        let data: Data
    }

    private struct GPU0042LifecycleRunIdentity: Equatable {
        let runID: String
        let instanceID: String
        let sessionEpoch: String
        let bootID: String
        let surfaceServerPID: Int
        let surfaceServiceName: String
    }

    /// The nested native proof and restart helpers are shared by the two
    /// reviewed native families, but every family keeps its own schema and
    /// object key.  This prevents a GPU0042 envelope from being accepted as
    /// GPU0043 evidence while avoiding a second copy of the artifact parser.
    private enum NativeProofFamily {
        case gpu0042
        case gpu0043
        case gpu0046

        var nativeKey: String {
            switch self {
            case .gpu0042: return "gpu0042_native"
            case .gpu0043: return "gpu0043_native"
            case .gpu0046: return "gpu0046_native"
            }
        }

        var executionEnvelopeSchema: String {
            switch self {
            case .gpu0042: return gpu0042ExecutionEnvelopeSchema
            case .gpu0043: return gpu0043ExecutionEnvelopeSchema
            case .gpu0046: return gpu0046ExecutionEnvelopeSchema
            }
        }

        var observerIdentitySchema: String {
            switch self {
            case .gpu0042: return gpu0042ObserverIdentitySchema
            case .gpu0043: return gpu0043ObserverIdentitySchema
            case .gpu0046: return gpu0046ObserverIdentitySchema
            }
        }

        var displayRunIdentitySchema: String {
            switch self {
            case .gpu0042: return gpu0042DisplayRunIdentitySchema
            case .gpu0043: return gpu0043DisplayRunIdentitySchema
            case .gpu0046: return gpu0046DisplayRunIdentitySchema
            }
        }

        var lifecycleRunIdentitySchema: String {
            switch self {
            case .gpu0042: return gpu0042LifecycleRunIdentitySchema
            case .gpu0043: return gpu0043LifecycleRunIdentitySchema
            case .gpu0046: return gpu0046LifecycleRunIdentitySchema
            }
        }

        var label: String {
            switch self {
            case .gpu0042: return "GPU0042"
            case .gpu0043: return "GPU0043"
            case .gpu0046: return "GPU0046"
            }
        }

        var usesNativeV3Observers: Bool {
            switch self {
            case .gpu0042: return false
            case .gpu0043, .gpu0046: return true
            }
        }

        var nativeProofSchema: String {
            switch self {
            case .gpu0042: return gpu0042ExecutionEnvelopeSchema // not used by the legacy parser
            case .gpu0043: return gpu0043NativeProofSchema
            case .gpu0046: return gpu0046NativeProofSchema
            }
        }

        var proofBundleSchema: String {
            switch self {
            case .gpu0042: return gpu0042ProofBundleSchema
            case .gpu0043: return gpu0043ProofBundleSchema
            case .gpu0046: return gpu0046ProofBundleSchema
            }
        }

        var identityObservationSchema: String {
            switch self {
            case .gpu0042: return gpu0043IdentityObservationSchema
            case .gpu0043: return gpu0043IdentityObservationSchema
            case .gpu0046: return gpu0046IdentityObservationSchema
            }
        }

        var graphicsObservationSchema: String {
            switch self {
            case .gpu0042: return gpu0043GraphicsObservationSchema
            case .gpu0043: return gpu0043GraphicsObservationSchema
            case .gpu0046: return gpu0046GraphicsObservationSchema
            }
        }

        var transportObservationSchema: String {
            switch self {
            case .gpu0042: return gpu0043TransportObservationSchema
            case .gpu0043: return gpu0043TransportObservationSchema
            case .gpu0046: return gpu0046TransportObservationSchema
            }
        }

        var transportScope: String {
            switch self {
            case .gpu0042: return gpu0043TransportScope
            case .gpu0043: return gpu0043TransportScope
            case .gpu0046: return gpu0046TransportScope
            }
        }

        var displayComponent: String {
            switch self {
            case .gpu0042: return "native-iosurface-diagnostic-gpu0042"
            case .gpu0043: return "native-iosurface-diagnostic-gpu0043"
            case .gpu0046: return "native-iosurface-diagnostic-gpu0046"
            }
        }
    }

    /// A short-lived verification transaction used only by one GPU0042
    /// review.  PackageSnapshot.load performs the complete managed-system
    /// verification; this table prevents repeating that same full hash pass
    /// when the candidate, a relocated lifecycle root, or the display proof
    /// names the same canonical root.  It is never persisted or shared across
    /// reviews and therefore cannot turn a stale receipt into evidence.
    private struct GPU0042VerificationTransaction {
        private struct FileGeneration: Equatable {
            let systemNumber: UInt64
            let fileNumber: UInt64
            let size: UInt64
            let modificationDateBits: UInt64
            let type: String
        }

        private struct LoadedPackage {
            let system: VerifiedManagedAndroidSystem
            let snapshot: PackageSnapshot
            let generation: [String: FileGeneration]
        }

        private var packages: [String: LoadedPackage] = [:]

        private func key(for root: URL) -> String {
            root.resolvingSymlinksInPath().standardizedFileURL.path
        }

        private func generation(
            for system: VerifiedManagedAndroidSystem
        ) throws -> [String: FileGeneration] {
            let fileManager = FileManager.default
            let paths = Set(system.manifest.files.map(\.path)).union([ManagedAndroidSystem.manifestFilename])
            var result: [String: FileGeneration] = [:]
            for path in paths.sorted() {
                let url = system.root.appendingPathComponent(path, isDirectory: false)
                let attributes: [FileAttributeKey: Any]
                do {
                    attributes = try fileManager.attributesOfItem(atPath: url.path)
                } catch {
                    throw Error.runtimeProof("could not fence verified package path \(path): \(error.localizedDescription)")
                }
                guard let device = attributes[.systemNumber] as? NSNumber,
                      let file = attributes[.systemFileNumber] as? NSNumber,
                      let size = attributes[.size] as? NSNumber,
                      let modified = attributes[.modificationDate] as? Date else {
                    throw Error.runtimeProof("could not fence verified package path \(path): incomplete file identity")
                }
                result[path] = FileGeneration(
                    systemNumber: device.uint64Value,
                    fileNumber: file.uint64Value,
                    size: size.uint64Value,
                    modificationDateBits: modified.timeIntervalSince1970.bitPattern,
                    type: String(describing: attributes[.type] ?? "")
                )
            }
            return result
        }

        private mutating func loadVerified(root: URL) throws -> LoadedPackage {
            let packageKey = key(for: root)
            if let package = packages[packageKey] {
                // The cache is transaction-local, but proof files can name a
                // relocated root and another process could replace a package
                // while this review is running.  A cheap stat fence is
                // checked before reusing the fully hashed snapshot.  Any
                // generation change forces a fresh ManagedAndroidSystem.load;
                // a stat failure also falls through to that full verifier.
                if let currentGeneration = try? generation(for: package.system),
                   currentGeneration == package.generation {
                    return package
                }
            }
            let system = try ManagedAndroidSystem.load(from: root)
            let package = LoadedPackage(
                system: system,
                snapshot: PackageSnapshot(verified: system),
                generation: try generation(for: system)
            )
            packages[packageKey] = package
            return package
        }

        mutating func system(root: URL) throws -> VerifiedManagedAndroidSystem {
            try loadVerified(root: root).system
        }

        mutating func load(root: URL) throws -> PackageSnapshot {
            try loadVerified(root: root).snapshot
        }

        mutating func verify(candidate: PackageSnapshot) throws -> PackageSnapshot {
            let verified = try loadVerified(root: candidate.root).snapshot
            guard verified.manifestSHA256.caseInsensitiveCompare(candidate.manifestSHA256) == .orderedSame,
                  verified.manifest == candidate.manifest,
                  verified.inventory == candidate.inventory else {
                throw Error.runtimeProof("candidate snapshot does not match its fully verified package")
            }
            return verified
        }
    }

    private static func validatedGPU0042ProofDescriptor(
        _ descriptor: [String: Any],
        candidate: PackageSnapshot,
        label: String
    ) throws -> GPU0042ProofArtifact {
        let path = try string(descriptor, key: "path", path: "\(label).path")
        let expectedSHA256 = try string(descriptor, key: "sha256", path: "\(label).sha256")
        let url = try validatedExternalArtifactURL(path, candidate: candidate, label: label)
        let data = try boundedData(at: url, label: label)
        try requireDigest(
            digest(data),
            equals: expectedSHA256,
            field: "\(label).sha256"
        )
        return GPU0042ProofArtifact(url: url, data: data)
    }

    /// GPU0043 and GPU0046 use the native-v3 producer, which intentionally does not
    /// expose global fence lifetime counters.  A proof may therefore carry
    /// the explicit unavailable contract used by GPU0042 v2.  It must not
    /// pair that claim with fabricated zero-valued global counters.
    private static func reviewNativeIOSurfaceMetrics(
        _ iosurface: [String: Any],
        family: NativeProofFamily = .gpu0043
    ) throws -> NativeIOSurfaceMetrics {
        try requireString(
            iosurface,
            key: "transport",
            equals: "iosurface",
            path: "\(family.nativeKey).iosurface.transport"
        )
        try requireBool(
            iosurface,
            key: "native",
            equals: true,
            path: "\(family.nativeKey).iosurface.native"
        )
        let pixelSampleCount = try integer(
            iosurface,
            key: "pixel_sample_count",
            path: "\(family.nativeKey).iosurface.pixel_sample_count"
        )
        let nonzeroPixelSampleCount = try integer(
            iosurface,
            key: "nonzero_pixel_sample_count",
            path: "\(family.nativeKey).iosurface.nonzero_pixel_sample_count"
        )
        guard pixelSampleCount > 0,
              nonzeroPixelSampleCount > 0,
              nonzeroPixelSampleCount <= pixelSampleCount else {
            throw Error.runtimeProof("\(family.label) native proof did not observe nonzero IOSurface pixels")
        }
        let cpuPixelBytesCopied = try integer(
            iosurface,
            key: "cpu_pixel_bytes_copied",
            path: "\(family.nativeKey).iosurface.cpu_pixel_bytes_copied"
        )
        let stagingBytes = try integer(
            iosurface,
            key: "staging_bytes",
            path: "\(family.nativeKey).iosurface.staging_bytes"
        )
        let fenceFailures: Int?
        let fenceTimeouts: Int?
        let unsignaledSlotRecycles: Int?
        let globalFenceCountersStatus: String?
        let globalFenceCountersReason: String?
        let directFenceKeys = ["fence_failures", "fence_timeouts", "unsignaled_slot_recycles"]
        let hasAnyDirectFenceCounter = directFenceKeys.contains { iosurface[$0] != nil }
        if hasAnyDirectFenceCounter {
            guard directFenceKeys.allSatisfy({ iosurface[$0] != nil }),
                  iosurface["global_fence_counters"] == nil else {
                throw Error.runtimeProof(
                    "\(family.label) native proof must use either direct fence counters or explicit unavailable global counters"
                )
            }
            fenceFailures = try integer(
                iosurface,
                key: "fence_failures",
                path: "\(family.nativeKey).iosurface.fence_failures"
            )
            fenceTimeouts = try integer(
                iosurface,
                key: "fence_timeouts",
                path: "\(family.nativeKey).iosurface.fence_timeouts"
            )
            unsignaledSlotRecycles = try integer(
                iosurface,
                key: "unsignaled_slot_recycles",
                path: "\(family.nativeKey).iosurface.unsignaled_slot_recycles"
            )
            globalFenceCountersStatus = nil
            globalFenceCountersReason = nil
        } else {
            guard iosurface["global_fence_counters"] != nil else {
                throw Error.runtimeProof(
                    "\(family.label) native proof must describe unavailable global fence counters"
                )
            }
            let globalCounters = try object(
                iosurface,
                key: "global_fence_counters",
                path: "\(family.nativeKey).iosurface.global_fence_counters"
            )
            try requireString(
                globalCounters,
                key: "status",
                equals: "unavailable",
                path: "\(family.nativeKey).iosurface.global_fence_counters.status"
            )
            try requireString(
                globalCounters,
                key: "scope",
                equals: family.transportScope,
                path: "\(family.nativeKey).iosurface.global_fence_counters.scope"
            )
            let reason = try string(
                globalCounters,
                key: "reason",
                path: "\(family.nativeKey).iosurface.global_fence_counters.reason"
            )
            // Whitespace is only a nonempty validation condition.  Retain
            // the observed reason byte-for-byte so the native evidence and
            // transport summary keep the same descriptor value as the
            // producer; do not canonicalize it here.
            guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Error.runtimeProof(
                    "\(family.label) unavailable global fence counters must have a reason"
                )
            }
            fenceFailures = nil
            fenceTimeouts = nil
            unsignaledSlotRecycles = nil
            globalFenceCountersStatus = "unavailable"
            globalFenceCountersReason = reason
        }

        let surfaceFrames = try integer(
            iosurface,
            key: "surface_frames",
            path: "\(family.nativeKey).iosurface.surface_frames"
        )
        let acknowledgementFailures = try integer(
            iosurface,
            key: "acknowledgement_failures",
            path: "\(family.nativeKey).iosurface.acknowledgement_failures"
        )
        let lease = try object(
            iosurface,
            key: "lease_lifecycle",
            path: "\(family.nativeKey).iosurface.lease_lifecycle"
        )
        try requireString(
            lease,
            key: "status",
            equals: "passed",
            path: "\(family.nativeKey).iosurface.lease_lifecycle.status"
        )
        try requireBool(
            lease,
            key: "full_lease_gate_passed",
            equals: true,
            path: "\(family.nativeKey).iosurface.lease_lifecycle.full_lease_gate_passed"
        )

        var zeroMetrics: [(String, Int)] = [
            ("cpu_pixel_bytes_copied", cpuPixelBytesCopied),
            ("staging_bytes", stagingBytes),
            ("acknowledgement_failures", acknowledgementFailures),
        ]
        if let fenceFailures {
            zeroMetrics.append(("fence_failures", fenceFailures))
        }
        if let fenceTimeouts {
            zeroMetrics.append(("fence_timeouts", fenceTimeouts))
        }
        if let unsignaledSlotRecycles {
            zeroMetrics.append(("unsignaled_slot_recycles", unsignaledSlotRecycles))
        }
        for (key, value) in zeroMetrics where value != 0 {
            throw Error.runtimeProof("\(family.label) native proof requires \(key)=0, got \(value)")
        }
        guard surfaceFrames > 0 else {
            throw Error.runtimeProof("\(family.label) native proof did not observe an IOSurface frame")
        }
        return NativeIOSurfaceMetrics(
            pixelSampleCount: pixelSampleCount,
            nonzeroPixelSampleCount: nonzeroPixelSampleCount,
            cpuPixelBytesCopied: cpuPixelBytesCopied,
            stagingBytes: stagingBytes,
            fenceFailures: fenceFailures,
            fenceTimeouts: fenceTimeouts,
            unsignaledSlotRecycles: unsignaledSlotRecycles,
            globalFenceCountersStatus: globalFenceCountersStatus,
            globalFenceCountersReason: globalFenceCountersReason,
            surfaceFrames: surfaceFrames,
            acknowledgementFailures: acknowledgementFailures
        )
    }

    private static func requireGPU0043IdentityObservation(
        _ evidence: [String: Any],
        equals expected: GPU0042ExecutionIdentity,
        runID: String,
        manifestSHA256: String,
        path: String,
        family: NativeProofFamily = .gpu0043
    ) throws {
        try requireString(
            evidence,
            key: "schema",
            equals: family.identityObservationSchema,
            path: "\(path).schema"
        )
        try requireDigest(
            try string(evidence, key: "manifest_sha256", path: "\(path).manifest_sha256"),
            equals: manifestSHA256,
            field: "\(path).manifest_sha256"
        )

        // The observer may place the normalized process record under an
        // `identity` object.  Merge it exactly as the native assembler does,
        // while checking a nested schema independently so a GPU0042 record
        // cannot be hidden by the outer GPU0043 observation schema.
        var source = evidence
        if let nested = evidence["identity"] as? [String: Any] {
            if nested["schema"] != nil {
                try requireString(
                    nested,
                    key: "schema",
                    equals: family.displayRunIdentitySchema,
                    path: "\(path).identity.schema"
                )
            }
            source.merge(nested) { _, nestedValue in nestedValue }
        }
        try requireString(source, key: "run_id", equals: runID, path: "\(path).run_id")
        try requireBool(source, key: "identity_fence_verified", equals: true, path: "\(path).identity_fence_verified")
        try requireBool(source, key: "same_engine_process", equals: true, path: "\(path).same_engine_process")
        try requireBool(source, key: "same_player_process", equals: true, path: "\(path).same_player_process")
        try requireInteger(source, key: "engine_pid", equals: expected.enginePID, path: "\(path).engine_pid")
        try requireInteger(source, key: "engine_pidversion", equals: expected.enginePIDVersion, path: "\(path).engine_pidversion")
        try requireInteger(source, key: "player_pid", equals: expected.playerPID, path: "\(path).player_pid")
        try requireInteger(source, key: "player_pidversion", equals: expected.playerPIDVersion, path: "\(path).player_pidversion")
        try requireString(source, key: "session_epoch", equals: expected.sessionEpoch, path: "\(path).session_epoch")
        try requireString(source, key: "boot_id", equals: expected.bootID, path: "\(path).boot_id")
        try requireString(source, key: "surface_service_name", equals: expected.surfaceServiceName, path: "\(path).surface_service_name")
    }

    private static func requireGPU0043GraphicsObservation(
        _ evidence: [String: Any],
        runID: String,
        manifestSHA256: String,
        path: String,
        family: NativeProofFamily = .gpu0043
    ) throws {
        try requireString(
            evidence,
            key: "schema",
            equals: family.graphicsObservationSchema,
            path: "\(path).schema"
        )
        try requireDigest(
            try string(evidence, key: "manifest_sha256", path: "\(path).manifest_sha256"),
            equals: manifestSHA256,
            field: "\(path).manifest_sha256"
        )
        // The producer may omit this compatibility field, but when present
        // it remains part of the per-run identity fence and must be a string
        // matching the display run that loaded the descriptor.
        try requireOptionalString(evidence, key: "run_id", equals: runID, path: "\(path).run_id")
        try requireBool(evidence, key: "host_gpu", equals: true, path: "\(path).host_gpu")
        try requireBool(evidence, key: "angle_metal", equals: true, path: "\(path).angle_metal")
        _ = try string(evidence, key: "source", path: "\(path).source")
        _ = try string(evidence, key: "renderer", path: "\(path).renderer")
        _ = try string(evidence, key: "gpu_mode", path: "\(path).gpu_mode")
    }

    private static func nativeTransportSummary(
        from values: [String: Any],
        path: String,
        family: NativeProofFamily = .gpu0043
    ) throws -> [String: Any] {
        var synthetic = values
        synthetic["transport"] = "iosurface"
        synthetic["native"] = true
        // The external transport record intentionally has no pixel sample or
        // lease object.  The native proof and the five diagnostic artifacts
        // validate those observations separately; this synthetic wrapper is
        // only used to apply the exact fence/counter policy to the record.
        synthetic["pixel_sample_count"] = 1
        synthetic["nonzero_pixel_sample_count"] = 1
        synthetic["lease_lifecycle"] = [
            "status": "passed",
            "full_lease_gate_passed": true,
        ]
        _ = try reviewNativeIOSurfaceMetrics(synthetic, family: family)

        let keys = [
            "cpu_pixel_bytes_copied",
            "staging_bytes",
            "surface_frames",
            "acknowledgement_failures",
        ]
        var result: [String: Any] = [:]
        for key in keys {
            result[key] = try integer(values, key: key, path: "\(path).\(key)")
        }
        let directFenceKeys = ["fence_failures", "fence_timeouts", "unsignaled_slot_recycles"]
        if directFenceKeys.contains(where: { values[$0] != nil }) {
            for key in directFenceKeys {
                result[key] = try integer(values, key: key, path: "\(path).\(key)")
            }
        } else {
            result["global_fence_counters"] = try object(
                values,
                key: "global_fence_counters",
                path: "\(path).global_fence_counters"
            )
        }
        return result
    }

    private static func requireNativeTransportSummary(
        _ actual: [String: Any],
        equals expected: [String: Any],
        path: String,
        family: NativeProofFamily = .gpu0043
    ) throws {
        let directFenceKeys = ["fence_failures", "fence_timeouts", "unsignaled_slot_recycles"]
        let expectedUsesDirectFenceCounters = directFenceKeys.contains { expected[$0] != nil }
        let actualUsesDirectFenceCounters = directFenceKeys.contains { actual[$0] != nil }
        guard expectedUsesDirectFenceCounters == actualUsesDirectFenceCounters,
              (expected["global_fence_counters"] != nil) == (actual["global_fence_counters"] != nil) else {
            throw Error.runtimeProof("\(path) mixes or omits the \(family.label) fence-counter policy")
        }
        for key in [
            "cpu_pixel_bytes_copied",
            "staging_bytes",
            "surface_frames",
            "acknowledgement_failures",
            "fence_failures",
            "fence_timeouts",
            "unsignaled_slot_recycles",
        ] where expected[key] != nil {
            try requireInteger(
                actual,
                key: key,
                equals: try integer(expected, key: key, path: "\(path).expected.\(key)"),
                path: "\(path).\(key)"
            )
        }
        if let expectedGlobal = expected["global_fence_counters"] as? [String: Any] {
            let actualGlobal = try object(actual, key: "global_fence_counters", path: "\(path).global_fence_counters")
            try requireString(actualGlobal, key: "status", equals: "unavailable", path: "\(path).global_fence_counters.status")
            try requireString(actualGlobal, key: "scope", equals: family.transportScope, path: "\(path).global_fence_counters.scope")
            try requireString(
                actualGlobal,
                key: "reason",
                equals: try string(expectedGlobal, key: "reason", path: "\(path).expected.global_fence_counters.reason"),
                path: "\(path).global_fence_counters.reason"
            )
        }
    }

    private static func requireNativeTransportObservation(
        _ evidence: [String: Any],
        summary: [String: Any],
        runID: String,
        manifestSHA256: String,
        metalMetrics: [String: Any],
        surfaceMetrics: [String: Any],
        path: String,
        family: NativeProofFamily = .gpu0043
    ) throws {
        try requireString(
            evidence,
            key: "schema",
            equals: family.transportObservationSchema,
            path: "\(path).schema"
        )
        try requireDigest(
            try string(evidence, key: "manifest_sha256", path: "\(path).manifest_sha256"),
            equals: manifestSHA256,
            field: "\(path).manifest_sha256"
        )
        try requireOptionalString(evidence, key: "run_id", equals: runID, path: "\(path).run_id")
        try requireString(evidence, key: "scope", equals: family.transportScope, path: "\(path).scope")

        let transportSummary = try nativeTransportSummary(from: evidence, path: path, family: family)
        for key in [
            "cpu_pixel_bytes_copied",
            "staging_bytes",
            "surface_frames",
            "acknowledgement_failures",
        ] {
            try requireInteger(
                transportSummary,
                key: key,
                equals: try integer(
                    key == "cpu_pixel_bytes_copied"
                        ? metalMetrics
                        : key == "staging_bytes"
                            ? metalMetrics
                            : surfaceMetrics,
                    key: key == "cpu_pixel_bytes_copied"
                        ? "cpuPixelBytesCopied"
                        : key == "staging_bytes"
                            ? "stagingBytes"
                            : key == "surface_frames"
                                ? "frames"
                                : "acknowledgementFailures",
                    path: "\(path).bound.\(key)"
                ),
                path: "\(path).\(key)"
            )
        }

        let expectedSummary = try nativeTransportSummary(from: evidence, path: path, family: family)
        try requireNativeTransportSummary(summary, equals: expectedSummary, path: "\(path).transport_values", family: family)
    }

    private static func loadNativeObservationArtifacts(
        from diagnostics: [String: Any],
        candidate: PackageSnapshot,
        expectedIdentity: GPU0042ExecutionIdentity,
        runID: String,
        metalMetrics: [String: Any],
        surfaceMetrics: [String: Any],
        path: String,
        family: NativeProofFamily = .gpu0043
    ) throws -> NativeObservationArtifacts {
        func loadDescriptor(_ key: String, label: String) throws -> (path: String, sha256: String, object: [String: Any]) {
            let descriptor = try object(diagnostics, key: key, path: "\(path).\(key)")
            let artifact = try validatedGPU0042ProofDescriptor(
                descriptor,
                candidate: candidate,
                label: "\(path).\(key)"
            )
            return (
                path: artifact.url.path,
                sha256: digest(artifact.data),
                object: try jsonObject(artifact.data, label: label)
            )
        }

        let identityDescriptor = try loadDescriptor("identity_observation", label: "\(path).identity_observation")
        let identity = identityDescriptor.object
        try requireGPU0043IdentityObservation(
            identity,
            equals: expectedIdentity,
            runID: runID,
            manifestSHA256: candidate.manifestSHA256,
            path: "\(path).identity_observation"
            , family: family
        )
        let graphicsDescriptor = try loadDescriptor("graphics_observation", label: "\(path).graphics_observation")
        let graphics = graphicsDescriptor.object
        try requireGPU0043GraphicsObservation(
            graphics,
            runID: runID,
            manifestSHA256: candidate.manifestSHA256,
            path: "\(path).graphics_observation"
            , family: family
        )
        let transportDescriptor = try loadDescriptor("transport_observation", label: "\(path).transport_observation")
        let transportValues = try object(diagnostics, key: "transport_values", path: "\(path).transport_values")
        try requireNativeTransportObservation(
            transportDescriptor.object,
            summary: transportValues,
            runID: runID,
            manifestSHA256: candidate.manifestSHA256,
            metalMetrics: metalMetrics,
            surfaceMetrics: surfaceMetrics,
            path: "\(path).transport_observation"
            , family: family
        )

        return NativeObservationArtifacts(
            identity: identity,
            graphics: graphics,
            transport: transportDescriptor.object,
            transportValues: transportValues,
            identityPath: identityDescriptor.path,
            identitySHA256: identityDescriptor.sha256,
            graphicsPath: graphicsDescriptor.path,
            graphicsSHA256: graphicsDescriptor.sha256,
            transportPath: transportDescriptor.path,
            transportSHA256: transportDescriptor.sha256
        )
    }

    private static func loadGPU0042ObservedPackage(
        from proof: [String: Any],
        candidate: PackageSnapshot,
        label: String,
        verification: inout GPU0042VerificationTransaction
    ) throws -> PackageSnapshot {
        let packagePath = try string(proof, key: "package_path", path: "\(label).package_path")
        guard packagePath.hasPrefix("/") else {
            throw Error.runtimeProof("\(label).package_path must be an absolute package root")
        }
        let root = URL(fileURLWithPath: packagePath).standardizedFileURL
        guard !isSymbolicLink(root) else {
            throw Error.runtimeProof("\(label).package_path must not be a symbolic link")
        }
        let observed = try verification.load(root: root)
        guard observed.manifestSHA256.caseInsensitiveCompare(candidate.manifestSHA256) == .orderedSame,
              observed.manifest == candidate.manifest,
              observed.inventory == candidate.inventory else {
            throw Error.runtimeProof("\(label).package_path does not contain the candidate package")
        }
        return observed
    }

    private static func parseNativeLifecycleRunIdentity(
        from run: [String: Any],
        proof: [String: Any],
        path: String,
        family: NativeProofFamily = .gpu0042
    ) throws -> GPU0042LifecycleRunIdentity {
        let identity = try object(run, key: "identity", path: "\(path).identity")
        let declaredRunID = try string(run, key: "run_id", path: "\(path).run_id")
        try requireString(
            identity,
            key: "schema",
            equals: family.lifecycleRunIdentitySchema,
            path: "\(path).identity.schema"
        )
        try requireBool(
            identity,
            key: "identity_fence_verified",
            equals: true,
            path: "\(path).identity.identity_fence_verified"
        )
        let runID = try string(identity, key: "run_id", path: "\(path).identity.run_id")
        let instanceID = try string(identity, key: "instance_id", path: "\(path).identity.instance_id")
        let session = try object(proof, key: "session", path: "\(path).proof.session")
        let boot = try object(proof, key: "boot", path: "\(path).proof.boot")
        let sessionEpoch = try string(session, key: "epoch", path: "\(path).proof.session.epoch")
        let bootID = try string(boot, key: "boot_id", path: "\(path).proof.boot.boot_id")
        let surfaceServerPID = try integer(session, key: "surface_server_pid", path: "\(path).proof.session.surface_server_pid")
        let processID = try integer(session, key: "process_id", path: "\(path).proof.session.process_id")
        guard processID == surfaceServerPID else {
            throw Error.runtimeProof("\(path).proof.session process identity is inconsistent")
        }
        let surfaceServiceName = try string(session, key: "surface_service_name", path: "\(path).proof.session.surface_service_name")
        try requireString(identity, key: "run_id", equals: declaredRunID, path: "\(path).identity.run_id")
        try requireString(identity, key: "instance_id", equals: instanceID, path: "\(path).identity.instance_id")
        try requireString(identity, key: "session_epoch", equals: sessionEpoch, path: "\(path).identity.session_epoch")
        try requireString(identity, key: "boot_id", equals: bootID, path: "\(path).identity.boot_id")
        try requireInteger(identity, key: "surface_server_pid", equals: surfaceServerPID, path: "\(path).identity.surface_server_pid")
        try requireString(identity, key: "surface_service_name", equals: surfaceServiceName, path: "\(path).identity.surface_service_name")
        try requireString(proof, key: "instance_id", equals: instanceID, path: "\(path).proof.instance_id")
        return GPU0042LifecycleRunIdentity(
            runID: runID,
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: bootID,
            surfaceServerPID: surfaceServerPID,
            surfaceServiceName: surfaceServiceName
        )
    }

    private static func requireNativeExecutionIdentity(
        _ object: [String: Any],
        equals expected: GPU0042ExecutionIdentity,
        runID: String,
        path: String,
        family: NativeProofFamily = .gpu0042
    ) throws {
        try requireString(object, key: "schema", equals: family.displayRunIdentitySchema, path: "\(path).schema")
        try requireBool(object, key: "identity_fence_verified", equals: true, path: "\(path).identity_fence_verified")
        try requireString(object, key: "run_id", equals: runID, path: "\(path).run_id")
        try requireInteger(object, key: "engine_pid", equals: expected.enginePID, path: "\(path).engine_pid")
        try requireInteger(object, key: "engine_pidversion", equals: expected.enginePIDVersion, path: "\(path).engine_pidversion")
        try requireInteger(object, key: "player_pid", equals: expected.playerPID, path: "\(path).player_pid")
        try requireInteger(object, key: "player_pidversion", equals: expected.playerPIDVersion, path: "\(path).player_pidversion")
        try requireString(object, key: "session_epoch", equals: expected.sessionEpoch, path: "\(path).session_epoch")
        try requireString(object, key: "boot_id", equals: expected.bootID, path: "\(path).boot_id")
        try requireString(object, key: "surface_service_name", equals: expected.surfaceServiceName, path: "\(path).surface_service_name")
    }

    private static func loadGPU0042NativeDiagnosticArtifacts(
        from native: [String: Any],
        candidate: PackageSnapshot
    ) throws -> GPU0042NativeDiagnosticArtifacts {
        let receiptDescriptor = try object(
            native,
            key: "native_diagnostic_receipt",
            path: "gpu0042_native.native_diagnostic_receipt"
        )
        let verificationDescriptor = try object(
            native,
            key: "native_diagnostic_verification",
            path: "gpu0042_native.native_diagnostic_verification"
        )
        let rawCorrectnessDescriptor = try object(
            native,
            key: "raw_correctness",
            path: "gpu0042_native.raw_correctness"
        )
        let metalDescriptor = try object(
            native,
            key: "host_metal_metrics",
            path: "gpu0042_native.host_metal_metrics"
        )
        let surfaceDescriptor = try object(
            native,
            key: "host_surface_metrics",
            path: "gpu0042_native.host_surface_metrics"
        )
        let receiptPath = try string(
            receiptDescriptor,
            key: "path",
            path: "gpu0042_native.native_diagnostic_receipt.path"
        )
        let receiptSHA256 = try string(
            receiptDescriptor,
            key: "sha256",
            path: "gpu0042_native.native_diagnostic_receipt.sha256"
        ).lowercased()
        let verificationPath = try string(
            verificationDescriptor,
            key: "path",
            path: "gpu0042_native.native_diagnostic_verification.path"
        )
        let verificationSHA256 = try string(
            verificationDescriptor,
            key: "sha256",
            path: "gpu0042_native.native_diagnostic_verification.sha256"
        ).lowercased()
        let rawCorrectnessPath = try string(
            rawCorrectnessDescriptor,
            key: "path",
            path: "gpu0042_native.raw_correctness.path"
        )
        let rawCorrectnessSHA256 = try string(
            rawCorrectnessDescriptor,
            key: "sha256",
            path: "gpu0042_native.raw_correctness.sha256"
        ).lowercased()
        let metalMetricsPath = try string(
            metalDescriptor,
            key: "path",
            path: "gpu0042_native.host_metal_metrics.path"
        )
        let metalMetricsSHA256 = try string(
            metalDescriptor,
            key: "sha256",
            path: "gpu0042_native.host_metal_metrics.sha256"
        ).lowercased()
        let surfaceMetricsPath = try string(
            surfaceDescriptor,
            key: "path",
            path: "gpu0042_native.host_surface_metrics.path"
        )
        let surfaceMetricsSHA256 = try string(
            surfaceDescriptor,
            key: "sha256",
            path: "gpu0042_native.host_surface_metrics.sha256"
        ).lowercased()

        let receiptURL = try validatedExternalArtifactURL(
            receiptPath,
            candidate: candidate,
            label: "GPU0042 native diagnostic receipt"
        )
        let verificationURL = try validatedExternalArtifactURL(
            verificationPath,
            candidate: candidate,
            label: "GPU0042 native diagnostic verification"
        )
        let rawCorrectnessURL = try validatedExternalArtifactURL(
            rawCorrectnessPath,
            candidate: candidate,
            label: "GPU0042 raw IOSurface correctness report"
        )
        let metalMetricsURL = try validatedExternalArtifactURL(
            metalMetricsPath,
            candidate: candidate,
            label: "GPU0042 host Metal metrics"
        )
        let surfaceMetricsURL = try validatedExternalArtifactURL(
            surfaceMetricsPath,
            candidate: candidate,
            label: "GPU0042 host IOSurface metrics"
        )
        let receiptData = try boundedData(at: receiptURL, label: "GPU0042 native diagnostic receipt")
        let verificationData = try boundedData(at: verificationURL, label: "GPU0042 native diagnostic verification")
        let rawCorrectnessData = try boundedData(at: rawCorrectnessURL, label: "GPU0042 raw IOSurface correctness report")
        let metalMetricsData = try boundedData(at: metalMetricsURL, label: "GPU0042 host Metal metrics")
        let surfaceMetricsData = try boundedData(at: surfaceMetricsURL, label: "GPU0042 host IOSurface metrics")
        try requireDigest(
            digest(receiptData),
            equals: receiptSHA256,
            field: "gpu0042_native.native_diagnostic_receipt.sha256"
        )
        try requireDigest(
            digest(verificationData),
            equals: verificationSHA256,
            field: "gpu0042_native.native_diagnostic_verification.sha256"
        )
        try requireDigest(
            digest(rawCorrectnessData),
            equals: rawCorrectnessSHA256,
            field: "gpu0042_native.raw_correctness.sha256"
        )
        try requireDigest(
            digest(metalMetricsData),
            equals: metalMetricsSHA256,
            field: "gpu0042_native.host_metal_metrics.sha256"
        )
        try requireDigest(
            digest(surfaceMetricsData),
            equals: surfaceMetricsSHA256,
            field: "gpu0042_native.host_surface_metrics.sha256"
        )

        return GPU0042NativeDiagnosticArtifacts(
            receipt: try jsonObject(receiptData, label: "GPU0042 native diagnostic receipt"),
            verification: try jsonObject(verificationData, label: "GPU0042 native diagnostic verification"),
            rawCorrectness: try jsonObject(rawCorrectnessData, label: "GPU0042 raw IOSurface correctness report"),
            receiptPath: receiptPath,
            verificationPath: verificationPath,
            rawCorrectnessPath: rawCorrectnessPath,
            metalMetricsPath: metalMetricsPath,
            surfaceMetricsPath: surfaceMetricsPath,
            receiptSHA256: receiptSHA256,
            verificationSHA256: verificationSHA256,
            rawCorrectnessSHA256: rawCorrectnessSHA256,
            metalMetrics: try jsonObject(metalMetricsData, label: "GPU0042 host Metal metrics"),
            surfaceMetrics: try jsonObject(surfaceMetricsData, label: "GPU0042 host IOSurface metrics"),
            metalMetricsSHA256: metalMetricsSHA256,
            surfaceMetricsSHA256: surfaceMetricsSHA256
        )
    }

    private static func validateGPU0042NativeDiagnosticArtifacts(
        _ artifacts: GPU0042NativeDiagnosticArtifacts,
        expectedServerPID: Int,
        expectedServiceName: String
    ) throws {
        let receipt = artifacts.receipt
        try requireString(
            receipt,
            key: "schema",
            equals: "meomeoplayer.iosurface-native-diagnostic-receipt.v3",
            path: "native_diagnostic_receipt.schema"
        )
        try requireString(receipt, key: "status", equals: "valid", path: "native_diagnostic_receipt.status")
        if let error = receipt["error"], !(error is NSNull) {
            throw Error.runtimeProof("native diagnostic receipt contains an error")
        }
        let checker = try object(receipt, key: "checker", path: "native_diagnostic_receipt.checker")
        try requireString(checker, key: "status", equals: "valid", path: "native_diagnostic_receipt.checker.status")
        try requireInteger(checker, key: "returncode", equals: 0, path: "native_diagnostic_receipt.checker.returncode")
        let helper = try object(receipt, key: "helper", path: "native_diagnostic_receipt.helper")
        try requireInteger(helper, key: "returncode", equals: 0, path: "native_diagnostic_receipt.helper.returncode")

        let validation = try object(receipt, key: "native_validation", path: "native_diagnostic_receipt.native_validation")
        try requireInteger(validation, key: "frame_count", equals: 19, path: "native_diagnostic_receipt.native_validation.frame_count")
        try requireInteger(validation, key: "distinct_barcode_ids", equals: 19, path: "native_diagnostic_receipt.native_validation.distinct_barcode_ids")
        try requireInteger(validation, key: "raw_artifact_count", equals: 19, path: "native_diagnostic_receipt.native_validation.raw_artifact_count")
        try requireInteger(validation, key: "marker_failure_count", equals: 0, path: "native_diagnostic_receipt.native_validation.marker_failure_count")
        try requireString(validation, key: "pixel_evidence", equals: "marker_validated", path: "native_diagnostic_receipt.native_validation.pixel_evidence")
        let held = try object(validation, key: "held_frame", path: "native_diagnostic_receipt.native_validation.held_frame")
        try requireBool(held, key: "attempted", equals: true, path: "native_diagnostic_receipt.native_validation.held_frame.attempted")
        try requireString(held, key: "status", equals: "valid", path: "native_diagnostic_receipt.native_validation.held_frame.status")
        try requireBool(held, key: "unchanged_before_ack", equals: true, path: "native_diagnostic_receipt.native_validation.held_frame.unchanged_before_ack")
        try requireBool(held, key: "producer_advanced", equals: true, path: "native_diagnostic_receipt.native_validation.held_frame.producer_advanced")
        let competingFrames = try integer(held, key: "competing_frames", path: "native_diagnostic_receipt.native_validation.held_frame.competing_frames")
        guard competingFrames >= 3 else {
            throw Error.runtimeProof("native diagnostic held-frame proof observed fewer than three competing frames")
        }
        let lease = try object(validation, key: "lease_lifecycle", path: "native_diagnostic_receipt.native_validation.lease_lifecycle")
        try requireString(lease, key: "status", equals: "passed", path: "native_diagnostic_receipt.native_validation.lease_lifecycle.status")
        try requireBool(lease, key: "full_lease_gate_passed", equals: true, path: "native_diagnostic_receipt.native_validation.lease_lifecycle.full_lease_gate_passed")
        let acceptance = try object(receipt, key: "acceptance", path: "native_diagnostic_receipt.acceptance")
        let acceptanceLease = try object(acceptance, key: "lease_lifecycle", path: "native_diagnostic_receipt.acceptance.lease_lifecycle")
        try requireString(acceptanceLease, key: "status", equals: "passed", path: "native_diagnostic_receipt.acceptance.lease_lifecycle.status")
        try requireBool(acceptanceLease, key: "full_lease_gate_passed", equals: true, path: "native_diagnostic_receipt.acceptance.lease_lifecycle.full_lease_gate_passed")
        try requireString(acceptance, key: "pixel_transport", equals: "valid", path: "native_diagnostic_receipt.acceptance.pixel_transport")

        let plan = try object(receipt, key: "plan", path: "native_diagnostic_receipt.plan")
        let bounded = try object(plan, key: "bounded_diagnostic", path: "native_diagnostic_receipt.plan.bounded_diagnostic")
        try requireInteger(bounded, key: "frames", equals: 19, path: "native_diagnostic_receipt.plan.bounded_diagnostic.frames")
        try requireInteger(bounded, key: "bursts", equals: 3, path: "native_diagnostic_receipt.plan.bounded_diagnostic.bursts")
        try requireInteger(bounded, key: "competitor_frames", equals: 3, path: "native_diagnostic_receipt.plan.bounded_diagnostic.competitor_frames")
        try requireInteger(bounded, key: "timeout_ms", equals: 1500, path: "native_diagnostic_receipt.plan.bounded_diagnostic.timeout_ms")
        try requireInteger(bounded, key: "no_frame_retries", equals: 600, path: "native_diagnostic_receipt.plan.bounded_diagnostic.no_frame_retries")
        try requireBool(bounded, key: "allow_marker_failures", equals: false, path: "native_diagnostic_receipt.plan.bounded_diagnostic.allow_marker_failures")
        try requireBool(bounded, key: "held_frame_check", equals: true, path: "native_diagnostic_receipt.plan.bounded_diagnostic.held_frame_check")
        try requireString(bounded, key: "raw_readback", equals: "one IOSurfaceLock/read-only copy per returned frame; timing excluded", path: "native_diagnostic_receipt.plan.bounded_diagnostic.raw_readback")
        let inputs = try object(plan, key: "inputs", path: "native_diagnostic_receipt.plan.inputs")
        try requireInteger(inputs, key: "expected_server_pid", equals: expectedServerPID, path: "native_diagnostic_receipt.plan.inputs.expected_server_pid")
        try requireString(inputs, key: "surface_service_name", equals: expectedServiceName, path: "native_diagnostic_receipt.plan.inputs.surface_service_name")
        let safety = try object(plan, key: "safety", path: "native_diagnostic_receipt.plan.safety")
        for key in ["calls_legacy_get_screenshot", "diagnostic_readback_excluded_from_performance", "iosurface_ids_or_mach_port_names_emitted", "launches_player", "launches_vm", "software_rendering_allowed", "starts_adb", "stops_vm"] {
            let expected = key == "diagnostic_readback_excluded_from_performance"
            try requireBool(safety, key: key, equals: expected, path: "native_diagnostic_receipt.plan.safety.\(key)")
        }

        let verification = artifacts.verification
        try requireString(
            verification,
            key: "schema",
            equals: "meomeoplayer.iosurface-correctness-verification.v3",
            path: "native_diagnostic_verification.schema"
        )
        try requireString(verification, key: "status", equals: "valid", path: "native_diagnostic_verification.status")
        try requireString(verification, key: "transport", equals: "native-iosurface-mach-send-right", path: "native_diagnostic_verification.transport")
        try requireInteger(verification, key: "frame_count", equals: 19, path: "native_diagnostic_verification.frame_count")
        try requireInteger(verification, key: "valid_frame_count", equals: 19, path: "native_diagnostic_verification.valid_frame_count")
        try requireInteger(verification, key: "marker_failure_count", equals: 0, path: "native_diagnostic_verification.marker_failure_count")
        try requireEmptyArray(verification, key: "errors", path: "native_diagnostic_verification.errors")
        try requireString(verification, key: "readback_scope", equals: "diagnostic_only", path: "native_diagnostic_verification.readback_scope")
        try requireString(verification, key: "timing_scope", equals: "excluded_from_performance_measurement", path: "native_diagnostic_verification.timing_scope")
        let verificationLease = try object(verification, key: "lease_lifecycle", path: "native_diagnostic_verification.lease_lifecycle")
        try requireString(verificationLease, key: "status", equals: "passed", path: "native_diagnostic_verification.lease_lifecycle.status")
        try requireBool(verificationLease, key: "full_lease_gate_passed", equals: true, path: "native_diagnostic_verification.lease_lifecycle.full_lease_gate_passed")
        try requireInteger(verification, key: "server_pid", equals: expectedServerPID, path: "native_diagnostic_verification.server_pid")
        try requireInteger(verification, key: "server_pidversion", equals: try integer(inputs, key: "expected_server_pidversion", path: "native_diagnostic_receipt.plan.inputs.expected_server_pidversion"), path: "native_diagnostic_verification.server_pidversion")

        let rawCorrectness = artifacts.rawCorrectness
        try requireString(
            rawCorrectness,
            key: "schema",
            equals: gpu0042RawCorrectnessSchema,
            path: "raw_correctness.schema"
        )
        try requireString(
            rawCorrectness,
            key: "transport",
            equals: "native-iosurface-mach-send-right",
            path: "raw_correctness.transport"
        )
        try requireString(
            rawCorrectness,
            key: "readback_scope",
            equals: "diagnostic_only",
            path: "raw_correctness.readback_scope"
        )
        try requireString(
            rawCorrectness,
            key: "timing_scope",
            equals: "excluded_from_performance_measurement",
            path: "raw_correctness.timing_scope"
        )
        try requireInteger(rawCorrectness, key: "server_pid", equals: expectedServerPID, path: "raw_correctness.server_pid")
        try requireInteger(
            rawCorrectness,
            key: "server_pidversion",
            equals: try integer(inputs, key: "expected_server_pidversion", path: "native_diagnostic_receipt.plan.inputs.expected_server_pidversion"),
            path: "raw_correctness.server_pidversion"
        )
        try requireString(rawCorrectness, key: "pixel_evidence", equals: "marker_validated", path: "raw_correctness.pixel_evidence")
        try requireInteger(rawCorrectness, key: "marker_failure_count", equals: 0, path: "raw_correctness.marker_failure_count")
        try requireEmptyArray(rawCorrectness, key: "errors", path: "raw_correctness.errors")
        let rawFrames = try array(rawCorrectness, key: "frames", path: "raw_correctness.frames")
        guard rawFrames.count == 19 else {
            throw Error.runtimeProof("raw_correctness.frames must contain exactly 19 frames")
        }
        let rawHeldFrame = try object(rawCorrectness, key: "held_frame", path: "raw_correctness.held_frame")
        try requireString(rawHeldFrame, key: "status", equals: "valid", path: "raw_correctness.held_frame.status")
        try requireBool(rawHeldFrame, key: "unchanged_before_ack", equals: true, path: "raw_correctness.held_frame.unchanged_before_ack")
        try requireBool(rawHeldFrame, key: "producer_advanced", equals: true, path: "raw_correctness.held_frame.producer_advanced")

        let metal = artifacts.metalMetrics
        try requireInteger(metal, key: "schema", equals: 1, path: "host_metal_metrics.schema")
        let metalGeneration = try integer(metal, key: "generation", path: "host_metal_metrics.generation")
        guard metalGeneration > 0 else {
            throw Error.runtimeProof("host Metal metrics generation must be positive")
        }
        try requireString(metal, key: "actualUploadMode", equals: "iosurface", path: "host_metal_metrics.actualUploadMode")
        try requireInteger(metal, key: "cpuPixelBytesCopied", equals: 0, path: "host_metal_metrics.cpuPixelBytesCopied")
        try requireInteger(metal, key: "stagingBytes", equals: 0, path: "host_metal_metrics.stagingBytes")
        try requireInteger(metal, key: "errors", equals: 0, path: "host_metal_metrics.errors")
        try requireInteger(metal, key: "drawRetryExhausted", equals: 0, path: "host_metal_metrics.drawRetryExhausted")
        try requireInteger(metal, key: "drawableUnavailable", equals: 0, path: "host_metal_metrics.drawableUnavailable")
        guard try integer(metal, key: "received", path: "host_metal_metrics.received") > 0,
              try integer(metal, key: "presented", path: "host_metal_metrics.presented") > 0,
              try integer(metal, key: "uniqueContentPresented", path: "host_metal_metrics.uniqueContentPresented") > 0 else {
            throw Error.runtimeProof("host Metal metrics do not bind a positive presented frame")
        }

        let surface = artifacts.surfaceMetrics
        try requireInteger(surface, key: "schema", equals: 2, path: "host_surface_metrics.schema")
        try requireString(surface, key: "serviceName", equals: expectedServiceName, path: "host_surface_metrics.serviceName")
        let surfaceGeneration = try string(surface, key: "metricsGeneration", path: "host_surface_metrics.metricsGeneration")
        guard !surfaceGeneration.isEmpty else {
            throw Error.runtimeProof("host IOSurface metrics generation must be non-empty")
        }
        try requireInteger(surface, key: "expectedServerPID", equals: expectedServerPID, path: "host_surface_metrics.expectedServerPID")
        try requireInteger(surface, key: "errors", equals: 0, path: "host_surface_metrics.errors")
        try requireInteger(surface, key: "acknowledgementFailures", equals: 0, path: "host_surface_metrics.acknowledgementFailures")
        guard try integer(surface, key: "frames", path: "host_surface_metrics.frames") > 0 else {
            throw Error.runtimeProof("host IOSurface metrics do not bind a positive frame count")
        }
        let acknowledgements = try integer(surface, key: "acknowledgements", path: "host_surface_metrics.acknowledgements")
        guard acknowledgements > 0 else {
            throw Error.runtimeProof("host IOSurface metrics contain no acknowledged frames")
        }
    }

    private static func parseGPU0042ExecutionIdentity(
        _ object: [String: Any],
        path: String,
        family: NativeProofFamily = .gpu0042,
        expectedRunID: String? = nil
    ) throws -> GPU0042ExecutionIdentity {
        if family.usesNativeV3Observers {
            try requireString(
                object,
                key: "schema",
                equals: family.displayRunIdentitySchema,
                path: "\(path).schema"
            )
            try requireBool(
                object,
                key: "identity_fence_verified",
                equals: true,
                path: "\(path).identity_fence_verified"
            )
            if let expectedRunID {
                try requireString(object, key: "run_id", equals: expectedRunID, path: "\(path).run_id")
            } else {
                _ = try string(object, key: "run_id", path: "\(path).run_id")
            }
        }
        let enginePID = try integer(object, key: "engine_pid", path: "\(path).engine_pid")
        let enginePIDVersion = try integer(object, key: "engine_pidversion", path: "\(path).engine_pidversion")
        let playerPID = try integer(object, key: "player_pid", path: "\(path).player_pid")
        let playerPIDVersion = try integer(object, key: "player_pidversion", path: "\(path).player_pidversion")
        guard enginePID > 0, enginePIDVersion > 0, playerPID > 0, playerPIDVersion > 0 else {
            throw Error.runtimeProof("\(path) must contain positive process identities")
        }
        return GPU0042ExecutionIdentity(
            enginePID: enginePID,
            enginePIDVersion: enginePIDVersion,
            playerPID: playerPID,
            playerPIDVersion: playerPIDVersion,
            sessionEpoch: try string(object, key: "session_epoch", path: "\(path).session_epoch"),
            bootID: try string(object, key: "boot_id", path: "\(path).boot_id"),
            surfaceServiceName: try string(object, key: "surface_service_name", path: "\(path).surface_service_name")
        )
    }

    /// Compare an execution envelope's first-run descriptors with the
    /// already loaded native proof.  The proof files are intentionally not
    /// read a second time: the first load has already hashed and parsed the
    /// bytes, and matching path/digest descriptors binds the envelope to that
    /// immutable in-memory observation for this review transaction.
    private static func requireMatchingGPU0042NativeDiagnosticDescriptorValues(
        _ expected: GPU0042NativeDiagnosticArtifacts,
        from actual: [String: Any],
        path: String
    ) throws {
        let values: [(String, String, String, String)] = [
            ("native_diagnostic_receipt", expected.receiptPath, expected.receiptSHA256, "receipt"),
            ("native_diagnostic_verification", expected.verificationPath, expected.verificationSHA256, "verification"),
            ("raw_correctness", expected.rawCorrectnessPath, expected.rawCorrectnessSHA256, "raw_correctness"),
            ("host_metal_metrics", expected.metalMetricsPath, expected.metalMetricsSHA256, "host_metal_metrics"),
            ("host_surface_metrics", expected.surfaceMetricsPath, expected.surfaceMetricsSHA256, "host_surface_metrics"),
        ]
        for (key, expectedPath, expectedDigest, name) in values {
            let descriptor = try object(actual, key: key, path: "\(path).\(key)")
            let actualPath = try string(descriptor, key: "path", path: "\(path).\(key).path")
            guard URL(fileURLWithPath: expectedPath).standardizedFileURL.path ==
                    URL(fileURLWithPath: actualPath).standardizedFileURL.path else {
                throw Error.runtimeProof("\(path).\(name).path does not match the proof descriptor")
            }
            let actualDigest = try string(descriptor, key: "sha256", path: "\(path).\(key).sha256").lowercased()
            guard actualDigest == expectedDigest else {
                throw Error.runtimeProof("\(path).\(name).sha256 does not match the proof descriptor")
            }
        }
    }

    private static func loadNativeExecutionEnvelope(
        from native: [String: Any],
        proof: [String: Any],
        proofPath: String,
        candidate: PackageSnapshot,
        firstArtifacts: GPU0042NativeDiagnosticArtifacts,
        family: NativeProofFamily = .gpu0042,
        expectedRunID: String? = nil
    ) throws -> GPU0042ExecutionEnvelope {
        let descriptor = try object(
            native,
            key: "execution_envelope",
            path: "\(family.nativeKey).execution_envelope"
        )
        let path = try string(descriptor, key: "path", path: "\(family.nativeKey).execution_envelope.path")
        let expectedSHA256 = try string(descriptor, key: "sha256", path: "\(family.nativeKey).execution_envelope.sha256")
        let envelopeURL = try validatedExternalArtifactURL(
            path,
            candidate: candidate,
            label: "\(family.label) native execution envelope"
        )
        let envelopeData = try boundedData(at: envelopeURL, label: "\(family.label) native execution envelope")
        try requireDigest(
            digest(envelopeData),
            equals: expectedSHA256,
            field: "\(family.nativeKey).execution_envelope.sha256"
        )
        let envelope = try jsonObject(envelopeData, label: "\(family.label) native execution envelope")
        try requireString(
            envelope,
            key: "schema",
            equals: family.executionEnvelopeSchema,
            path: "\(family.nativeKey).execution_envelope.schema"
        )
        try requireDigest(
            try string(envelope, key: "candidate_manifest_sha256", path: "\(family.nativeKey).execution_envelope.candidate_manifest_sha256"),
            equals: candidate.manifestSHA256,
            field: "\(family.nativeKey).execution_envelope.candidate_manifest_sha256"
        )
        let proofPackagePath = try string(proof, key: "package_path", path: "package_path")
        try requirePath(
            envelope,
            key: "proof_path",
            equals: proofPath,
            path: "\(family.nativeKey).execution_envelope.proof_path"
        )
        try requirePath(
            envelope,
            key: "package_path",
            equals: proofPackagePath,
            path: "\(family.nativeKey).execution_envelope.package_path"
        )

        let observer = try object(
            envelope,
            key: "observer_identity",
            path: "\(family.nativeKey).execution_envelope.observer_identity"
        )
        try requireString(
            observer,
            key: "schema",
            equals: family.observerIdentitySchema,
            path: "\(family.nativeKey).execution_envelope.observer_identity.schema"
        )
        try requireString(
            observer,
            key: "source",
            equals: "native-runtime-observer",
            path: "\(family.nativeKey).execution_envelope.observer_identity.source"
        )
        try requireBool(
            observer,
            key: "identity_fence_verified",
            equals: true,
            path: "\(family.nativeKey).execution_envelope.observer_identity.identity_fence_verified"
        )

        let first = try object(envelope, key: "first", path: "\(family.nativeKey).execution_envelope.first")
        let second = try object(envelope, key: "second", path: "\(family.nativeKey).execution_envelope.second")
        let firstIdentity = try parseGPU0042ExecutionIdentity(
            try object(first, key: "identity", path: "\(family.nativeKey).execution_envelope.first.identity"),
            path: "\(family.nativeKey).execution_envelope.first.identity",
            family: family,
            expectedRunID: expectedRunID
        )
        let secondIdentity = try parseGPU0042ExecutionIdentity(
            try object(second, key: "identity", path: "\(family.nativeKey).execution_envelope.second.identity"),
            path: "\(family.nativeKey).execution_envelope.second.identity",
            family: family,
            expectedRunID: expectedRunID
        )
        guard firstIdentity.sessionEpoch != secondIdentity.sessionEpoch else {
            throw Error.runtimeProof("\(family.label) restart identities reuse the same session epoch")
        }
        if family.usesNativeV3Observers, firstIdentity.bootID == secondIdentity.bootID {
            throw Error.runtimeProof("\(family.label) restart identities reuse the same boot ID")
        }
        guard firstIdentity.enginePID != secondIdentity.enginePID ||
              firstIdentity.enginePIDVersion != secondIdentity.enginePIDVersion else {
            throw Error.runtimeProof("\(family.label) restart identities reuse the same engine PID identity")
        }
        guard firstIdentity.playerPID != secondIdentity.playerPID ||
              firstIdentity.playerPIDVersion != secondIdentity.playerPIDVersion else {
            throw Error.runtimeProof("\(family.label) restart identities reuse the same player PID identity")
        }

        let observerFirst = try parseGPU0042ExecutionIdentity(
            try object(observer, key: "first", path: "\(family.nativeKey).execution_envelope.observer_identity.first"),
            path: "\(family.nativeKey).execution_envelope.observer_identity.first",
            family: family,
            expectedRunID: expectedRunID
        )
        let observerSecond = try parseGPU0042ExecutionIdentity(
            try object(observer, key: "second", path: "\(family.nativeKey).execution_envelope.observer_identity.second"),
            path: "\(family.nativeKey).execution_envelope.observer_identity.second",
            family: family,
            expectedRunID: expectedRunID
        )
        guard observerFirst == firstIdentity, observerSecond == secondIdentity else {
            throw Error.runtimeProof("\(family.label) observer identity does not match the execution identities")
        }

        let firstDiagnostics = try object(
            first,
            key: "diagnostics",
            path: "\(family.nativeKey).execution_envelope.first.diagnostics"
        )
        let secondDiagnostics = try object(
            second,
            key: "diagnostics",
            path: "\(family.nativeKey).execution_envelope.second.diagnostics"
        )
        try requireMatchingGPU0042NativeDiagnosticDescriptorValues(
            firstArtifacts,
            from: firstDiagnostics,
            path: "\(family.nativeKey).execution_envelope.first.diagnostics"
        )
        if family.usesNativeV3Observers {
            guard let expectedRunID else {
                throw Error.runtimeProof("\(family.label) execution envelope requires a display run ID")
            }
            let firstObservations = try loadNativeObservationArtifacts(
                from: firstDiagnostics,
                candidate: candidate,
                expectedIdentity: firstIdentity,
                runID: expectedRunID,
                metalMetrics: firstArtifacts.metalMetrics,
                surfaceMetrics: firstArtifacts.surfaceMetrics,
                path: "\(family.nativeKey).execution_envelope.first.diagnostics",
                family: family
            )
            let iosurface = try object(native, key: "iosurface", path: "\(family.nativeKey).iosurface")
            let nativeSummary = try nativeTransportSummary(from: iosurface, path: "\(family.nativeKey).iosurface", family: family)
            try requireNativeTransportSummary(
                firstObservations.transportValues,
                equals: nativeSummary,
                path: "\(family.nativeKey).execution_envelope.first.diagnostics.transport_values",
                family: family
            )
        }
        let secondArtifacts = try loadGPU0042NativeDiagnosticArtifacts(
            from: secondDiagnostics,
            candidate: candidate
        )
        try validateGPU0042NativeDiagnosticArtifacts(
            secondArtifacts,
            expectedServerPID: secondIdentity.enginePID,
            expectedServiceName: secondIdentity.surfaceServiceName
        )
        if family.usesNativeV3Observers {
            guard let expectedRunID else {
                throw Error.runtimeProof("\(family.label) execution envelope requires a display run ID")
            }
            _ = try loadNativeObservationArtifacts(
                from: secondDiagnostics,
                candidate: candidate,
                expectedIdentity: secondIdentity,
                runID: expectedRunID,
                metalMetrics: secondArtifacts.metalMetrics,
                surfaceMetrics: secondArtifacts.surfaceMetrics,
                path: "\(family.nativeKey).execution_envelope.second.diagnostics",
                family: family
            )
        }
        return GPU0042ExecutionEnvelope(
            sha256: expectedSHA256.lowercased(),
            firstIdentity: firstIdentity,
            secondIdentity: secondIdentity,
            firstArtifacts: firstArtifacts,
            secondArtifacts: secondArtifacts
        )
    }

#if DEBUG
    /// Focused contract hook for the GPU0042 proof tests.  It exercises the
    /// same external-envelope and second-run artifact loader as production,
    /// without requiring a full package review or a live guest session.
    internal static func validateGPU0042ExecutionEnvelopeForTesting(
        at url: URL,
        candidate: PackageSnapshot
    ) throws {
        let proofData = try boundedData(at: url.standardizedFileURL, label: "GPU0042 native proof")
        guard let proof = try JSONSerialization.jsonObject(
            with: proofData,
            options: [.fragmentsAllowed]
        ) as? [String: Any] else {
            throw Error.runtimeProof("GPU0042 native proof top-level value is not an object")
        }
        let native = try object(proof, key: "gpu0042_native", path: "gpu0042_native")
        let firstArtifacts = try loadGPU0042NativeDiagnosticArtifacts(from: native, candidate: candidate)
        let firstIdentity = try parseGPU0042ExecutionIdentity(
            try object(native, key: "identity", path: "gpu0042_native.identity"),
            path: "gpu0042_native.identity"
        )
        try validateGPU0042NativeDiagnosticArtifacts(
            firstArtifacts,
            expectedServerPID: firstIdentity.enginePID,
            expectedServiceName: firstIdentity.surfaceServiceName
        )
        let envelope = try loadNativeExecutionEnvelope(
            from: native,
            proof: proof,
            proofPath: url.standardizedFileURL.path,
            candidate: candidate,
            firstArtifacts: firstArtifacts
        )
        guard envelope.firstIdentity == firstIdentity else {
            throw Error.runtimeProof("GPU0042 execution envelope first identity does not match the proof")
        }
    }

    /// Validate the versioned component-run join used by the GPU0042 proof
    /// bundle.  The test hook intentionally skips only the expensive managed
    /// package/lifecycle checks; it still reads every external descriptor,
    /// native diagnostic, execution identity, and cross-run relationship.
    /// Production reviewGPU0042 always uses the strict package path.
    internal static func validateGPU0042ProofBundleForTesting(
        at url: URL,
        candidate: PackageSnapshot,
        backendSHA256: String
    ) throws {
        var verification = GPU0042VerificationTransaction()
        _ = try reviewGPU0042ProofBundle(
            at: url,
            candidate: candidate,
            backendSHA256: backendSHA256,
            verification: &verification,
            validatePackageContents: false
        )
    }

    /// Focused contract hook for GPU0043 proof-bundle tests.  It skips only
    /// the expensive package/lifecycle contents pass; outer family schema,
    /// external artifact fencing, and native proof validation remain strict.
    internal static func validateGPU0043ProofBundleForTesting(
        at url: URL,
        candidate: PackageSnapshot,
        backendSHA256: String
    ) throws {
        var verification = GPU0042VerificationTransaction()
        _ = try reviewGPU0043ProofBundle(
            at: url,
            candidate: candidate,
            backendSHA256: backendSHA256,
            verification: &verification,
            validatePackageContents: false
        )
    }

    /// Focused contract hook for the GPU0046 execution-envelope path.  The
    /// production loader is parameterized with the GPU0046 family here so a
    /// family-specific observer/artifact descriptor cannot silently fall back
    /// to the GPU0043 schema or transport scope.
    internal static func validateGPU0046ExecutionEnvelopeForTesting(
        at url: URL,
        candidate: PackageSnapshot
    ) throws {
        let proofData = try boundedData(at: url.standardizedFileURL, label: "GPU0046 native proof")
        guard let proof = try JSONSerialization.jsonObject(
            with: proofData,
            options: [.fragmentsAllowed]
        ) as? [String: Any] else {
            throw Error.runtimeProof("GPU0046 native proof top-level value is not an object")
        }
        let native = try object(proof, key: "gpu0046_native", path: "gpu0046_native")
        let firstArtifacts = try loadGPU0042NativeDiagnosticArtifacts(from: native, candidate: candidate)
        let identity = try object(native, key: "identity", path: "gpu0046_native.identity")
        let displayRunID = try string(identity, key: "run_id", path: "gpu0046_native.identity.run_id")
        let firstIdentity = try parseGPU0042ExecutionIdentity(
            identity,
            path: "gpu0046_native.identity",
            family: .gpu0046
        )
        try validateGPU0042NativeDiagnosticArtifacts(
            firstArtifacts,
            expectedServerPID: firstIdentity.enginePID,
            expectedServiceName: firstIdentity.surfaceServiceName
        )
        let envelope = try loadNativeExecutionEnvelope(
            from: native,
            proof: proof,
            proofPath: url.standardizedFileURL.path,
            candidate: candidate,
            firstArtifacts: firstArtifacts,
            family: .gpu0046,
            expectedRunID: displayRunID
        )
        guard envelope.firstIdentity == firstIdentity else {
            throw Error.runtimeProof("GPU0046 execution envelope first identity does not match the proof")
        }
    }

    /// Focused metric-policy hook for GPU0043 tests.  This is the same
    /// production parser used by the native proof review; it does not accept
    /// a test-only boolean or bypass the lease/fence checks.
    internal static func validateNativeIOSurfaceMetricsForTesting(
        _ iosurface: [String: Any]
    ) throws -> String? {
        try reviewNativeIOSurfaceMetrics(iosurface).globalFenceCountersReason
    }

    /// Compatibility hook for the existing GPU0043 contract tests.  The
    /// production parser is shared with GPU0046, but the old test entry point
    /// remains stable so the older family cannot silently lose coverage.
    internal static func validateGPU0043IOSurfaceMetricsForTesting(
        _ iosurface: [String: Any]
    ) throws -> String? {
        try reviewNativeIOSurfaceMetrics(iosurface, family: .gpu0043).globalFenceCountersReason
    }

    /// Focused GPU0043 observer hook.  It retains the production descriptor
    /// hashing, schema, manifest, process-run, graphics, and transport-value
    /// checks while allowing contract tests to use small synthetic JSON files.
    internal static func validateGPU0043ObservationDescriptorsForTesting(
        _ diagnostics: [String: Any],
        candidate: PackageSnapshot,
        expectedIdentity: [String: Any],
        runID: String,
        metalMetrics: [String: Any],
        surfaceMetrics: [String: Any]
    ) throws {
        let identity = try parseGPU0042ExecutionIdentity(
            expectedIdentity,
            path: "gpu0043_test.identity",
            family: .gpu0043,
            expectedRunID: runID
        )
        _ = try loadNativeObservationArtifacts(
            from: diagnostics,
            candidate: candidate,
            expectedIdentity: identity,
            runID: runID,
            metalMetrics: metalMetrics,
            surfaceMetrics: surfaceMetrics,
            path: "gpu0043_test.diagnostics"
        )
    }

    /// Focused nested identity hook for mutations that do not require a
    /// complete package or external observer directory.
    internal static func validateGPU0043ExecutionIdentityForTesting(
        _ identity: [String: Any],
        runID: String
    ) throws {
        _ = try parseGPU0042ExecutionIdentity(
            identity,
            path: "gpu0043_test.execution_identity",
            family: .gpu0043,
            expectedRunID: runID
        )
    }

    /// GPU0046 proof-bundle contract hook.  It skips only the expensive
    /// managed package/lifecycle contents pass; all external artifact,
    /// family-schema, identity, graphics, lease, transport, and restart
    /// checks remain the production checks.
    internal static func validateGPU0046ProofBundleForTesting(
        at url: URL,
        candidate: PackageSnapshot,
        backendSHA256: String
    ) throws {
        var verification = GPU0042VerificationTransaction()
        _ = try reviewGPU0046ProofBundle(
            at: url,
            candidate: candidate,
            backendSHA256: backendSHA256,
            verification: &verification,
            validatePackageContents: false
        )
    }

    /// Focused GPU0046 metric-policy hook.  The new family uses the same
    /// native-v3 transport policy as GPU0043, but its scope is selected by
    /// the GPU0046 family rather than inherited from an older schema.
    internal static func validateGPU0046IOSurfaceMetricsForTesting(
        _ iosurface: [String: Any]
    ) throws -> String? {
        try reviewNativeIOSurfaceMetrics(iosurface, family: .gpu0046).globalFenceCountersReason
    }

    internal static func validateGPU0046ObservationDescriptorsForTesting(
        _ diagnostics: [String: Any],
        candidate: PackageSnapshot,
        expectedIdentity: [String: Any],
        runID: String,
        metalMetrics: [String: Any],
        surfaceMetrics: [String: Any]
    ) throws {
        let identity = try parseGPU0042ExecutionIdentity(
            expectedIdentity,
            path: "gpu0046_test.identity",
            family: .gpu0046,
            expectedRunID: runID
        )
        _ = try loadNativeObservationArtifacts(
            from: diagnostics,
            candidate: candidate,
            expectedIdentity: identity,
            runID: runID,
            metalMetrics: metalMetrics,
            surfaceMetrics: surfaceMetrics,
            path: "gpu0046_test.diagnostics",
            family: .gpu0046
        )
    }

    internal static func validateGPU0046ExecutionIdentityForTesting(
        _ identity: [String: Any],
        runID: String
    ) throws {
        _ = try parseGPU0042ExecutionIdentity(
            identity,
            path: "gpu0046_test.execution_identity",
            family: .gpu0046,
            expectedRunID: runID
        )
    }
#endif

    private static func jsonObject(_ data: Data, label: String) throws -> [String: Any] {
        do {
            guard let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw Error.runtimeProof("\(label) top-level value is not an object")
            }
            return object
        } catch let error as Error {
            throw error
        } catch {
            throw Error.runtimeProof("\(label) JSON is invalid: \(error.localizedDescription)")
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isGuestPath(_ path: String) -> Bool {
        path.hasPrefix(imagePrefix) || path.hasPrefix(guestProvenancePrefix)
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private static func isWithin(_ url: URL, root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path.hasSuffix("/") ? root.standardizedFileURL.path : root.standardizedFileURL.path + "/"
        let candidate = url.standardizedFileURL.path
        return candidate == root.standardizedFileURL.path || candidate.hasPrefix(rootPath)
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeRegular
    }

    private static func object(_ root: [String: Any], key: String, path: String) throws -> [String: Any] {
        guard let value = root[key] as? [String: Any] else {
            throw Error.invalidField(path: path, reason: "expected an object")
        }
        return value
    }

    private static func optionalObject(_ root: [String: Any], key: String, path: String) throws -> [String: Any] {
        guard let value = root[key] else { return [:] }
        guard let object = value as? [String: Any] else {
            throw Error.invalidField(path: path, reason: "expected an object")
        }
        return object
    }

    private static func array(_ root: [String: Any], key: String, path: String) throws -> [Any] {
        guard let value = root[key] as? [Any] else {
            throw Error.invalidField(path: path, reason: "expected an array")
        }
        return value
    }

    private static func stringArray(_ root: [String: Any], key: String, path: String) throws -> [String] {
        let values = try array(root, key: key, path: path)
        guard let strings = values as? [String] else {
            throw Error.invalidField(path: path, reason: "expected a string array")
        }
        return strings
    }

    private static func string(_ root: [String: Any], key: String, path: String) throws -> String {
        guard let value = root[key] as? String, !value.isEmpty else {
            throw Error.invalidField(path: path, reason: "expected a non-empty string")
        }
        return value
    }

    private static func firstString(
        _ root: [String: Any],
        paths: [[String]],
        field: String
    ) throws -> String {
        for path in paths {
            var current: Any = root
            var found = true
            for key in path {
                guard let object = current as? [String: Any], let next = object[key] else {
                    found = false
                    break
                }
                current = next
            }
            if found, let value = current as? String, !value.isEmpty {
                return value
            }
        }
        throw Error.invalidField(path: field, reason: "expected a non-empty string")
    }

    private static func number(_ root: [String: Any], key: String, path: String) throws -> Double {
        guard let value = root[key] as? NSNumber, value.doubleValue.isFinite else {
            throw Error.invalidField(path: path, reason: "expected a finite number")
        }
        return value.doubleValue
    }

    private static func positiveNumber(_ root: [String: Any], key: String, path: String) throws -> Double {
        let value = try number(root, key: key, path: path)
        guard value > 0 else { throw Error.invalidField(path: path, reason: "must be positive") }
        return value
    }

    private static func integer(_ root: [String: Any], key: String, path: String) throws -> Int {
        guard let value = root[key] as? NSNumber, value.doubleValue.rounded() == value.doubleValue else {
            throw Error.invalidField(path: path, reason: "expected an integer")
        }
        return value.intValue
    }

    private static func requireInteger(_ root: [String: Any], key: String, equals expected: Int, path: String) throws {
        guard try integer(root, key: key, path: path) == expected else {
            throw Error.invalidField(path: path, reason: "expected \(expected)")
        }
    }

    private static func requireString(_ root: [String: Any], key: String, equals expected: String, path: String) throws {
        let actual = try string(root, key: key, path: path)
        guard actual == expected else {
            throw Error.invalidField(path: path, reason: "expected \(expected), got \(actual)")
        }
    }

    private static func requireOptionalString(_ root: [String: Any], key: String, equals expected: String, path: String) throws {
        guard root[key] != nil else { return }
        try requireString(root, key: key, equals: expected, path: path)
    }

    private static func requirePath(_ root: [String: Any], key: String, equals expected: String, path: String) throws {
        let actual = try string(root, key: key, path: path)
        guard URL(fileURLWithPath: actual).standardizedFileURL.path == URL(fileURLWithPath: expected).standardizedFileURL.path else {
            throw Error.invalidField(path: path, reason: "path is not bound to the candidate")
        }
    }

    private static func requireOptionalPath(_ root: [String: Any], key: String, equals expected: String, path: String) throws {
        guard root[key] != nil else { return }
        try requirePath(root, key: key, equals: expected, path: path)
    }

    private static func requireBool(_ root: [String: Any], key: String, equals expected: Bool, path: String) throws {
        guard let actual = root[key] as? Bool else {
            throw Error.invalidField(path: path, reason: "expected a boolean")
        }
        guard actual == expected else {
            throw Error.invalidField(path: path, reason: "expected \(expected), got \(actual)")
        }
    }

    private static func requireEmptyArray(_ root: [String: Any], key: String, path: String) throws {
        guard let values = root[key] as? [Any], values.isEmpty else {
            throw Error.invalidField(path: path, reason: "expected an empty array")
        }
    }

    private static func requireOptionalBool(_ root: [String: Any], key: String, equals expected: Bool, path: String) throws {
        guard root[key] != nil else { return }
        try requireBool(root, key: key, equals: expected, path: path)
    }

    private static func requireDigest(_ value: String, equals expected: String, field: String) throws {
        let normalized = value.lowercased()
        guard normalized.count == 64, normalized.allSatisfy({ $0.isHexDigit }) else {
            throw Error.invalidField(path: field, reason: "expected a SHA-256 digest")
        }
        guard normalized == expected.lowercased() else {
            throw Error.invalidField(path: field, reason: "digest does not match the bound package inventory")
        }
    }

    private static func requireOptionalDigest(_ root: [String: Any], key: String, equals expected: String, path: String) throws {
        guard let value = root[key] else { return }
        guard let string = value as? String else {
            throw Error.invalidField(path: path, reason: "expected a SHA-256 digest")
        }
        try requireDigest(string, equals: expected, field: path)
    }

    private static func requireRelativePath(
        _ value: String,
        equals expected: String,
        field: String
    ) throws {
        guard isSafeRelativePath(value), value == expected else {
            throw Error.invalidPath(value)
        }
    }

    private static func requireRegularInventoryEntry(
        _ path: String,
        in candidate: PackageSnapshot,
        field: String
    ) throws -> ManagedAndroidSystemFile {
        guard isSafeRelativePath(path) else {
            throw Error.invalidPath(path)
        }
        guard let entry = candidate.inventory[path], entry.kind == .regular else {
            throw Error.missingPath(package: candidate.root.path, path: path)
        }
        let url = candidate.root.appendingPathComponent(path, isDirectory: false).standardizedFileURL
        guard isWithin(url, root: candidate.root), !isSymbolicLink(url), isRegularFile(url) else {
            throw Error.invalidField(path: field, reason: "expected a regular non-symlink inventory entry")
        }
        try requireDigest(entry.sha256, equals: entry.sha256, field: "\(field).sha256")
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw Error.unreadablePath(path, error.localizedDescription)
        }
        guard UInt64(data.count) == entry.size else {
            throw Error.invalidField(path: field, reason: "inventory size does not match the regular file")
        }
        try requireDigest(digest(data), equals: entry.sha256, field: "\(field).sha256")
        return entry
    }

    private static func validateHistoricalIOSurfaceLineage(
        _ host: [String: Any],
        candidate: PackageSnapshot
    ) throws {
        guard let ancestor = host[historicalIOSurfaceLayerKey] as? [String: Any] else {
            throw Error.invalidLayer(edge: "current", reason: "missing historical IOSurface ancestor")
        }
        try requireString(
            ancestor,
            key: "schema",
            equals: historicalIOSurfaceLayerSchema,
            path: "host.\(historicalIOSurfaceLayerKey).schema"
        )
        try requireRelativePath(
            try string(ancestor, key: "base_backend_path", path: "host.\(historicalIOSurfaceLayerKey).base_backend_path"),
            equals: currentBackendPath,
            field: "host.\(historicalIOSurfaceLayerKey).base_backend_path"
        )
        try requireRelativePath(
            try string(ancestor, key: "derived_backend_path", path: "host.\(historicalIOSurfaceLayerKey).derived_backend_path"),
            equals: currentBackendPath,
            field: "host.\(historicalIOSurfaceLayerKey).derived_backend_path"
        )
        try requireDigest(
            try string(ancestor, key: "base_backend_sha256", path: "host.\(historicalIOSurfaceLayerKey).base_backend_sha256"),
            equals: try string(ancestor, key: "base_backend_sha256", path: "host.\(historicalIOSurfaceLayerKey).base_backend_sha256"),
            field: "host.\(historicalIOSurfaceLayerKey).base_backend_sha256"
        )
        try requireDigest(
            try string(ancestor, key: "derived_backend_sha256", path: "host.\(historicalIOSurfaceLayerKey).derived_backend_sha256"),
            equals: try string(ancestor, key: "derived_backend_sha256", path: "host.\(historicalIOSurfaceLayerKey).derived_backend_sha256"),
            field: "host.\(historicalIOSurfaceLayerKey).derived_backend_sha256"
        )
        try requireBool(
            ancestor,
            key: "base_engine_lineage_preserved",
            equals: true,
            path: "host.\(historicalIOSurfaceLayerKey).base_engine_lineage_preserved"
        )
        try requireBool(
            ancestor,
            key: "base_guest_preserved",
            equals: true,
            path: "host.\(historicalIOSurfaceLayerKey).base_guest_preserved"
        )
        try requireBool(
            ancestor,
            key: "host_gpu_required",
            equals: true,
            path: "host.\(historicalIOSurfaceLayerKey).host_gpu_required"
        )
        try requireBool(
            ancestor,
            key: "zero_copy_candidate",
            equals: true,
            path: "host.\(historicalIOSurfaceLayerKey).zero_copy_candidate"
        )
        try requireBool(
            ancestor,
            key: "production_rollout_accepted",
            equals: false,
            path: "host.\(historicalIOSurfaceLayerKey).production_rollout_accepted"
        )
        let deltaPath = try string(
            ancestor,
            key: "delta_provenance_path",
            path: "host.\(historicalIOSurfaceLayerKey).delta_provenance_path"
        )
        try requireRelativePath(
            deltaPath,
            equals: historicalIOSurfaceDeltaPath,
            field: "host.\(historicalIOSurfaceLayerKey).delta_provenance_path"
        )
        let deltaEntry = try requireRegularInventoryEntry(
            deltaPath,
            in: candidate,
            field: "historical_iosurface_delta"
        )
        let deltaData = try candidate.data(at: deltaPath)
        try requireDigest(
            digest(deltaData),
            equals: deltaEntry.sha256,
            field: "\(deltaPath).sha256"
        )
        let delta = try candidate.jsonObject(at: deltaPath)
        try requireString(
            delta,
            key: "schema",
            equals: "meomeoplayer.iosurface-transport-host-delta-provenance.v1",
            path: "\(deltaPath).schema"
        )
    }

    private static func validatedExternalReceiptURL(
        _ url: URL,
        candidate: PackageSnapshot
    ) throws -> URL {
        let receiptURL = url.standardizedFileURL
        let resolvedReceiptURL = receiptURL.resolvingSymlinksInPath().standardizedFileURL
        guard !isWithin(resolvedReceiptURL, root: candidate.root) else {
            throw Error.runtimeProof("acceptance receipt must live outside the managed package")
        }
        guard !isSymbolicLink(receiptURL), isRegularFile(receiptURL) else {
            throw Error.runtimeProof("acceptance receipt must be a regular non-symlink file")
        }
        return receiptURL
    }

    private static func boundedData(at url: URL, label: String) throws -> Data {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size <= 16 * 1024 * 1024 else {
                throw Error.runtimeProof("\(label) exceeds the 16 MiB bound")
            }
            return try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch let error as Error {
            throw error
        } catch {
            throw Error.runtimeProof("\(label) could not be read: \(error.localizedDescription)")
        }
    }

    private static func requireAbsoluteExternalProofURL(
        _ path: String,
        candidate: PackageSnapshot
    ) throws {
        let proofURL = try validatedExternalArtifactURL(
            path,
            candidate: candidate,
            label: "current lifecycle proof"
        )
        _ = try boundedData(at: proofURL, label: "current lifecycle proof")
    }

    private static func validatedExternalArtifactURL(
        _ path: String,
        candidate: PackageSnapshot,
        label: String
    ) throws -> URL {
        guard path.hasPrefix("/") else {
            throw Error.runtimeProof("\(label) path must be absolute")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard !isWithin(resolved, root: candidate.root) else {
            throw Error.runtimeProof("\(label) must live outside the managed package")
        }
        guard !isSymbolicLink(url), isRegularFile(url) else {
            throw Error.runtimeProof("\(label) must be a regular non-symlink file")
        }
        return url
    }
}
