import CryptoKit
import Darwin
import Foundation

/// The input topology that a verified managed engine is allowed to request.
///
/// `stock` is the compatibility default.  The two opt-in values describe who
/// owns the multitouch devices: the host launch policy for the current GPU43
/// workaround, or the QEMU engine for a future native implementation.  A
/// contract is useful only after the loader binds it to a package identity and
/// an independently recorded QA receipt.
public enum AndroidRuntimeInputDeviceContract: String, Codable, Equatable, Sendable {
    case stock
    case explicitMixedInputV1 = "explicit_mixed_input_v1"
    case nativeMixedInputV1 = "native_mixed_input_v1"
}

/// External, create-only promotion for the mixed pointer/touch topology.
///
/// The record lives beside the managed package, never inside it.  This keeps
/// the immutable system image unchanged while still requiring the loader to
/// bind the capability to the exact release, manifest, host provenance,
/// engine, and image inventory.  The evidence file is hashed and re-read on
/// every load, so replacing the evidence after promotion cannot silently keep
/// the capability enabled.
public enum ManagedInputTopologyPromotion {
    public static let schema = "meomeoplayer.managed-host-input-topology-promotion.v1"
    public static let evidenceSchema = "meomeoplayer.input-topology-evidence.v1"
    public static let featureOverride = "VirtioMouse,VirtioDualModeMouse,-VirtioTablet"
    public static let touchDeviceCount = 11
    public static let touchDevicePrefix = "virtio_input_multi_touch_pci_"
    public static let maximumReceiptBytes: UInt64 = 4 * 1024 * 1024
    public static let maximumEvidenceBytes: UInt64 = 16 * 1024 * 1024

    /// Discover the stable sibling receipt for an installed package. A
    /// missing receipt is the normal stock path. Any present non-regular path
    /// fails closed before its contents can influence launch arguments.
    public static func receiptIfPresent(for packageURL: URL) throws -> URL? {
        let receipt = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(for: packageURL)
        var info = stat()
        guard lstat(receipt.path, &info) == 0 else {
            guard errno == ENOENT else {
                throw Error.unreadable(receipt, "could not inspect the receipt location (errno \(errno))")
            }
            return nil
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw Error.receiptNotRegular(receipt)
        }
        return receipt
    }

    public struct Evidence: Codable, Equatable, Sendable {
        public let schema: String
        public let eligible: Bool
        public let releaseID: String
        public let manifestSHA256: String
        public let engineSHA256: String
        public let imageInventorySHA256: String
        public let hostGPUVerified: Bool
        public let wheelRelAxisVerified: Bool
        public let touchDeviceCount: Int
        public let tapVerified: Bool
        public let dragVerified: Bool
        public let keyboardVerified: Bool
        public let restartVerified: Bool

        public init(
            eligible: Bool,
            releaseID: String,
            manifestSHA256: String,
            engineSHA256: String,
            imageInventorySHA256: String,
            hostGPUVerified: Bool,
            wheelRelAxisVerified: Bool,
            touchDeviceCount: Int,
            tapVerified: Bool,
            dragVerified: Bool,
            keyboardVerified: Bool,
            restartVerified: Bool
        ) {
            self.schema = ManagedInputTopologyPromotion.evidenceSchema
            self.eligible = eligible
            self.releaseID = releaseID
            self.manifestSHA256 = manifestSHA256.lowercased()
            self.engineSHA256 = engineSHA256.lowercased()
            self.imageInventorySHA256 = imageInventorySHA256.lowercased()
            self.hostGPUVerified = hostGPUVerified
            self.wheelRelAxisVerified = wheelRelAxisVerified
            self.touchDeviceCount = touchDeviceCount
            self.tapVerified = tapVerified
            self.dragVerified = dragVerified
            self.keyboardVerified = keyboardVerified
            self.restartVerified = restartVerified
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case eligible
            case releaseID = "release_id"
            case manifestSHA256 = "manifest_sha256"
            case engineSHA256 = "engine_sha256"
            case imageInventorySHA256 = "image_inventory_sha256"
            case hostGPUVerified = "host_gpu_verified"
            case wheelRelAxisVerified = "wheel_rel_axis_verified"
            case touchDeviceCount = "touch_device_count"
            case tapVerified = "tap_verified"
            case dragVerified = "drag_verified"
            case keyboardVerified = "keyboard_verified"
            case restartVerified = "restart_verified"
        }
    }

    public struct Review: Codable, Equatable, Sendable {
        public let schema: String
        public let eligible: Bool
        public let releaseID: String
        public let manifestSHA256: String
        public let hostProvenanceSHA256: String
        public let engineSHA256: String
        public let imageInventorySHA256: String
        public let contract: AndroidRuntimeInputDeviceContract
        public let featureOverride: String
        public let touchDeviceCount: Int
        public let touchDevicePrefix: String
        public let touchOwner: String
        public let evidencePath: String
        public let evidenceSHA256: String
        public let evidenceSchema: String

        public init(
            releaseID: String,
            manifestSHA256: String,
            hostProvenanceSHA256: String,
            engineSHA256: String,
            imageInventorySHA256: String,
            contract: AndroidRuntimeInputDeviceContract,
            evidencePath: String,
            evidenceSHA256: String,
            evidenceSchema: String = ManagedInputTopologyPromotion.evidenceSchema,
            eligible: Bool = true
        ) {
            self.schema = ManagedInputTopologyPromotion.schema
            self.eligible = eligible
            self.releaseID = releaseID
            self.manifestSHA256 = manifestSHA256.lowercased()
            self.hostProvenanceSHA256 = hostProvenanceSHA256.lowercased()
            self.engineSHA256 = engineSHA256.lowercased()
            self.imageInventorySHA256 = imageInventorySHA256.lowercased()
            self.contract = contract
            self.featureOverride = ManagedInputTopologyPromotion.featureOverride
            self.touchDeviceCount = ManagedInputTopologyPromotion.touchDeviceCount
            self.touchDevicePrefix = ManagedInputTopologyPromotion.touchDevicePrefix
            self.touchOwner = Self.touchOwner(for: contract)
            self.evidencePath = evidencePath
            self.evidenceSHA256 = evidenceSHA256.lowercased()
            self.evidenceSchema = evidenceSchema
        }

        private static func touchOwner(for contract: AndroidRuntimeInputDeviceContract) -> String {
            switch contract {
            case .stock:
                return "none"
            case .explicitMixedInputV1:
                return "host_launch"
            case .nativeMixedInputV1:
                return "qemu_native"
            }
        }

        private enum CodingKeys: String, CodingKey {
            case schema
            case eligible
            case releaseID = "release_id"
            case manifestSHA256 = "manifest_sha256"
            case hostProvenanceSHA256 = "host_provenance_sha256"
            case engineSHA256 = "engine_sha256"
            case imageInventorySHA256 = "image_inventory_sha256"
            case contract
            case featureOverride = "feature_override"
            case touchDeviceCount = "touch_device_count"
            case touchDevicePrefix = "touch_device_prefix"
            case touchOwner = "touch_owner"
            case evidencePath = "evidence_path"
            case evidenceSHA256 = "evidence_sha256"
            case evidenceSchema = "evidence_schema"
        }
    }

    public enum Error: Swift.Error, LocalizedError, Equatable, Sendable {
        case receiptMissing(URL)
        case receiptNotRegular(URL)
        case receiptInsidePackage(URL)
        case receiptTooLarge(URL)
        case unreadable(URL, String)
        case invalidJSON(URL, String)
        case unsupportedSchema(String)
        case invalidField(String, String)
        case identityMismatch(String, expected: String, actual: String)
        case evidenceNotExternal(URL)
        case evidenceMissing(URL)
        case evidenceNotRegular(URL)
        case evidenceTooLarge(URL)
        case evidenceHashMismatch(expected: String, actual: String)
        case evidenceRejected(String)

        public var errorDescription: String? {
            switch self {
            case .receiptMissing(let url):
                return "Mixed-input promotion receipt is missing: \(url.path)."
            case .receiptNotRegular(let url):
                return "Mixed-input promotion receipt must be a regular non-symlink file: \(url.path)."
            case .receiptInsidePackage(let url):
                return "Mixed-input promotion receipt must be outside the managed package: \(url.path)."
            case .receiptTooLarge(let url):
                return "Mixed-input promotion receipt is too large: \(url.path)."
            case .unreadable(let url, let reason):
                return "Mixed-input promotion receipt could not be read at \(url.path): \(reason)."
            case .invalidJSON(let url, let reason):
                return "Mixed-input promotion receipt JSON is invalid at \(url.path): \(reason)."
            case .unsupportedSchema(let schema):
                return "Mixed-input promotion receipt schema is unsupported: \(schema)."
            case .invalidField(let field, let reason):
                return "Mixed-input promotion field \(field) is invalid: \(reason)."
            case .identityMismatch(let field, let expected, let actual):
                return "Mixed-input promotion \(field) does not match the verified package (expected \(expected), got \(actual))."
            case .evidenceNotExternal(let url):
                return "Mixed-input evidence must live outside the managed package: \(url.path)."
            case .evidenceMissing(let url):
                return "Mixed-input evidence is missing: \(url.path)."
            case .evidenceNotRegular(let url):
                return "Mixed-input evidence must be a regular non-symlink file: \(url.path)."
            case .evidenceTooLarge(let url):
                return "Mixed-input evidence is too large: \(url.path)."
            case .evidenceHashMismatch(let expected, let actual):
                return "Mixed-input evidence hash mismatch (expected \(expected), got \(actual))."
            case .evidenceRejected(let reason):
                return "Mixed-input evidence did not pass its required gates: \(reason)."
            }
        }
    }

    /// Return an active review for a sibling receipt.  An absent or unknown
    /// schema returns `nil`, preserving stock behavior for older packages.
    /// A recognized but malformed receipt fails closed.
    public static func loadAcceptedReview(
        at url: URL,
        for candidate: VerifiedManagedAndroidSystem
    ) throws -> Review? {
        let receiptURL = url.standardizedFileURL
        let resolvedReceiptURL = receiptURL.resolvingSymlinksInPath().standardizedFileURL
        guard !isWithin(resolvedReceiptURL, root: candidate.root) else {
            throw Error.receiptInsidePackage(receiptURL)
        }
        guard !isSymbolicLink(receiptURL), isRegularFile(receiptURL) else {
            throw Error.receiptNotRegular(receiptURL)
        }
        let receiptData = try boundedData(at: receiptURL, maximum: maximumReceiptBytes, tooLarge: .receiptTooLarge(receiptURL))
        return try loadAcceptedReview(data: receiptData, at: receiptURL, for: candidate)
    }

    /// Validate already-read receipt bytes against a candidate. The installer
    /// uses this after resolving portable same-directory evidence basenames
    /// and rebasing only `evidence_path`. Ordinary loader callers use the URL
    /// overload, which rejects relative evidence paths instead of resolving
    /// them against the process working directory.
    static func loadAcceptedReview(
        data receiptData: Data,
        at url: URL,
        for candidate: VerifiedManagedAndroidSystem
    ) throws -> Review? {
        let receiptURL = url.standardizedFileURL
        guard UInt64(receiptData.count) <= maximumReceiptBytes else {
            throw Error.receiptTooLarge(receiptURL)
        }
        let resolvedReceiptURL = receiptURL.resolvingSymlinksInPath().standardizedFileURL
        guard !isWithin(resolvedReceiptURL, root: candidate.root) else {
            throw Error.receiptInsidePackage(receiptURL)
        }
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: receiptData, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw Error.invalidJSON(receiptURL, "top-level value is not an object")
            }
            object = value
        } catch let error as Error {
            throw error
        } catch {
            throw Error.invalidJSON(receiptURL, error.localizedDescription)
        }
        guard let rawSchema = object["schema"] as? String else {
            throw Error.invalidField("schema", "expected a string")
        }
        guard rawSchema == schema else { return nil }

        let review: Review
        do {
            review = try JSONDecoder().decode(Review.self, from: receiptData)
        } catch {
            throw Error.invalidJSON(receiptURL, error.localizedDescription)
        }
        guard review.schema == schema else {
            throw Error.unsupportedSchema(review.schema)
        }
        guard review.eligible else {
            throw Error.evidenceRejected("eligible must be true")
        }

        try requireEqual(review.releaseID, candidate.releaseID, field: "release_id")
        try requireDigest(review.manifestSHA256, equals: candidate.manifestSHA256, field: "manifest_sha256")
        try requireDigest(
            review.hostProvenanceSHA256,
            equals: candidate.manifest.hostSourceProvenance.sha256,
            field: "host_provenance_sha256"
        )
        try requireDigest(review.engineSHA256, equals: candidate.engineSHA256, field: "engine_sha256")
        try requireDigest(
            review.imageInventorySHA256,
            equals: imageInventorySHA256(for: candidate),
            field: "image_inventory_sha256"
        )
        guard review.contract != .stock else {
            throw Error.invalidField("contract", "stock cannot be promoted")
        }
        guard review.featureOverride == featureOverride else {
            throw Error.invalidField("feature_override", "does not match the managed mixed-input feature set")
        }
        guard review.touchDeviceCount == touchDeviceCount else {
            throw Error.invalidField("touch_device_count", "must be exactly \(touchDeviceCount)")
        }
        guard review.touchDevicePrefix == touchDevicePrefix else {
            throw Error.invalidField("touch_device_prefix", "does not match the managed touch-device prefix")
        }
        let expectedOwner: String = review.contract == .explicitMixedInputV1 ? "host_launch" : "qemu_native"
        guard review.touchOwner == expectedOwner else {
            throw Error.invalidField("touch_owner", "must be \(expectedOwner) for \(review.contract.rawValue)")
        }
        guard review.evidenceSchema == evidenceSchema else {
            throw Error.invalidField("evidence_schema", "must be \(evidenceSchema)")
        }

        guard review.evidencePath.hasPrefix("/") else {
            throw Error.invalidField("evidence_path", "must be an absolute path")
        }
        let evidenceURL = URL(fileURLWithPath: review.evidencePath).standardizedFileURL
        let resolvedEvidenceURL = evidenceURL.resolvingSymlinksInPath().standardizedFileURL
        guard !isWithin(resolvedEvidenceURL, root: candidate.root) else {
            throw Error.evidenceNotExternal(evidenceURL)
        }
        guard !isSymbolicLink(evidenceURL), isRegularFile(evidenceURL) else {
            throw Error.evidenceNotRegular(evidenceURL)
        }
        let evidenceData = try boundedData(
            at: evidenceURL,
            maximum: maximumEvidenceBytes,
            tooLarge: .evidenceTooLarge(evidenceURL)
        )
        let actualEvidenceSHA256 = digest(evidenceData)
        guard actualEvidenceSHA256.caseInsensitiveCompare(review.evidenceSHA256) == .orderedSame else {
            throw Error.evidenceHashMismatch(expected: review.evidenceSHA256.lowercased(), actual: actualEvidenceSHA256)
        }
        let evidence: Evidence
        do {
            evidence = try JSONDecoder().decode(Evidence.self, from: evidenceData)
        } catch {
            throw Error.invalidJSON(evidenceURL, error.localizedDescription)
        }
        try validate(evidence, contract: review.contract, candidate: candidate)
        return review
    }

    /// Deterministic image-inventory digest shared with the runtime identity.
    public static func imageInventorySHA256(for candidate: VerifiedManagedAndroidSystem) -> String {
        let imageDirectoryPath = "system-images/android-36/meomeo/arm64-v8a"
        let prefix = imageDirectoryPath + "/"
        let records = candidate.manifest.files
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

    private static func validate(
        _ evidence: Evidence,
        contract: AndroidRuntimeInputDeviceContract,
        candidate: VerifiedManagedAndroidSystem
    ) throws {
        guard evidence.schema == evidenceSchema else {
            throw Error.evidenceRejected("schema is not \(evidenceSchema)")
        }
        guard evidence.eligible else {
            throw Error.evidenceRejected("eligible is false")
        }
        try requireEqual(evidence.releaseID, candidate.releaseID, field: "evidence.release_id")
        try requireDigest(evidence.manifestSHA256, equals: candidate.manifestSHA256, field: "evidence.manifest_sha256")
        try requireDigest(evidence.engineSHA256, equals: candidate.engineSHA256, field: "evidence.engine_sha256")
        try requireDigest(
            evidence.imageInventorySHA256,
            equals: imageInventorySHA256(for: candidate),
            field: "evidence.image_inventory_sha256"
        )
        guard evidence.hostGPUVerified else {
            throw Error.evidenceRejected("host GPU was not verified")
        }
        guard evidence.wheelRelAxisVerified else {
            throw Error.evidenceRejected("REL_WHEEL was not observed")
        }
        guard evidence.touchDeviceCount == touchDeviceCount else {
            throw Error.evidenceRejected("the observed touch-device count is not \(touchDeviceCount)")
        }
        guard evidence.tapVerified, evidence.dragVerified else {
            throw Error.evidenceRejected("tap/drag input was not verified")
        }
        guard evidence.keyboardVerified else {
            throw Error.evidenceRejected("keyboard input was not verified")
        }
        guard evidence.restartVerified else {
            throw Error.evidenceRejected("restart input lifecycle was not verified")
        }
        if contract == .nativeMixedInputV1 {
            // The engine owns the touch devices in the native contract.  The
            // record still uses the same observed gates, but the launch policy
            // must not append explicit -device arguments.
            return
        }
    }

    private static func boundedData(
        at url: URL,
        maximum: UInt64,
        tooLarge: Error
    ) throws -> Data {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            throw Error.unreadable(url, "could not inspect file size")
        }
        guard size.uint64Value <= maximum else { throw tooLarge }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw Error.unreadable(url, error.localizedDescription)
        }
        guard UInt64(data.count) <= maximum else { throw tooLarge }
        return data
    }

    private static func requireEqual(_ actual: String, _ expected: String, field: String) throws {
        guard actual == expected else {
            throw Error.identityMismatch(field, expected: expected, actual: actual)
        }
    }

    private static func requireDigest(_ actual: String, equals expected: String, field: String) throws {
        guard validDigest(actual), actual.caseInsensitiveCompare(expected) == .orderedSame else {
            throw Error.identityMismatch(field, expected: expected.lowercased(), actual: actual.lowercased())
        }
    }

    private static func validDigest(_ value: String) -> Bool {
        value.range(of: "^[0-9a-fA-F]{64}$", options: .regularExpression) != nil
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isWithin(_ candidate: URL, root: URL) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath == rootPath || candidatePath.hasPrefix(prefix)
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeSymbolicLink
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeRegular
    }
}

public extension VerifiedManagedAndroidSystem {
    /// Preserve the loader's immutable package fields while applying a
    /// separately verified host input contract.
    func applyingInputDeviceContract(_ contract: AndroidRuntimeInputDeviceContract) -> Self {
        Self(
            releaseID: releaseID,
            sdk: sdk,
            image: image,
            root: root,
            engineSHA256: engineSHA256,
            manifestSHA256: manifestSHA256,
            manifest: manifest,
            distributionMode: distributionMode,
            nativeIOSurfaceTransportVerified: nativeIOSurfaceTransportVerified,
            inputDeviceContract: contract
        )
    }
}
