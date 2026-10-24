import Foundation
import CryptoKit

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A per-instance writable qcow2 layer whose backing disk remains an
/// artifact-owned, manifest-verified file.  The backing file is never used as
/// the qemu-img output target and is opened by qemu-img only through `-b`.
public struct NativeDiskOverlay: Equatable, Sendable {
    private static let maximumProcessOutputBytes = 1024 * 1024

    public let role: String
    public let baseURL: URL
    public let overlayURL: URL
    public let baseFormat: NativeDiskFormat
    public let baseSHA256: String

    /// Build one new overlay from a verified manifest disk.  The operation is
    /// deliberately synchronous because it is a small bounded preparation
    /// step; callers that run it from UI code should move it to their own
    /// task.  The qemu-img process is launched directly without a shell.
    @discardableResult
    public static func create(
        from baseDisk: NativeArtifactDiskResolution,
        validation: NativeArtifactValidationReport,
        runtimeDirectory: URL,
        overlayName: String? = nil,
        timeout: TimeInterval = 30
    ) throws -> NativeDiskOverlay {
        guard timeout > 0, timeout.isFinite else {
            throw NativeDiskOverlayError.invalidTimeout(timeout)
        }
        guard let diskTool = validation.diskTool else {
            throw NativeDiskOverlayError.diskToolMissing
        }
        guard validation.disks.contains(where: {
            $0.role == baseDisk.role &&
            $0.format == baseDisk.format &&
            Self.standardizedResolvedPath($0.url) == Self.standardizedResolvedPath(baseDisk.url)
        }) else {
            throw NativeDiskOverlayError.baseDiskNotVerified(baseDisk.url)
        }

        let name = overlayName ?? baseDisk.role
        guard Self.isSafeOverlayName(name) else {
            throw NativeDiskOverlayError.invalidOverlayName(name)
        }

        let fm = FileManager.default
        let requestedRuntime = runtimeDirectory.standardizedFileURL
        var createdRuntime = false
        do {
            guard (try? fm.destinationOfSymbolicLink(atPath: requestedRuntime.path)) == nil else {
                throw NativeDiskOverlayError.invalidRuntimeDirectory(requestedRuntime)
            }
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: requestedRuntime.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else {
                    throw NativeDiskOverlayError.invalidRuntimeDirectory(requestedRuntime)
                }
                let permissions = try Self.permissions(of: requestedRuntime)
                guard permissions == 0o700 else {
                    throw NativeDiskOverlayError.runtimeDirectoryNotPrivate(requestedRuntime, permissions: permissions)
                }
            } else {
                let parent = requestedRuntime.deletingLastPathComponent()
                var parentIsDirectory: ObjCBool = false
                guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory), parentIsDirectory.boolValue else {
                    throw NativeDiskOverlayError.invalidRuntimeDirectory(requestedRuntime)
                }
                // Create exactly one fresh private directory. Do not create
                // intermediate parents and never chmod an existing path.
                guard mkdir(requestedRuntime.path, 0o700) == 0 else {
                    throw NativeDiskOverlayError.invalidRuntimeDirectory(requestedRuntime)
                }
                createdRuntime = true
                let permissions = try Self.permissions(of: requestedRuntime)
                guard permissions == 0o700 else {
                    throw NativeDiskOverlayError.runtimeDirectoryNotPrivate(requestedRuntime, permissions: permissions)
                }
            }
            let resolvedRuntime = Self.standardizedResolvedPath(requestedRuntime)

            let baseURL = Self.standardizedResolvedPath(baseDisk.url)
            var baseIsDirectory: ObjCBool = false
            guard fm.fileExists(atPath: baseURL.path, isDirectory: &baseIsDirectory), !baseIsDirectory.boolValue else {
                throw NativeDiskOverlayError.baseDiskMissing(baseURL)
            }
            let baseAttributes = try fm.attributesOfItem(atPath: baseURL.path)
            guard (baseAttributes[.type] as? FileAttributeType) == .typeRegular else {
                throw NativeDiskOverlayError.baseDiskMissing(baseURL)
            }
            guard let expectedHash = Self.expectedHash(for: baseURL, validation: validation) else {
                throw NativeDiskOverlayError.baseDiskHashUnavailable(baseURL)
            }
            let beforeHash = try Self.sha256(of: baseURL)
            guard beforeHash == expectedHash else {
                throw NativeDiskOverlayError.baseDiskHashMismatch(
                    baseURL,
                    expected: expectedHash,
                    actual: beforeHash
                )
            }
            guard let expectedDiskToolHash = Self.expectedHash(for: diskTool, validation: validation) else {
                throw NativeDiskOverlayError.diskToolHashUnavailable(diskTool)
            }
            let actualDiskToolHash = try Self.sha256(of: diskTool)
            guard actualDiskToolHash == expectedDiskToolHash else {
                throw NativeDiskOverlayError.diskToolHashMismatch(
                    diskTool,
                    expected: expectedDiskToolHash,
                    actual: actualDiskToolHash
                )
            }

            let finalURL = resolvedRuntime.appendingPathComponent("\(name).qcow2", isDirectory: false)
            guard !Self.pathExistsIncludingSymlink(finalURL) else {
                throw NativeDiskOverlayError.overlayAlreadyExists(finalURL)
            }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let temporaryURL = resolvedRuntime.appendingPathComponent(".\(name).\(token).qcow2.tmp", isDirectory: false)
            let stdoutURL = resolvedRuntime.appendingPathComponent(".\(name).\(token).stdout", isDirectory: false)
            let stderrURL = resolvedRuntime.appendingPathComponent(".\(name).\(token).stderr", isDirectory: false)
            var movedToFinal = false
            var committed = false
            defer {
                try? fm.removeItem(at: temporaryURL)
                try? fm.removeItem(at: stdoutURL)
                try? fm.removeItem(at: stderrURL)
                if movedToFinal && !committed {
                    try? fm.removeItem(at: finalURL)
                }
                if createdRuntime {
                    let contents = try? fm.contentsOfDirectory(at: resolvedRuntime, includingPropertiesForKeys: nil)
                    if contents?.isEmpty == true { try? fm.removeItem(at: resolvedRuntime) }
                }
            }

            guard fm.createFile(atPath: stdoutURL.path, contents: nil),
                  fm.createFile(atPath: stderrURL.path, contents: nil) else {
                throw NativeDiskOverlayError.invalidRuntimeDirectory(resolvedRuntime)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stdoutURL.path)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stderrURL.path)
            let stdout = try FileHandle(forWritingTo: stdoutURL)
            let stderr = try FileHandle(forWritingTo: stderrURL)
            defer {
                try? stdout.close()
                try? stderr.close()
            }

            let process = Process()
            process.executableURL = diskTool
            process.arguments = [
                "create",
                "-f", NativeDiskFormat.qcow2.rawValue,
                "-F", baseDisk.format.rawValue,
                "-b", baseURL.path,
                temporaryURL.path
            ]
            process.standardOutput = stdout
            process.standardError = stderr
            do {
                try process.run()
            } catch {
                throw NativeDiskOverlayError.processLaunchFailed(diskTool, error.localizedDescription)
            }

            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while process.isRunning {
                if let oversized = Self.firstOversizedOutput(stdoutURL: stdoutURL, stderrURL: stderrURL) {
                    Self.terminate(process)
                    throw NativeDiskOverlayError.processOutputTooLarge(oversized.url, bytes: oversized.bytes)
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    Self.terminate(process)
                    throw NativeDiskOverlayError.processTimedOut(diskTool, timeout: timeout)
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                Thread.sleep(forTimeInterval: min(0.02, max(0.001, remaining)))
            }
            process.waitUntilExit()

            if let oversized = Self.firstOversizedOutput(stdoutURL: stdoutURL, stderrURL: stderrURL) {
                throw NativeDiskOverlayError.processOutputTooLarge(oversized.url, bytes: oversized.bytes)
            }
            let stderrText = Self.readBoundedText(from: stderrURL)
            guard process.terminationStatus == 0 else {
                throw NativeDiskOverlayError.processFailed(
                    diskTool,
                    status: process.terminationStatus,
                    stderr: stderrText
                )
            }

            var outputIsDirectory: ObjCBool = false
            guard fm.fileExists(atPath: temporaryURL.path, isDirectory: &outputIsDirectory) else {
                throw NativeDiskOverlayError.overlayMissing(temporaryURL)
            }
            guard !outputIsDirectory.boolValue,
                  (try fm.attributesOfItem(atPath: temporaryURL.path)[.type] as? FileAttributeType) == .typeRegular else {
                throw NativeDiskOverlayError.overlayNotRegular(temporaryURL)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporaryURL.path)

            // Keep the final name create-only. qemu-img worked on the UUID
            // temporary target, and link(2) publishes it atomically without
            // replacing a target that won a concurrent race.
            guard !Self.pathExistsIncludingSymlink(finalURL) else {
                throw NativeDiskOverlayError.overlayAlreadyExists(finalURL)
            }
            do {
                try fm.linkItem(at: temporaryURL, to: finalURL)
            } catch {
                throw NativeDiskOverlayError.overlayMoveFailed(finalURL, error.localizedDescription)
            }
            do {
                try fm.removeItem(at: temporaryURL)
                movedToFinal = true
            } catch {
                try? fm.removeItem(at: finalURL)
                throw NativeDiskOverlayError.overlayMoveFailed(finalURL, error.localizedDescription)
            }
            let finalPermissions = try Self.permissions(of: finalURL)
            guard finalPermissions == 0o600 else {
                throw NativeDiskOverlayError.overlayPermissions(finalURL, actual: finalPermissions)
            }

            let afterHash = try Self.sha256(of: baseURL)
            guard afterHash == expectedHash else {
                throw NativeDiskOverlayError.baseDiskHashMismatch(
                    baseURL,
                    expected: expectedHash,
                    actual: afterHash
                )
            }
            committed = true
            return NativeDiskOverlay(
                role: baseDisk.role,
                baseURL: baseURL,
                overlayURL: finalURL,
                baseFormat: baseDisk.format,
                baseSHA256: expectedHash
            )
        } catch {
            // Preserve the concrete filesystem/hash error.  Cleanup belongs
            // here, but converting an unexpected Foundation error into an
            // "invalid runtime" result would hide the actual failure.
            if createdRuntime {
                let resolvedRuntime = Self.standardizedResolvedPath(requestedRuntime)
                let contents = try? fm.contentsOfDirectory(at: resolvedRuntime, includingPropertiesForKeys: nil)
                if contents?.isEmpty == true { try? fm.removeItem(at: resolvedRuntime) }
            }
            throw error
        }
    }

    private static func isSafeOverlayName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64, name != ".", name != "..", !name.hasPrefix(".") else {
            return false
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return name.unicodeScalars.allSatisfy(allowed.contains)
    }

    private static func standardizedResolvedPath(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func pathExistsIncludingSymlink(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return true }
        return (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func permissions(of url: URL) throws -> UInt16 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
    }

    private static func expectedHash(for baseURL: URL, validation: NativeArtifactValidationReport) -> String? {
        validation.hashes.first { relativePath, _ in
            let candidate = validation.root.appendingPathComponent(relativePath, isDirectory: false)
            return standardizedResolvedPath(candidate).path == baseURL.path
        }?.value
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

    private static func readBoundedText(from url: URL) -> String {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return "" }
        return String(decoding: data.prefix(64 * 1024), as: UTF8.self)
    }

    private static func firstOversizedOutput(stdoutURL: URL, stderrURL: URL) -> (url: URL, bytes: UInt64)? {
        let limit = UInt64(maximumProcessOutputBytes)
        for url in [stdoutURL, stderrURL] {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  size > limit else { continue }
            return (url: url, bytes: size)
        }
        return nil
    }

    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let grace = ProcessInfo.processInfo.systemUptime + 0.25
        while process.isRunning, ProcessInfo.processInfo.systemUptime < grace {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
#if canImport(Darwin)
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
#else
            _ = kill(process.processIdentifier, SIGKILL)
#endif
        }
        process.waitUntilExit()
    }
}

public enum NativeDiskOverlayError: Error, LocalizedError, Sendable {
    case diskToolMissing
    case baseDiskNotVerified(URL)
    case baseDiskMissing(URL)
    case baseDiskHashUnavailable(URL)
    case baseDiskHashMismatch(URL, expected: String, actual: String)
    case diskToolHashUnavailable(URL)
    case diskToolHashMismatch(URL, expected: String, actual: String)
    case invalidRuntimeDirectory(URL)
    case runtimeDirectoryNotPrivate(URL, permissions: UInt16)
    case invalidOverlayName(String)
    case invalidTimeout(TimeInterval)
    case overlayAlreadyExists(URL)
    case processLaunchFailed(URL, String)
    case processTimedOut(URL, timeout: TimeInterval)
    case processOutputTooLarge(URL, bytes: UInt64)
    case processFailed(URL, status: Int32, stderr: String)
    case overlayMissing(URL)
    case overlayNotRegular(URL)
    case overlayPermissions(URL, actual: UInt16)
    case overlayMoveFailed(URL, String)

    public var errorDescription: String? {
        switch self {
        case .diskToolMissing:
            return "The native artifact manifest has no verified qemu-img disk tool."
        case .baseDiskNotVerified(let url):
            return "The requested base disk was not verified by the native artifact manifest: \(url.path)."
        case .baseDiskMissing(let url):
            return "The verified base disk is missing or not a regular file: \(url.path)."
        case .baseDiskHashUnavailable(let url):
            return "The manifest has no hash record for the verified base disk: \(url.path)."
        case .baseDiskHashMismatch(let url, let expected, let actual):
            return "The base disk changed while creating the overlay: \(url.path) (expected \(expected), got \(actual))."
        case .diskToolHashUnavailable(let url):
            return "The manifest has no hash record for the verified qemu-img tool: \(url.path)."
        case .diskToolHashMismatch(let url, let expected, let actual):
            return "The verified qemu-img tool changed before execution: \(url.path) (expected \(expected), got \(actual))."
        case .invalidRuntimeDirectory(let url):
            return "The native overlay runtime directory is unavailable: \(url.path)."
        case .runtimeDirectoryNotPrivate(let url, let permissions):
            return "The native overlay runtime directory is not private (mode \(String(permissions, radix: 8))): \(url.path)."
        case .invalidOverlayName(let name):
            return "The native overlay name is invalid: \(name)."
        case .invalidTimeout(let timeout):
            return "The qemu-img timeout must be finite and greater than zero (got \(timeout))."
        case .overlayAlreadyExists(let url):
            return "Refusing to overwrite an existing native overlay: \(url.path)."
        case .processLaunchFailed(let url, let message):
            return "Could not launch verified qemu-img \(url.path): \(message)."
        case .processTimedOut(let url, let timeout):
            return "qemu-img timed out after \(timeout)s: \(url.path)."
        case .processOutputTooLarge(let url, let bytes):
            return "qemu-img exceeded the 1 MiB diagnostic output limit (\(bytes) bytes): \(url.path)."
        case .processFailed(let url, let status, let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "qemu-img failed with status \(status): \(url.path)\(detail.isEmpty ? "" : " · \(detail)")."
        case .overlayMissing(let url):
            return "qemu-img completed without creating the overlay: \(url.path)."
        case .overlayNotRegular(let url):
            return "qemu-img created a non-regular overlay path: \(url.path)."
        case .overlayPermissions(let url, let actual):
            return "The native overlay does not have private mode 0600 (mode \(String(actual, radix: 8))): \(url.path)."
        case .overlayMoveFailed(let url, let message):
            return "Could not publish the native overlay at \(url.path): \(message)."
        }
    }
}
