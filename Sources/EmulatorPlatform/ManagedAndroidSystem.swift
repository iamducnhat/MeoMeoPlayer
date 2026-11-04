import CryptoKit
import Darwin
import EmulatorCore
import Foundation

/// The one Android guest distribution that MeoMeoPlayer is allowed to select.
///
/// This is deliberately separate from `SDKDiscovery`.  An installed Android
/// SDK is a toolchain and may contain Google's stock system images; it is not
/// evidence that a guest was built from the MeoMeoPlayer sources.  The managed
/// distribution has a manifest that records source and content hashes, plus a
/// complete content inventory.  Those hashes provide integrity checks only;
/// they are not a cryptographic signature or an authenticity claim.
public enum ManagedAndroidSystem {
    public static let packageID = "meomeoplayer;android-16;arm64-v8a"
    public static let displayName = "MeoMeo Android"

    public static let product = "MeoMeoPlayer"
    public static let productID = "meomeo_arm64"
    public static let variant = "userdebug"
    public static let abi = "arm64-v8a"
    public static let apiLevel = 36
    // This is only the conventional `source.properties` metadata spelling.
    // The app-facing image identity remains `packageID` above.
    static let sourcePropertiesPackageID = "system-images;android-36;meomeo;arm64-v8a"
    public static let manifestFilename = "system.json"
    public static let maximumManifestBytes: UInt64 = 4 * 1024 * 1024
    public static let hashChunkBytes = 1024 * 1024

    // These values describe the package metadata format.  They do not turn
    // the recorded source hashes into a signature or prove external source
    // authenticity.
    public static let guestProvenanceSchema = "meomeoplayer.managed-android-guest-provenance.v1"
    /// Explicit distribution contract for a package built without any Google
    /// input.  This is intentionally separate from the historical
    /// `NOT_PROVIDED` engineering marker: an AOSP-only package is installable
    /// only when the Linux builder supplied a hash-bound audit proof.
    public static let aospOnlyDistributionAuditSchema = "meomeoplayer.aosp-only-distribution-audit.v1"
    public static let aospOnlyDistributionMode = "AOSP_ONLY"
    public static let aospOnlyGoogleBundleStatus = "EXCLUDED_FROM_BUILD"
    public static let aospOnlyAuditRelativePath = "provenance/guest/aosp-only-distribution-audit.json"
    public static let hostProvenanceSchema = "meomeoplayer.managed-android-host-provenance.v1"
    public static let hostSourceSchema = "meomeoplayer.android-engine-source-provenance.v1"

    // Native transport is enabled automatically only after the managed
    // package verifier binds the production marker and its delta/backend to
    // this package's inventory.  A free-form launch environment is not such
    // evidence.
    static let iosurfaceTransportHostLayerSchema = "meomeoplayer.managed-android-host-iosurface-reference.v1"
    static let iosurfaceTransportDeltaSchema = "meomeoplayer.iosurface-transport-host-delta-provenance.v1"
    static let iosurfaceTransportDeltaPath = "provenance/host/iosurface-transport-delta-provenance.json"
    static let iosurfaceTransportBackendPath = "emulator/lib64/libgfxstream_backend.dylib"

    /// Load and verify one complete MeoMeoPlayer Android distribution.
    ///
    /// The method is read-only.  It never launches `emulator`, `adb`, a
    /// package manager, or any other artifact from the distribution.
    public static func load(from root: URL) throws -> VerifiedManagedAndroidSystem {
        try ManagedAndroidSystemLoader.load(from: root)
    }

    /// Return the external promotion receipt belonging to an installed
    /// package, when one exists.
    ///
    /// The receipt is deliberately discovered beside the package rather than
    /// from package contents.  A missing receipt preserves the legacy,
    /// unpromoted loading behavior.  Any present path must be a regular file:
    /// symlinks (including dangling symlinks), directories, and special files
    /// are rejected before a caller can pass the path to the receipt loader.
    public static func promotionReceiptIfPresent(for packageURL: URL) throws -> URL? {
        let receipt = ManagedAndroidSystemInstaller.promotionReceiptURL(for: packageURL)
        var info = stat()
        guard lstat(receipt.path, &info) == 0 else {
            let errorCode = errno
            guard errorCode == ENOENT else {
                throw ManagedAndroidSystemError.unreadable(
                    path: receipt.path,
                    message: "could not inspect the promotion receipt (errno \(errorCode))"
                )
            }
            return nil
        }

        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: receipt.path,
                reason: "the installed promotion receipt must be a regular file"
            )
        }
        return receipt
    }

    /// Load an installed package and its sibling acceptance receipt using the
    /// same boundary for Settings refresh, startup, and host-only migration.
    ///
    /// This is intentionally separate from `load(from:)`: staged packages and
    /// guest-upgrade candidates must keep their explicit receipt contracts.
    /// Native transport is exposed only when the explicit receipt path is
    /// fully revalidated by the normal managed-system loader.
    public static func loadInstalled(from root: URL) throws -> VerifiedManagedAndroidSystem {
        let verified: VerifiedManagedAndroidSystem
        if let receipt = try promotionReceiptIfPresent(for: root) {
            verified = try load(from: root, acceptedPromotionReceipt: receipt)
        } else {
            verified = try load(from: root)
        }
        guard let inputReceipt = try ManagedInputTopologyPromotion.receiptIfPresent(for: root) else {
            return verified
        }
        guard let review = try ManagedInputTopologyPromotion.loadAcceptedReview(
            at: inputReceipt,
            for: verified
        ) else {
            // Unknown future schemas are deliberately ignored. The package
            // remains usable with stock input until this host understands the
            // new contract; recognized malformed receipts fail closed above.
            return verified
        }
        return verified.applyingInputDeviceContract(review.contract)
    }

    /// Load a managed package with an explicit external promotion receipt.
    ///
    /// Normal package loading remains fail-closed for staged candidates.  The
    /// receipt path is an explicit, create-only output of
    /// `ManagedHostPromotion`; the loader revalidates the bound native proof
    /// and the package's IOSurface evidence before exposing the capability to
    /// the runtime.  This method never edits the package or changes the
    /// canonical installation.
    public static func load(
        from root: URL,
        acceptedPromotionReceipt: URL
    ) throws -> VerifiedManagedAndroidSystem {
        try ManagedAndroidSystemLoader.load(
            from: root,
            acceptedPromotionReceipt: acceptedPromotionReceipt
        )
    }
}

/// A path/hash pair for one source provenance file inside the managed
/// distribution.  Both provenance files must also occur as regular files in
/// the manifest inventory; the path and digest are not trusted merely because
/// they appear in this object.
public struct ManagedAndroidProvenance: Codable, Equatable, Sendable {
    public let path: String
    public let sha256: String

    public init(path: String, sha256: String) {
        self.path = path
        self.sha256 = sha256
    }
}

/// A complete content inventory entry.  Directories are implicit in the
/// relative paths, so the inventory contains files and symlinks only.
///
/// Symlinks are supported for distributions that need them, but they must be
/// explicitly listed and their resolved destination must remain inside the
/// package.  The digest and size for a symlink describe its UTF-8 link target,
/// not the bytes of the destination file.
public struct ManagedAndroidSystemFile: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case regular
        case symlink
    }

    public let path: String
    public let kind: Kind
    public let size: UInt64
    public let sha256: String
    public let target: String?

    public init(
        path: String,
        kind: Kind = .regular,
        size: UInt64,
        sha256: String,
        target: String? = nil
    ) {
        self.path = path
        self.kind = kind
        self.size = size
        self.sha256 = sha256
        self.target = target
    }

    private enum CodingKeys: String, CodingKey {
        case path
        case kind
        case size
        case sha256
        case target
    }
}

/// `system.json` at the root of a MeoMeo Android package.
public struct ManagedAndroidSystemManifest: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.managed-android-system.v1"

    public let schema: String
    public let releaseID: String
    public let displayName: String
    public let packageID: String
    public let product: String
    public let productID: String
    public let variant: String
    public let abi: String
    public let apiLevel: Int
    public let guestSourceProvenance: ManagedAndroidProvenance
    public let hostSourceProvenance: ManagedAndroidProvenance
    public let files: [ManagedAndroidSystemFile]

    public init(
        schema: String = ManagedAndroidSystemManifest.currentSchema,
        releaseID: String,
        displayName: String = ManagedAndroidSystem.displayName,
        packageID: String = ManagedAndroidSystem.packageID,
        product: String = ManagedAndroidSystem.product,
        productID: String = ManagedAndroidSystem.productID,
        variant: String = ManagedAndroidSystem.variant,
        abi: String = ManagedAndroidSystem.abi,
        apiLevel: Int = ManagedAndroidSystem.apiLevel,
        guestSourceProvenance: ManagedAndroidProvenance,
        hostSourceProvenance: ManagedAndroidProvenance,
        files: [ManagedAndroidSystemFile]
    ) {
        self.schema = schema
        self.releaseID = releaseID
        self.displayName = displayName
        self.packageID = packageID
        self.product = product
        self.productID = productID
        self.variant = variant
        self.abi = abi
        self.apiLevel = apiLevel
        self.guestSourceProvenance = guestSourceProvenance
        self.hostSourceProvenance = hostSourceProvenance
        self.files = files
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case releaseID = "release_id"
        case displayName = "display_name"
        case packageID = "package_id"
        case product
        case productID = "product_id"
        case variant
        case abi
        case apiLevel = "api_level"
        case guestSourceProvenance = "guest_source_provenance"
        case hostSourceProvenance = "host_source_provenance"
        case files
    }
}

/// The verified host tools and guest image selected from one managed package.
/// `sdk` intentionally has no `avdmanager` or `sdkmanager`: a managed package
/// is immutable input to the runtime, not an SDK package-install root.
public struct VerifiedManagedAndroidSystem: Equatable, Sendable {
    public let releaseID: String
    public let sdk: SDKInstallation
    public let image: AndroidSystemImage
    public let root: URL
    public let engineSHA256: String
    /// SHA-256 of the raw `system.json` bytes used for this verification.
    /// The value is bound to the distribution root and is available to
    /// per-launch/session metadata; it is not a signature.
    public let manifestSHA256: String
    public let manifest: ManagedAndroidSystemManifest
    /// The guest distribution contract selected by the verified provenance.
    /// Google-prebaked packages retain the historical default; AOSP-only
    /// packages are admitted only with an explicit distribution audit proof.
    public let distributionMode: ManagedAndroidDistributionMode
    /// True only when host provenance explicitly accepts the native
    /// IOSurface transport for production and its delta/backend are bound to
    /// the verified package inventory. Older packages decode as false.
    public let nativeIOSurfaceTransportVerified: Bool
    /// Host input topology accepted by an external, hash-bound promotion
    /// receipt. Missing receipts and all legacy packages remain `.stock`.
    public let inputDeviceContract: AndroidRuntimeInputDeviceContract

    public init(
        releaseID: String,
        sdk: SDKInstallation,
        image: AndroidSystemImage,
        root: URL,
        engineSHA256: String,
        manifestSHA256: String,
        manifest: ManagedAndroidSystemManifest,
        distributionMode: ManagedAndroidDistributionMode = .googlePrebaked,
        nativeIOSurfaceTransportVerified: Bool = false,
        inputDeviceContract: AndroidRuntimeInputDeviceContract = .stock
    ) {
        self.releaseID = releaseID
        self.sdk = sdk
        self.image = image
        self.root = root
        self.engineSHA256 = engineSHA256
        self.manifestSHA256 = manifestSHA256
        self.manifest = manifest
        self.distributionMode = distributionMode
        self.nativeIOSurfaceTransportVerified = nativeIOSurfaceTransportVerified
        self.inputDeviceContract = inputDeviceContract
    }

    public var packageRoot: URL { root }
    public var engineURL: URL { sdk.emulator }
    public var adbURL: URL { sdk.adb }
}

public enum ManagedAndroidDistributionMode: String, Codable, Equatable, Sendable {
    case googlePrebaked = "GOOGLE_PREBAKED"
    case aospOnly = "AOSP_ONLY"
}

public enum ManagedAndroidSystemError: Error, LocalizedError, Equatable, Sendable {
    case rootMissing(URL)
    case rootNotDirectory(URL)
    case rootSymlinkRejected(URL)
    case manifestMissing(URL)
    case manifestNotRegular(URL)
    case manifestTooLarge(URL, UInt64)
    case invalidManifest(URL, String)
    case unsupportedSchema(String)
    case invalidField(String)
    case productMismatch(field: String, expected: String, actual: String)
    case invalidReleaseID(String)
    case inventoryTooLarge(Int)
    case invalidRelativePath(String)
    case duplicateInventoryPath(String)
    case manifestInInventory
    case inventoryPathOutsideRoot(String)
    case inventoryEntryMissing(String)
    case inventoryKindMismatch(path: String, expected: String, actual: String)
    case unlistedRegularFile(String)
    case unlistedSymlink(String)
    case symlinkEscapesRoot(path: String, destination: String)
    case symlinkTargetMissing(String)
    case symlinkTargetNotRelativeOrInternal(String)
    case requiredFileMissing(String)
    case requiredFileNotRegular(String)
    case requiredDirectoryMissing(String)
    case requiredDirectorySymlink(String)
    case invalidSHA256(field: String, value: String)
    case hashMismatch(path: String, expected: String, actual: String)
    case sizeMismatch(path: String, expected: UInt64, actual: UInt64)
    case unreadable(path: String, message: String)
    case executableMissing(URL)
    case engineNotMachO(URL)
    case invalidSourceProperties(String)
    case invalidProvenance(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .rootMissing(let url):
            return "The MeoMeo Android package does not exist: \(url.path)."
        case .rootNotDirectory(let url):
            return "The MeoMeo Android package root is not a directory: \(url.path)."
        case .rootSymlinkRejected(let url):
            return "The MeoMeo Android package root must not be a symlink: \(url.path)."
        case .manifestMissing(let url):
            return "The MeoMeo Android package is missing system.json: \(url.path)."
        case .manifestNotRegular(let url):
            return "The MeoMeo Android system manifest is not a regular file: \(url.path)."
        case .manifestTooLarge(let url, let bytes):
            return "The MeoMeo Android system manifest is too large (\(bytes) bytes): \(url.path)."
        case .invalidManifest(let url, let reason):
            return "The MeoMeo Android system manifest is invalid at \(url.path): \(reason)."
        case .unsupportedSchema(let schema):
            return "Unsupported MeoMeo Android system manifest schema: \(schema)."
        case .invalidField(let field):
            return "The MeoMeo Android system manifest has an invalid field: \(field)."
        case .productMismatch(let field, let expected, let actual):
            return "The managed Android package has the wrong \(field) (expected \(expected), got \(actual))."
        case .invalidReleaseID(let releaseID):
            return "The managed Android package has an invalid release ID: \(releaseID)."
        case .inventoryTooLarge(let count):
            return "The managed Android package inventory is too large: \(count) entries."
        case .invalidRelativePath(let path):
            return "The managed Android package inventory contains an unsafe relative path: \(path)."
        case .duplicateInventoryPath(let path):
            return "The managed Android package inventory lists the same path more than once: \(path)."
        case .manifestInInventory:
            return "system.json is the manifest and must not be included in its own content inventory."
        case .inventoryPathOutsideRoot(let path):
            return "The managed Android inventory path escapes the package root: \(path)."
        case .inventoryEntryMissing(let path):
            return "The managed Android inventory lists a file that does not exist: \(path)."
        case .inventoryKindMismatch(let path, let expected, let actual):
            return "The managed Android inventory has the wrong type for \(path) (expected \(expected), got \(actual))."
        case .unlistedRegularFile(let path):
            return "The managed Android package contains an unlisted regular file: \(path)."
        case .unlistedSymlink(let path):
            return "The managed Android package contains an unlisted symlink: \(path)."
        case .symlinkEscapesRoot(let path, let destination):
            return "The managed Android symlink \(path) resolves outside the package: \(destination)."
        case .symlinkTargetMissing(let path):
            return "The managed Android symlink target does not exist: \(path)."
        case .symlinkTargetNotRelativeOrInternal(let path):
            return "The managed Android symlink target is not an internal package path: \(path)."
        case .requiredFileMissing(let path):
            return "The managed Android package is missing required file: \(path)."
        case .requiredFileNotRegular(let path):
            return "The managed Android required file is not a regular file: \(path)."
        case .requiredDirectoryMissing(let path):
            return "The managed Android package is missing required directory: \(path)."
        case .requiredDirectorySymlink(let path):
            return "The managed Android required directory must not be a symlink: \(path)."
        case .invalidSHA256(let field, let value):
            return "The managed Android manifest has an invalid SHA-256 in \(field): \(value)."
        case .hashMismatch(let path, let expected, let actual):
            return "The managed Android file hash does not match for \(path) (expected \(expected), got \(actual))."
        case .sizeMismatch(let path, let expected, let actual):
            return "The managed Android file size does not match for \(path) (expected \(expected), got \(actual))."
        case .unreadable(let path, let message):
            return "The managed Android package could not be read at \(path): \(message)."
        case .executableMissing(let url):
            return "The managed Android host tool is not executable: \(url.path)."
        case .engineNotMachO(let url):
            return "The managed Android host engine is not a Mach-O executable: \(url.path)."
        case .invalidSourceProperties(let reason):
            return "The managed Android image source.properties is invalid: \(reason)."
        case .invalidProvenance(let path, let reason):
            return "The managed Android provenance file is invalid at \(path): \(reason)."
        }
    }
}

private enum ManagedAndroidSystemLoader {
    private static let optionalUnlistedFiles: Set<String> = ["validation.json"]
    private static let maximumInventoryEntries = 100_000

    static func load(
        from inputRoot: URL,
        acceptedPromotionReceipt: URL? = nil
    ) throws -> VerifiedManagedAndroidSystem {
        let fileManager = FileManager.default
        let lexicalRoot = inputRoot.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: lexicalRoot.path, isDirectory: &isDirectory) else {
            throw ManagedAndroidSystemError.rootMissing(lexicalRoot)
        }
        guard isDirectory.boolValue else {
            throw ManagedAndroidSystemError.rootNotDirectory(lexicalRoot)
        }
        guard !isSymlink(lexicalRoot) else {
            throw ManagedAndroidSystemError.rootSymlinkRejected(lexicalRoot)
        }
        let root = lexicalRoot.resolvingSymlinksInPath().standardizedFileURL

        let manifestURL = root.appendingPathComponent(ManagedAndroidSystem.manifestFilename, isDirectory: false)
        let manifestData = try readManifestData(at: manifestURL)
        let manifest: ManagedAndroidSystemManifest
        do {
            manifest = try JSONDecoder().decode(ManagedAndroidSystemManifest.self, from: manifestData)
        } catch {
            throw ManagedAndroidSystemError.invalidManifest(manifestURL, error.localizedDescription)
        }

        try validateManifest(manifest)
        let inventory = try validateInventory(manifest.files, root: root)
        try validateInventoryCompleteness(inventory, root: root)

        let guestProvenance = try validateProvenance(
            manifest.guestSourceProvenance,
            field: "guest_source_provenance",
            inventory: inventory,
            root: root
        )
        let hostProvenance = try validateProvenance(
            manifest.hostSourceProvenance,
            field: "host_source_provenance",
            inventory: inventory,
            root: root
        )
        let distributionMode = try validateGuestProvenance(
            at: root.appendingPathComponent(guestProvenance.path),
            root: root,
            inventory: inventory
        )

        let engineRelativePath = "emulator/emulator"
        let adbRelativePath = "platform-tools/adb"
        let engineURL = try validateRequiredRegularFile(engineRelativePath, inventory: inventory, root: root)
        let adbURL = try validateRequiredRegularFile(adbRelativePath, inventory: inventory, root: root)
        let engineEntry = try inventoryEntry(for: engineRelativePath, inventory: inventory)
        try validateExecutable(engineURL)
        try validateExecutable(adbURL)
        try validateMachO(engineURL)
        let hostProvenanceObject = try validateHostProvenance(
            at: root.appendingPathComponent(hostProvenance.path, isDirectory: false),
            root: root,
            enginePath: engineRelativePath,
            engineSHA256: engineEntry.sha256
        )
        let nativeIOSurfaceTransportVerified = try validateNativeIOSurfaceTransportCapability(
            hostProvenanceObject,
            hostProvenancePath: hostProvenance.path,
            hostProvenanceSHA256: hostProvenance.sha256,
            releaseID: manifest.releaseID,
            inventory: inventory,
            root: root,
            allowUnacceptedMarker: false
        )

        let imageDirectoryRelativePath = "system-images/android-36/meomeo/arm64-v8a"
        let imageDirectory = try validateRequiredDirectory(imageDirectoryRelativePath, root: root)
        let requiredImageFiles = [
            "kernel-ranchu",
            "kernel_cmdline.txt",
            "ramdisk.img",
            "vendor.img",
            "system.img",
            "userdata.img",
            "VerifiedBootParams.textproto",
            "advancedFeatures.ini",
            "encryptionkey.img",
            "build.prop",
            "NOTICE.txt",
            "source.properties",
        ]
        for filename in requiredImageFiles {
            let relativePath = imageDirectoryRelativePath + "/" + filename
            _ = try validateRequiredRegularFile(relativePath, inventory: inventory, root: root)
        }
        try validateSourceProperties(
            at: imageDirectory.appendingPathComponent("source.properties", isDirectory: false),
            buildPropertiesAt: imageDirectory.appendingPathComponent("build.prop", isDirectory: false)
        )

        let sdk = SDKInstallation(
            root: root,
            emulator: engineURL,
            adb: adbURL,
            avdmanager: nil,
            sdkmanager: nil
        )
        let image = AndroidSystemImage(
            package: ManagedAndroidSystem.packageID,
            apiLevel: ManagedAndroidSystem.apiLevel,
            variant: "meomeo",
            abi: ManagedAndroidSystem.abi,
            directory: imageDirectory
        )
        let manifestSHA256 = digest(manifestData)
        let unpromoted = VerifiedManagedAndroidSystem(
            releaseID: manifest.releaseID,
            sdk: sdk,
            image: image,
            root: root,
            engineSHA256: engineEntry.sha256.lowercased(),
            manifestSHA256: manifestSHA256,
            manifest: manifest,
            distributionMode: distributionMode,
            nativeIOSurfaceTransportVerified: nativeIOSurfaceTransportVerified
        )

        guard let acceptedPromotionReceipt else {
            return unpromoted
        }

        let candidate = ManagedHostPromotion.PackageSnapshot(verified: unpromoted)
        if let gpu0046Review = try ManagedHostPromotion.loadAcceptedGPU0046ReviewIfApplicable(
            at: acceptedPromotionReceipt,
            for: candidate
        ) {
            guard gpu0046Review.eligible else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: hostProvenance.path,
                    reason: "an accepted GPU0046 promotion receipt must include a passed native IOSurface proof"
                )
            }
            // GPU0046 is an independent host-backend proof family over the
            // same Android 16/API 36 guest.  Only its external, freshly
            // revalidated sidecar can expose the capability; the candidate's
            // static qa_only markers remain unchanged.
            return VerifiedManagedAndroidSystem(
                releaseID: unpromoted.releaseID,
                sdk: unpromoted.sdk,
                image: unpromoted.image,
                root: unpromoted.root,
                engineSHA256: unpromoted.engineSHA256,
                manifestSHA256: unpromoted.manifestSHA256,
                manifest: unpromoted.manifest,
                distributionMode: unpromoted.distributionMode,
                nativeIOSurfaceTransportVerified: true
            )
        }
        if let gpu0043Review = try ManagedHostPromotion.loadAcceptedGPU0043ReviewIfApplicable(
            at: acceptedPromotionReceipt,
            for: candidate
        ) {
            guard gpu0043Review.eligible else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: hostProvenance.path,
                    reason: "an accepted GPU0043 promotion receipt must include a passed native IOSurface proof"
                )
            }
            // GPU0043 owns a distinct backend receipt/delta and native proof
            // family.  The accepted sidecar is the sole source of this
            // capability; its static GPU0042 lineage is not current proof.
            return VerifiedManagedAndroidSystem(
                releaseID: unpromoted.releaseID,
                sdk: unpromoted.sdk,
                image: unpromoted.image,
                root: unpromoted.root,
                engineSHA256: unpromoted.engineSHA256,
                manifestSHA256: unpromoted.manifestSHA256,
                manifest: unpromoted.manifest,
                distributionMode: unpromoted.distributionMode,
                nativeIOSurfaceTransportVerified: true
            )
        }
        if let gpu0042Review = try ManagedHostPromotion.loadAcceptedGPU0042ReviewIfApplicable(
            at: acceptedPromotionReceipt,
            for: candidate
        ) {
            guard gpu0042Review.eligible else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: hostProvenance.path,
                    reason: "an accepted GPU0042 promotion receipt must include a passed native IOSurface proof"
                )
            }
            // GPU0042 has its own current backend receipt/delta and v3 native
            // proof.  The historical IOSurface layer remains lineage only;
            // the accepted review is the sole source of this capability.
            return VerifiedManagedAndroidSystem(
                releaseID: unpromoted.releaseID,
                sdk: unpromoted.sdk,
                image: unpromoted.image,
                root: unpromoted.root,
                engineSHA256: unpromoted.engineSHA256,
                manifestSHA256: unpromoted.manifestSHA256,
                manifest: unpromoted.manifest,
                distributionMode: unpromoted.distributionMode,
                nativeIOSurfaceTransportVerified: true
            )
        }
        if let currentReview = try ManagedHostPromotion.loadAcceptedCurrentReviewIfApplicable(
            at: acceptedPromotionReceipt,
            for: candidate
        ) {
            guard currentReview.eligible else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: hostProvenance.path,
                    reason: "an accepted CURRENT promotion receipt must include a passed native lifecycle proof"
                )
            }
            // CURRENT 0041 owns the backend revision.  Its external review
            // already validates the historical IOSurface layer as lineage,
            // but it must not route through the legacy 5b330f backend
            // comparison below.
            return VerifiedManagedAndroidSystem(
                releaseID: unpromoted.releaseID,
                sdk: unpromoted.sdk,
                image: unpromoted.image,
                root: unpromoted.root,
                engineSHA256: unpromoted.engineSHA256,
                manifestSHA256: unpromoted.manifestSHA256,
                manifest: unpromoted.manifest,
                distributionMode: unpromoted.distributionMode,
                nativeIOSurfaceTransportVerified: true
            )
        }
        _ = try ManagedHostPromotion.loadAcceptedReview(
            at: acceptedPromotionReceipt,
            for: candidate
        )
        let promotedCapability = try validateNativeIOSurfaceTransportCapability(
            hostProvenanceObject,
            hostProvenancePath: hostProvenance.path,
            hostProvenanceSHA256: hostProvenance.sha256,
            releaseID: manifest.releaseID,
            inventory: inventory,
            root: root,
            allowUnacceptedMarker: true
        )
        guard promotedCapability else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: hostProvenance.path,
                reason: "an accepted promotion receipt requires a complete native IOSurface host layer"
            )
        }
        return VerifiedManagedAndroidSystem(
            releaseID: unpromoted.releaseID,
            sdk: unpromoted.sdk,
            image: unpromoted.image,
            root: unpromoted.root,
            engineSHA256: unpromoted.engineSHA256,
            manifestSHA256: unpromoted.manifestSHA256,
            manifest: unpromoted.manifest,
            distributionMode: unpromoted.distributionMode,
            nativeIOSurfaceTransportVerified: true
        )
    }

    private static func readManifestData(at url: URL) throws -> Data {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ManagedAndroidSystemError.manifestMissing(url)
        }
        guard !isDirectory.boolValue, !isSymlink(url) else {
            throw ManagedAndroidSystemError.manifestNotRegular(url)
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular else {
            throw ManagedAndroidSystemError.manifestNotRegular(url)
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard size <= ManagedAndroidSystem.maximumManifestBytes else {
            throw ManagedAndroidSystemError.manifestTooLarge(url, size)
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Int(ManagedAndroidSystem.maximumManifestBytes) + 1) ?? Data()
            guard data.count <= Int(ManagedAndroidSystem.maximumManifestBytes) else {
                throw ManagedAndroidSystemError.manifestTooLarge(url, UInt64(data.count))
            }
            return data
        } catch let error as ManagedAndroidSystemError {
            throw error
        } catch {
            throw ManagedAndroidSystemError.unreadable(path: url.path, message: error.localizedDescription)
        }
    }

    private static func validateManifest(_ manifest: ManagedAndroidSystemManifest) throws {
        guard manifest.schema == ManagedAndroidSystemManifest.currentSchema else {
            throw ManagedAndroidSystemError.unsupportedSchema(manifest.schema)
        }
        guard validReleaseID(manifest.releaseID) else {
            throw ManagedAndroidSystemError.invalidReleaseID(manifest.releaseID)
        }
        try requireEqual(manifest.displayName, ManagedAndroidSystem.displayName, field: "display_name")
        try requireEqual(manifest.packageID, ManagedAndroidSystem.packageID, field: "package_id")
        try requireEqual(manifest.product, ManagedAndroidSystem.product, field: "product")
        try requireEqual(manifest.productID, ManagedAndroidSystem.productID, field: "product_id")
        try requireEqual(manifest.variant, ManagedAndroidSystem.variant, field: "variant")
        try requireEqual(manifest.abi, ManagedAndroidSystem.abi, field: "abi")
        guard manifest.apiLevel == ManagedAndroidSystem.apiLevel else {
            throw ManagedAndroidSystemError.productMismatch(
                field: "api_level",
                expected: String(ManagedAndroidSystem.apiLevel),
                actual: String(manifest.apiLevel)
            )
        }
        guard !manifest.files.isEmpty else {
            throw ManagedAndroidSystemError.invalidField("files must not be empty")
        }
        guard manifest.files.count <= maximumInventoryEntries else {
            throw ManagedAndroidSystemError.inventoryTooLarge(manifest.files.count)
        }
    }

    private static func validateInventory(
        _ entries: [ManagedAndroidSystemFile],
        root: URL
    ) throws -> [String: ManagedAndroidSystemFile] {
        var inventory: [String: ManagedAndroidSystemFile] = [:]
        var seenKeys = Set<String>()
        for entry in entries {
            try validateRelativePath(entry.path)
            if entry.path == ManagedAndroidSystem.manifestFilename {
                throw ManagedAndroidSystemError.manifestInInventory
            }
            let key = entry.path.precomposedStringWithCanonicalMapping.lowercased()
            guard seenKeys.insert(key).inserted else {
                throw ManagedAndroidSystemError.duplicateInventoryPath(entry.path)
            }
            guard validSHA256(entry.sha256) else {
                throw ManagedAndroidSystemError.invalidSHA256(field: "files[\(entry.path)].sha256", value: entry.sha256)
            }
            if entry.kind == .regular, entry.target != nil {
                throw ManagedAndroidSystemError.invalidField("files[\(entry.path)].target must be omitted for regular files")
            }
            if entry.kind == .symlink {
                guard let target = entry.target, !target.isEmpty else {
                    throw ManagedAndroidSystemError.invalidField("files[\(entry.path)].target")
                }
            }

            let candidate = root.appendingPathComponent(entry.path, isDirectory: false).standardizedFileURL
            guard isWithin(candidate, root: root) else {
                throw ManagedAndroidSystemError.inventoryPathOutsideRoot(entry.path)
            }
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard isWithin(resolved, root: root) else {
                throw ManagedAndroidSystemError.symlinkEscapesRoot(path: entry.path, destination: resolved.path)
            }
            guard fileManagerExists(candidate) else {
                throw ManagedAndroidSystemError.inventoryEntryMissing(entry.path)
            }

            switch entry.kind {
            case .regular:
                guard !isSymlink(candidate), isRegularFile(candidate) else {
                    let actual = isSymlink(candidate) ? "symlink" : "non-regular"
                    throw ManagedAndroidSystemError.inventoryKindMismatch(path: entry.path, expected: "regular", actual: actual)
                }
                try validateRegularEntry(entry, at: candidate)
            case .symlink:
                guard isSymlink(candidate) else {
                    throw ManagedAndroidSystemError.inventoryKindMismatch(path: entry.path, expected: "symlink", actual: "regular")
                }
                try validateSymlinkEntry(entry, at: candidate, root: root)
            }
            inventory[entry.path] = entry
        }
        return inventory
    }

    private static func validateInventoryCompleteness(
        _ inventory: [String: ManagedAndroidSystemFile],
        root: URL
    ) throws {
        var actual: [(path: String, kind: ManagedAndroidSystemFile.Kind)] = []
        try enumerateFiles(at: root, relativeTo: root, into: &actual)
        let expectedKeys = Set(inventory.keys.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        for item in actual {
            let key = item.path.precomposedStringWithCanonicalMapping.lowercased()
            guard !optionalUnlistedFiles.contains(item.path), item.path != ManagedAndroidSystem.manifestFilename else {
                continue
            }
            guard expectedKeys.contains(key) else {
                if item.kind == .symlink {
                    throw ManagedAndroidSystemError.unlistedSymlink(item.path)
                }
                throw ManagedAndroidSystemError.unlistedRegularFile(item.path)
            }
        }
        for entry in inventory.values {
            guard actual.contains(where: { $0.path == entry.path && $0.kind == entry.kind }) else {
                throw ManagedAndroidSystemError.inventoryEntryMissing(entry.path)
            }
        }
    }

    private static func enumerateFiles(
        at directory: URL,
        relativeTo root: URL,
        into result: inout [(path: String, kind: ManagedAndroidSystemFile.Kind)]
    ) throws {
        let fileManager = FileManager.default
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            ).sorted { $0.path < $1.path }
        } catch {
            throw ManagedAndroidSystemError.unreadable(path: directory.path, message: error.localizedDescription)
        }
        for child in children {
            let relativePath = try relativePath(of: child, root: root)
            if relativePath == ManagedAndroidSystem.manifestFilename {
                continue
            }
            if isSymlink(child) {
                let resolved = child.resolvingSymlinksInPath().standardizedFileURL
                guard isWithin(resolved, root: root) else {
                    throw ManagedAndroidSystemError.symlinkEscapesRoot(path: relativePath, destination: resolved.path)
                }
                guard FileManager.default.fileExists(atPath: resolved.path) else {
                    throw ManagedAndroidSystemError.symlinkTargetMissing(relativePath)
                }
                result.append((relativePath, .symlink))
                continue
            }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: child.path, isDirectory: &isDirectory) else {
                throw ManagedAndroidSystemError.inventoryEntryMissing(relativePath)
            }
            if isDirectory.boolValue {
                try enumerateFiles(at: child, relativeTo: root, into: &result)
            } else if isRegularFile(child) {
                result.append((relativePath, .regular))
            } else {
                throw ManagedAndroidSystemError.unreadable(path: relativePath, message: "unsupported special file")
            }
        }
    }

    private static func validateProvenance(
        _ provenance: ManagedAndroidProvenance,
        field: String,
        inventory: [String: ManagedAndroidSystemFile],
        root: URL
    ) throws -> ManagedAndroidSystemFile {
        try validateRelativePath(provenance.path)
        guard let entry = inventory[provenance.path] else {
            throw ManagedAndroidSystemError.inventoryEntryMissing("\(field).path=\(provenance.path)")
        }
        guard entry.kind == .regular else {
            throw ManagedAndroidSystemError.requiredFileNotRegular(provenance.path)
        }
        guard validSHA256(provenance.sha256) else {
            throw ManagedAndroidSystemError.invalidSHA256(field: "\(field).sha256", value: provenance.sha256)
        }
        guard entry.sha256.caseInsensitiveCompare(provenance.sha256) == .orderedSame else {
            throw ManagedAndroidSystemError.hashMismatch(
                path: provenance.path,
                expected: provenance.sha256.lowercased(),
                actual: entry.sha256.lowercased()
            )
        }
        let url = root.appendingPathComponent(provenance.path, isDirectory: false)
        guard !isSymlink(url), isRegularFile(url) else {
            throw ManagedAndroidSystemError.requiredFileNotRegular(provenance.path)
        }
        return entry
    }

    /// Validate the guest record's identity metadata.  These fields make a
    /// package self-describing for the installer; they are deliberately
    /// structural checks and do not claim that an external source server or
    /// build service has authenticated the values.
    private static func validateGuestProvenance(
        at url: URL,
        root: URL,
        inventory: [String: ManagedAndroidSystemFile]
    ) throws -> ManagedAndroidDistributionMode {
        let object = try readProvenanceObject(at: url, root: root)
        try requireProvenanceString(object, key: "schema", equals: ManagedAndroidSystem.guestProvenanceSchema, path: url)
        try requireProvenanceString(object, key: "product", equals: ManagedAndroidSystem.product, path: url)
        try requireProvenanceString(object, key: "product_id", equals: ManagedAndroidSystem.productID, path: url)
        try requireProvenanceString(object, key: "variant", equals: ManagedAndroidSystem.variant, path: url)
        try requireProvenanceString(object, key: "abi", equals: ManagedAndroidSystem.abi, path: url)
        try requireProvenanceString(object, key: "root_service", equals: "meomeorootd", path: url)
        try requireProvenanceString(object, key: "root_client", equals: "su", path: url)
        guard let sourceTag = object["source_tag"] as? String, !sourceTag.isEmpty,
              sourceTag.utf8.count <= 256 else {
            throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: "source_tag must be a non-empty string")
        }

        guard let status = object["google_bundle_status"] as? String else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: url.path,
                reason: "google_bundle_status must be PREBAKED_IN_GUEST or EXCLUDED_FROM_BUILD"
            )
        }
        switch status {
        case "PREBAKED_IN_GUEST":
            guard let googleBundleSHA256 = object["google_bundle_sha256"] as? String,
                  validSHA256(googleBundleSHA256) else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: url.path,
                    reason: "google_bundle_sha256 must be a SHA-256 digest for a prebaked Google package"
                )
            }
            // The old Google-containing package contract is intentionally
            // unchanged.  Additional AOSP-only fields are not required and
            // are ignored for this legacy mode.
            return .googlePrebaked

        case ManagedAndroidSystem.aospOnlyGoogleBundleStatus:
            try requireProvenanceString(
                object,
                key: "distribution_mode",
                equals: ManagedAndroidSystem.aospOnlyDistributionMode,
                path: url
            )
            guard object["google_bundle_sha256"] is NSNull else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: url.path,
                    reason: "AOSP-only guest provenance must set google_bundle_sha256 to null"
                )
            }
            try validateAOSPOnlyDistributionAudit(
                guest: object,
                wrapperURL: url,
                root: root,
                inventory: inventory
            )
            return .aospOnly

        default:
            throw ManagedAndroidSystemError.invalidProvenance(
                path: url.path,
                reason: "unsupported google_bundle_status \(status); expected PREBAKED_IN_GUEST or EXCLUDED_FROM_BUILD; NOT_PROVIDED is engineering-only and cannot be loaded"
            )
        }
    }

    /// Validate the explicit no-Google distribution proof.  This proof is
    /// generated by the clean Linux AOSP export and copied into the managed
    /// package; the host verifies its path/hash binding and only the narrow
    /// structural assertions below.  It is evidence of the export contract,
    /// not a software-license grant or an external signature.
    private static func validateAOSPOnlyDistributionAudit(
        guest: [String: Any],
        wrapperURL: URL,
        root: URL,
        inventory: [String: ManagedAndroidSystemFile]
    ) throws {
        guard let auditPath = guest["distribution_audit_path"] as? String,
              auditPath == ManagedAndroidSystem.aospOnlyAuditRelativePath else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: wrapperURL.path,
                reason: "AOSP-only guest provenance must bind distribution_audit_path to \(ManagedAndroidSystem.aospOnlyAuditRelativePath)"
            )
        }
        guard let auditSHA256 = guest["distribution_audit_sha256"] as? String,
              validSHA256(auditSHA256) else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: wrapperURL.path,
                reason: "distribution_audit_sha256 must be a SHA-256 digest"
            )
        }
        guard let entry = inventory[auditPath], entry.kind == .regular else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: wrapperURL.path,
                reason: "AOSP-only distribution audit is missing from the package inventory"
            )
        }
        guard entry.sha256.caseInsensitiveCompare(auditSHA256) == .orderedSame else {
            throw ManagedAndroidSystemError.hashMismatch(
                path: auditPath,
                expected: auditSHA256.lowercased(),
                actual: entry.sha256.lowercased()
            )
        }
        let auditURL = root.appendingPathComponent(auditPath, isDirectory: false)
        let audit = try readProvenanceObject(at: auditURL, root: root)
        try requireProvenanceString(
            audit,
            key: "schema",
            equals: ManagedAndroidSystem.aospOnlyDistributionAuditSchema,
            path: auditURL
        )
        try requireProvenanceString(audit, key: "status", equals: "PASSED", path: auditURL)
        try requireProvenanceString(
            audit,
            key: "distribution_mode",
            equals: ManagedAndroidSystem.aospOnlyDistributionMode,
            path: auditURL
        )
        try requireProvenanceString(
            audit,
            key: "google_bundle_status",
            equals: ManagedAndroidSystem.aospOnlyGoogleBundleStatus,
            path: auditURL
        )
        guard audit["google_bundle_sha256"] is NSNull else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit must set google_bundle_sha256 to null"
            )
        }
        try requireProvenanceBool(audit, key: "clean_source_checkout", equals: true, path: auditURL.path)
        try requireProvenanceBool(audit, key: "no_google_apks", equals: true, path: auditURL.path)
        try requireProvenanceBool(audit, key: "no_google_userdata", equals: true, path: auditURL.path)
        try requireProvenanceBool(audit, key: "no_userdata_accounts", equals: true, path: auditURL.path)
        guard let googleAPKCount = audit["google_apk_count"] as? Int,
              googleAPKCount == 0 else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit google_apk_count must be zero"
            )
        }
        guard let userdataAccountCount = audit["userdata_account_count"] as? Int,
              userdataAccountCount == 0 else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit userdata_account_count must be zero"
            )
        }
        guard let googlePackageNames = audit["google_package_names"] as? [Any],
              googlePackageNames.isEmpty else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit google_package_names must be an empty list"
            )
        }
        guard let sourceTreeSHA256 = audit["source_tree_sha256"] as? String,
              validSHA256(sourceTreeSHA256) else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit source_tree_sha256 must be a SHA-256 digest"
            )
        }
        guard let sourceRevision = audit["source_revision"] as? String,
              !sourceRevision.isEmpty,
              sourceRevision.utf8.count <= 256 else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit source_revision must be a non-empty string"
            )
        }

        // Bind the payload that the managed image actually boots.  The
        // source/artifact inventories above identify the build inputs, but a
        // copied audit and wrapper must not be reusable with a different
        // system/vendor/userdata export whose manifest was freshly rebuilt.
        // `source.properties` is deliberately excluded because the packager
        // may normalize that metadata while retaining the independently
        // validated API and package identity.
        let imageRoot = "system-images/android-36/meomeo/arm64-v8a/"
        let sourceProperties = imageRoot + "source.properties"
        guard let rawImageFiles = audit["guest_image_files"] as? [[String: Any]],
              !rawImageFiles.isEmpty else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit guest_image_files must be a non-empty list"
            )
        }
        var auditedImagePaths = Set<String>()
        for item in rawImageFiles {
            guard let imagePath = item["path"] as? String,
                  imagePath.hasPrefix(imageRoot),
                  imagePath != sourceProperties else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: auditURL.path,
                    reason: "AOSP-only distribution audit guest_image_files contains an invalid image path"
                )
            }
            try validateRelativePath(imagePath)
            guard let imageSHA256 = item["sha256"] as? String,
                  validSHA256(imageSHA256),
                  auditedImagePaths.insert(imagePath).inserted else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: auditURL.path,
                    reason: "AOSP-only distribution audit guest_image_files contains an invalid or duplicate hash"
                )
            }
            guard let inventoryEntry = inventory[imagePath], inventoryEntry.kind == .regular else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: auditURL.path,
                    reason: "AOSP-only distribution audit guest_image_files references a missing image file \(imagePath)"
                )
            }
            guard inventoryEntry.sha256.caseInsensitiveCompare(imageSHA256) == .orderedSame else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: auditURL.path,
                    reason: "AOSP-only distribution audit guest_image_files hash is not bound to the package inventory for \(imagePath)"
                )
            }
        }
        let packageImagePaths: Set<String> = Set(
            inventory.compactMap { path, entry in
                guard path.hasPrefix(imageRoot), path != sourceProperties, entry.kind == .regular else {
                    return nil
                }
                return path
            }
        )
        guard auditedImagePaths == packageImagePaths else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: auditURL.path,
                reason: "AOSP-only distribution audit guest_image_files must cover every packaged image payload"
            )
        }
        for requiredName in [
            "kernel-ranchu",
            "kernel_cmdline.txt",
            "ramdisk.img",
            "vendor.img",
            "system.img",
            "userdata.img",
            "VerifiedBootParams.textproto",
            "advancedFeatures.ini",
            "encryptionkey.img",
            "build.prop",
            "NOTICE.txt",
        ] {
            guard auditedImagePaths.contains(imageRoot + requiredName) else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: auditURL.path,
                    reason: "AOSP-only distribution audit guest_image_files is missing \(requiredName)"
                )
            }
        }

        // Bind the proof to the exact source and guest export inventories
        // referenced by the wrapper, so a standalone audit file cannot be
        // copied beside an unrelated package.
        for (auditKey, guestKey, label) in [
            ("raw_build_provenance_sha256", "raw_build_provenance_sha256", "raw guest provenance"),
            ("source_hashes_sha256", "source_hashes_sha256", "guest source inventory"),
            ("artifact_hashes_sha256", "artifact_hashes_sha256", "guest artifact inventory"),
        ] {
            guard let auditHash = audit[auditKey] as? String,
                  validSHA256(auditHash),
                  let guestHash = guest[guestKey] as? String,
                  auditHash.caseInsensitiveCompare(guestHash) == .orderedSame else {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: auditURL.path,
                    reason: "AOSP-only distribution audit \(label) hash is not bound to guest provenance"
                )
            }
        }
    }

    /// Validate the host record that accompanies the source-built emulator.
    /// It binds the engine inventory hash to a recorded source-provenance
    /// schema and digest.  The source digest is recorded evidence only; this
    /// loader does not present it as a signature or as an authenticity proof.
    private static func validateHostProvenance(
        at url: URL,
        root: URL,
        enginePath: String,
        engineSHA256: String
    ) throws -> [String: Any] {
        let object = try readProvenanceObject(at: url, root: root)
        try requireProvenanceString(object, key: "schema", equals: ManagedAndroidSystem.hostProvenanceSchema, path: url)
        try requireProvenanceString(object, key: "product", equals: ManagedAndroidSystem.product, path: url)
        try requireProvenanceString(object, key: "source_schema", equals: ManagedAndroidSystem.hostSourceSchema, path: url)
        try requireProvenanceString(object, key: "engine_path", equals: enginePath, path: url)

        guard let sourceSHA256 = object["source_sha256"] as? String, validSHA256(sourceSHA256) else {
            throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: "source_sha256 must be a SHA-256 digest")
        }
        guard let recordedEngineSHA256 = object["engine_sha256"] as? String,
              validSHA256(recordedEngineSHA256) else {
            throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: "engine_sha256 must be a SHA-256 digest")
        }
        guard recordedEngineSHA256.caseInsensitiveCompare(engineSHA256) == .orderedSame else {
            throw ManagedAndroidSystemError.hashMismatch(
                path: enginePath,
                expected: engineSHA256.lowercased(),
                actual: recordedEngineSHA256.lowercased()
            )
        }
        return object
    }

    /// Derive the native IOSurface capability from package evidence. A
    /// missing layer is the normal state for v6 and earlier packages and
    /// deliberately returns false. An explicitly accepted layer is held to a
    /// stricter contract: its production marker, delta, backend, transport,
    /// and host-provenance digest must all agree with the current inventory.
    private static func validateNativeIOSurfaceTransportCapability(
        _ host: [String: Any],
        hostProvenancePath: String,
        hostProvenanceSHA256: String,
        releaseID: String,
        inventory: [String: ManagedAndroidSystemFile],
        root: URL,
        allowUnacceptedMarker: Bool
    ) throws -> Bool {
        guard let rawLayer = host["derived_iosurface_transport_layer"] else {
            return false
        }
        guard let layer = rawLayer as? [String: Any] else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: hostProvenancePath,
                reason: "derived_iosurface_transport_layer must be an object"
            )
        }

        // Staged candidates can carry all implementation evidence before the
        // performance/lifecycle gates promote them. They remain legacy until
        // this explicit boolean is true.
        // The first staged IOSurface candidates predate the promotion field.
        // Treat an absent marker exactly like an unaccepted candidate so an
        // old package can still be selected through the legacy path.
        guard let rawAccepted = layer["production_rollout_accepted"] else {
            return false
        }
        guard let accepted = rawAccepted as? Bool else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: hostProvenancePath,
                reason: "derived_iosurface_transport_layer.production_rollout_accepted must be a boolean"
            )
        }
        guard accepted || allowUnacceptedMarker else { return false }

        let hostURL = root.appendingPathComponent(hostProvenancePath, isDirectory: false)
        try requireProvenanceString(
            layer,
            key: "schema",
            equals: ManagedAndroidSystem.iosurfaceTransportHostLayerSchema,
            path: hostURL
        )
        try requireProvenanceString(layer, key: "release_id", equals: releaseID, path: hostURL)
        try requireProvenanceString(
            layer,
            key: "delta_provenance_path",
            equals: ManagedAndroidSystem.iosurfaceTransportDeltaPath,
            path: hostURL
        )
        try requireProvenanceBool(layer, key: "base_engine_lineage_preserved", equals: true, path: hostProvenancePath)
        try requireProvenanceBool(layer, key: "base_guest_preserved", equals: true, path: hostProvenancePath)
        try requireProvenanceBool(layer, key: "host_gpu_required", equals: true, path: hostProvenancePath)
        try requireProvenanceBool(layer, key: "zero_copy_candidate", equals: true, path: hostProvenancePath)

        let backendEntry = try requireInventoryRegularFile(
            ManagedAndroidSystem.iosurfaceTransportBackendPath,
            inventory: inventory,
            provenancePath: hostProvenancePath
        )
        try requireProvenanceString(
            layer,
            key: "base_backend_path",
            equals: ManagedAndroidSystem.iosurfaceTransportBackendPath,
            path: hostURL
        )
        try requireProvenanceString(
            layer,
            key: "derived_backend_path",
            equals: ManagedAndroidSystem.iosurfaceTransportBackendPath,
            path: hostURL
        )
        try requireProvenanceSHA256(layer, key: "base_backend_sha256", path: hostProvenancePath)
        guard let derivedBackendSHA256 = layer["derived_backend_sha256"] as? String,
              validSHA256(derivedBackendSHA256),
              derivedBackendSHA256.caseInsensitiveCompare(backendEntry.sha256) == .orderedSame else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: hostProvenancePath,
                reason: "derived_backend_sha256 must match the package backend inventory"
            )
        }
        try validateNativeTransportDescriptor(
            layer["transport"],
            path: hostProvenancePath + ":derived_iosurface_transport_layer.transport"
        )

        guard let deltaEntry = inventory[ManagedAndroidSystem.iosurfaceTransportDeltaPath],
              deltaEntry.kind == .regular else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: hostProvenancePath,
                reason: "the accepted IOSurface layer requires a regular delta file in the package inventory"
            )
        }
        let deltaURL = root.appendingPathComponent(
            ManagedAndroidSystem.iosurfaceTransportDeltaPath,
            isDirectory: false
        )
        let delta = try readProvenanceObject(at: deltaURL, root: root)
        try requireProvenanceString(
            delta,
            key: "schema",
            equals: ManagedAndroidSystem.iosurfaceTransportDeltaSchema,
            path: deltaURL
        )
        try requireProvenanceString(delta, key: "release_id", equals: releaseID, path: deltaURL)

        let backendDelta = try requireProvenanceObject(delta["backend_delta"], key: "backend_delta", path: deltaURL)
        try requireProvenanceString(
            backendDelta,
            key: "path",
            equals: ManagedAndroidSystem.iosurfaceTransportBackendPath,
            path: deltaURL
        )
        try requireProvenanceSHA256(backendDelta, key: "base_sha256", path: deltaURL.path)
        guard let derivedDeltaSHA256 = backendDelta["derived_sha256"] as? String,
              validSHA256(derivedDeltaSHA256),
              derivedDeltaSHA256.caseInsensitiveCompare(backendEntry.sha256) == .orderedSame,
              derivedDeltaSHA256.caseInsensitiveCompare(derivedBackendSHA256) == .orderedSame else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: deltaURL.path,
                reason: "backend_delta.derived_sha256 must match both the package backend and host layer"
            )
        }

        let derivedHost = try requireProvenanceObject(
            delta["derived_host_provenance"],
            key: "derived_host_provenance",
            path: deltaURL
        )
        try requireProvenanceString(derivedHost, key: "path", equals: hostProvenancePath, path: deltaURL)
        try requireProvenanceSHA256(derivedHost, key: "base_sha256", path: deltaURL.path)
        guard let derivedHostSHA256 = derivedHost["derived_sha256"] as? String,
              validSHA256(derivedHostSHA256),
              derivedHostSHA256.caseInsensitiveCompare(hostProvenanceSHA256) == .orderedSame else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: deltaURL.path,
                reason: "derived_host_provenance.derived_sha256 must match the verified host provenance file"
            )
        }

        let changedPaths = delta["changed_paths"] as? [String] ?? []
        let expectedPaths: Set<String> = [
            ManagedAndroidSystem.manifestFilename,
            ManagedAndroidSystem.iosurfaceTransportBackendPath,
            ManagedAndroidSystem.iosurfaceTransportDeltaPath,
            hostProvenancePath,
        ]
        guard Set(changedPaths) == expectedPaths else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: deltaURL.path,
                reason: "accepted IOSurface delta changed_paths is not bound to the reviewed package files"
            )
        }
        return true
    }

    private static func requireInventoryRegularFile(
        _ path: String,
        inventory: [String: ManagedAndroidSystemFile],
        provenancePath: String
    ) throws -> ManagedAndroidSystemFile {
        guard let entry = inventory[path], entry.kind == .regular else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: provenancePath,
                reason: "required regular inventory entry is missing: " + path
            )
        }
        return entry
    }

    private static func requireProvenanceObject(
        _ value: Any?,
        key: String,
        path: URL
    ) throws -> [String: Any] {
        guard let object = value as? [String: Any] else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: path.path,
                reason: key + " must be an object"
            )
        }
        return object
    }

    private static func requireProvenanceBool(
        _ object: [String: Any],
        key: String,
        equals expected: Bool,
        path: String
    ) throws {
        guard let value = object[key] as? Bool, value == expected else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: path,
                reason: key + " must equal " + String(expected)
            )
        }
    }

    private static func requireProvenanceSHA256(
        _ object: [String: Any],
        key: String,
        path: String
    ) throws {
        guard let value = object[key] as? String, validSHA256(value) else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: path,
                reason: key + " must be a SHA-256 digest"
            )
        }
    }

    private static func validateNativeTransportDescriptor(
        _ value: Any?,
        path: String,
        requireName: Bool = true
    ) throws {
        let descriptor: [String: Any]
        if let string = value as? String {
            descriptor = ["name": string]
        } else if let object = value as? [String: Any] {
            descriptor = object
        } else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: path,
                reason: "transport must be a string or object"
            )
        }
        let name = (descriptor["name"] as? String)
            ?? (descriptor["kind"] as? String)
            ?? (descriptor["mode"] as? String)
            ?? (descriptor["protocol"] as? String)
            ?? ""
        let normalized = name.lowercased().replacingOccurrences(of: "_", with: "-")
        if requireName && ![
            "native-iosurface-mach-send-right",
            "iosurface-mach-send-right",
            "native-iosurface",
            "iosurface",
        ].contains(normalized) {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: path,
                reason: "transport must identify the native IOSurface Mach-send-right path"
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
        ] where descriptor[key] as? Bool == true {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: path,
                reason: "transport." + key + " must not be true"
            )
        }
        for key in ["zero_copy", "gpu_resident", "metal_surface_backed"] {
            if let value = descriptor[key] as? Bool, !value {
                throw ManagedAndroidSystemError.invalidProvenance(
                    path: path,
                    reason: "transport." + key + " must be true when declared"
                )
            }
        }
        if let nested = descriptor["descriptor"] as? [String: Any] {
            try validateNativeTransportDescriptor(
                nested,
                path: path + ".descriptor",
                requireName: false
            )
        }
    }

    private static func readProvenanceObject(at url: URL, root: URL) throws -> [String: Any] {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(resolved, root: root) else {
            throw ManagedAndroidSystemError.symlinkEscapesRoot(path: url.path, destination: resolved.path)
        }
        guard !isSymlink(url), isRegularFile(url) else {
            throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: "file must be a regular non-symlink")
        }
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size <= ManagedAndroidSystem.maximumManifestBytes else {
                throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: "JSON exceeds the 4 MiB limit")
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: Int(ManagedAndroidSystem.maximumManifestBytes) + 1) ?? Data()
        } catch let error as ManagedAndroidSystemError {
            throw error
        } catch {
            throw ManagedAndroidSystemError.unreadable(path: url.path, message: error.localizedDescription)
        }
        guard data.count <= Int(ManagedAndroidSystem.maximumManifestBytes) else {
            throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: "JSON exceeds the 4 MiB limit")
        }
        do {
            guard let object = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: "JSON root must be an object")
            }
            return object
        } catch let error as ManagedAndroidSystemError {
            throw error
        } catch {
            throw ManagedAndroidSystemError.invalidProvenance(path: url.path, reason: error.localizedDescription)
        }
    }

    private static func requireProvenanceString(
        _ object: [String: Any],
        key: String,
        equals expected: String,
        path: URL
    ) throws {
        guard let value = object[key] as? String, value == expected else {
            throw ManagedAndroidSystemError.invalidProvenance(
                path: path.path,
                reason: "\(key) must equal \(expected)"
            )
        }
    }

    private static func validateRequiredRegularFile(
        _ relativePath: String,
        inventory: [String: ManagedAndroidSystemFile],
        root: URL
    ) throws -> URL {
        guard let entry = inventory[relativePath] else {
            throw ManagedAndroidSystemError.requiredFileMissing(relativePath)
        }
        guard entry.kind == .regular else {
            throw ManagedAndroidSystemError.requiredFileNotRegular(relativePath)
        }
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        guard isRegularFile(url), !isSymlink(url) else {
            throw ManagedAndroidSystemError.requiredFileNotRegular(relativePath)
        }
        return url
    }

    private static func validateRequiredDirectory(_ relativePath: String, root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: true)
        guard fileManagerExists(url) else {
            throw ManagedAndroidSystemError.requiredDirectoryMissing(relativePath)
        }
        guard !isSymlink(url) else {
            throw ManagedAndroidSystemError.requiredDirectorySymlink(relativePath)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ManagedAndroidSystemError.requiredDirectoryMissing(relativePath)
        }
        return url
    }

    private static func validateRegularEntry(
        _ entry: ManagedAndroidSystemFile,
        at url: URL
    ) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw ManagedAndroidSystemError.unreadable(path: entry.path, message: error.localizedDescription)
        }
        let actualSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard actualSize == entry.size else {
            throw ManagedAndroidSystemError.sizeMismatch(path: entry.path, expected: entry.size, actual: actualSize)
        }
        let actualHash = try sha256(of: url, path: entry.path)
        guard actualHash.caseInsensitiveCompare(entry.sha256) == .orderedSame else {
            throw ManagedAndroidSystemError.hashMismatch(
                path: entry.path,
                expected: entry.sha256.lowercased(),
                actual: actualHash
            )
        }
    }

    private static func validateSymlinkEntry(
        _ entry: ManagedAndroidSystemFile,
        at url: URL,
        root: URL
    ) throws {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path), !target.isEmpty else {
            throw ManagedAndroidSystemError.symlinkTargetMissing(entry.path)
        }
        guard let targetData = target.data(using: .utf8) else {
            throw ManagedAndroidSystemError.invalidField("files[\(entry.path)].target")
        }
        let actualSize = UInt64(targetData.count)
        guard actualSize == entry.size else {
            throw ManagedAndroidSystemError.sizeMismatch(path: entry.path, expected: entry.size, actual: actualSize)
        }
        let actualHash = digest(targetData)
        guard actualHash.caseInsensitiveCompare(entry.sha256) == .orderedSame else {
            throw ManagedAndroidSystemError.hashMismatch(
                path: entry.path,
                expected: entry.sha256.lowercased(),
                actual: actualHash
            )
        }

        let targetURL: URL
        if target.hasPrefix("/") {
            targetURL = URL(fileURLWithPath: target, isDirectory: false)
        } else {
            targetURL = url.deletingLastPathComponent().appendingPathComponent(target, isDirectory: false)
        }
        let resolved = targetURL.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(resolved, root: root) else {
            throw ManagedAndroidSystemError.symlinkEscapesRoot(path: entry.path, destination: resolved.path)
        }
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            throw ManagedAndroidSystemError.symlinkTargetMissing(entry.path)
        }
    }

    private static func validateSourceProperties(at url: URL, buildPropertiesAt: URL? = nil) throws {
        let properties = try readProperties(at: url)
        if let abi = properties["SystemImage.Abi"], abi != ManagedAndroidSystem.abi {
            throw ManagedAndroidSystemError.invalidSourceProperties("SystemImage.Abi must be \(ManagedAndroidSystem.abi)")
        }
        if let tag = properties["SystemImage.TagId"], tag != "meomeo" {
            throw ManagedAndroidSystemError.invalidSourceProperties("SystemImage.TagId must be meomeo")
        }
        guard let api = properties["AndroidVersion.ApiLevel"] else {
            throw ManagedAndroidSystemError.invalidSourceProperties("AndroidVersion.ApiLevel must be present")
        }
        guard let sourceAPI = parseAndroidAPIVersion(api) else {
            throw ManagedAndroidSystemError.invalidSourceProperties(
                "AndroidVersion.ApiLevel must use major[.minor] decimal form (got \(api))"
            )
        }
        guard sourceAPI.major == ManagedAndroidSystem.apiLevel else {
            throw ManagedAndroidSystemError.invalidSourceProperties(
                "AndroidVersion.ApiLevel major must be \(ManagedAndroidSystem.apiLevel) (got \(api))"
            )
        }
        if let buildPropertiesAt {
            try validateBuildAPIVersion(
                sourceRaw: api,
                sourceAPI: sourceAPI,
                properties: readProperties(at: buildPropertiesAt)
            )
        }
        if let packageID = properties["Pkg.Path"], packageID != ManagedAndroidSystem.sourcePropertiesPackageID {
            throw ManagedAndroidSystemError.invalidSourceProperties("Pkg.Path must be \(ManagedAndroidSystem.sourcePropertiesPackageID)")
        }
    }

    private static func readProperties(at url: URL) throws -> [String: String] {
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: 64 * 1024) ?? Data()
        } catch {
            throw ManagedAndroidSystemError.unreadable(path: url.path, message: error.localizedDescription)
        }
        let text = String(decoding: data, as: UTF8.self)
        var properties: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else {
                continue
            }
            let key = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            properties[key] = value
        }
        return properties
    }

    private static func parseAndroidAPIVersion(_ raw: String) -> (major: Int, minor: Int?)? {
        let components = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 1 || components.count == 2 else { return nil }

        func parseComponent(_ component: Substring) -> Int? {
            guard !component.isEmpty,
                  component.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  (component.count == 1 || component.first != "0") else {
                return nil
            }
            return Int(String(component))
        }

        guard let major = parseComponent(components[0]) else { return nil }
        let minor: Int?
        if components.count == 2 {
            guard let parsedMinor = parseComponent(components[1]) else { return nil }
            minor = parsedMinor
        } else {
            minor = nil
        }
        return (major, minor)
    }

    private static func validateBuildAPIVersion(
        sourceRaw: String,
        sourceAPI: (major: Int, minor: Int?),
        properties: [String: String]
    ) throws {
        let baseKeys = ["ro.build.version.sdk", "ro.system.build.version.sdk"]
        let baseValues = baseKeys.compactMap { key -> (String, String)? in
            guard let value = properties[key] else { return nil }
            return (key, value)
        }
        guard !baseValues.isEmpty else {
            throw ManagedAndroidSystemError.invalidSourceProperties(
                "build.prop must include ro.build.version.sdk or ro.system.build.version.sdk"
            )
        }

        for (key, raw) in baseValues {
            guard let parsed = parseAndroidAPIVersion(raw), parsed.minor == nil else {
                throw ManagedAndroidSystemError.invalidSourceProperties(
                    "build.prop \(key) must contain the base major API only (got \(raw))"
                )
            }
            guard parsed.major == sourceAPI.major else {
                throw ManagedAndroidSystemError.invalidSourceProperties(
                    "build.prop \(key) does not match AndroidVersion.ApiLevel \(sourceRaw)"
                )
            }
        }

        let fullKeys = ["ro.build.version.sdk_full", "ro.system.build.version.sdk_full"]
        let fullValues = fullKeys.compactMap { key -> (String, String)? in
            guard let value = properties[key] else { return nil }
            return (key, value)
        }
        if sourceAPI.minor != nil && fullValues.isEmpty {
            throw ManagedAndroidSystemError.invalidSourceProperties(
                "build.prop must include ro.build.version.sdk_full or ro.system.build.version.sdk_full for AndroidVersion.ApiLevel \(sourceRaw)"
            )
        }

        var parsedFull: [(key: String, raw: String, api: (major: Int, minor: Int?))] = []
        for (key, raw) in fullValues {
            guard let api = parseAndroidAPIVersion(raw), api.major == sourceAPI.major else {
                throw ManagedAndroidSystemError.invalidSourceProperties(
                    "build.prop \(key) does not have major API \(sourceAPI.major) (got \(raw))"
                )
            }
            parsedFull.append((key, raw, api))
        }
        if let first = parsedFull.first {
            if parsedFull.dropFirst().contains(where: { $0.raw != first.raw }) {
                throw ManagedAndroidSystemError.invalidSourceProperties("build.prop full SDK API values disagree")
            }
            if let sourceMinor = sourceAPI.minor {
                guard first.raw == sourceRaw, first.api.minor == sourceMinor else {
                    throw ManagedAndroidSystemError.invalidSourceProperties(
                        "AndroidVersion.ApiLevel \(sourceRaw) does not match build.prop full SDK API \(first.raw)"
                    )
                }
            } else if first.api.minor != nil && first.api.minor != 0 {
                throw ManagedAndroidSystemError.invalidSourceProperties(
                    "AndroidVersion.ApiLevel \(sourceRaw) does not identify build.prop full SDK API \(first.raw)"
                )
            }
        }
    }

    private static func validateExecutable(_ url: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw ManagedAndroidSystemError.executableMissing(url)
        }
    }

    private static func validateMachO(_ url: URL) throws {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let magic = try handle.read(upToCount: 4) ?? Data()
            let valid = [
                Data([0xfe, 0xed, 0xfa, 0xce]), Data([0xce, 0xfa, 0xed, 0xfe]),
                Data([0xfe, 0xed, 0xfa, 0xcf]), Data([0xcf, 0xfa, 0xed, 0xfe]),
                Data([0xca, 0xfe, 0xba, 0xbe]), Data([0xbe, 0xba, 0xfe, 0xca]),
            ]
            guard valid.contains(magic) else {
                throw ManagedAndroidSystemError.engineNotMachO(url)
            }
        } catch let error as ManagedAndroidSystemError {
            throw error
        } catch {
            throw ManagedAndroidSystemError.unreadable(path: url.path, message: error.localizedDescription)
        }
    }

    private static func sha256(of url: URL, path: String) throws -> String {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try BoundedFileSHA256.hexDigest(
                from: handle,
                chunkBytes: ManagedAndroidSystem.hashChunkBytes
            )
        } catch {
            throw ManagedAndroidSystemError.unreadable(path: path, message: error.localizedDescription)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"), !path.contains("\0") else {
            throw ManagedAndroidSystemError.invalidRelativePath(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !path.hasSuffix("/") else {
            throw ManagedAndroidSystemError.invalidRelativePath(path)
        }
        guard path.unicodeScalars.allSatisfy({ scalar in scalar.value >= 0x20 && scalar.value != 0x7f }) else {
            throw ManagedAndroidSystemError.invalidRelativePath(path)
        }
    }

    private static func requireEqual(_ actual: String, _ expected: String, field: String) throws {
        guard actual == expected else {
            throw ManagedAndroidSystemError.productMismatch(field: field, expected: expected, actual: actual)
        }
    }

    private static func validReleaseID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 256 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (scalar.isAlphaNumeric || scalar.value == 45 || scalar.value == 95 || scalar.value == 46 || scalar.value == 43)
        }
    }

    private static func validSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 65 && scalar.value <= 70) ||
            (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    private static func inventoryEntry(
        for path: String,
        inventory: [String: ManagedAndroidSystemFile]
    ) throws -> ManagedAndroidSystemFile {
        guard let entry = inventory[path] else {
            throw ManagedAndroidSystemError.requiredFileMissing(path)
        }
        return entry
    }

    private static func relativePath(of url: URL, root: URL) throws -> String {
        // Foundation can return /var URLs for children enumerated beneath a
        // /private/var root. Resolve the parent only: resolving the leaf would
        // erase a symlink entry's own name and break inventory verification.
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let canonicalChild = url.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(url.lastPathComponent).standardizedFileURL
        let rootPath = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard canonicalChild.path.hasPrefix(rootPath) else {
            throw ManagedAndroidSystemError.unreadable(path: url.path, message: "enumerated entry is outside the managed system")
        }
        return String(canonicalChild.path.dropFirst(rootPath.count))
    }

    private static func isWithin(_ url: URL, root: URL) -> Bool {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path == root.path || url.path.hasPrefix(rootPath)
    }

    private static func fileManagerExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            return true
        }
        return isSymlink(url)
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeRegular
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }
}

private extension Unicode.Scalar {
    var isAlphaNumeric: Bool {
        (value >= 48 && value <= 57) || (value >= 65 && value <= 90) || (value >= 97 && value <= 122)
    }
}
