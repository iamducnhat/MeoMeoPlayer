import CryptoKit
import Foundation
import EmulatorCore

/// Result of updating the in-guest MeoMeoRoot consent UI. This helper only
/// updates the APK and starts its consent watcher; it never enables root,
/// grants a UID, changes HOME, or talks to the root broker protocol.
public struct GuestRootUIUpdateResult: Equatable, Sendable {
    public let instanceID: UUID
    public let packageName: String
    public let apkSHA256: String
    public let installedPackagePaths: [String]
    public let installedAPK: Bool
    /// The host activation command was accepted by ADB/`am`. This is not a
    /// substitute for a live prompt acceptance; ROOT-001 still must exercise
    /// an ordinary caller after startup.
    public let consentServiceActivationIssued: Bool
    public let previousRecordedDigest: String?

    public init(
        instanceID: UUID,
        packageName: String,
        apkSHA256: String,
        installedPackagePaths: [String],
        installedAPK: Bool,
        consentServiceActivationIssued: Bool,
        previousRecordedDigest: String?
    ) {
        self.instanceID = instanceID
        self.packageName = packageName
        self.apkSHA256 = apkSHA256
        self.installedPackagePaths = installedPackagePaths
        self.installedAPK = installedAPK
        self.consentServiceActivationIssued = consentServiceActivationIssued
        self.previousRecordedDigest = previousRecordedDigest
    }
}

public enum GuestRootUIUpdateError: LocalizedError, Equatable, Sendable {
    case invalidAPK(URL, String)
    case sessionFenceMissing
    case sessionFenceMismatch(expected: UUID, actual: UUID?)
    case installNotAcknowledged(String)
    case packageVerificationFailed(String)
    case settingsVerificationFailed(key: String, expected: String, actual: String)
    case consentServiceActivationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAPK(let url, let detail):
            return "The bundled MeoMeoRoot APK is invalid at \(url.path): \(detail)."
        case .sessionFenceMissing:
            return "The Android guest session fence is missing; refusing to update the root UI package."
        case .sessionFenceMismatch(let expected, let actual):
            let actualDescription = actual?.uuidString ?? "an unknown instance"
            return "The Android session fence belongs to \(actualDescription), not the requested instance \(expected.uuidString)."
        case .installNotAcknowledged(let output):
            return "Android did not acknowledge the MeoMeoRoot replacement install: \(output)."
        case .packageVerificationFailed(let detail):
            return "The installed MeoMeoRoot package could not be verified: \(detail)."
        case .settingsVerificationFailed(let key, let expected, let actual):
            return "Android secure setting \(key) was not recorded (expected \(expected), found \(actual))."
        case .consentServiceActivationFailed(let detail):
            return "The MeoMeoRoot consent watcher could not be started: \(detail)."
        }
    }
}

/// Fenced, idempotent host-side updater for the platform-signed MeoMeoRoot
/// consent screen. `adb install -r` is intentionally the only APK mutation:
/// Android's PackageManager enforces the existing platform signer/lineage and
/// rejects an incompatible replacement. After package verification, the host
/// explicitly starts the package's non-exported foreground consent service.
/// That activation is fenced and does not enable root, grant a UID, or open
/// the manager activity. The explicit activation is required because Android
/// may force-stop a replaced system app before delivering its package-replaced
/// receiver, leaving an otherwise valid consent watcher absent.
public struct GuestRootUIUpdate: Sendable {
    public static let packageName = "dev.meomeoplayer.root"
    public static let consentServiceComponent = "\(packageName)/.RootConsentService"
    public static let digestSetting = "meomeoplayer_root_ui_apk_sha256"
    public static let maxAPKBytes = 256 * 1_048_576

    public init() {}

    /// Install the supplied RootManager APK only when its bounded byte digest
    /// differs from the guest's recorded digest or the package is absent.
    /// The digest setting is written only after `install -r` succeeds, `pm
    /// path` confirms the package, and the original session fence remains
    /// valid. A missing package is a valid first-install state; an empty path
    /// after an acknowledged install is a verification failure.
    public func updateIfNeeded(
        from apk: URL,
        to client: ADBClient,
        instanceID: UUID
    ) async throws -> GuestRootUIUpdateResult {
        let digest = try Self.sha256(of: apk)
        let fence = try await captureFence(client, instanceID: instanceID)
        let previousDigest = try await readSetting(Self.digestSetting, client: client)
        var packagePaths = try await readInstalledPackagePaths(client: client)
        var didInstall = false

        // The secure digest is only a host-written receipt. It can survive a
        // guest rollback or a failed runtime restart, so a matching setting
        // must be paired with a digest of the APK that PackageManager actually
        // resolves before the update is skipped.
        let installedDigestMatches: Bool
        if previousDigest == digest, !packagePaths.isEmpty {
            try await verifyFence(fence, client: client)
            let matches = try await installedPackageMatches(
                digest,
                paths: packagePaths,
                client: client
            )
            try await verifyFence(fence, client: client)
            installedDigestMatches = matches
        } else {
            installedDigestMatches = false
        }

        if previousDigest != digest || packagePaths.isEmpty || !installedDigestMatches {
            try await verifyFence(fence, client: client)
            let output = try await client.installPackage(apk, replace: true, grantPermissions: false)
            let normalizedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalizedOutput.localizedCaseInsensitiveContains("success") else {
                throw GuestRootUIUpdateError.installNotAcknowledged(normalizedOutput)
            }
            didInstall = true

            try await verifyFence(fence, client: client)
            packagePaths = try await readInstalledPackagePaths(client: client)
            guard !packagePaths.isEmpty else {
                throw GuestRootUIUpdateError.packageVerificationFailed(
                    "pm path \(Self.packageName) returned no installed APK"
                )
            }

            // `-r` has already made PackageManager enforce the current
            // platform signer/lineage. Hash the exact APK path returned by
            // PackageManager before recording the host digest.
            try await verifyFence(fence, client: client)
            let matches = try await installedPackageMatches(
                digest,
                paths: packagePaths,
                client: client
            )
            try await verifyFence(fence, client: client)
            guard matches else {
                throw GuestRootUIUpdateError.packageVerificationFailed(
                    "sha256sum did not match the bundled APK after installation"
                )
            }

            // Record the host digest only after install -r, pm, sha256sum,
            // and the post-install session fence all succeeded.
            try await verifyFence(fence, client: client)
            _ = try await client.shell([
                "settings", "put", "secure", Self.digestSetting, digest
            ], maxOutputBytes: 64 * 1024)
            let recorded = try await readSetting(Self.digestSetting, client: client) ?? ""
            guard recorded == digest else {
                throw GuestRootUIUpdateError.settingsVerificationFailed(
                    key: Self.digestSetting,
                    expected: digest,
                    actual: recorded
                )
            }
        } else {
            try await verifyFence(fence, client: client)
        }

        // A package replacement force-stops the old process. Android normally
        // delivers MY_PACKAGE_REPLACED, but that delivery is not a reliable
        // liveness guarantee for an updated system app. Start the service
        // explicitly after the package and digest checks on every startup;
        // start-foreground-service is idempotent when it is already running.
        try await verifyFence(fence, client: client)
        try await activateConsentService(on: client)
        try await verifyFence(fence, client: client)
        return GuestRootUIUpdateResult(
            instanceID: instanceID,
            packageName: Self.packageName,
            apkSHA256: digest,
            installedPackagePaths: packagePaths,
            installedAPK: didInstall,
            consentServiceActivationIssued: true,
            previousRecordedDigest: previousDigest
        )
    }

    private func activateConsentService(on client: ADBClient) async throws {
        let output: String
        do {
            output = try await client.shell([
                "am", "start-foreground-service", "--user", "0",
                "-n", Self.consentServiceComponent
            ], maxOutputBytes: 64 * 1024)
        } catch {
            throw GuestRootUIUpdateError.consentServiceActivationFailed(error.localizedDescription)
        }
        let normalized = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let failureMarkers = [
            "error:",
            "exception",
            "permission denial",
            "unable to start",
            "not found",
            "does not exist"
        ]
        guard !failureMarkers.contains(where: {
            normalized.localizedCaseInsensitiveContains($0)
        }) else {
            throw GuestRootUIUpdateError.consentServiceActivationFailed(
                normalized.isEmpty ? "Android returned an empty failure" : normalized
            )
        }
    }

    private func captureFence(
        _ client: ADBClient,
        instanceID: UUID
    ) async throws -> ADBSessionFenceSnapshot {
        let fence = await client.managedRootReadinessFenceSnapshot()
        guard let session = fence.fence else {
            throw GuestRootUIUpdateError.sessionFenceMissing
        }
        guard session.instanceID == instanceID else {
            throw GuestRootUIUpdateError.sessionFenceMismatch(
                expected: instanceID,
                actual: session.instanceID
            )
        }
        try await client.verifyManagedRootReadinessFence(fence)
        return fence
    }

    private func verifyFence(
        _ fence: ADBSessionFenceSnapshot,
        client: ADBClient
    ) async throws {
        do {
            try await client.verifyManagedRootReadinessFence(fence)
        } catch ADBClientError.sessionNotReady {
            throw GuestRootUIUpdateError.sessionFenceMissing
        } catch ADBClientError.sessionChanged {
            throw ADBClientError.sessionChanged
        }
    }

    private func readSetting(_ key: String, client: ADBClient) async throws -> String? {
        let value = try await client.shell([
            "settings", "get", "secure", key
        ], maxOutputBytes: 64 * 1024)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null" else { return nil }
        return trimmed
    }

    private func readInstalledPackagePaths(client: ADBClient) async throws -> [String] {
        do {
            return try await GuestAPKVerification.readPackagePaths(
                packageName: Self.packageName,
                client: client
            )
        } catch let error as GuestAPKVerificationError {
            throw GuestRootUIUpdateError.packageVerificationFailed(
                error.errorDescription ?? "PackageManager verification failed"
            )
        }
    }

    private func installedPackageMatches(
        _ expectedDigest: String,
        paths: [String],
        client: ADBClient
    ) async throws -> Bool {
        do {
            return try await GuestAPKVerification.installedPackageMatches(
                expectedDigest: expectedDigest,
                paths: paths,
                client: client
            )
        } catch let error as GuestAPKVerificationError {
            throw GuestRootUIUpdateError.packageVerificationFailed(
                error.errorDescription ?? "Installed package verification failed"
            )
        }
    }

    private static func sha256(of url: URL) throws -> String {
        var isDirectory: ObjCBool = false
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw GuestRootUIUpdateError.invalidAPK(url, "file is missing or a directory")
        }
        guard let attributes = try? manager.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size >= 1,
              size <= maxAPKBytes else {
            throw GuestRootUIUpdateError.invalidAPK(url, "file size is outside the safe APK limit")
        }
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        } catch {
            throw GuestRootUIUpdateError.invalidAPK(url, error.localizedDescription)
        }
    }
}
