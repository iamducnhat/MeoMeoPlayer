import CryptoKit
import EmulatorCore
import Foundation

/// The JSON receipt emitted by `prepare-android-engine.py`.
///
/// A receipt describes a host-engine artifact only.  It does not assert that
/// Android booted, that a display was observed, or that any game, store, or
/// integrity service accepts the guest.
public struct AndroidEngineReceipt: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.android-engine-receipt.v1"

    public let schema: String
    public let product: String?
    public let component: String?
    public let archiveRoot: String
    public let enginePath: String
    public let engineRelativePath: String
    public let engineSHA256: String
    public let zipSHA256: String
    public let archiveSHA256: String?
    public let archiveFilename: String?
    public let archiveBytes: UInt64?
    public let sourceProvenancePath: String
    public let sourceProvenanceSHA256: String
    public let pinnedManifestPath: String
    public let pinnedManifestSHA256: String
    public let buildProvenancePath: String?
    public let buildProvenanceSchema: String?
    public let target: String?
    public let configuration: String?
    public let sdkBinaryCopy: Bool
    public let customGuestBuilt: Bool
    public let gameCompatibility: Bool
    public let playStore: Bool
    public let playIntegrity: Bool
    public let claims: AndroidEngineReceiptClaims?

    public init(
        schema: String = AndroidEngineReceipt.currentSchema,
        product: String? = "MeoMeoPlayer",
        component: String? = "aosp-android-emulator-host-engine",
        archiveRoot: String,
        enginePath: String,
        engineRelativePath: String,
        engineSHA256: String,
        zipSHA256: String,
        archiveSHA256: String? = nil,
        archiveFilename: String? = nil,
        archiveBytes: UInt64? = nil,
        sourceProvenancePath: String,
        sourceProvenanceSHA256: String,
        pinnedManifestPath: String,
        pinnedManifestSHA256: String,
        buildProvenancePath: String? = nil,
        buildProvenanceSchema: String? = nil,
        target: String? = "darwin_aarch64",
        configuration: String? = "release",
        sdkBinaryCopy: Bool = false,
        customGuestBuilt: Bool = false,
        gameCompatibility: Bool = false,
        playStore: Bool = false,
        playIntegrity: Bool = false,
        claims: AndroidEngineReceiptClaims? = AndroidEngineReceiptClaims()
    ) {
        self.schema = schema
        self.product = product
        self.component = component
        self.archiveRoot = archiveRoot
        self.enginePath = enginePath
        self.engineRelativePath = engineRelativePath
        self.engineSHA256 = engineSHA256
        self.zipSHA256 = zipSHA256
        self.archiveSHA256 = archiveSHA256
        self.archiveFilename = archiveFilename
        self.archiveBytes = archiveBytes
        self.sourceProvenancePath = sourceProvenancePath
        self.sourceProvenanceSHA256 = sourceProvenanceSHA256
        self.pinnedManifestPath = pinnedManifestPath
        self.pinnedManifestSHA256 = pinnedManifestSHA256
        self.buildProvenancePath = buildProvenancePath
        self.buildProvenanceSchema = buildProvenanceSchema
        self.target = target
        self.configuration = configuration
        self.sdkBinaryCopy = sdkBinaryCopy
        self.customGuestBuilt = customGuestBuilt
        self.gameCompatibility = gameCompatibility
        self.playStore = playStore
        self.playIntegrity = playIntegrity
        self.claims = claims
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case product
        case component
        case archiveRoot = "archive_root"
        case enginePath = "engine_path"
        case engineRelativePath = "engine_relative_path"
        case engineSHA256 = "engine_sha256"
        case zipSHA256 = "zip_sha256"
        case archiveSHA256 = "archive_sha256"
        case archiveFilename = "archive_filename"
        case archiveBytes = "archive_bytes"
        case sourceProvenancePath = "source_provenance_path"
        case sourceProvenanceSHA256 = "source_provenance_sha256"
        case pinnedManifestPath = "pinned_manifest_path"
        case pinnedManifestSHA256 = "pinned_manifest_sha256"
        case buildProvenancePath = "build_provenance_path"
        case buildProvenanceSchema = "build_provenance_schema"
        case target
        case configuration
        case sdkBinaryCopy = "sdk_binary_copy"
        case customGuestBuilt = "custom_guest_built"
        case gameCompatibility = "game_compatibility"
        case playStore = "play_store"
        case playIntegrity = "play_integrity"
        case claims
    }

    /// Load only a bounded JSON receipt.  Binary engine and provenance files
    /// are never loaded through this method; their hashes are streamed by the
    /// verifier below.
    public static func load(from url: URL) throws -> AndroidEngineReceipt {
        let receiptURL = url.standardizedFileURL
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: receiptURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw AndroidEngineReceiptError.receiptMissing(receiptURL)
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: receiptURL.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular else {
            throw AndroidEngineReceiptError.receiptNotRegular(receiptURL)
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard size <= AndroidEngineReceiptVerifier.maxReceiptBytes else {
            throw AndroidEngineReceiptError.receiptTooLarge(receiptURL, size)
        }
        do {
            let data = try Data(contentsOf: receiptURL, options: [.mappedIfSafe])
            return try JSONDecoder().decode(AndroidEngineReceipt.self, from: data)
        } catch let error as AndroidEngineReceiptError {
            throw error
        } catch {
            throw AndroidEngineReceiptError.invalidReceipt(receiptURL, error.localizedDescription)
        }
    }
}

/// The nested receipt claims are intentionally separate from the top-level
/// fields.  If a producer includes them, every claim must remain false; a
/// successful host-engine verification must never turn these into readiness
/// claims.
public struct AndroidEngineReceiptClaims: Codable, Equatable, Sendable {
    public let customGuestBuilt: Bool
    public let game: Bool
    public let store: Bool
    public let integrity: Bool

    public init(
        customGuestBuilt: Bool = false,
        game: Bool = false,
        store: Bool = false,
        integrity: Bool = false
    ) {
        self.customGuestBuilt = customGuestBuilt
        self.game = game
        self.store = store
        self.integrity = integrity
    }

    private enum CodingKeys: String, CodingKey {
        case customGuestBuilt
        case game
        case store
        case integrity
    }
}

public struct VerifiedAndroidEngine: Equatable, Sendable {
    public let receipt: AndroidEngineReceipt
    public let receiptURL: URL
    public let archiveRoot: URL
    public let engineURL: URL
    public let engineSHA256: String
    public let zipSHA256: String
    public let sourceProvenanceSHA256: String
    public let pinnedManifestSHA256: String
    public let target: String
    public let configuration: String?

    public init(
        receipt: AndroidEngineReceipt,
        receiptURL: URL,
        archiveRoot: URL,
        engineURL: URL,
        engineSHA256: String,
        zipSHA256: String,
        sourceProvenanceSHA256: String,
        pinnedManifestSHA256: String,
        target: String,
        configuration: String?
    ) {
        self.receipt = receipt
        self.receiptURL = receiptURL
        self.archiveRoot = archiveRoot
        self.engineURL = engineURL
        self.engineSHA256 = engineSHA256
        self.zipSHA256 = zipSHA256
        self.sourceProvenanceSHA256 = sourceProvenanceSHA256
        self.pinnedManifestSHA256 = pinnedManifestSHA256
        self.target = target
        self.configuration = configuration
    }

    /// Preserve the official SDK root and ADB executable.  Only the host
    /// emulator process is selected from this verified artifact.
    public func runtimeSDK(using official: SDKInstallation) -> SDKInstallation {
        SDKInstallation(
            root: official.root,
            emulator: engineURL,
            adb: official.adb,
            avdmanager: official.avdmanager,
            sdkmanager: official.sdkmanager
        )
    }
}

public enum AndroidEngineReceiptError: Error, LocalizedError, Equatable, Sendable {
    case receiptMissing(URL)
    case receiptNotRegular(URL)
    case receiptTooLarge(URL, UInt64)
    case invalidReceipt(URL, String)
    case unsupportedSchema(String)
    case invalidField(String)
    case unsupportedTarget(String?)
    case prohibitedClaim(String)
    case invalidArchiveRoot(URL)
    case archiveRootNotPrivate(URL)
    case archiveRootInsideDocuments(URL)
    case pathNotAbsolute(field: String, value: String)
    case unsafePath(field: String, value: String)
    case pathEscapesArchive(field: String, path: URL, root: URL)
    case pathDoesNotMatch(field: String)
    case symlinkEscapesArchive(field: String, path: URL, root: URL)
    case symlinkNotAllowed(field: String, path: URL)
    case missingArtifact(field: String, path: URL)
    case artifactNotRegular(field: String, path: URL)
    case artifactNotExecutable(URL)
    case artifactNotMachO(URL)
    case engineInsideSDK(URL, URL)
    case engineIsSDKEmulator(URL)
    case invalidSHA256(field: String, value: String)
    case hashMismatch(field: String, expected: String, actual: String)
    case cannotRead(field: String, path: URL, message: String)

    public var errorDescription: String? {
        switch self {
        case .receiptMissing(let url): return "Android engine receipt does not exist: \(url.path)."
        case .receiptNotRegular(let url): return "Android engine receipt is not a regular file: \(url.path)."
        case .receiptTooLarge(let url, let size): return "Android engine receipt is too large (\(size) bytes): \(url.path)."
        case .invalidReceipt(let url, let message): return "Android engine receipt is invalid at \(url.path): \(message)."
        case .unsupportedSchema(let schema): return "Unsupported Android engine receipt schema: \(schema)."
        case .invalidField(let field): return "Android engine receipt has an invalid field: \(field)."
        case .unsupportedTarget(let target): return "Android engine receipt target is not darwin_aarch64: \(target ?? "missing")."
        case .prohibitedClaim(let claim): return "Android engine receipt contains a prohibited claim: \(claim)."
        case .invalidArchiveRoot(let url): return "Android engine archive root is not a directory: \(url.path)."
        case .archiveRootNotPrivate(let url): return "Android engine archive root is not private: \(url.path)."
        case .archiveRootInsideDocuments(let url): return "Android engine archive root must be outside Documents: \(url.path)."
        case .pathNotAbsolute(let field, let value): return "Android engine receipt path \(field) is not absolute: \(value)."
        case .unsafePath(let field, let value): return "Android engine receipt path \(field) contains unsafe components: \(value)."
        case .pathEscapesArchive(let field, let path, let root): return "Android engine receipt path \(field) escapes \(root.path): \(path.path)."
        case .pathDoesNotMatch(let field): return "Android engine receipt path \(field) does not match its recorded archive-relative path."
        case .symlinkEscapesArchive(let field, let path, let root): return "Android engine symlink \(field) escapes \(root.path): \(path.path)."
        case .symlinkNotAllowed(let field, let path): return "Android engine receipt \(field) must not be a symlink: \(path.path)."
        case .missingArtifact(let field, let path): return "Android engine receipt artifact \(field) is missing: \(path.path)."
        case .artifactNotRegular(let field, let path): return "Android engine receipt artifact \(field) is not a regular file: \(path.path)."
        case .artifactNotExecutable(let url): return "Android engine is not executable: \(url.path)."
        case .artifactNotMachO(let url): return "Android engine is not a Mach-O executable: \(url.path)."
        case .engineInsideSDK(let engine, let sdk): return "Android engine is inside the official SDK root \(sdk.path): \(engine.path)."
        case .engineIsSDKEmulator(let url): return "Android engine points at the official SDK emulator: \(url.path)."
        case .invalidSHA256(let field, let value): return "Android engine receipt hash \(field) is not a SHA-256 digest: \(value)."
        case .hashMismatch(let field, let expected, let actual): return "Android engine \(field) hash mismatch: expected \(expected), got \(actual)."
        case .cannotRead(let field, let path, let message): return "Could not read Android engine \(field) at \(path.path): \(message)."
        }
    }
}

public enum AndroidEngineReceiptVerifier {
    public static let maxReceiptBytes: UInt64 = 1 * 1_024 * 1_024
    private static let hashChunkBytes = 1 * 1_024 * 1_024

    public static func loadVerified(
        from receiptURL: URL,
        officialSDK: SDKInstallation
    ) throws -> VerifiedAndroidEngine {
        let receipt = try AndroidEngineReceipt.load(from: receiptURL)
        return try verify(receipt, at: receiptURL, officialSDK: officialSDK)
    }

    public static func verify(
        _ receipt: AndroidEngineReceipt,
        at receiptURL: URL,
        officialSDK: SDKInstallation
    ) throws -> VerifiedAndroidEngine {
        guard receipt.schema == AndroidEngineReceipt.currentSchema else {
            throw AndroidEngineReceiptError.unsupportedSchema(receipt.schema)
        }
        guard receipt.target == "darwin_aarch64" else {
            throw AndroidEngineReceiptError.unsupportedTarget(receipt.target)
        }
        try validateClaims(receipt)
        try validateHash(receipt.engineSHA256, field: "engine_sha256")
        try validateHash(receipt.zipSHA256, field: "zip_sha256")
        if let archiveSHA256 = receipt.archiveSHA256 {
            try validateHash(archiveSHA256, field: "archive_sha256")
        }
        try validateHash(receipt.sourceProvenanceSHA256, field: "source_provenance_sha256")
        try validateHash(receipt.pinnedManifestSHA256, field: "pinned_manifest_sha256")

        let root = try privateArchiveRoot(receipt.archiveRoot)
        let engine = try absolutePath(receipt.enginePath, field: "engine_path")
        let source = try absolutePath(receipt.sourceProvenancePath, field: "source_provenance_path")
        let pinned = try absolutePath(receipt.pinnedManifestPath, field: "pinned_manifest_path")
        let relative = try relativePath(receipt.engineRelativePath, field: "engine_relative_path")

        let resolvedEngine = try artifactPath(
            engine,
            field: "engine_path",
            root: root,
            allowSymlinkInsideRoot: true
        )
        let relativeEngine = root
            .appendingPathComponent(relative, isDirectory: false)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard relativeEngine.path == resolvedEngine.path else {
            throw AndroidEngineReceiptError.pathDoesNotMatch(field: "engine_relative_path")
        }

        try validateRegularFile(resolvedEngine, field: "engine_path")
        guard FileManager.default.isExecutableFile(atPath: resolvedEngine.path) else {
            throw AndroidEngineReceiptError.artifactNotExecutable(resolvedEngine)
        }
        try validateMachO(resolvedEngine)

        let sdkRoot = officialSDK.root.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        let sdkEmulator = officialSDK.emulator.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        if resolvedEngine.path == sdkEmulator.path {
            throw AndroidEngineReceiptError.engineIsSDKEmulator(resolvedEngine)
        }
        if isWithin(resolvedEngine, root: sdkRoot) {
            throw AndroidEngineReceiptError.engineInsideSDK(resolvedEngine, sdkRoot)
        }

        try validateRecordedFile(source, field: "source_provenance_path", expectedHash: receipt.sourceProvenanceSHA256, rejectSymlink: true)
        try validateRecordedFile(pinned, field: "pinned_manifest_path", expectedHash: receipt.pinnedManifestSHA256, rejectSymlink: true)
        let engineHash = try sha256(of: resolvedEngine, field: "engine_path")
        guard engineHash == receipt.engineSHA256.lowercased() else {
            throw AndroidEngineReceiptError.hashMismatch(field: "engine_path", expected: receipt.engineSHA256.lowercased(), actual: engineHash)
        }

        guard let target = receipt.target else {
            throw AndroidEngineReceiptError.unsupportedTarget(nil)
        }
        return VerifiedAndroidEngine(
            receipt: receipt,
            receiptURL: receiptURL.standardizedFileURL,
            archiveRoot: root,
            engineURL: resolvedEngine,
            engineSHA256: engineHash,
            zipSHA256: receipt.zipSHA256.lowercased(),
            sourceProvenanceSHA256: receipt.sourceProvenanceSHA256.lowercased(),
            pinnedManifestSHA256: receipt.pinnedManifestSHA256.lowercased(),
            target: target,
            configuration: receipt.configuration
        )
    }

    private static func validateClaims(_ receipt: AndroidEngineReceipt) throws {
        if receipt.sdkBinaryCopy { throw AndroidEngineReceiptError.prohibitedClaim("sdk_binary_copy") }
        if receipt.customGuestBuilt { throw AndroidEngineReceiptError.prohibitedClaim("custom_guest_built") }
        if receipt.gameCompatibility { throw AndroidEngineReceiptError.prohibitedClaim("game_compatibility") }
        if receipt.playStore { throw AndroidEngineReceiptError.prohibitedClaim("play_store") }
        if receipt.playIntegrity { throw AndroidEngineReceiptError.prohibitedClaim("play_integrity") }
        if let claims = receipt.claims {
            if claims.customGuestBuilt { throw AndroidEngineReceiptError.prohibitedClaim("claims.customGuestBuilt") }
            if claims.game { throw AndroidEngineReceiptError.prohibitedClaim("claims.game") }
            if claims.store { throw AndroidEngineReceiptError.prohibitedClaim("claims.store") }
            if claims.integrity { throw AndroidEngineReceiptError.prohibitedClaim("claims.integrity") }
        }
    }

    private static func privateArchiveRoot(_ value: String) throws -> URL {
        let root = try absolutePath(value, field: "archive_root")
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AndroidEngineReceiptError.invalidArchiveRoot(resolved)
        }
        let attributes = try fileManager.attributesOfItem(atPath: resolved.path)
        guard let type = attributes[.type] as? FileAttributeType, type == .typeDirectory else {
            throw AndroidEngineReceiptError.invalidArchiveRoot(resolved)
        }
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        guard permissions & 0o077 == 0, permissions & 0o700 == 0o700 else {
            throw AndroidEngineReceiptError.archiveRootNotPrivate(resolved)
        }
        let documents = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        if isWithin(resolved, root: documents) {
            throw AndroidEngineReceiptError.archiveRootInsideDocuments(resolved)
        }
        return resolved
    }

    private static func absolutePath(_ value: String, field: String) throws -> URL {
        guard !value.isEmpty, value.hasPrefix("/") else {
            throw AndroidEngineReceiptError.pathNotAbsolute(field: field, value: value)
        }
        guard !value.contains("\0"), !value.contains("\\") else {
            throw AndroidEngineReceiptError.unsafePath(field: field, value: value)
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw AndroidEngineReceiptError.unsafePath(field: field, value: value)
        }
        return URL(fileURLWithPath: value, isDirectory: false).standardizedFileURL
    }

    private static func relativePath(_ value: String, field: String) throws -> String {
        guard !value.isEmpty, !value.hasPrefix("/"), !value.contains("\0"), !value.contains("\\") else {
            throw AndroidEngineReceiptError.unsafePath(field: field, value: value)
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw AndroidEngineReceiptError.unsafePath(field: field, value: value)
        }
        return components.map(String.init).joined(separator: "/")
    }

    private static func artifactPath(
        _ candidate: URL,
        field: String,
        root: URL,
        allowSymlinkInsideRoot: Bool
    ) throws -> URL {
        let lexical = candidate.standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(resolved, root: root) else {
            if isWithin(lexical, root: root) || isSymlink(candidate) {
                throw AndroidEngineReceiptError.symlinkEscapesArchive(field: field, path: resolved, root: root)
            }
            throw AndroidEngineReceiptError.pathEscapesArchive(field: field, path: lexical, root: root)
        }
        if !allowSymlinkInsideRoot, isSymlink(candidate) {
            throw AndroidEngineReceiptError.symlinkNotAllowed(field: field, path: candidate)
        }
        return resolved
    }

    private static func validateRegularFile(_ url: URL, field: String) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw AndroidEngineReceiptError.missingArtifact(field: field, path: url)
        }
        guard !isDirectory.boolValue else {
            throw AndroidEngineReceiptError.artifactNotRegular(field: field, path: url)
        }
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let type = attributes[.type] as? FileAttributeType, type == .typeRegular else {
            throw AndroidEngineReceiptError.artifactNotRegular(field: field, path: url)
        }
    }

    private static func validateRecordedFile(
        _ url: URL,
        field: String,
        expectedHash: String,
        rejectSymlink: Bool
    ) throws {
        if rejectSymlink, isSymlink(url) {
            throw AndroidEngineReceiptError.symlinkNotAllowed(field: field, path: url)
        }
        try validateRegularFile(url, field: field)
        let actual = try sha256(of: url, field: field)
        guard actual == expectedHash.lowercased() else {
            throw AndroidEngineReceiptError.hashMismatch(field: field, expected: expectedHash.lowercased(), actual: actual)
        }
    }

    private static func validateMachO(_ url: URL) throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw AndroidEngineReceiptError.cannotRead(field: "engine_path", path: url, message: error.localizedDescription)
        }
        defer { try? handle.close() }
        let magic: Data
        do {
            magic = try handle.read(upToCount: 4) ?? Data()
        } catch {
            throw AndroidEngineReceiptError.cannotRead(field: "engine_path", path: url, message: error.localizedDescription)
        }
        let valid = [
            Data([0xfe, 0xed, 0xfa, 0xce]), Data([0xce, 0xfa, 0xed, 0xfe]),
            Data([0xfe, 0xed, 0xfa, 0xcf]), Data([0xcf, 0xfa, 0xed, 0xfe]),
            Data([0xca, 0xfe, 0xba, 0xbe]), Data([0xbe, 0xba, 0xfe, 0xca]),
        ]
        guard valid.contains(magic) else {
            throw AndroidEngineReceiptError.artifactNotMachO(url)
        }
    }

    private static func sha256(of url: URL, field: String) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw AndroidEngineReceiptError.cannotRead(field: field, path: url, message: error.localizedDescription)
        }
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            let block: Data
            do {
                block = try handle.read(upToCount: hashChunkBytes) ?? Data()
            } catch {
                throw AndroidEngineReceiptError.cannotRead(field: field, path: url, message: error.localizedDescription)
            }
            if block.isEmpty { break }
            digest.update(data: block)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func validateHash(_ value: String, field: String) throws {
        guard value.count == 64,
              value.unicodeScalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) ||
                  ($0.value >= 65 && $0.value <= 70) ||
                  ($0.value >= 97 && $0.value <= 102)
              }) else {
            throw AndroidEngineReceiptError.invalidSHA256(field: field, value: value)
        }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    private static func isWithin(_ candidate: URL, root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let candidatePath = candidate.standardizedFileURL.path
        guard candidatePath != rootPath else { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath.hasPrefix(prefix)
    }
}
