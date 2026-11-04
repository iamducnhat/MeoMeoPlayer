import Foundation

/// Bounded verification of an APK path reported by Android's PackageManager.
///
/// This helper deliberately owns only path parsing and the read-only digest
/// probe. Callers still own their session fences, install decisions, secure
/// settings, and error domains.
internal enum GuestAPKVerification {
    static let maxGuestHashOutputBytes = 8 * 1024

    private static let installedAPKPrefixes = [
        "/data/app/",
        "/system/app/",
        "/system/priv-app/",
        "/system/product/app/",
        "/system/product/priv-app/",
        "/product/app/",
        "/product/priv-app/",
        "/system_ext/app/",
        "/system_ext/priv-app/"
    ]

    static func readPackagePaths(
        packageName: String,
        client: ADBClient
    ) async throws -> [String] {
        let output = try await client.shell([
            "pm", "path", packageName
        ], maxOutputBytes: 128 * 1024)
        let lines = output.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var paths: [String] = []
        for line in lines where line.hasPrefix("package:") {
            let path = String(line.dropFirst("package:".count))
            guard !path.isEmpty, isAllowedInstalledAPKPath(path) else {
                throw GuestAPKVerificationError.invalidPackagePath(
                    package: packageName,
                    path: path
                )
            }
            paths.append(path)
        }

        if !paths.isEmpty { return paths }

        // `pm path` uses a successful command with a human-readable “not
        // found” line for an absent package on common Android releases. That
        // is a valid first-install state; all other non-empty output is kept
        // as a verification failure instead of being treated as absence.
        let normalized = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.isEmpty || normalized.localizedCaseInsensitiveContains("not found") else {
            throw GuestAPKVerificationError.invalidPackageOutput(
                package: packageName,
                output: normalized
            )
        }
        return []
    }

    static func installedPackageMatches(
        expectedDigest: String,
        paths: [String],
        client: ADBClient
    ) async throws -> Bool {
        for path in paths {
            let actual = try await installedAPKDigest(path: path, client: client)
            if actual.caseInsensitiveCompare(expectedDigest) == .orderedSame {
                return true
            }
        }
        return false
    }

    private static func installedAPKDigest(path: String, client: ADBClient) async throws -> String {
        guard isAllowedInstalledAPKPath(path) else {
            throw GuestAPKVerificationError.invalidInstalledPath(path)
        }

        // ADBClient accepts argv elements and quotes them at the transport
        // boundary. Passing the validated pm path as its own argument avoids
        // constructing a guest shell command from untrusted output.
        let output = try await client.shell([
            "/system/bin/sha256sum", path
        ], maxOutputBytes: maxGuestHashOutputBytes)
        let line = output
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard let separator = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            throw GuestAPKVerificationError.malformedHash(path: path)
        }
        let digest = String(line[..<separator]).lowercased()
        let reportedPath = line[separator...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSHA256(digest),
              (reportedPath == path || reportedPath == "*\(path)") else {
            throw GuestAPKVerificationError.hashPathMismatch(
                path: path,
                reportedPath: reportedPath
            )
        }
        return digest
    }

    private static func isAllowedInstalledAPKPath(_ path: String) -> Bool {
        guard !path.isEmpty,
              path == path.trimmingCharacters(in: .whitespacesAndNewlines),
              path.hasSuffix(".apk"),
              path.first == "/",
              !path.contains("\0"),
              !path.contains("\n"),
              !path.contains("\r"),
              !path.contains("//") else {
            return false
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains("."), !components.contains("..") else { return false }
        return installedAPKPrefixes.contains { path.hasPrefix($0) }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }
}

internal enum GuestAPKVerificationError: Error, LocalizedError, Equatable, Sendable {
    case invalidPackagePath(package: String, path: String)
    case invalidPackageOutput(package: String, output: String)
    case invalidInstalledPath(String)
    case malformedHash(path: String)
    case hashPathMismatch(path: String, reportedPath: String)

    var errorDescription: String? {
        switch self {
        case .invalidPackagePath(let package, let path):
            return "pm path \(package) returned an APK path outside the guest allowlist: \(path)"
        case .invalidPackageOutput(let package, let output):
            return "pm path \(package) returned an invalid APK path: \(output)"
        case .invalidInstalledPath(let path):
            return "PackageManager returned an APK path outside the guest allowlist: \(path)"
        case .malformedHash(let path):
            return "sha256sum returned malformed output for \(path)"
        case .hashPathMismatch(let path, let reportedPath):
            return "sha256sum did not identify the requested APK path \(path) (reported \(reportedPath))"
        }
    }
}
