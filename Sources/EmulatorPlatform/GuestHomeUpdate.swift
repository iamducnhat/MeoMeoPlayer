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
    case installedPackageIsNewer(
        installedVersionCode: UInt64,
        installedVersionName: String,
        bundledVersionCode: UInt64,
        bundledVersionName: String
    )
    case sameVersionDifferentDigest(versionCode: UInt64, versionName: String)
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
        case .installedPackageIsNewer(
            let installedVersionCode,
            let installedVersionName,
            let bundledVersionCode,
            let bundledVersionName
        ):
            return "Refusing to replace newer installed MeoMeoHome \(installedVersionName) (\(installedVersionCode)) with older bundled Home \(bundledVersionName) (\(bundledVersionCode))."
        case .sameVersionDifferentDigest(let versionCode, let versionName):
            return "Refusing same-version MeoMeoHome replacement for \(versionName) (\(versionCode)) because the installed bytes differ and no fresh strict provenance is present."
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
    private static let appResourceValidationReceipt = "MeoMeoAppResourceValidation.json"
    private static let maxValidationReceiptBytes = 1 * 1_048_576

    private struct BundledHomeMetadata: Sendable {
        let versionCode: UInt64
        let versionName: String
    }

    private struct InstalledHomeMetadata: Sendable {
        let versionCode: UInt64
        let versionName: String
    }

    public init() {}

    /// Install the supplied launcher only when its trusted package version is
    /// newer than the installed package or the package is absent. A same-code
    /// digest mismatch is rejected: the host cannot establish fresh strict
    /// provenance for an arbitrary replacement, so it must preserve the
    /// installed distribution image rather than risk a rollback or swap.
    /// Every install is verified through `pm path`, `dumpsys package`, and a
    /// guest-side digest before the receipt is committed.
    /// The HOME component is selected exactly once, guarded by the initializer
    /// setting; later updates never silently replace a user's launcher choice.
    public func updateIfNeeded(
        from apk: URL,
        to client: ADBClient,
        instanceID: UUID
    ) async throws -> GuestHomeUpdateResult {
        let digest = try Self.sha256(of: apk)
        let bundledHome = try Self.bundledHomeMetadata(for: apk, digest: digest)
        let fence = try await captureFence(client, instanceID: instanceID)
        let previousDigest = try await readSetting(Self.digestSetting, client: client)
        var packagePaths = try await verifyPackage(client: client)
        var didInstall = false

        // A secure setting is only a host-written receipt. It can survive a
        // guest rollback or a failed runtime restart, so every existing
        // PackageManager result is checked independently of that setting.
        if !packagePaths.isEmpty {
            try await verifyFence(fence, client: client)
            let installedHome = try await installedPackageMetadata(client: client)
            if installedHome.versionCode > bundledHome.versionCode {
                throw GuestHomeUpdateError.installedPackageIsNewer(
                    installedVersionCode: installedHome.versionCode,
                    installedVersionName: installedHome.versionName,
                    bundledVersionCode: bundledHome.versionCode,
                    bundledVersionName: bundledHome.versionName
                )
            }

            try await verifyFence(fence, client: client)
            let installedDigestMatches = try await installedPackageMatches(
                digest,
                paths: packagePaths,
                client: client
            )
            try await verifyFence(fence, client: client)
            if installedHome.versionCode == bundledHome.versionCode,
               !installedDigestMatches {
                throw GuestHomeUpdateError.sameVersionDifferentDigest(
                    versionCode: bundledHome.versionCode,
                    versionName: bundledHome.versionName
                )
            }

            if installedHome.versionCode == bundledHome.versionCode {
                guard installedHome.versionName == bundledHome.versionName else {
                    throw GuestHomeUpdateError.packageVerificationFailed(
                        "installed version name \(installedHome.versionName) does not match bundled Home \(bundledHome.versionName)"
                    )
                }
            }

            // A lower installed code is an upgrade candidate even if its APK
            // bytes happen to match the new bundle. The version comparison is
            // the update decision; the digest remains an independent proof.
            if installedHome.versionCode >= bundledHome.versionCode,
               installedDigestMatches {
                if previousDigest != digest {
                    try await recordDigest(
                        digest,
                        fence: fence,
                        client: client
                    )
                }
            } else {
                packagePaths = try await installAndVerify(
                    apk: apk,
                    digest: digest,
                    bundledHome: bundledHome,
                    fence: fence,
                    client: client
                )
                didInstall = true
            }
        } else {
            try await verifyFence(fence, client: client)
            packagePaths = try await installAndVerify(
                apk: apk,
                digest: digest,
                bundledHome: bundledHome,
                fence: fence,
                client: client
            )
            didInstall = true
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

    private func installAndVerify(
        apk: URL,
        digest: String,
        bundledHome: BundledHomeMetadata,
        fence: ADBSessionFenceSnapshot,
        client: ADBClient
    ) async throws -> [String] {
        try await verifyFence(fence, client: client)
        let output = try await client.installPackage(apk, replace: true, grantPermissions: false)
        guard output.localizedCaseInsensitiveContains("success") else {
            throw GuestHomeUpdateError.installNotAcknowledged(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try await verifyFence(fence, client: client)
        let packagePaths = try await verifyPackage(client: client)
        guard !packagePaths.isEmpty else {
            throw GuestHomeUpdateError.packageVerificationFailed("pm path returned no installed APK")
        }
        try await verifyFence(fence, client: client)
        let installedHome = try await installedPackageMetadata(client: client)
        try await verifyFence(fence, client: client)
        if installedHome.versionCode > bundledHome.versionCode {
            throw GuestHomeUpdateError.installedPackageIsNewer(
                installedVersionCode: installedHome.versionCode,
                installedVersionName: installedHome.versionName,
                bundledVersionCode: bundledHome.versionCode,
                bundledVersionName: bundledHome.versionName
            )
        }
        guard installedHome.versionCode == bundledHome.versionCode,
              installedHome.versionName == bundledHome.versionName else {
            throw GuestHomeUpdateError.packageVerificationFailed(
                "installed Home version \(installedHome.versionName) (\(installedHome.versionCode)) does not match bundled Home \(bundledHome.versionName) (\(bundledHome.versionCode)) after installation"
            )
        }
        try await verifyFence(fence, client: client)
        guard try await installedPackageMatches(digest, paths: packagePaths, client: client) else {
            throw GuestHomeUpdateError.packageVerificationFailed(
                "sha256sum did not match the bundled APK after installation"
            )
        }
        try await recordDigest(digest, fence: fence, client: client)
        return packagePaths
    }

    private func recordDigest(
        _ digest: String,
        fence: ADBSessionFenceSnapshot,
        client: ADBClient
    ) async throws {
        // The secure digest is written only after PackageManager, version, and
        // sha256sum checks passed while the original boot fence was valid.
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

    private func installedPackageMetadata(client: ADBClient) async throws -> InstalledHomeMetadata {
        let output: String
        do {
            output = try await client.shell(
                ["dumpsys", "package", Self.packageName],
                maxOutputBytes: 256 * 1024
            )
        } catch {
            throw GuestHomeUpdateError.packageVerificationFailed(
                "dumpsys package failed: \(error.localizedDescription)"
            )
        }

        let lines = output.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard output.contains("Package [\(Self.packageName)]") else {
            throw GuestHomeUpdateError.packageVerificationFailed(
                "dumpsys package did not identify \(Self.packageName)"
            )
        }
        guard let codeLine = lines.first(where: { $0.hasPrefix("versionCode=") }),
              let codeText = codeLine.dropFirst("versionCode=".count)
                .split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
              let versionCode = UInt64(codeText),
              versionCode > 0,
              let nameLine = lines.first(where: { $0.hasPrefix("versionName=") }),
              let versionName = nameLine.dropFirst("versionName=".count)
                .split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
              !versionName.isEmpty else {
            throw GuestHomeUpdateError.packageVerificationFailed(
                "dumpsys package did not provide a positive versionCode and versionName"
            )
        }
        return InstalledHomeMetadata(versionCode: versionCode, versionName: String(versionName))
    }

    private static func bundledHomeMetadata(
        for apk: URL,
        digest: String
    ) throws -> BundledHomeMetadata {
        let fileManager = FileManager.default
        var directory = apk.deletingLastPathComponent()
        var candidates: [URL] = []
        for _ in 0..<6 {
            candidates.append(directory.appendingPathComponent(appResourceValidationReceipt))
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        if let bundleReceipt = Bundle.main.url(
            forResource: appResourceValidationReceipt,
            withExtension: nil
        ) {
            candidates.append(bundleReceipt)
        }

        var receiptURL: URL?
        for candidate in candidates {
            guard candidate.pathExtension == "json",
                  fileManager.fileExists(atPath: candidate.path) else { continue }
            let values = try? candidate.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            )
            guard values?.isRegularFile == true,
                  values?.isSymbolicLink != true,
                  (values?.fileSize ?? 0) <= maxValidationReceiptBytes else { continue }
            receiptURL = candidate
            break
        }
        guard let receiptURL else {
            throw GuestHomeUpdateError.invalidAPK(
                apk,
                "the signed app resource validation receipt is missing"
            )
        }

        let data: Data
        do {
            data = try Data(contentsOf: receiptURL, options: [.mappedIfSafe])
        } catch {
            throw GuestHomeUpdateError.invalidAPK(
                apk,
                "the app resource validation receipt could not be read: \(error.localizedDescription)"
            )
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw GuestHomeUpdateError.invalidAPK(apk, "the app resource validation receipt is not valid JSON")
        }
        guard let root = object as? [String: Any],
              root["schema"] as? String == "meomeoplayer.android-app-resource-proof.v1",
              root["status"] as? String == "PASSED",
              let platformCertificate = root["platform_cert_sha256"] as? String,
              isSHA256(platformCertificate),
              let apps = root["apps"] as? [String: Any],
              let home = apps["home"] as? [String: Any],
              let package = home["package"] as? String,
              package == packageName,
              let apkDigest = home["apk_sha256"] as? String,
              apkDigest.caseInsensitiveCompare(digest) == .orderedSame,
              let signer = home["signer_cert_sha256"] as? String,
              isSHA256(signer),
              signer.caseInsensitiveCompare(platformCertificate) == .orderedSame,
              let v3Verified = home["v3_verified"] as? Bool,
              v3Verified,
              let versionCode = positiveVersionCode(home["version_code"]),
              let versionName = home["version_name"] as? String,
              validVersionName(versionName),
              let sourceContracts = root["source_contracts"] as? [String: Any],
              let sourceHome = sourceContracts["home"] as? [String: Any],
              sourceHome["package"] as? String == packageName,
              positiveVersionCode(sourceHome["version_code"]) == versionCode,
              sourceHome["version_name"] as? String == versionName,
              let manifestPath = sourceHome["manifest_path"] as? String,
              !manifestPath.isEmpty,
              let manifestDigest = sourceHome["manifest_sha256"] as? String,
              isSHA256(manifestDigest) else {
            throw GuestHomeUpdateError.invalidAPK(
                apk,
                "the app resource validation receipt is incomplete or does not bind this Home APK"
            )
        }
        return BundledHomeMetadata(versionCode: versionCode, versionName: versionName)
    }

    private static func positiveVersionCode(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.int64Value > 0,
              number.doubleValue == Double(number.int64Value) else { return nil }
        return UInt64(number.int64Value)
    }

    private static func validVersionName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && value.allSatisfy {
            !$0.isWhitespace && !$0.isNewline && $0 != "\0"
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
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
