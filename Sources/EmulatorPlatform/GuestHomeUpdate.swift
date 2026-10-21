import CryptoKit
import Foundation
import EmulatorCore

/// The host-side HOME update is intentionally separate from AndroidRuntime.
/// It can only install the bundled MeoMeoHome package into an already fenced
/// guest and never changes the root, GMS or user-data profile.
public struct GuestHomeUpdateResult: Equatable, Sendable {
    public let instanceID: UUID
    public let packageName: String
    public let apkSHA256: String
    public let installedPackagePaths: [String]
    public let installedAPK: Bool
    public let initializedHome: Bool
    public let previousRecordedDigest: String?

    public init(
        instanceID: UUID,
        packageName: String,
        apkSHA256: String,
        installedPackagePaths: [String],
        installedAPK: Bool,
        initializedHome: Bool,
        previousRecordedDigest: String?
    ) {
        self.instanceID = instanceID
        self.packageName = packageName
        self.apkSHA256 = apkSHA256
        self.installedPackagePaths = installedPackagePaths
        self.installedAPK = installedAPK
        self.initializedHome = initializedHome
        self.previousRecordedDigest = previousRecordedDigest
    }
}

public enum GuestHomeUpdateError: LocalizedError, Equatable, Sendable {
    case invalidAPK(URL, String)
    case sessionFenceMissing
    case sessionFenceMismatch(expected: UUID, actual: UUID?)
    case installNotAcknowledged(String)
    case packageVerificationFailed(String)
    case homeInitializationFailed(String)
    case settingsVerificationFailed(key: String, expected: String, actual: String)

    public var errorDescription: String? {
        switch self {
        case .invalidAPK(let url, let detail):
            return "The bundled MeoMeoHome APK is invalid at \(url.path): \(detail)."
        case .sessionFenceMissing:
            return "The Android guest session fence is missing; refusing to update the HOME package."
        case .sessionFenceMismatch(let expected, let actual):
            return "The Android session fence belongs to \(actual?.uuidString ?? "an unknown instance"), not the requested instance \(expected.uuidString)."
        case .installNotAcknowledged(let output):
            return "Android did not acknowledge the MeoMeoHome replacement install: \(output)."
        case .packageVerificationFailed(let detail):
            return "The installed MeoMeoHome package could not be verified: \(detail)."
        case .homeInitializationFailed(let detail):
            return "The Android HOME initializer was not completed: \(detail)."
        case .settingsVerificationFailed(let key, let expected, let actual):
            return "Android secure setting \(key) was not recorded (expected \(expected), found \(actual))."
        }
    }
}

public struct GuestHomeUpdate: Sendable {
    public static let packageName = "dev.meomeoplayer.home"
    public static let activityName = "dev.meomeoplayer.home/.MainActivity"
    public static let digestSetting = "meomeoplayer_home_apk_sha256"
    public static let initializedSetting = "meomeoplayer_home_initialized"
    public static let maxAPKBytes = 256 * 1_048_576

    public init() {}

    /// Install the supplied launcher only when its byte digest differs from
    /// the guest's recorded digest, verify the package through `pm path`, and
    /// record the digest only after the package and session fence are valid.
    /// The HOME component is selected exactly once, guarded by the initializer
    /// setting; later updates never silently replace a user's launcher choice.
    public func updateIfNeeded(
        from apk: URL,
        to client: ADBClient,
        instanceID: UUID
    ) async throws -> GuestHomeUpdateResult {
        let digest = try Self.sha256(of: apk)
        let fence = try await captureFence(client, instanceID: instanceID)
        let previousDigest = try await readSetting(Self.digestSetting, client: client)
        var packagePaths = try await verifyPackage(client: client)
        var didInstall = false

        // A secure setting is only a host-written receipt. It can survive a
        // guest rollback or a failed runtime restart, so a matching setting
        // must be paired with a digest of the APK that PackageManager actually
        // resolves before we skip installation.
        let installedDigestMatches: Bool
        if previousDigest == digest, !packagePaths.isEmpty {
            try await verifyFence(fence, client: client)
            installedDigestMatches = try await installedPackageMatches(
                digest,
                paths: packagePaths,
                client: client
            )
        } else {
            installedDigestMatches = false
        }

        if previousDigest != digest || packagePaths.isEmpty || !installedDigestMatches {
            try await verifyFence(fence, client: client)
            let output = try await client.installPackage(apk, replace: true, grantPermissions: false)
            guard output.localizedCaseInsensitiveContains("success") else {
                throw GuestHomeUpdateError.installNotAcknowledged(output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            didInstall = true
            try await verifyFence(fence, client: client)
            packagePaths = try await verifyPackage(client: client)
            guard !packagePaths.isEmpty else {
                throw GuestHomeUpdateError.packageVerificationFailed("pm path returned no installed APK")
            }
            try await verifyFence(fence, client: client)
            guard try await installedPackageMatches(digest, paths: packagePaths, client: client) else {
                throw GuestHomeUpdateError.packageVerificationFailed(
                    "sha256sum did not match the bundled APK after installation"
                )
            }
            // The secure digest is written only after install -r returned
            // Success, pm and sha256sum confirmed this package, and the
            // original boot fence still identifies the same guest.
            try await verifyFence(fence, client: client)
            _ = try await client.shell([
                "settings", "put", "secure", Self.digestSetting, digest
            ], maxOutputBytes: 64 * 1024)
            let recorded = try await readSetting(Self.digestSetting, client: client) ?? ""
            guard recorded == digest else {
                throw GuestHomeUpdateError.settingsVerificationFailed(
                    key: Self.digestSetting,
                    expected: digest,
                    actual: recorded
                )
            }
        } else {
            try await verifyFence(fence, client: client)
        }

        let initialized = try await readSetting(Self.initializedSetting, client: client) == "1"
        var didInitializeHome = false
        if !initialized {
            try await verifyFence(fence, client: client)
            let output = try await client.shell([
                "cmd", "package", "set-home-activity", "--user", "0", Self.activityName
            ], maxOutputBytes: 128 * 1024)
            // PackageManagerShellCommand has emitted `Success` on some
            // Android releases and no body on others. The command's exit
            // status is already checked by ADBClient; reject only explicit
            // failure text and use HOME resolution below as the authoritative
            // postcondition.
            let normalizedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedOutput.localizedCaseInsensitiveContains("error"),
                  !normalizedOutput.localizedCaseInsensitiveContains("failed"),
                  !normalizedOutput.localizedCaseInsensitiveContains("exception") else {
                throw GuestHomeUpdateError.homeInitializationFailed(
                    output.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            let resolved = try await client.shell([
                "cmd", "package", "resolve-activity", "--brief", "--user", "0",
                "-a", "android.intent.action.MAIN",
                "-c", "android.intent.category.HOME"
            ], maxOutputBytes: 128 * 1024)
            guard resolved.contains(Self.activityName) else {
                throw GuestHomeUpdateError.homeInitializationFailed(
                    "HOME resolution did not return \(Self.activityName): \(resolved.trimmingCharacters(in: .whitespacesAndNewlines))"
                )
            }
            // PackageManager resolution selects the preferred HOME component,
            // but it does not necessarily leave the current activity on that
            // component. Send one physical HOME event so the first launch
            // leaves the resolver/chooser on the selected MeoMeoHome surface.
            // Keep the initialization receipt unset until the event succeeds.
            try await verifyFence(fence, client: client)
            _ = try await client.shell([
                "input", "keyevent", "3"
            ], maxOutputBytes: 64 * 1024)
            try await verifyFence(fence, client: client)
            _ = try await client.shell([
                "settings", "put", "secure", Self.initializedSetting, "1"
            ], maxOutputBytes: 64 * 1024)
            let recorded = try await readSetting(Self.initializedSetting, client: client) ?? ""
            guard recorded == "1" else {
                throw GuestHomeUpdateError.settingsVerificationFailed(
                    key: Self.initializedSetting,
                    expected: "1",
                    actual: recorded
                )
            }
            didInitializeHome = true
        }

        try await verifyFence(fence, client: client)
        return GuestHomeUpdateResult(
            instanceID: instanceID,
            packageName: Self.packageName,
            apkSHA256: digest,
            installedPackagePaths: packagePaths,
            installedAPK: didInstall,
            initializedHome: didInitializeHome,
            previousRecordedDigest: previousDigest
        )
    }

    private func captureFence(_ client: ADBClient, instanceID: UUID) async throws -> ADBSessionFenceSnapshot {
        let fence = await client.managedRootReadinessFenceSnapshot()
        guard let session = fence.fence else { throw GuestHomeUpdateError.sessionFenceMissing }
        guard session.instanceID == instanceID else {
            throw GuestHomeUpdateError.sessionFenceMismatch(
                expected: instanceID,
                actual: session.instanceID
            )
        }
        try await client.verifyManagedRootReadinessFence(fence)
        return fence
    }

    private func verifyFence(_ fence: ADBSessionFenceSnapshot, client: ADBClient) async throws {
        try await client.verifyManagedRootReadinessFence(fence)
    }

    private func readSetting(_ key: String, client: ADBClient) async throws -> String? {
        let value = try await client.shell([
            "settings", "get", "secure", key
        ], maxOutputBytes: 64 * 1024)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null" else { return nil }
        return trimmed
    }

    private func verifyPackage(client: ADBClient) async throws -> [String] {
        do {
            return try await GuestAPKVerification.readPackagePaths(
                packageName: Self.packageName,
                client: client
            )
        } catch let error as GuestAPKVerificationError {
            throw GuestHomeUpdateError.packageVerificationFailed(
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
            throw GuestHomeUpdateError.packageVerificationFailed(
                error.errorDescription ?? "Installed package verification failed"
            )
        }
    }

    private static func sha256(of url: URL) throws -> String {
        var isDirectory: ObjCBool = false
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw GuestHomeUpdateError.invalidAPK(url, "file is missing or a directory")
        }
        guard let attributes = try? manager.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size >= 1,
              size <= maxAPKBytes else {
            throw GuestHomeUpdateError.invalidAPK(url, "file size is outside the safe APK limit")
        }
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        } catch {
            throw GuestHomeUpdateError.invalidAPK(url, error.localizedDescription)
        }
    }
}
