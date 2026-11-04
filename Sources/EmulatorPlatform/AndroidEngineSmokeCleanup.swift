import Foundation
import EmulatorCore

/// The namespace and report format written by the opt-in Android engine
/// smoke.  Cleanup deliberately understands only the small ownership
/// envelope below; it never consumes an engine path, SDK path, or any other
/// executable path from the report.
public struct AndroidEngineSmokeCleanupReport: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.android-engine-smoke.v1"

    public let schema: String
    public let status: String?
    public let instanceID: UUID
    public let runtimeBase: String
    public let processID: Int32?
    public let customGuestBuilt: Bool?
    public let gameCompatibility: Bool?
    public let playStore: Bool?
    public let playIntegrity: Bool?
    public let claims: Claims?

    public struct Claims: Codable, Equatable, Sendable {
        public let customGuestBuilt: Bool?
        public let game: Bool?
        public let store: Bool?
        public let integrity: Bool?

        public init(
            customGuestBuilt: Bool? = nil,
            game: Bool? = nil,
            store: Bool? = nil,
            integrity: Bool? = nil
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

    private enum CodingKeys: String, CodingKey {
        case schema
        case status
        case instanceID = "instance_id"
        case runtimeBase = "runtime_base"
        case processID = "process_id"
        case customGuestBuilt = "custom_guest_built"
        case gameCompatibility = "game_compatibility"
        case playStore = "play_store"
        case playIntegrity = "play_integrity"
        case claims
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(String.self, forKey: .schema)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        let instanceText = try values.decode(String.self, forKey: .instanceID)
        guard let instanceID = UUID(uuidString: instanceText) else {
            throw AndroidEngineSmokeCleanupError.invalidInstanceID
        }
        self.instanceID = instanceID
        runtimeBase = try values.decode(String.self, forKey: .runtimeBase)
        processID = try values.decodeIfPresent(Int32.self, forKey: .processID)
        customGuestBuilt = try values.decodeIfPresent(Bool.self, forKey: .customGuestBuilt)
        gameCompatibility = try values.decodeIfPresent(Bool.self, forKey: .gameCompatibility)
        playStore = try values.decodeIfPresent(Bool.self, forKey: .playStore)
        playIntegrity = try values.decodeIfPresent(Bool.self, forKey: .playIntegrity)
        claims = try values.decodeIfPresent(Claims.self, forKey: .claims)
    }
}

public struct AndroidEngineSmokeCleanupClaims: Codable, Equatable, Sendable {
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

/// Machine-readable result of a cleanup attempt.  The false capability
/// fields are intentional: stopping an owned bring-up process does not prove
/// a custom guest, game compatibility, Store, or Play Integrity support.
public struct AndroidEngineSmokeCleanupResult: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.android-engine-smoke-cleanup.v1"

    public let schema: String
    public let status: Status
    public let instanceID: UUID
    public let runtimeBase: String
    public let processID: Int32?
    public let diagnostic: String
    public let customGuestBuilt: Bool
    public let gameCompatibility: Bool
    public let playStore: Bool
    public let playIntegrity: Bool
    public let claims: AndroidEngineSmokeCleanupClaims

    public enum Status: String, Codable, Sendable {
        case stopped
        case noOwnedRunningGuest = "no_owned_running_guest"
    }

    public init(
        status: Status,
        instanceID: UUID,
        runtimeBase: String,
        processID: Int32?,
        diagnostic: String
    ) {
        self.schema = Self.currentSchema
        self.status = status
        self.instanceID = instanceID
        self.runtimeBase = runtimeBase
        self.processID = processID
        self.diagnostic = diagnostic
        self.customGuestBuilt = false
        self.gameCompatibility = false
        self.playStore = false
        self.playIntegrity = false
        self.claims = AndroidEngineSmokeCleanupClaims()
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case status
        case instanceID = "instance_id"
        case runtimeBase = "runtime_base"
        case processID = "process_id"
        case diagnostic
        case customGuestBuilt = "custom_guest_built"
        case gameCompatibility = "game_compatibility"
        case playStore = "play_store"
        case playIntegrity = "play_integrity"
        case claims
    }
}

public enum AndroidEngineSmokeCleanupError: Error, LocalizedError, Equatable, Sendable {
    case reportMissing(URL)
    case reportNotRegular(URL)
    case reportTooLarge(URL, UInt64)
    case symlinkRejected(URL)
    case invalidReport(URL, String)
    case unsupportedSchema(String)
    case invalidInstanceID
    case runtimeNamespaceRejected(String)
    case invalidProcessID(Int32)
    case prohibitedClaim(String)
    case processIDMismatch(expected: Int32, reported: Int32)
    case officialSDKUnavailable
    case adoptionFailed(String)
    case stopFailed(String)

    public var errorDescription: String? {
        switch self {
        case .reportMissing(let url):
            return "Android engine smoke cleanup report does not exist: \(url.path)."
        case .reportNotRegular(let url):
            return "Android engine smoke cleanup report is not a regular file: \(url.path)."
        case .reportTooLarge(let url, let size):
            return "Android engine smoke cleanup report is too large (\(size) bytes): \(url.path)."
        case .symlinkRejected(let url):
            return "Android engine smoke cleanup refuses a symlinked path: \(url.path)."
        case .invalidReport(let url, let message):
            return "Android engine smoke cleanup report is invalid at \(url.path): \(message)."
        case .unsupportedSchema(let schema):
            return "Unsupported Android engine smoke cleanup schema: \(schema)."
        case .invalidInstanceID:
            return "Android engine smoke cleanup report has an invalid instance_id."
        case .runtimeNamespaceRejected(let path):
            return "Android engine smoke cleanup refuses runtime_base outside its private temp namespace: \(path)."
        case .invalidProcessID(let pid):
            return "Android engine smoke cleanup report has an invalid process_id: \(pid)."
        case .prohibitedClaim(let field):
            return "Android engine smoke cleanup report contains a prohibited capability claim: \(field)."
        case .processIDMismatch(let expected, let reported):
            return "Android engine smoke cleanup report process_id \(reported) does not match the owned session PID \(expected)."
        case .officialSDKUnavailable:
            return "The official Android SDK with adb is unavailable; no owned guest was stopped."
        case .adoptionFailed(let message):
            return "The owned Android runtime could not be adopted safely: \(message)."
        case .stopFailed(let message):
            return "The owned Android runtime could not be stopped: \(message)."
        }
    }
}

/// Stops only an owned source-engine smoke guest left behind by a cancelled
/// XCTest/process-group.  It is intentionally narrower than app recovery:
/// the report UUID and exact temp namespace select the runtime, while
/// `AndroidRuntime` rechecks the PID, AVD paths, command line, and private ADB
/// port before any stop operation.
public enum AndroidEngineSmokeCleanup {
    public static let maxReportBytes: UInt64 = 1 * 1_024 * 1_024

    /// Decode and validate the ownership envelope without discovering or
    /// touching any runtime.  This is useful for callers that need to show a
    /// clear recovery error before asking the actor-isolated runtime to act.
    public static func loadAndValidate(reportURL: URL) throws -> AndroidEngineSmokeCleanupReport {
        let reportURL = reportURL.standardizedFileURL
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: reportURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw AndroidEngineSmokeCleanupError.reportMissing(reportURL)
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: reportURL.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular else {
            throw AndroidEngineSmokeCleanupError.reportNotRegular(reportURL)
        }
        guard reportURL.resolvingSymlinksInPath().standardizedFileURL.path == reportURL.path else {
            throw AndroidEngineSmokeCleanupError.symlinkRejected(reportURL)
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard size <= maxReportBytes else {
            throw AndroidEngineSmokeCleanupError.reportTooLarge(reportURL, size)
        }

        let report: AndroidEngineSmokeCleanupReport
        do {
            let handle = try FileHandle(forReadingFrom: reportURL)
            defer { try? handle.close() }
            let data = handle.readData(ofLength: Int(maxReportBytes) + 1)
            guard UInt64(data.count) <= maxReportBytes else {
                throw AndroidEngineSmokeCleanupError.reportTooLarge(reportURL, UInt64(data.count))
            }
            report = try JSONDecoder().decode(AndroidEngineSmokeCleanupReport.self, from: data)
        } catch let error as AndroidEngineSmokeCleanupError {
            throw error
        } catch {
            throw AndroidEngineSmokeCleanupError.invalidReport(reportURL, error.localizedDescription)
        }

        guard report.schema == AndroidEngineSmokeCleanupReport.currentSchema else {
            throw AndroidEngineSmokeCleanupError.unsupportedSchema(report.schema)
        }
        guard report.runtimeBase.hasPrefix("/") else {
            throw AndroidEngineSmokeCleanupError.runtimeNamespaceRejected(report.runtimeBase)
        }
        guard report.processID == nil || report.processID! > 0 else {
            throw AndroidEngineSmokeCleanupError.invalidProcessID(report.processID!)
        }
        try validateClaims(report)

        let expected = expectedRuntimeBase(for: report.instanceID)
        guard report.runtimeBase == expected.path else {
            throw AndroidEngineSmokeCleanupError.runtimeNamespaceRejected(report.runtimeBase)
        }
        let runtimeBase = expected
        guard runtimeBase.resolvingSymlinksInPath().standardizedFileURL.path == runtimeBase.path else {
            throw AndroidEngineSmokeCleanupError.symlinkRejected(runtimeBase)
        }
        return report
    }

    /// Find and stop only the process that `AndroidRuntime` can prove belongs
    /// to this exact smoke namespace.  A valid stale report with no live owned
    /// session is a successful no-op; it never resets userdata or touches the
    /// default ADB server.
    @MainActor
    public static func cleanup(reportURL: URL) async throws -> AndroidEngineSmokeCleanupResult {
        let report = try loadAndValidate(reportURL: reportURL)
        let runtimeBase = expectedRuntimeBase(for: report.instanceID)
        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let matches = (try await runtime.discoverLingeringSessionsAsync()).filter { $0.deviceID == report.instanceID }
        guard let session = matches.first else {
            return AndroidEngineSmokeCleanupResult(
                status: .noOwnedRunningGuest,
                instanceID: report.instanceID,
                runtimeBase: runtimeBase.path,
                processID: nil,
                diagnostic: "No live MeoMeoPlayer-owned guest matched this smoke instance."
            )
        }

        if let reportedPID = report.processID, reportedPID != session.processID {
            throw AndroidEngineSmokeCleanupError.processIDMismatch(
                expected: session.processID,
                reported: reportedPID
            )
        }
        guard let sdk = SDKDiscovery.discover() else {
            throw AndroidEngineSmokeCleanupError.officialSDKUnavailable
        }

        let adopted: RuntimeSession
        do {
            adopted = try await runtime.adoptLingeringSession(session: session)
        } catch {
            throw AndroidEngineSmokeCleanupError.adoptionFailed(error.localizedDescription)
        }
        do {
            try await runtime.stop(session: adopted, sdk: sdk)
        } catch {
            throw AndroidEngineSmokeCleanupError.stopFailed(error.localizedDescription)
        }
        return AndroidEngineSmokeCleanupResult(
            status: .stopped,
            instanceID: report.instanceID,
            runtimeBase: runtimeBase.path,
            processID: session.processID,
            diagnostic: "Stopped the verified MeoMeoPlayer-owned guest and its private ADB server."
        )
    }

    private static func expectedRuntimeBase(for instanceID: UUID) -> URL {
        FileManager.default.temporaryDirectory
            .standardizedFileURL
            .appendingPathComponent(
                "meomeoplayer-android-engine-smoke-\(instanceID.uuidString)",
                isDirectory: true
            )
            .standardizedFileURL
    }

    private static func validateClaims(_ report: AndroidEngineSmokeCleanupReport) throws {
        for (field, value) in [
            ("custom_guest_built", report.customGuestBuilt),
            ("game_compatibility", report.gameCompatibility),
            ("play_store", report.playStore),
            ("play_integrity", report.playIntegrity),
        ] where value == true {
            throw AndroidEngineSmokeCleanupError.prohibitedClaim(field)
        }
        if let claims = report.claims {
            for (field, value) in [
                ("claims.customGuestBuilt", claims.customGuestBuilt),
                ("claims.game", claims.game),
                ("claims.store", claims.store),
                ("claims.integrity", claims.integrity),
            ] where value == true {
                throw AndroidEngineSmokeCleanupError.prohibitedClaim(field)
            }
        }
    }
}
