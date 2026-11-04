import Foundation
import EmulatorCore

/// A validated acknowledgement from the managed guest's root broker.
///
/// The broker deliberately reports state as JSON after every control request.
/// Host code must use that state rather than treating a zero `adb` exit code as
/// proof that root is enabled or that an app UID was granted.
public struct ManagedGuestRootStatus: Decodable, Equatable, Sendable {
    public let daemon: String
    public let enabled: Bool
    public let rootOnly: Bool
    public let rootVisible: Bool
    public let grantedUIDs: [UInt32]

    public static let minimumApplicationUID: UInt32 = 10_000
    public static let maximumApplicationUID: UInt32 = UInt32(Int32.max)

    private enum CodingKeys: String, CodingKey {
        case daemon, enabled
        case rootOnly = "root_only"
        case rootVisible = "root_visible"
        case grantedUIDs = "granted_uids"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        daemon = try container.decode(String.self, forKey: .daemon)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        // `root_only` was added to the broker response after the first host
        // client. Treat an omitted field as the legacy, root-only contract;
        // an explicit false value is still rejected by `validated()`.
        rootOnly = try container.decodeIfPresent(Bool.self, forKey: .rootOnly) ?? true
        rootVisible = try container.decode(Bool.self, forKey: .rootVisible)
        grantedUIDs = try container.decode([UInt32].self, forKey: .grantedUIDs)
    }

    public static func isValidApplicationUID(_ uid: UInt32) -> Bool {
        (minimumApplicationUID...maximumApplicationUID).contains(uid)
    }

    /// Validate that this is a complete, visible response from the managed
    /// broker and that every grant is an Android application UID understood by
    /// the guest daemon.
    public func validated() throws -> ManagedGuestRootStatus {
        guard daemon == "meomeorootd" else {
            throw ManagedGuestRootError.unexpectedDaemon(daemon)
        }
        guard rootOnly else {
            throw ManagedGuestRootError.notRootOnly
        }
        guard rootVisible else {
            throw ManagedGuestRootError.rootNotVisible
        }

        var seen = Set<UInt32>()
        for uid in grantedUIDs {
            guard Self.isValidApplicationUID(uid) else {
                throw ManagedGuestRootError.invalidUID(uid)
            }
            guard seen.insert(uid).inserted else {
                throw ManagedGuestRootError.duplicateUID(uid)
            }
        }
        return self
    }
}

public enum ManagedGuestRootError: LocalizedError, Equatable, Sendable {
    case malformedStatus
    case unexpectedDaemon(String)
    case notRootOnly
    case rootNotVisible
    case readinessTimedOut(timeout: TimeInterval, lastError: String)
    case invalidUID(UInt32)
    case duplicateUID(UInt32)
    case unexpectedEnabledState(expected: Bool, actual: Bool)
    case grantNotAcknowledged(UInt32)
    case revokeNotAcknowledged(UInt32)

    public var errorDescription: String? {
        switch self {
        case .malformedStatus:
            return "The managed Android root broker returned malformed status."
        case .unexpectedDaemon(let daemon):
            return "Unexpected Android root broker: \(daemon)."
        case .notRootOnly:
            return "The Android root broker did not confirm its root-only contract."
        case .rootNotVisible:
            return "The Android root broker did not confirm that root is visible."
        case .readinessTimedOut(let timeout, let lastError):
            return "The Android root broker did not become ready within \(Int(timeout)) seconds: \(lastError)"
        case .invalidUID(let uid):
            return "UID \(uid) is outside the Android application UID range."
        case .duplicateUID(let uid):
            return "The Android root broker returned duplicate UID \(uid)."
        case .unexpectedEnabledState(let expected, let actual):
            return "The Android root broker reported enabled=\(actual); expected \(expected)."
        case .grantNotAcknowledged(let uid):
            return "The Android root broker did not acknowledge root access for UID \(uid)."
        case .revokeNotAcknowledged(let uid):
            return "The Android root broker still reports root access for revoked UID \(uid)."
        }
    }
}

public extension ADBClient {
    /// Read the broker's current, validated state without changing it.
    func managedRootStatus() async throws -> ManagedGuestRootStatus {
        try await readManagedRootStatus(["/system/bin/meomeo-rootctl", "status"])
    }

    /// Wait for the guest root broker's externally observable readiness point.
    ///
    /// `managedRootStatus()` intentionally remains a single immediate read for
    /// normal controls and polling. Startup uses this bounded variant because
    /// `meomeorootd` is an init `late_start` service and its Unix socket can be
    /// absent for a short period after ADB has become root. Only the two
    /// socket-connect failures emitted by the managed client and recognized ADB
    /// reconnect failures are transient. A malformed response, authorization
    /// error, protocol error, or session fence error is returned immediately.
    func waitForManagedRootReady(timeout: TimeInterval = 30) async throws -> ManagedGuestRootStatus {
        guard timeout > 0, timeout.isFinite else {
            throw ADBClientError.invalidArgument(name: "timeout")
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let expectedFence = managedRootReadinessFenceSnapshot()
        var lastRetryableError: Error?

        while true {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                let detail = lastRetryableError?.localizedDescription ?? "the broker socket was not ready"
                throw ManagedGuestRootError.readinessTimedOut(timeout: timeout, lastError: detail)
            }
            do {
                // When a caller has installed a boot/session fence, verify it
                // on both sides of the broker request. A successful status from
                // a replacement guest must never be accepted as readiness for
                // the original session.
                try await verifyManagedRootReadinessFence(expectedFence)
                let status = try await managedRootStatus()
                try await verifyManagedRootReadinessFence(expectedFence)
                try Task.checkCancellation()
                // Do not report a success that completed after the caller's
                // bounded handshake deadline.
                guard ProcessInfo.processInfo.systemUptime <= deadline else {
                    let detail = lastRetryableError?.localizedDescription ?? "the status request exceeded the deadline"
                    throw ManagedGuestRootError.readinessTimedOut(timeout: timeout, lastError: detail)
                }
                return status
            } catch is CancellationError {
                throw CancellationError()
            } catch let error where Self.isRetryableManagedRootReadinessError(error) {
                lastRetryableError = error
            } catch {
                // Invalid JSON, broker authentication/protocol errors, and
                // session/epoch errors must never be hidden by a retry loop.
                throw error
            }

            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                let detail = lastRetryableError?.localizedDescription ?? "the broker socket was not ready"
                throw ManagedGuestRootError.readinessTimedOut(timeout: timeout, lastError: detail)
            }
            let delay = min(Self.managedRootReadinessRetryInterval, remaining)
            let nanoseconds = max(1, UInt64((delay * 1_000_000_000).rounded(.down)))
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    }

    /// Configure the root broker inside the already-booted managed guest.
    /// Success requires its response to confirm the requested mode; completing
    /// `adb root` alone is not treated as app-facing root configuration.
    func configureManagedRoot(enabled: Bool) async throws -> ManagedGuestRootStatus {
        let status = try await readManagedRootStatus([
            "/system/bin/meomeo-rootctl", enabled ? "enable" : "disable"
        ])
        guard status.enabled == enabled else {
            throw ManagedGuestRootError.unexpectedEnabledState(
                expected: enabled,
                actual: status.enabled
            )
        }
        return status
    }

    /// Grant root to one Android application UID. The command is considered
    /// successful only when the broker's acknowledgement contains that UID.
    func grantManagedRoot(uid: UInt32) async throws -> ManagedGuestRootStatus {
        try Self.validateManagedApplicationUID(uid)
        let status = try await readManagedRootStatus([
            "/system/bin/meomeo-rootctl", "grant", String(uid)
        ])
        guard status.grantedUIDs.contains(uid) else {
            throw ManagedGuestRootError.grantNotAcknowledged(uid)
        }
        return status
    }

    /// Revoke root from one Android application UID. The command is considered
    /// successful only when the broker's acknowledgement no longer contains
    /// that UID.
    func revokeManagedRoot(uid: UInt32) async throws -> ManagedGuestRootStatus {
        try Self.validateManagedApplicationUID(uid)
        let status = try await readManagedRootStatus([
            "/system/bin/meomeo-rootctl", "revoke", String(uid)
        ])
        guard !status.grantedUIDs.contains(uid) else {
            throw ManagedGuestRootError.revokeNotAcknowledged(uid)
        }
        return status
    }
}

private extension ADBClient {
    static let managedRootReadinessRetryInterval: TimeInterval = 0.1

    static func isRetryableManagedRootReadinessError(_ error: Error) -> Bool {
        guard case let ADBClientError.commandFailed(_, exitCode, stderr) = error else {
            return false
        }

        let message = stderr.lowercased()
        // meomeo-su returns 125 when its Unix-socket connect fails. These are
        // the only broker-side connect errors that startup may retry.
        if exitCode == 125,
           message.contains("no such file or directory") || message.contains("connection refused") {
            return true
        }

        // `adb root` restarts adbd. During that reconnect, adb reports one of
        // these stable transport messages. Keep this allowlist narrow so an
        // auth/protocol failure is surfaced instead of being retried forever.
        let reconnectMarkers = [
            "device offline",
            "device not found",
            "no devices/emulators found",
            "failed to read command",
            "connection reset by peer",
            "error: closed",
            "transport endpoint is not connected",
            "failed to connect to",
            "cannot connect to daemon",
        ]
        return reconnectMarkers.contains(where: message.contains)
    }

    static func validateManagedApplicationUID(_ uid: UInt32) throws {
        guard ManagedGuestRootStatus.isValidApplicationUID(uid) else {
            throw ManagedGuestRootError.invalidUID(uid)
        }
    }

    func readManagedRootStatus(_ command: [String]) async throws -> ManagedGuestRootStatus {
        let output = try await shell(command, maxOutputBytes: 64 * 1024)
        let status: ManagedGuestRootStatus
        do {
            status = try JSONDecoder().decode(
                ManagedGuestRootStatus.self,
                from: Data(output.utf8)
            )
        } catch {
            throw ManagedGuestRootError.malformedStatus
        }
        return try status.validated()
    }
}
