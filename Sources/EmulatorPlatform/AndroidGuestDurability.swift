import Foundation
import CryptoKit
import EmulatorCore

/// A durable, per-instance record of whether Android's package metadata and
/// guest filesystem were flushed before the host emulator stopped. A pending
/// or unverified record must never be treated as a safe clone point.
public struct AndroidGuestDurabilityReceipt: Codable, Equatable, Sendable {
    public static let filename = "guest-durability.json"

    public let schemaVersion: Int
    public let deviceID: UUID
    /// Nil only for a clone whose initial disk state was inherited from a
    /// verified stopped source rather than produced by a guest boot of its own.
    public let sessionEpoch: UUID?
    public let status: Status
    public let guestBootID: String?
    public let updatedAt: Date
    public let diagnostic: String?
    public let processTerminationMode: ProcessTerminationMode?
    public let processExitStatus: Int32?
    public let inheritedFromDeviceID: UUID?
    public let inheritedFromSessionEpoch: UUID?
    /// Host-side bindings make a verified receipt unusable after an AVD is
    /// moved, renamed, or its saved device configuration changes.
    public let avdName: String?
    public let runtimeDirectory: URL?
    public let configurationFingerprint: String?

    public enum Status: String, Codable, Sendable, Equatable {
        case pending
        case verified
        case unverified
    }

    public init(
        deviceID: UUID,
        sessionEpoch: UUID?,
        status: Status,
        guestBootID: String? = nil,
        updatedAt: Date = Date(),
        diagnostic: String? = nil,
        processTerminationMode: ProcessTerminationMode? = nil,
        processExitStatus: Int32? = nil,
        inheritedFromDeviceID: UUID? = nil,
        inheritedFromSessionEpoch: UUID? = nil,
        avdName: String? = nil,
        runtimeDirectory: URL? = nil,
        configurationFingerprint: String? = nil
    ) {
        self.schemaVersion = 1
        self.deviceID = deviceID
        self.sessionEpoch = sessionEpoch
        self.status = status
        self.guestBootID = guestBootID
        self.updatedAt = updatedAt
        self.diagnostic = diagnostic
        self.processTerminationMode = processTerminationMode
        self.processExitStatus = processExitStatus
        self.inheritedFromDeviceID = inheritedFromDeviceID
        self.inheritedFromSessionEpoch = inheritedFromSessionEpoch
        self.avdName = avdName
        self.runtimeDirectory = runtimeDirectory?.standardizedFileURL
        self.configurationFingerprint = configurationFingerprint
    }

    /// Stable digest of the complete device configuration persisted with the
    /// instance. Sorted JSON keys make the fingerprint independent of Swift
    /// dictionary iteration order.
    public static func configurationFingerprint(of configuration: DeviceConfiguration) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(configuration)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A clone inherits the verified disk snapshot, while its receipt records
    /// that provenance instead of pretending the clone had a guest session.
    public func inheritedClone(
        to cloneID: UUID,
        avdName: String,
        runtimeDirectory: URL,
        at date: Date = Date()
    ) -> Self {
        Self(
            deviceID: cloneID,
            sessionEpoch: nil,
            status: .verified,
            guestBootID: guestBootID,
            updatedAt: date,
            diagnostic: "Persistent disks were copied from a verified stopped instance.",
            processTerminationMode: processTerminationMode,
            processExitStatus: processExitStatus,
            inheritedFromDeviceID: deviceID,
            inheritedFromSessionEpoch: sessionEpoch ?? inheritedFromSessionEpoch,
            avdName: avdName,
            runtimeDirectory: runtimeDirectory,
            configurationFingerprint: configurationFingerprint
        )
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case deviceID = "device_id"
        case sessionEpoch = "session_epoch"
        case status
        case guestBootID = "guest_boot_id"
        case updatedAt = "updated_at"
        case diagnostic
        case processTerminationMode = "process_termination_mode"
        case processExitStatus = "process_exit_status"
        case inheritedFromDeviceID = "inherited_from_device_id"
        case inheritedFromSessionEpoch = "inherited_from_session_epoch"
        case avdName = "avd_name"
        case runtimeDirectory = "runtime_directory"
        case configurationFingerprint = "configuration_fingerprint"
    }
}

/// The fixed guest-side barrier used immediately before a host stop. The
/// package-manager waits are individually bounded by Android's command, and
/// the host ProcessRunner applies a second hard deadline to the whole call.
enum AndroidGuestDurabilityBarrier {
    static let hostTimeout: TimeInterval = 18

    static let shellScript = """
    set -eu
    before=$(cat /proc/sys/kernel/random/boot_id)
    test "$(getprop sys.boot_completed)" = 1
    cmd package wait-for-handler --timeout 5000
    cmd package wait-for-background-handler --timeout 5000
    sync
    after=$(cat /proc/sys/kernel/random/boot_id)
    test "$before" = "$after"
    printf '__MEOMEO_GUEST_DURABILITY_OK__=%s\\n' "$after"
    """

    static func verifiedBootID(from result: ProcessResult) -> String? {
        guard result.status == 0,
              !result.stdoutTruncated,
              !result.stderrTruncated else { return nil }
        let output = result.stdoutText + "\n" + result.stderrText
        let marker = "__MEOMEO_GUEST_DURABILITY_OK__="
        guard let line = output.split(whereSeparator: \.isNewline).last(where: { $0.contains(marker) }),
              let range = line.range(of: marker) else { return nil }
        let candidate = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: candidate), uuid.uuidString.lowercased() == candidate.lowercased() else {
            return nil
        }
        return uuid.uuidString.lowercased()
    }

    static func failureDiagnostic(for result: ProcessResult) -> String {
        if result.status != 0 {
            return "Guest durability barrier exited with status \(result.status)."
        }
        if result.stdoutTruncated || result.stderrTruncated {
            return "Guest durability barrier output was truncated."
        }
        return "Guest durability barrier did not return a valid boot-ID confirmation."
    }
}
