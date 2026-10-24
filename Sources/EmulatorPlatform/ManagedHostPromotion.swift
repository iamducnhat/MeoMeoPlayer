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
    private static let nativeLifecycleSchema = "meomeoplayer.managed-android-long-lifecycle.v1"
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
            throw Error.runtimeProof("acceptance receipt could not be read: (error.localizedDescription)")
        }

        let review: Review
        do {
            review = try JSONDecoder().decode(Review.self, from: data)
        } catch {
            throw Error.runtimeProof("acceptance receipt is not a valid managed-host review: (error.localizedDescription)")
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
        allowIdenticalPackageRelocation: Bool = false
    ) throws -> RuntimeReview {
        let proofURL = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: proofURL.path) else {
            throw Error.runtimeProof("proof file does not exist")
        }
        let data: Data
        do {
            data = try Data(contentsOf: proofURL, options: [.mappedIfSafe])
        } catch {
            throw Error.runtimeProof("proof file could not be read: \(error.localizedDescription)")
        }
        guard data.count <= 16 * 1024 * 1024 else {
            throw Error.runtimeProof("proof file exceeds the 16 MiB bound")
        }
        let proof: [String: Any]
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
        guard path.hasPrefix("/") else {
            throw Error.runtimeProof("current lifecycle proof path must be absolute")
        }
        let proofURL = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = proofURL.resolvingSymlinksInPath().standardizedFileURL
        guard !isWithin(resolved, root: candidate.root) else {
            throw Error.runtimeProof("current lifecycle proof must live outside the managed package")
        }
        guard !isSymbolicLink(proofURL), isRegularFile(proofURL) else {
            throw Error.runtimeProof("current lifecycle proof must be a regular non-symlink file")
        }
        _ = try boundedData(at: proofURL, label: "current lifecycle proof")
    }
}
