import Foundation
import CryptoKit

/// The kind of guest an artifact is intended to boot.  The native bring-up
/// path deliberately distinguishes a generic Linux guest from Android; this
/// value is descriptive metadata and is never upgraded to an Android-ready
/// claim by validation.
public enum NativeArtifactKind: String, Codable, Sendable, CaseIterable {
    case bareMetal
    case linuxBringup
    case androidBringup
}

/// Maturity is an author-supplied declaration.  Validation checks the
/// artifact and its evidence, but never invents a production or Android
/// readiness result.
public enum NativeArtifactMaturity: String, Codable, Sendable, CaseIterable {
    case experimental
    case probe
    case productionReady
}

/// Evidence that may be attached to a manifest.  There is intentionally no
/// `androidReady` capability: Android support needs an independently recorded
/// boot and compatibility result rather than a flag inferred from a file.
public enum NativeArtifactCapability: String, Codable, Sendable, CaseIterable {
    case qmpControl
    case serialConsole
    case physicalMemoryRead
    case bareMetalBootObserved
    case linuxBootObserved
    case androidBootObserved
    case rootObserved
    case displayObserved
}

public struct NativeArtifactEvidence: Codable, Equatable, Sendable {
    public let capabilities: Set<NativeArtifactCapability>
    public let references: [String]

    public init(
        capabilities: Set<NativeArtifactCapability> = [],
        references: [String] = []
    ) {
        self.capabilities = capabilities
        self.references = references
    }
}

public struct NativeArtifactFile: Codable, Equatable, Sendable {
    /// A slash-separated path relative to the artifact root.  Absolute paths,
    /// `.`/`..` components, and platform-specific backslashes are rejected by
    /// `NativeArtifactManifest.validate(at:)`.
    public let relativePath: String
    public let sha256: String
    public let sizeBytes: UInt64?
    public let executable: Bool

    public init(
        relativePath: String,
        sha256: String,
        sizeBytes: UInt64? = nil,
        executable: Bool = false
    ) {
        self.relativePath = relativePath
        self.sha256 = sha256.lowercased()
        self.sizeBytes = sizeBytes
        self.executable = executable
    }
}

public enum NativeDiskFormat: String, Codable, Sendable, CaseIterable {
    case raw
    case qcow2
}

public struct NativeArtifactDisk: Codable, Equatable, Sendable {
    public let role: String
    public let format: NativeDiskFormat
    public let artifact: NativeArtifactFile

    public init(role: String, format: NativeDiskFormat, artifact: NativeArtifactFile) {
        self.role = role
        self.format = format
        self.artifact = artifact
    }
}

public struct NativeBuildProvenance: Codable, Equatable, Sendable {
    public let builder: String
    public let toolchain: String
    public let buildID: String
    public let builtAtISO8601: String?
    public let flags: [String]

    public init(
        builder: String,
        toolchain: String,
        buildID: String,
        builtAtISO8601: String? = nil,
        flags: [String] = []
    ) {
        self.builder = builder
        self.toolchain = toolchain
        self.buildID = buildID
        self.builtAtISO8601 = builtAtISO8601
        self.flags = flags
    }
}

public struct NativeEngineProvenance: Codable, Equatable, Sendable {
    public let sourceURL: String
    public let revision: String
    public let build: NativeBuildProvenance

    public init(sourceURL: String, revision: String, build: NativeBuildProvenance) {
        self.sourceURL = sourceURL
        self.revision = revision
        self.build = build
    }
}

public enum NativeArtifactError: Error, LocalizedError, Sendable {
    case unsupportedSchema(Int)
    case invalidRoot(URL)
    case invalidRelativePath(String)
    case missingArtifact(String)
    case artifactNotRegularFile(String)
    case symlinkEscapesRoot(String)
    case invalidSHA256(String)
    case sizeMismatch(path: String, expected: UInt64, actual: UInt64)
    case hashMismatch(path: String, expected: String, actual: String)
    case executableBitMissing(String)
    case sdkEmulatorNotAllowed(URL)
    case invalidProvenance(String)
    case invalidRole(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            return "Unsupported native artifact manifest schema: \(version)."
        case .invalidRoot(let url):
            return "Artifact root is not a directory: \(url.path)."
        case .invalidRelativePath(let path):
            return "Artifact path is not an exact root-relative path: \(path)."
        case .missingArtifact(let path):
            return "Artifact file is missing: \(path)."
        case .artifactNotRegularFile(let path):
            return "Artifact path is not a regular file: \(path)."
        case .symlinkEscapesRoot(let path):
            return "Artifact symlink escapes its root: \(path)."
        case .invalidSHA256(let path):
            return "Artifact SHA-256 is invalid for \(path)."
        case .sizeMismatch(let path, let expected, let actual):
            return "Artifact size mismatch for \(path): expected \(expected), got \(actual)."
        case .hashMismatch(let path, let expected, let actual):
            return "Artifact SHA-256 mismatch for \(path): expected \(expected), got \(actual)."
        case .executableBitMissing(let path):
            return "Engine is marked executable but has no executable permission: \(path)."
        case .sdkEmulatorNotAllowed(let url):
            return "The Android SDK emulator binary is not a native QEMU engine: \(url.path)."
        case .invalidProvenance(let field):
            return "Native engine provenance is incomplete: \(field)."
        case .invalidRole(let role):
            return "Native disk role is empty or invalid: \(role)."
        }
    }
}

public struct NativeArtifactValidationReport: Equatable, Sendable {
    public let root: URL
    public let engine: URL
    /// Verified `qemu-img`, when the manifest declares one. Older manifests
    /// remain valid and simply cannot create writable disk overlays.
    public let diskTool: URL?
    public let kernel: URL?
    public let initrd: URL?
    public let disks: [NativeArtifactDiskResolution]
    public let hashes: [String: String]
    public let kind: NativeArtifactKind
    public let maturity: NativeArtifactMaturity
    public let evidence: NativeArtifactEvidence

    public init(
        root: URL,
        engine: URL,
        kernel: URL?,
        initrd: URL?,
        disks: [NativeArtifactDiskResolution],
        hashes: [String: String],
        kind: NativeArtifactKind,
        maturity: NativeArtifactMaturity,
        evidence: NativeArtifactEvidence,
        diskTool: URL? = nil
    ) {
        self.root = root
        self.engine = engine
        self.diskTool = diskTool
        self.kernel = kernel
        self.initrd = initrd
        self.disks = disks
        self.hashes = hashes
        self.kind = kind
        self.maturity = maturity
        self.evidence = evidence
    }
}

public struct NativeArtifactDiskResolution: Equatable, Sendable {
    public let role: String
    public let format: NativeDiskFormat
    public let url: URL

    public init(role: String, format: NativeDiskFormat, url: URL) {
        self.role = role
        self.format = format
        self.url = url
    }
}

/// A manifest for assets that are owned by the native runtime.  It purposely
/// has no SDK AVD name or `-avd` field: native QEMU artifacts must be addressed
/// by their verified files and provenance.
public struct NativeArtifactManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let kind: NativeArtifactKind
    public let maturity: NativeArtifactMaturity
    public let engine: NativeArtifactFile
    /// Optional verified `qemu-img` used for copy-on-write disk creation.
    /// It is optional so existing bare-metal manifests remain schema-compatible.
    public let diskTool: NativeArtifactFile?
    public let kernel: NativeArtifactFile?
    public let initrd: NativeArtifactFile?
    public let disks: [NativeArtifactDisk]
    public let engineProvenance: NativeEngineProvenance
    public let evidence: NativeArtifactEvidence

    public init(
        schemaVersion: Int = NativeArtifactManifest.currentSchemaVersion,
        kind: NativeArtifactKind,
        maturity: NativeArtifactMaturity,
        engine: NativeArtifactFile,
        kernel: NativeArtifactFile? = nil,
        initrd: NativeArtifactFile? = nil,
        disks: [NativeArtifactDisk] = [],
        engineProvenance: NativeEngineProvenance,
        evidence: NativeArtifactEvidence = NativeArtifactEvidence(),
        diskTool: NativeArtifactFile? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.kind = kind
        self.maturity = maturity
        self.engine = engine
        self.diskTool = diskTool
        self.kernel = kernel
        self.initrd = initrd
        self.disks = disks
        self.engineProvenance = engineProvenance
        self.evidence = evidence
    }

    public static func load(from url: URL) throws -> NativeArtifactManifest {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        return try JSONDecoder().decode(NativeArtifactManifest.self, from: data)
    }

    /// Validate every file, its SHA-256, and its resolved location.  A
    /// symlink is allowed only when its final target remains below `root`.
    /// This method is intentionally the only place that turns manifest paths
    /// into launchable URLs.
    public func validate(at root: URL) throws -> NativeArtifactValidationReport {
        let fm = FileManager.default
        let rootURL = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw NativeArtifactError.invalidRoot(root)
        }

        try validateProvenance()

        var hashes: [String: String] = [:]
        func check(_ artifact: NativeArtifactFile, requiredExecutable: Bool) throws -> URL {
            let path = artifact.relativePath
            try Self.validateRelativePath(path)
            guard Self.isValidSHA256(artifact.sha256) else {
                throw NativeArtifactError.invalidSHA256(path)
            }

            let candidate = rootURL.appendingPathComponent(path, isDirectory: false)
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard Self.isWithinRoot(resolved, root: rootURL) else {
                throw NativeArtifactError.symlinkEscapesRoot(path)
            }
            var candidateIsDirectory: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &candidateIsDirectory) else {
                throw NativeArtifactError.missingArtifact(path)
            }
            let attributes = try fm.attributesOfItem(atPath: resolved.path)
            guard !candidateIsDirectory.boolValue,
                  (attributes[.type] as? FileAttributeType) == .typeRegular else {
                throw NativeArtifactError.artifactNotRegularFile(path)
            }
            if requiredExecutable || artifact.executable {
                guard fm.isExecutableFile(atPath: resolved.path) else {
                    throw NativeArtifactError.executableBitMissing(path)
                }
            }
            if requiredExecutable && Self.isSDKEmulatorPath(resolved) {
                throw NativeArtifactError.sdkEmulatorNotAllowed(resolved)
            }
            if let expectedSize = artifact.sizeBytes {
                let actualSize = (try fm.attributesOfItem(atPath: resolved.path)[.size] as? NSNumber)?.uint64Value ?? 0
                guard actualSize == expectedSize else {
                    throw NativeArtifactError.sizeMismatch(path: path, expected: expectedSize, actual: actualSize)
                }
            }
            let actualHash = try Self.sha256(of: resolved)
            guard actualHash == artifact.sha256 else {
                throw NativeArtifactError.hashMismatch(path: path, expected: artifact.sha256, actual: actualHash)
            }
            hashes[path] = actualHash
            return resolved
        }

        let engine = try check(engine, requiredExecutable: true)
        let diskTool = try diskTool.map { try check($0, requiredExecutable: true) }
        let kernel = try kernel.map { try check($0, requiredExecutable: false) }
        let initrd = try initrd.map { try check($0, requiredExecutable: false) }
        var disks: [NativeArtifactDiskResolution] = []
        for disk in self.disks {
            guard !disk.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NativeArtifactError.invalidRole(disk.role)
            }
            let url = try check(disk.artifact, requiredExecutable: false)
            disks.append(NativeArtifactDiskResolution(role: disk.role, format: disk.format, url: url))
        }

        return NativeArtifactValidationReport(
            root: rootURL,
            engine: engine,
            kernel: kernel,
            initrd: initrd,
            disks: disks,
            hashes: hashes,
            kind: kind,
            maturity: maturity,
            evidence: evidence,
            diskTool: diskTool
        )
    }

    private func validateProvenance() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw NativeArtifactError.unsupportedSchema(schemaVersion)
        }
        guard !engineProvenance.sourceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeArtifactError.invalidProvenance("sourceURL")
        }
        guard !engineProvenance.revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeArtifactError.invalidProvenance("revision")
        }
        guard !engineProvenance.build.builder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeArtifactError.invalidProvenance("build.builder")
        }
        guard !engineProvenance.build.toolchain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeArtifactError.invalidProvenance("build.toolchain")
        }
        guard !engineProvenance.build.buildID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeArtifactError.invalidProvenance("build.buildID")
        }
        let source = engineProvenance.sourceURL.lowercased()
        if source.contains("android/sdk") || (source.contains("sdk") && source.contains("emulator")) {
            throw NativeArtifactError.invalidProvenance("SDK emulator provenance")
        }
    }

    private static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("~"),
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw NativeArtifactError.invalidRelativePath(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw NativeArtifactError.invalidRelativePath(path)
        }
    }

    private static func isWithinRoot(_ url: URL, root: URL) -> Bool {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path == root.path || url.path.hasPrefix(rootPath)
    }

    private static func isValidSHA256(_ hash: String) -> Bool {
        hash.count == 64 && hash.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 97 && scalar.value <= 102) ||
            (scalar.value >= 65 && scalar.value <= 70)
        }
    }

    private static func isSDKEmulatorPath(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path.lowercased()
        let components = path.split(separator: "/").map(String.init)
        let hasAndroidSDK = components.contains("android") && components.contains("sdk")
        let basename = url.lastPathComponent.lowercased()
        let knownSDKNames = ["emulator", "emulator-headless", "emulator-check"]
        return hasAndroidSDK || knownSDKNames.contains(basename)
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            var reachedEnd = false
            var readError: Swift.Error?
            autoreleasepool {
                do {
                    let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                    if chunk.isEmpty {
                        reachedEnd = true
                    } else {
                        digest.update(data: chunk)
                    }
                } catch {
                    readError = error
                }
            }
            if let readError { throw readError }
            if reachedEnd { break }
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
