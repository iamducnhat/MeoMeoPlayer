import Foundation
import EmulatorCore

/// The stream from which one sdkmanager output chunk was read.
public enum SDKProcessOutputStream: String, Codable, Sendable {
    case stdout
    case stderr
}

public struct SDKProcessOutputChunk: Sendable, Equatable {
    public let stream: SDKProcessOutputStream
    public let text: String

    public init(stream: SDKProcessOutputStream, text: String) {
        self.stream = stream
        self.text = text
    }
}

/// A direct process invocation. Arguments are kept as an argv array so an
/// SDK package name can never become shell syntax.
public struct SDKProcessRequest: Sendable, Equatable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let currentDirectoryURL: URL?

    public init(
        executableURL: URL,
        arguments: [String] = [],
        environment: [String: String] = [:],
        currentDirectoryURL: URL? = nil
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.currentDirectoryURL = currentDirectoryURL
    }
}

public struct SDKProcessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var combinedOutput: String {
        if stdout.isEmpty { return stderr }
        if stderr.isEmpty { return stdout }
        return stdout + "\n" + stderr
    }
}

/// Injectable process boundary for SDK discovery and installation. The
/// production implementation never opens stdin, accepts a license, updates
/// all packages, or invokes a shell.
public protocol SDKProcessRunner: Sendable {
    func run(
        _ request: SDKProcessRequest,
        onOutput: @escaping @Sendable (SDKProcessOutputChunk) -> Void
    ) async throws -> SDKProcessResult
}

public enum SDKProcessRunnerError: LocalizedError, Equatable, Sendable {
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let message):
            return "Could not launch sdkmanager: \(message)"
        }
    }
}

private final class SDKDataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()

    func append(_ data: Data) {
        lock.lock()
        value.append(data)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        let result = value
        lock.unlock()
        return result
    }
}

/// Foundation-backed direct child-process runner. sdkmanager writes progress
/// on both stdout and stderr, so both pipes are drained concurrently.
public final class FoundationSDKProcessRunner: SDKProcessRunner, @unchecked Sendable {
    public init() {}

    public func run(
        _ request: SDKProcessRequest,
        onOutput: @escaping @Sendable (SDKProcessOutputChunk) -> Void
    ) async throws -> SDKProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = request.executableURL
                process.arguments = request.arguments
                process.currentDirectoryURL = request.currentDirectoryURL
                var environment = ProcessInfo.processInfo.environment
                for (key, value) in request.environment {
                    environment[key] = value
                }
                process.environment = environment

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                // A closed stdin prevents sdkmanager from waiting for an
                // implicit license response.
                process.standardInput = FileHandle.nullDevice

                let stdoutData = SDKDataAccumulator()
                let stderrData = SDKDataAccumulator()
                let group = DispatchGroup()

                func drain(
                    _ handle: FileHandle,
                    stream: SDKProcessOutputStream,
                    accumulator: SDKDataAccumulator
                ) {
                    while true {
                        let data = handle.readData(ofLength: 64 * 1024)
                        if data.isEmpty { break }
                        accumulator.append(data)
                        onOutput(SDKProcessOutputChunk(
                            stream: stream,
                            text: String(decoding: data, as: UTF8.self)
                        ))
                    }
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: SDKProcessRunnerError.launchFailed(error.localizedDescription))
                    return
                }

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    drain(stdoutPipe.fileHandleForReading, stream: .stdout, accumulator: stdoutData)
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    drain(stderrPipe.fileHandleForReading, stream: .stderr, accumulator: stderrData)
                    group.leave()
                }

                process.waitUntilExit()
                group.wait()
                continuation.resume(returning: SDKProcessResult(
                    exitCode: process.terminationStatus,
                    stdout: String(decoding: stdoutData.snapshot(), as: UTF8.self),
                    stderr: String(decoding: stderrData.snapshot(), as: UTF8.self)
                ))
            }
        }
    }
}

public struct SDKImagePackageIdentity: Codable, Equatable, Hashable, Sendable {
    public let package: String
    public let api: String
    public let variant: String
    public let abi: String

    public init(package: String, api: String, variant: String, abi: String) {
        self.package = package
        self.api = api
        self.variant = variant
        self.abi = abi
    }

    public var apiLevel: Int? {
        let number = api.dropFirst("android-".count).split(separator: ".").first
        return number.flatMap { Int($0) }
    }

    /// Parse the only package shape accepted by this installer:
    /// system-images;android-N[.suffix];variant;arm64-v8a.
    public static func parse(_ value: String) -> SDKImagePackageIdentity? {
        let parts = value.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4,
              parts[0] == "system-images",
              parts[1].hasPrefix("android-"),
              validAPIVersion(parts[1]),
              parts[3] == "arm64-v8a",
              validToken(parts[2])
        else {
            return nil
        }

        let package = parts.joined(separator: ";")
        return SDKImagePackageIdentity(
            package: package,
            api: parts[1],
            variant: parts[2],
            abi: parts[3]
        )
    }

    private static func validAPIVersion(_ value: String) -> Bool {
        let suffix = value.dropFirst("android-".count)
        guard !suffix.isEmpty else { return false }
        var previousWasDot = false
        for character in suffix {
            if character == "." {
                guard !previousWasDot else { return false }
                previousWasDot = true
            } else if character.isASCII, character.isNumber {
                previousWasDot = false
            } else {
                return false
            }
        }
        return !previousWasDot
    }

    private static func validToken(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != ".." else { return false }
        return value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || "._+-".contains(character))
        }
    }
}

public enum SDKImagePackageState: String, Codable, Sendable {
    case installed
    case available
}

public struct SDKImagePackage: Identifiable, Codable, Equatable, Sendable {
    public var id: String { package }
    public let package: String
    public let api: String
    public let variant: String
    public let abi: String
    public let version: String?
    public let displayName: String
    public let location: URL?
    public let state: SDKImagePackageState
    public let licenseIDs: [String]

    public init(
        package: String,
        api: String,
        variant: String,
        abi: String,
        version: String? = nil,
        displayName: String = "",
        location: URL? = nil,
        state: SDKImagePackageState,
        licenseIDs: [String] = []
    ) {
        self.package = package
        self.api = api
        self.variant = variant
        self.abi = abi
        self.version = version
        self.displayName = displayName
        self.location = location
        self.state = state
        self.licenseIDs = licenseIDs
    }

    public init(
        identity: SDKImagePackageIdentity,
        version: String? = nil,
        displayName: String = "",
        location: URL? = nil,
        state: SDKImagePackageState,
        licenseIDs: [String] = []
    ) {
        self.init(
            package: identity.package,
            api: identity.api,
            variant: identity.variant,
            abi: identity.abi,
            version: version,
            displayName: displayName,
            location: location,
            state: state,
            licenseIDs: licenseIDs
        )
    }

    public var apiLevel: Int? {
        SDKImagePackageIdentity.parse(package)?.apiLevel
    }

    public var isInstalled: Bool {
        state == .installed
    }

    public var identity: SDKImagePackageIdentity? {
        SDKImagePackageIdentity.parse(package)
    }
}

public struct SDKImageCatalog: Codable, Equatable, Sendable {
    public let packages: [SDKImagePackage]

    public init(packages: [SDKImagePackage]) {
        self.packages = packages.sorted { $0.package < $1.package }
    }

    public var installed: [SDKImagePackage] {
        packages.filter(\.isInstalled)
    }

    public var available: [SDKImagePackage] {
        packages.filter { !$0.isInstalled }
    }
}

/// sdkmanager's table output has no stable machine-readable flag, so this
/// parser is deliberately conservative: only rows with a strict ARM image
/// package path are returned.
public enum SDKManagerListParser {
    public static func parse(_ text: String) -> SDKImageCatalog {
        let clean = stripANSI(text)
        var section: SDKImagePackageState?
        var values: [String: SDKImagePackage] = [:]

        for rawLine in clean.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = line.lowercased()
            if lower.contains("installed packages:") {
                section = .installed
                continue
            }
            if lower.contains("available packages:") {
                section = .available
                continue
            }
            if lower.contains("available updates:") {
                section = .available
                continue
            }
            guard let section, line.contains("|") else { continue }

            let columns = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard columns.count >= 2,
                  let identity = SDKImagePackageIdentity.parse(columns[0]),
                  !isTableHeader(columns[0])
            else {
                continue
            }

            let version = columns.count > 1 && !columns[1].isEmpty && columns[1] != "--"
                ? columns[1]
                : nil
            let displayName = columns.count > 2 ? columns[2] : ""
            let rawLocation = columns.count > 3 ? columns[3] : ""
            let location = rawLocation.isEmpty || rawLocation == "--"
                ? nil
                : URL(fileURLWithPath: rawLocation)
            let package = SDKImagePackage(
                identity: identity,
                version: version,
                displayName: displayName,
                location: location,
                state: section
            )

            if let existing = values[identity.package] {
                if existing.state == .installed { continue }
                if package.state == .installed || package.version != nil {
                    values[identity.package] = package
                }
            } else {
                values[identity.package] = package
            }
        }

        return SDKImageCatalog(packages: Array(values.values))
    }

    private static func isTableHeader(_ value: String) -> Bool {
        value.lowercased() == "path" || value.allSatisfy { $0 == "-" || $0 == " " }
    }

    private static func stripANSI(_ text: String) -> String {
        var result = ""
        var iterator = text.makeIterator()
        while let character = iterator.next() {
            guard character == "\u{001B}" else {
                result.append(character)
                continue
            }
            guard iterator.next() == "[" else { continue }
            while let next = iterator.next() {
                let scalar = next.unicodeScalars.first?.value ?? 0
                if (0x40...0x7E).contains(scalar) { break }
            }
        }
        return result
    }
}

public enum SDKLicenseStatus: Codable, Equatable, Sendable {
    case accepted(required: [String], accepted: [String])
    case notAccepted(required: [String], accepted: [String])
    case unknown(reason: String)

    public var isAccepted: Bool {
        if case .accepted = self { return true }
        return false
    }

    public var requiredLicenseIDs: [String] {
        switch self {
        case .accepted(let required, _), .notAccepted(let required, _):
            return required
        case .unknown:
            return []
        }
    }

    public var acceptedLicenseIDs: [String] {
        switch self {
        case .accepted(_, let accepted), .notAccepted(_, let accepted):
            return accepted
        case .unknown:
            return []
        }
    }
}

public enum SDKInstallerError: LocalizedError, Equatable, Sendable {
    case invalidSDKRoot(URL, reason: String)
    case missingTool(String)
    case invalidImagePackage(String)
    case licenseNotAccepted(package: String, required: [String], accepted: [String], message: String)
    case licenseStatusUnknown(package: String, reason: String)
    case processFailed(package: String?, exitCode: Int32, output: String)
    case processLaunchFailed(String)
    case imageMissingAfterInstall(String)
    case imageMetadataInvalid(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSDKRoot(let root, let reason):
            return "Android SDK root is not usable at \(root.path): \(reason)"
        case .missingTool(let tool):
            return "Android SDK tool is missing or not executable: \(tool)"
        case .invalidImagePackage(let package):
            return "Only ARM64 Android system-image packages are allowed; rejected: \(package)"
        case .licenseNotAccepted(let package, let required, let accepted, let message):
            let missing = required.filter { !accepted.contains($0) }
            let ids = missing.isEmpty ? required : missing
            let suffix = ids.isEmpty ? "" : " Required license IDs: \(ids.joined(separator: ", "))."
            return "The license for \(package) was not accepted.\(suffix) \(message) Read the Android SDK terms and run sdkmanager --licenses yourself before retrying."
        case .licenseStatusUnknown(let package, let reason):
            return "Could not determine the Android SDK license state for \(package): \(reason). Read the terms and run sdkmanager --licenses yourself."
        case .processFailed(let package, let exitCode, let output):
            let name = package.map { " for \($0)" } ?? ""
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "sdkmanager failed\(name) with exit code \(exitCode)." : "sdkmanager failed\(name) with exit code \(exitCode): \(detail)"
        case .processLaunchFailed(let message):
            return "Could not start sdkmanager: \(message)"
        case .imageMissingAfterInstall(let package):
            return "sdkmanager completed, but the installed image metadata was not found for \(package)."
        case .imageMetadataInvalid(let package):
            return "The system-image metadata is invalid for \(package)."
        }
    }
}

public enum SDKInstallProgress: Sendable, Equatable {
    case started(package: String)
    case output(package: String, stream: SDKProcessOutputStream, text: String)
    case completed(package: String)
}

/// Read-only SDK inspection plus explicit, single-package system-image
/// installation. This type never starts an emulator, changes an AVD, accepts
/// a license, updates all SDK packages, or controls an adb server.
public final class SDKInstaller: @unchecked Sendable {
    public let installation: SDKInstallation
    private let runner: any SDKProcessRunner
    private let fileManager: FileManager

    public init(
        sdkRoot: URL,
        processRunner: any SDKProcessRunner = FoundationSDKProcessRunner(),
        fileManager: FileManager = .default
    ) throws {
        self.fileManager = fileManager
        let root = sdkRoot.standardizedFileURL
        guard fileManager.fileExists(atPath: root.path) else {
            throw SDKInstallerError.invalidSDKRoot(root, reason: "directory does not exist")
        }

        let emulator = root.appendingPathComponent("emulator/emulator")
        let adb = root.appendingPathComponent("platform-tools/adb")
        guard fileManager.isExecutableFile(atPath: emulator.path) else {
            throw SDKInstallerError.missingTool(emulator.path)
        }
        guard fileManager.isExecutableFile(atPath: adb.path) else {
            throw SDKInstallerError.missingTool(adb.path)
        }
        guard let sdkmanager = Self.findTool(named: "sdkmanager", root: root, fileManager: fileManager) else {
            throw SDKInstallerError.missingTool("sdkmanager")
        }
        let avdmanager = Self.findTool(named: "avdmanager", root: root, fileManager: fileManager)

        self.installation = SDKInstallation(
            root: root,
            emulator: emulator,
            adb: adb,
            avdmanager: avdmanager,
            sdkmanager: sdkmanager
        )
        self.runner = processRunner
    }

    /// Discover complete SDK roots without invoking sdkmanager and without
    /// treating an environment variable as proof that the SDK is installed.
    public static func discover(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> [SDKInstallation] {
        var candidates: [URL] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let value = environment[key], !value.isEmpty {
                candidates.append(URL(fileURLWithPath: value, isDirectory: true))
            }
        }
        candidates.append(homeDirectory.appendingPathComponent("Library/Android/sdk", isDirectory: true))
        candidates.append(homeDirectory.appendingPathComponent("Android/Sdk", isDirectory: true))

        var seen = Set<String>()
        var result: [SDKInstallation] = []
        for candidate in candidates {
            let root = candidate.standardizedFileURL
            guard seen.insert(root.path).inserted else { continue }
            if let installation = try? SDKInstaller(
                sdkRoot: root,
                processRunner: FoundationSDKProcessRunner(),
                fileManager: fileManager
            ) {
                result.append(installation.installation)
            }
        }
        return result
    }

    public func installedImages() throws -> [SDKImagePackage] {
        let root = installation.root.appendingPathComponent("system-images", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var images: [SDKImagePackage] = []
        for case let url as URL in enumerator where url.lastPathComponent == "package.xml" {
            let directory = url.deletingLastPathComponent()
            guard let metadata = Self.readImageMetadata(
                packageURL: url,
                directory: directory,
                sdkRoot: installation.root,
                fileManager: fileManager
            ) else {
                continue
            }
            images.append(SDKImagePackage(
                identity: metadata.identity,
                version: metadata.version,
                displayName: metadata.displayName,
                location: directory,
                state: .installed,
                licenseIDs: metadata.licenseIDs
            ))
        }
        return images.sorted { $0.package < $1.package }
    }

    public func listImagePackages() async throws -> SDKImageCatalog {
        guard let sdkmanager = installation.sdkmanager else {
            throw SDKInstallerError.missingTool("sdkmanager")
        }
        let request = SDKProcessRequest(
            executableURL: sdkmanager,
            arguments: ["--sdk_root=\(installation.root.path)", "--list"],
            environment: [
                "ANDROID_HOME": installation.root.path,
                "ANDROID_SDK_ROOT": installation.root.path
            ]
        )
        let result: SDKProcessResult
        do {
            result = try await runner.run(request) { _ in }
        } catch {
            throw SDKInstallerError.processLaunchFailed(error.localizedDescription)
        }
        guard result.exitCode == 0 else {
            throw SDKInstallerError.processFailed(package: nil, exitCode: result.exitCode, output: result.combinedOutput)
        }

        var packages = Dictionary(uniqueKeysWithValues: SDKManagerListParser.parse(result.combinedOutput).packages.map { ($0.package, $0) })
        for installed in try installedImages() {
            packages[installed.package] = installed
        }
        return SDKImageCatalog(packages: Array(packages.values))
    }

    public func licenseStatus(for package: String) throws -> SDKLicenseStatus {
        guard let identity = SDKImagePackageIdentity.parse(package) else {
            throw SDKInstallerError.invalidImagePackage(package)
        }
        let installed = try installedImages()
        if let exact = installed.first(where: { $0.package == identity.package }) {
            return status(forRequiredIDs: exact.licenseIDs, package: package)
        }

        // An unavailable image has no package.xml yet. An installed sibling
        // gives sdkmanager's license reference without guessing from the
        // marketing variant name.
        let siblingIDs = installed
            .filter { $0.api == identity.api && $0.variant == identity.variant }
            .flatMap(\.licenseIDs)
        if !siblingIDs.isEmpty {
            return status(forRequiredIDs: siblingIDs, package: package)
        }

        let standardIDs = ["android-sdk-arm-dbt-license", "android-sdk-license"]
        let present = standardIDs.filter { licenseFileExists($0) }
        if !present.isEmpty {
            return .accepted(required: present, accepted: present)
        }
        return .notAccepted(required: standardIDs, accepted: [])
    }

    public func licenseStatus(for package: SDKImagePackage) throws -> SDKLicenseStatus {
        try licenseStatus(for: package.package)
    }

    public func install(
        package: String,
        progress: @escaping @Sendable (SDKInstallProgress) -> Void = { _ in }
    ) async throws -> SDKImagePackage {
        guard let identity = SDKImagePackageIdentity.parse(package) else {
            throw SDKInstallerError.invalidImagePackage(package)
        }
        if let existing = try installedImages().first(where: { $0.package == identity.package }) {
            progress(.started(package: package))
            progress(.completed(package: package))
            return existing
        }

        let license = try licenseStatus(for: package)
        switch license {
        case .accepted:
            break
        case .notAccepted(let required, let accepted):
            throw SDKInstallerError.licenseNotAccepted(
                package: package,
                required: required,
                accepted: accepted,
                message: "The local SDK license files do not show acceptance."
            )
        case .unknown(let reason):
            throw SDKInstallerError.licenseStatusUnknown(package: package, reason: reason)
        }

        guard let sdkmanager = installation.sdkmanager else {
            throw SDKInstallerError.missingTool("sdkmanager")
        }
        let request = SDKProcessRequest(
            executableURL: sdkmanager,
            arguments: ["--sdk_root=\(installation.root.path)", identity.package],
            environment: [
                "ANDROID_HOME": installation.root.path,
                "ANDROID_SDK_ROOT": installation.root.path
            ]
        )
        progress(.started(package: package))

        let result: SDKProcessResult
        do {
            result = try await runner.run(request) { chunk in
                progress(.output(package: package, stream: chunk.stream, text: chunk.text))
            }
        } catch {
            throw SDKInstallerError.processLaunchFailed(error.localizedDescription)
        }

        if containsLicenseFailure(result.combinedOutput) {
            throw SDKInstallerError.licenseNotAccepted(
                package: package,
                required: license.requiredLicenseIDs,
                accepted: license.acceptedLicenseIDs,
                message: "sdkmanager reported that the license was not accepted."
            )
        }
        guard result.exitCode == 0 else {
            throw SDKInstallerError.processFailed(
                package: package,
                exitCode: result.exitCode,
                output: result.combinedOutput
            )
        }

        guard let image = try installedImages().first(where: { $0.package == identity.package }) else {
            throw SDKInstallerError.imageMissingAfterInstall(identity.package)
        }
        progress(.completed(package: package))
        return image
    }

    private func status(forRequiredIDs ids: [String], package: String) -> SDKLicenseStatus {
        let required = Array(Set(ids)).sorted()
        guard !required.isEmpty else {
            return .unknown(reason: "package.xml contains no uses-license reference for \(package)")
        }
        let accepted = required.filter { licenseFileExists($0) }
        return accepted.count == required.count
            ? .accepted(required: required, accepted: accepted)
            : .notAccepted(required: required, accepted: accepted)
    }

    private func licenseFileExists(_ identifier: String) -> Bool {
        let file = installation.root.appendingPathComponent("licenses/\(identifier)")
        guard let attributes = try? fileManager.attributesOfItem(atPath: file.path),
              let size = attributes[.size] as? NSNumber
        else {
            return false
        }
        return size.intValue > 0
    }

    private static func findTool(named name: String, root: URL, fileManager: FileManager) -> URL? {
        let direct = root.appendingPathComponent("cmdline-tools/latest/bin/\(name)")
        if fileManager.isExecutableFile(atPath: direct.path) { return direct }
        let directory = root.appendingPathComponent("cmdline-tools", isDirectory: true)
        guard let children = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for child in children.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            let candidate = child.appendingPathComponent("bin/\(name)")
            if fileManager.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private struct ImageMetadata {
        let identity: SDKImagePackageIdentity
        let version: String?
        let displayName: String
        let licenseIDs: [String]
    }

    private static func readImageMetadata(
        packageURL: URL,
        directory: URL,
        sdkRoot: URL,
        fileManager: FileManager
    ) -> ImageMetadata? {
        let standardizedRoot = sdkRoot.standardizedFileURL.path
        let standardizedDirectory = directory.standardizedFileURL.path
        guard standardizedDirectory == standardizedRoot || standardizedDirectory.hasPrefix(standardizedRoot + "/"),
              let xml = try? String(contentsOf: packageURL, encoding: .utf8),
              let path = captureAttribute("localPackage", "path", in: xml),
              let identity = SDKImagePackageIdentity.parse(path)
        else {
            return nil
        }

        let expectedDirectory = sdkRoot
            .appendingPathComponent("system-images", isDirectory: true)
            .appendingPathComponent(identity.api, isDirectory: true)
            .appendingPathComponent(identity.variant, isDirectory: true)
            .appendingPathComponent(identity.abi, isDirectory: true)
            .standardizedFileURL.path
        guard standardizedDirectory == expectedDirectory else { return nil }

        let version = captureTag("major", in: xml) ?? captureTag("revision", in: xml)
        let displayName = decodeXML(captureTag("display-name", in: xml) ?? "")
        let licenses = captureAttributes("uses-license", "ref", in: xml)
        return ImageMetadata(
            identity: identity,
            version: version,
            displayName: displayName,
            licenseIDs: Array(Set(licenses)).sorted()
        )
    }

    private static func captureTag(_ tag: String, in xml: String) -> String? {
        let pattern = "<\(tag)(?:\\s[^>]*)?>(.*?)</\(tag)>"
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = expression.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let range = Range(match.range(at: 1), in: xml)
        else { return nil }
        return String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func captureAttribute(_ element: String, _ attribute: String, in xml: String) -> String? {
        captureAttributes(element, attribute, in: xml).first
    }

    private static func captureAttributes(_ element: String, _ attribute: String, in xml: String) -> [String] {
        let pattern = "<\(element)\\b[^>]*\\b\(attribute)\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>"
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(xml.startIndex..., in: xml)
        return expression.matches(in: xml, range: range).compactMap { match in
            guard let valueRange = Range(match.range(at: 1), in: xml) else { return nil }
            return decodeXML(String(xml[valueRange]))
        }
    }

    private static func decodeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    private func containsLicenseFailure(_ output: String) -> Bool {
        let lower = output.lowercased()
        let phrases = [
            "license not accepted",
            "licenses not accepted",
            "accept the license",
            "accept licenses",
            "failed to install"
        ]
        return phrases.contains(where: lower.contains)
    }
}

public enum RuntimeSupportLevel: String, Codable, CaseIterable, Sendable {
    case integrated
    case configOnly
    case readOnlyObservation
    case unavailable
}

/// Declares what the current runtime path actually guarantees. These are
/// capability states, not claims that a guest identity or Google verdict can
/// be authored by the host.
public struct RuntimeSupport: Codable, Equatable, Sendable {
    public let androidSDK: RuntimeSupportLevel
    public let customGuest: RuntimeSupportLevel
    public let identity: RuntimeSupportLevel
    public let googleLicense: RuntimeSupportLevel
    public let playIntegrity: RuntimeSupportLevel

    public init(
        androidSDK: RuntimeSupportLevel,
        customGuest: RuntimeSupportLevel,
        identity: RuntimeSupportLevel,
        googleLicense: RuntimeSupportLevel,
        playIntegrity: RuntimeSupportLevel
    ) {
        self.androidSDK = androidSDK
        self.customGuest = customGuest
        self.identity = identity
        self.googleLicense = googleLicense
        self.playIntegrity = playIntegrity
    }

    public static let sdkBackedPrototype = RuntimeSupport(
        androidSDK: .integrated,
        customGuest: .unavailable,
        identity: .configOnly,
        googleLicense: .readOnlyObservation,
        playIntegrity: .readOnlyObservation
    )
}
