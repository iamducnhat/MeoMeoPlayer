import Foundation

/// The small, machine-readable subset of the opt-in Android engine smoke
/// report that is allowed to unlock the source-built host engine.  The smoke
/// test can contain additional diagnostics, but readiness is derived only
/// from these fields.
public struct AndroidEngineAcceptanceReport: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.android-engine-smoke.v1"

    public let schema: String
    public let status: String
    public let receiptPath: String?
    public let enginePath: String?
    public let engineSHA256: String?
    public let sourceProvenanceSHA256: String?
    public let pinnedManifestSHA256: String?
    public let rootUID: Int?
    public let displayTransport: String?
    public let displayFrameVerified: Bool?
    public let memoryRead: MemoryRead?
    public let nativeTouchVerified: Bool?
    public let runtimeCleaned: Bool?
    public let avdCleaned: Bool?
    public let customGuestBuilt: Bool?
    public let gameCompatibility: Bool?
    public let playStore: Bool?
    public let playIntegrity: Bool?
    public let claims: Claims?

    public struct MemoryRead: Codable, Equatable, Sendable {
        public let status: String?
        public let bytes: Int?
        public let prefix: String?

        public init(status: String? = nil, bytes: Int? = nil, prefix: String? = nil) {
            self.status = status
            self.bytes = bytes
            self.prefix = prefix
        }
    }

    public struct Claims: Codable, Equatable, Sendable {
        public let customGuestBuilt: Bool?
        public let game: Bool?
        public let store: Bool?
        public let integrity: Bool?

        private enum CodingKeys: String, CodingKey {
            case customGuestBuilt
            case game
            case store
            case integrity
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case status
        case receiptPath = "receipt_path"
        case enginePath = "engine_path"
        case engineSHA256 = "engine_sha256"
        case sourceProvenanceSHA256 = "source_provenance_sha256"
        case pinnedManifestSHA256 = "pinned_manifest_sha256"
        case rootUID = "root_uid"
        case displayTransport = "display_transport"
        case displayFrameVerified = "display_frame_verified"
        case memoryRead = "memory_read"
        case nativeTouchVerified = "native_touch_verified"
        case runtimeCleaned = "runtime_cleaned"
        case avdCleaned = "avd_cleaned"
        case customGuestBuilt = "custom_guest_built"
        case gameCompatibility = "game_compatibility"
        case playStore = "play_store"
        case playIntegrity = "play_integrity"
        case claims
    }
}

/// A deliberately coarse UI state.  Detailed verifier errors go to the
/// activity log; the settings screen should not become a hash dump.
public enum AndroidEngineReadiness: Equatable, Sendable {
    case receiptNotSelected
    case receiptMissing
    case sdkUnavailable
    case receiptInvalid
    case acceptanceNotSelected
    case acceptanceMissing
    case acceptanceInvalid
    case ready

    public var isReady: Bool { self == .ready }

    public var title: String {
        switch self {
        case .receiptNotSelected: return "Source engine not configured"
        case .receiptMissing: return "Source engine is not installed yet"
        case .sdkUnavailable: return "Official Android SDK unavailable"
        case .receiptInvalid: return "Runtime files need attention"
        case .acceptanceNotSelected: return "Android startup checks are pending"
        case .acceptanceMissing: return "Android startup checks are pending"
        case .acceptanceInvalid: return "Android startup checks need attention"
        case .ready: return "Source engine is ready"
        }
    }

    public var detail: String {
        switch self {
        case .receiptNotSelected:
            return "Select the prepared engine in Advanced runtime files."
        case .receiptMissing:
            return "Build and prepare the local Android engine to enable this option."
        case .sdkUnavailable:
            return "Choose an official Android SDK with emulator and platform-tools first."
        case .receiptInvalid:
            return "Review the selected files and verification details in Advanced."
        case .acceptanceNotSelected:
            return "Complete the initial Android checks before enabling this engine."
        case .acceptanceMissing:
            return "Complete the initial Android checks before enabling this engine."
        case .acceptanceInvalid:
            return "Review the startup verification report in Advanced."
        case .ready:
            return "The source host engine may be selected for a new session."
        }
    }
}

/// Evidence accepted by the runtime selector.  Receipt verification happens
/// before this type is created, so the report cannot authorize an unrelated
/// binary merely by containing a passing status string.
public struct VerifiedAndroidEngineAcceptance: Equatable, Sendable {
    public let reportURL: URL
    public let receiptURL: URL
    public let engineURL: URL
    public let engineSHA256: String
    public let sourceProvenanceSHA256: String
    public let pinnedManifestSHA256: String

    public init(
        reportURL: URL,
        receiptURL: URL,
        engineURL: URL,
        engineSHA256: String,
        sourceProvenanceSHA256: String,
        pinnedManifestSHA256: String
    ) {
        self.reportURL = reportURL
        self.receiptURL = receiptURL
        self.engineURL = engineURL
        self.engineSHA256 = engineSHA256
        self.sourceProvenanceSHA256 = sourceProvenanceSHA256
        self.pinnedManifestSHA256 = pinnedManifestSHA256
    }
}

public enum AndroidEngineAcceptanceError: Error, LocalizedError, Equatable, Sendable {
    case reportMissing(URL)
    case reportNotRegular(URL)
    case reportTooLarge(URL, UInt64)
    case invalidReport(URL, String)
    case unsupportedSchema(String)
    case statusNotPassed(String)
    case missingField(String)
    case pathMismatch(String)
    case hashMismatch(String)
    case rootNotVerified
    case displayNotVerified
    case memoryNotVerified
    case nativeTouchNotVerified
    case cleanupNotVerified(String)
    case prohibitedClaim(String)

    public var errorDescription: String? {
        switch self {
        case .reportMissing(let url): return "Android engine acceptance report does not exist: \(url.path)."
        case .reportNotRegular(let url): return "Android engine acceptance report is not a regular file: \(url.path)."
        case .reportTooLarge(let url, let size): return "Android engine acceptance report is too large (\(size) bytes): \(url.path)."
        case .invalidReport(let url, let message): return "Android engine acceptance report is invalid at \(url.path): \(message)."
        case .unsupportedSchema(let schema): return "Unsupported Android engine acceptance report schema: \(schema)."
        case .statusNotPassed(let status): return "Android engine acceptance report status is \(status), not passed."
        case .missingField(let field): return "Android engine acceptance report is missing \(field)."
        case .pathMismatch(let field): return "Android engine acceptance report does not match the verified \(field)."
        case .hashMismatch(let field): return "Android engine acceptance report does not match the verified \(field) digest."
        case .rootNotVerified: return "Android engine acceptance did not verify a guest UID 0 root session."
        case .displayNotVerified: return "Android engine acceptance did not verify an MMAP display frame."
        case .memoryNotVerified: return "Android engine acceptance did not complete the required 32-byte ELF memory read."
        case .nativeTouchNotVerified: return "Android engine acceptance did not verify the native touch path."
        case .cleanupNotVerified(let field): return "Android engine acceptance did not verify cleanup of \(field)."
        case .prohibitedClaim(let field): return "Android engine acceptance contains a prohibited readiness claim: \(field)."
        }
    }
}

public enum AndroidEngineAcceptanceVerifier {
    public static let maxReportBytes: UInt64 = 1 * 1_024 * 1_024

    public static func loadVerified(
        from reportURL: URL,
        against engine: VerifiedAndroidEngine
    ) throws -> VerifiedAndroidEngineAcceptance {
        let url = reportURL.standardizedFileURL
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw AndroidEngineAcceptanceError.reportMissing(url)
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular else {
            throw AndroidEngineAcceptanceError.reportNotRegular(url)
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard size <= maxReportBytes else {
            throw AndroidEngineAcceptanceError.reportTooLarge(url, size)
        }

        let report: AndroidEngineAcceptanceReport
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = handle.readData(ofLength: Int(maxReportBytes) + 1)
            guard UInt64(data.count) <= maxReportBytes else {
                throw AndroidEngineAcceptanceError.reportTooLarge(url, UInt64(data.count))
            }
            report = try JSONDecoder().decode(AndroidEngineAcceptanceReport.self, from: data)
        } catch let error as AndroidEngineAcceptanceError {
            throw error
        } catch {
            throw AndroidEngineAcceptanceError.invalidReport(url, error.localizedDescription)
        }

        guard report.schema == AndroidEngineAcceptanceReport.currentSchema else {
            throw AndroidEngineAcceptanceError.unsupportedSchema(report.schema)
        }
        guard report.status == "passed" else {
            throw AndroidEngineAcceptanceError.statusNotPassed(report.status)
        }

        let receiptPath = try required(report.receiptPath, field: "receipt_path")
        let enginePath = try required(report.enginePath, field: "engine_path")
        let engineSHA256 = try required(report.engineSHA256, field: "engine_sha256")
        let sourceSHA256 = try required(report.sourceProvenanceSHA256, field: "source_provenance_sha256")
        let pinnedSHA256 = try required(report.pinnedManifestSHA256, field: "pinned_manifest_sha256")
        guard receiptPath.hasPrefix("/"), enginePath.hasPrefix("/") else {
            throw AndroidEngineAcceptanceError.pathMismatch("absolute receipt/engine path")
        }
        guard canonicalPath(URL(fileURLWithPath: receiptPath)) == canonicalPath(engine.receiptURL) else {
            throw AndroidEngineAcceptanceError.pathMismatch("receipt path")
        }
        guard canonicalPath(URL(fileURLWithPath: enginePath)) == canonicalPath(engine.engineURL) else {
            throw AndroidEngineAcceptanceError.pathMismatch("engine path")
        }
        guard engineSHA256.lowercased() == engine.engineSHA256.lowercased() else {
            throw AndroidEngineAcceptanceError.hashMismatch("engine")
        }
        guard sourceSHA256.lowercased() == engine.sourceProvenanceSHA256.lowercased() else {
            throw AndroidEngineAcceptanceError.hashMismatch("source provenance")
        }
        guard pinnedSHA256.lowercased() == engine.pinnedManifestSHA256.lowercased() else {
            throw AndroidEngineAcceptanceError.hashMismatch("pinned manifest")
        }

        guard report.rootUID == 0 else {
            throw AndroidEngineAcceptanceError.rootNotVerified
        }
        guard report.displayTransport?.lowercased() == "mmap",
              report.displayFrameVerified == true else {
            throw AndroidEngineAcceptanceError.displayNotVerified
        }
        guard let memory = report.memoryRead,
              memory.status?.lowercased() == "complete",
              memory.bytes == 32,
              memory.prefix?.lowercased().hasPrefix("7f454c46") == true else {
            throw AndroidEngineAcceptanceError.memoryNotVerified
        }
        guard report.nativeTouchVerified == true else {
            throw AndroidEngineAcceptanceError.nativeTouchNotVerified
        }
        guard report.runtimeCleaned == true else {
            throw AndroidEngineAcceptanceError.cleanupNotVerified("runtime")
        }
        guard report.avdCleaned == true else {
            throw AndroidEngineAcceptanceError.cleanupNotVerified("AVD")
        }

        for (field, value) in [
            ("custom_guest_built", report.customGuestBuilt),
            ("game_compatibility", report.gameCompatibility),
            ("play_store", report.playStore),
            ("play_integrity", report.playIntegrity),
        ] where value == true {
            throw AndroidEngineAcceptanceError.prohibitedClaim(field)
        }
        if let claims = report.claims {
            for (field, value) in [
                ("claims.customGuestBuilt", claims.customGuestBuilt),
                ("claims.game", claims.game),
                ("claims.store", claims.store),
                ("claims.integrity", claims.integrity),
            ] where value == true {
                throw AndroidEngineAcceptanceError.prohibitedClaim(field)
            }
        }

        return VerifiedAndroidEngineAcceptance(
            reportURL: url,
            receiptURL: engine.receiptURL,
            engineURL: engine.engineURL,
            engineSHA256: engine.engineSHA256,
            sourceProvenanceSHA256: engine.sourceProvenanceSHA256,
            pinnedManifestSHA256: engine.pinnedManifestSHA256
        )
    }

    private static func required(_ value: String?, field: String) throws -> String {
        guard let value, !value.isEmpty else {
            throw AndroidEngineAcceptanceError.missingField(field)
        }
        return value
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
