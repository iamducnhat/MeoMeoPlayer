import CryptoKit
import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

/// This is an explicitly opt-in integration test for a disposable GPU
/// validation guest. It is intentionally inert in normal CI and refuses the
/// global ADB server, canonical image, and unspecified user AVDs.
final class GuestUXIntegrationTests: XCTestCase {
    private struct Configuration {
        let adb: URL
        let serial: String
        let serverPort: Int
        let instanceID: UUID
        let policyURL: URL
        let homeAPK: URL?
        let apksigner: URL?
        let expectedHomeCertSHA256: String?
        let expectedGuestHomeCertSHA256: String?
        let reportDirectory: URL
        let owner: String
        let processMarker: String
        let avdPrefix: String
        let settleSeconds: Double
        let restore: Bool
        let captureHomeEvidence: Bool
    }

    private struct Report: Codable {
        var schema = "meomeoplayer.guest-ux-integration-report.v1"
        let startedAt: String
        var finishedAt: String?
        let instanceID: UUID
        let serial: String
        let serverPort: Int
        let owner: String
        var status = "started"
        var bootID: String?
        var rootUID: Int?
        var qemuHardwareKeys: String?
        var windowPolicy: String?
        var navigationBarHidden: Bool?
        var corePackagesBefore: [String] = []
        var corePackagesAfter: [String] = []
        var missingCoreRolesBefore: [String] = []
        var missingCoreRolesAfter: [String] = []
        var homeBaselinePackagePresent: Bool?
        var homeBaselineCertificateMatched: Bool?
        var homeAPKDigest: String?
        var homeInstalled: Bool?
        var homeInitialized: Bool?
        var homeLaunched: Bool?
        var screenshotPath: String?
        var screenshotSHA256: String?
        var lightweightChangedPackages: [String] = []
        var lightweightReceiptStatus: String?
        var beforeMetrics: GuestLightweightMetricsArtifact?
        var afterMetrics: GuestLightweightMetricsArtifact?
        var restored: Bool = false
        var error: String?
    }

    func testDisposableGPUGuestUX() async throws {
        guard ProcessInfo.processInfo.environment["MEOMEOPLAYER_RUN_GUEST_UX"] == "1" else {
            throw XCTSkip("Set MEOMEOPLAYER_RUN_GUEST_UX=1 to run against an explicitly owned disposable GPU guest.")
        }
        let configuration = try configurationFromEnvironment()
        try verifyGPUValidationOwner(configuration)

        let started = Self.timestamp()
        var report = Report(
            startedAt: started,
            instanceID: configuration.instanceID,
            serial: configuration.serial,
            serverPort: configuration.serverPort,
            owner: configuration.owner
        )
        try Self.write(report, to: configuration.reportDirectory)

        let client = ADBClient(
            adb: configuration.adb,
            serial: configuration.serial,
            runner: ProcessRunnerADBAdapter(timeout: 45),
            serverPort: configuration.serverPort
        )
        do {
            try await client.waitUntilBooted(timeout: 90)
            let bootID = try await client.bootID()
            report.bootID = bootID
            let sessionFence = MemorySessionFence(
                instanceID: configuration.instanceID,
                sessionEpoch: UUID(),
                bootID: bootID,
                configRevision: 1
            )
            await client.setSessionFence(sessionFence)

            let root = try await client.rootStatus()
            report.rootUID = root.uid
            guard root.uid == 0 else {
                throw XCTSkip("The explicitly selected GPU validation guest did not expose UID 0 through ADB.")
            }

            let keys = try await client.getProperty("qemu.hw.mainkeys") ?? ""
            report.qemuHardwareKeys = keys
            guard keys == "1" else {
                throw XCTSkip("The selected guest has qemu.hw.mainkeys=\(keys), so host physical navigation controls are not verified.")
            }
            // Android 16 exposes the effective DisplayPolicy and InsetsState
            // under `dumpsys window displays`; a standalone `window policy`
            // query is empty on this image. Keep the full output in the report
            // so the no-navigation-bar decision remains inspectable.
            let windowPolicy = try await client.shell(["dumpsys", "window", "displays"], maxOutputBytes: 512 * 1024)
            report.windowPolicy = windowPolicy
            guard let navigationBarEvidence = Self.navigationBarEvidence(in: windowPolicy) else {
                throw XCTSkip("The selected guest did not expose explicit no-navigation-bar evidence in dumpsys window policy.")
            }
            guard navigationBarEvidence.hidden else {
                throw XCTSkip("The selected guest still reports a visible navigation bar: \(navigationBarEvidence.line)")
            }
            report.navigationBarHidden = true

            let policy = try GuestLightweightProfile.load(
                policyURL: configuration.policyURL,
                receiptDirectory: configuration.reportDirectory
            )
            let beforePackages = Set(try await client.listPackages())
            let beforeCore = Self.corePackageSelection(from: beforePackages)
            report.corePackagesBefore = beforeCore.selected.sorted()
            report.missingCoreRolesBefore = beforeCore.missingRoles
            guard beforeCore.missingRoles.isEmpty else {
                throw XCTSkip("The selected guest is missing required core roles: \(beforeCore.missingRoles.joined(separator: ", ")).")
            }

            let baselinePackageInfo = try? await client.shell(
                ["dumpsys", "package", GuestHomeUpdate.packageName],
                maxOutputBytes: 256 * 1024
            )
            report.homeBaselinePackagePresent = baselinePackageInfo?.contains("Package [") == true
            if configuration.expectedGuestHomeCertSHA256 != nil {
                report.homeBaselineCertificateMatched = try await Self.verifyInstalledHomeCertificate(
                    client: client,
                    configuration: configuration,
                    reportDirectory: configuration.reportDirectory
                )
            }

            report.beforeMetrics = try await policy.collectMetrics(
                from: client,
                instanceID: configuration.instanceID,
                phase: .before,
                settleSeconds: configuration.settleSeconds
            )
            if let homeAPK = configuration.homeAPK {
                try verifyHomeCertificate(homeAPK, configuration: configuration)
                let home = try await GuestHomeUpdate().updateIfNeeded(
                    from: homeAPK,
                    to: client,
                    instanceID: configuration.instanceID
                )
                report.homeAPKDigest = home.apkSHA256
                report.homeInstalled = home.installedAPK
                report.homeInitialized = home.initializedHome
            }

            let applied = try await policy.apply(to: client, instanceID: configuration.instanceID)
            report.lightweightChangedPackages = applied.changedPackages
            report.lightweightReceiptStatus = applied.receipt.status.rawValue

            let afterPackages = Set(try await client.listPackages())
            let afterCore = Self.corePackageSelection(from: afterPackages)
            report.corePackagesAfter = afterCore.selected.sorted()
            report.missingCoreRolesAfter = afterCore.missingRoles
            guard afterCore.missingRoles.isEmpty,
                  Set(report.corePackagesAfter) == Set(report.corePackagesBefore) else {
                throw GuestLightweightProfileError.packageStateUnavailable(
                    package: "core_keep",
                    detail: "a required core package disappeared after provisioning"
                )
            }
            report.afterMetrics = try await policy.collectMetrics(
                from: client,
                instanceID: configuration.instanceID,
                phase: .after,
                settleSeconds: configuration.settleSeconds
            )

            if configuration.captureHomeEvidence {
                let evidence = try await Self.captureHomeEvidence(
                    client: client,
                    reportDirectory: configuration.reportDirectory,
                    instanceID: configuration.instanceID
                )
                report.homeLaunched = true
                report.screenshotPath = evidence.path
                report.screenshotSHA256 = evidence.sha256
            }

            if configuration.restore {
                _ = try await policy.restore(from: client, instanceID: configuration.instanceID)
                report.restored = true
            }
            report.status = "passed"
            report.finishedAt = Self.timestamp()
            try Self.write(report, to: configuration.reportDirectory)
        } catch {
            report.status = "failed"
            report.error = error.localizedDescription
            report.finishedAt = Self.timestamp()
            try? Self.write(report, to: configuration.reportDirectory)
            throw error
        }
    }

    private func configurationFromEnvironment() throws -> Configuration {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MEOMEOPLAYER_CANONICAL_GUEST"] != "1",
              environment["MEOMEOPLAYER_DISPOSABLE_GUEST"] == "1" else {
            throw XCTSkip("The integration test requires MEOMEOPLAYER_DISPOSABLE_GUEST=1 and refuses canonical guests.")
        }
        guard environment["MEOMEOPLAYER_GUEST_OWNER"] == "GPUValidation" else {
            throw XCTSkip("Set MEOMEOPLAYER_GUEST_OWNER=GPUValidation to prove ownership of the disposable guest.")
        }
        guard let adbPath = environment["MEOMEOPLAYER_ADB_PATH"], !adbPath.isEmpty,
              let serial = environment["MEOMEOPLAYER_SERIAL"], !serial.isEmpty,
              let portText = environment["MEOMEOPLAYER_ADB_SERVER_PORT"],
              let port = Int(portText), (1...65_535).contains(port), port != 5_037,
              let instanceText = environment["MEOMEOPLAYER_INSTANCE_UUID"],
              let instanceID = UUID(uuidString: instanceText),
              let policyPath = environment["MEOMEOPLAYER_POLICY_PATH"],
              let reportPath = environment["MEOMEOPLAYER_UX_REPORT_DIR"] else {
            throw XCTSkip("The integration test needs explicit adb path, non-global server port, serial, instance UUID, policy path and report directory.")
        }
        let adbURL = URL(fileURLWithPath: adbPath).standardizedFileURL
        guard FileManager.default.isExecutableFile(atPath: adbURL.path) else {
            throw XCTSkip("The explicit adb path is not executable: \(adbURL.path).")
        }
        let policyURL = URL(fileURLWithPath: policyPath).standardizedFileURL
        let reportDirectory = URL(fileURLWithPath: reportPath, isDirectory: true).standardizedFileURL
        guard FileManager.default.fileExists(atPath: policyURL.path) else {
            throw XCTSkip("The selected lightweight policy does not exist at \(policyURL.path).")
        }
        try FileManager.default.createDirectory(
            at: reportDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let settle = Double(environment["MEOMEOPLAYER_UX_SETTLE_SECONDS"] ?? "60") ?? 60
        guard settle >= 0, settle <= 3_600 else {
            throw XCTSkip("MEOMEOPLAYER_UX_SETTLE_SECONDS must be between 0 and 3600.")
        }
        return Configuration(
            adb: URL(fileURLWithPath: adbPath),
            serial: serial,
            serverPort: port,
            instanceID: instanceID,
            policyURL: policyURL,
            homeAPK: environment["MEOMEOPLAYER_HOME_APK"].map { URL(fileURLWithPath: $0).standardizedFileURL },
            apksigner: environment["MEOMEOPLAYER_APKSIGNER_PATH"].map { URL(fileURLWithPath: $0).standardizedFileURL },
            expectedHomeCertSHA256: try Self.normalizedDigest(environment["MEOMEOPLAYER_HOME_CERT_SHA256"]),
            expectedGuestHomeCertSHA256: try Self.normalizedDigest(environment["MEOMEOPLAYER_GUEST_HOME_CERT_SHA256"]),
            reportDirectory: reportDirectory,
            owner: "GPUValidation",
            processMarker: environment["MEOMEOPLAYER_GPU_PROCESS_MARKER"] ?? "GPUValidation",
            avdPrefix: environment["MEOMEOPLAYER_GPU_AVD_PREFIX"] ?? "meomeo_angle_metal_",
            settleSeconds: settle,
            restore: environment["MEOMEOPLAYER_RESTORE_GUEST_UX"] == "1",
            captureHomeEvidence: environment["MEOMEOPLAYER_CAPTURE_HOME_SCREENSHOT"] == "1"
        )
    }

    private func verifyGPUValidationOwner(_ configuration: Configuration) throws {
        let processList = try Self.runProcess(URL(fileURLWithPath: "/bin/ps"), arguments: ["-axo", "pid=,command="])
        guard let emulatorPort = Self.emulatorPort(from: configuration.serial) else {
            throw XCTSkip("The selected serial must be an emulator-<port> identity so ownership can be tied to one engine process.")
        }
        let ownerLine = processList
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .first { line in
                let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard line.contains(configuration.processMarker),
                      tokens.contains(where: { $0.hasSuffix("qemu-system-aarch64-headless") }),
                      Self.hasOptionValue(tokens, option: "-port", value: String(emulatorPort)),
                      Self.hasOptionValue(tokens, option: "-avd", valuePrefix: configuration.avdPrefix) else {
                    return false
                }
                return true
            }
        guard let ownerLine else {
            throw XCTSkip("No single GPUValidation qemu process owns serial \(configuration.serial) at private port \(emulatorPort); refusing guest mutation.")
        }
        _ = ownerLine
    }

    private func verifyHomeCertificate(_ apk: URL, configuration: Configuration) throws {
        guard let apksigner = configuration.apksigner,
              let expected = configuration.expectedHomeCertSHA256,
              FileManager.default.isExecutableFile(atPath: apksigner.path) else {
            throw XCTSkip("A supplied home APK requires an explicit apksigner and expected certificate SHA-256 digest.")
        }
        let output = try Self.runProcess(
            apksigner,
            arguments: ["verify", "--verbose", "--print-certs", apk.path]
        )
        let actual = output
            .split(whereSeparator: \.isNewline)
            .first(where: { $0.localizedCaseInsensitiveContains("certificate SHA-256 digest") })
            .flatMap { line -> String? in
                let value = String(line)
                guard let marker = value.range(of: "certificate SHA-256 digest:", options: .caseInsensitive) else {
                    return nil
                }
                return try? Self.normalizedDigest(String(value[marker.upperBound...]))
            }
        guard actual == expected else {
            throw GuestHomeUpdateError.packageVerificationFailed(
                "bundled APK certificate digest did not match the explicitly supplied expected digest"
            )
        }
    }

    private static func runProcess(_ executable: URL, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // ps output can exceed a pipe buffer on a development Mac. A regular
        // temporary file avoids waitUntilExit/read-after-exit pipe deadlocks.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appendingPathComponent("process.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: logURL)
        defer { try? output.close() }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let deadline = Date().addingTimeInterval(45)
        while process.isRunning {
            guard Date() < deadline else {
                process.terminate()
                throw GuestUXIntegrationError.processFailed(executable.path, "Timed out after 45 seconds")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        process.waitUntilExit()
        let reader = try FileHandle(forReadingFrom: logURL)
        defer { try? reader.close() }
        let data = try reader.read(upToCount: 2 * 1_048_576 + 1) ?? Data()
        guard data.count <= 2 * 1_048_576 else {
            throw GuestUXIntegrationError.processFailed(executable.path, "Diagnostic output exceeded 2 MiB")
        }
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw GuestUXIntegrationError.processFailed(executable.path, text)
        }
        return text
    }

    private static func write(_ report: Report, to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let url = directory.appendingPathComponent("guest-ux-integration.v1.json")
        try encoder.encode(report).write(to: url, options: [.atomic])
    }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func emulatorPort(from serial: String) -> Int? {
        guard serial.hasPrefix("emulator-") else { return nil }
        return Int(serial.dropFirst("emulator-".count))
    }

    private static func hasOptionValue(_ tokens: [String], option: String, value: String) -> Bool {
        guard let index = tokens.firstIndex(of: option), tokens.index(after: index) < tokens.endIndex else {
            return false
        }
        return tokens[tokens.index(after: index)] == value
    }

    private static func hasOptionValue(_ tokens: [String], option: String, valuePrefix: String) -> Bool {
        guard let index = tokens.firstIndex(of: option), tokens.index(after: index) < tokens.endIndex else {
            return false
        }
        return tokens[tokens.index(after: index)].hasPrefix(valuePrefix)
    }

    private static let corePackageRoles: [(String, [String])] = [
        ("play_store", ["com.android.vending"]),
        ("play_services", ["com.google.android.gms"]),
        ("google_services_framework", ["com.google.android.gsf"]),
        ("input_method", ["com.android.inputmethod.latin"]),
        ("documents_ui", ["com.android.documentsui", "com.google.android.documentsui"]),
        ("root_manager", ["dev.meomeoplayer.root"]),
        ("meomeo_home", [GuestHomeUpdate.packageName])
    ]

    private static func corePackageSelection(from available: Set<String>) -> (selected: [String], missingRoles: [String]) {
        var selected: [String] = []
        var missing: [String] = []
        for (role, candidates) in corePackageRoles {
            if let package = candidates.first(where: available.contains) {
                selected.append(package)
            } else {
                missing.append(role)
            }
        }
        return (selected, missing)
    }

    private static func navigationBarEvidence(in output: String) -> (hidden: Bool, line: String)? {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        let visible = lines.first { line in
            let value = line.lowercased().replacingOccurrences(of: " ", with: "")
            guard value.contains("navigationbar") else { return false }
            return value.contains("mhasnavigationbar=true")
                || value.contains("visible=true")
                || value.contains("shown=true")
        }
        if let visible {
            return (hidden: false, line: visible.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let hidden = lines.first(where: { line in
            let value = line.lowercased().replacingOccurrences(of: " ", with: "")
            guard value.contains("navigationbar") else { return false }
            return value.contains("mhasnavigationbar=false")
                || value.contains("visible=false")
                || value.contains("shown=false")
                || value.contains("hidden")
        }) {
            return (hidden: true, line: hidden.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let hasNavigationBarInsetSource = lines.contains { line in
            let value = line.lowercased().replacingOccurrences(of: " ", with: "")
            return value.contains("insetssource") && value.contains("type=navigationbars")
        }
        if !hasNavigationBarInsetSource,
           lines.contains(where: { $0.lowercased().contains("mforceshownavigationbarenabled=false") }) {
            return (
                hidden: true,
                line: "mForceShowNavigationBarEnabled=false and no InsetsSource type=navigationBars"
            )
        }
        return nil
    }

    private static func normalizedDigest(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let digest = value
            .unicodeScalars
            .filter { scalar in
                (scalar.value >= 48 && scalar.value <= 57)
                    || (scalar.value >= 65 && scalar.value <= 70)
                    || (scalar.value >= 97 && scalar.value <= 102)
            }
            .map(String.init)
            .joined()
            .lowercased()
        guard digest.count == 64 else {
            throw XCTSkip("Certificate SHA-256 digests must contain exactly 64 hexadecimal characters.")
        }
        return digest
    }

    private static func verifyInstalledHomeCertificate(
        client: ADBClient,
        configuration: Configuration,
        reportDirectory: URL
    ) async throws -> Bool {
        guard let expected = configuration.expectedGuestHomeCertSHA256 else { return false }
        guard let apksigner = configuration.apksigner,
              FileManager.default.isExecutableFile(atPath: apksigner.path) else {
            throw XCTSkip("A guest certificate comparison requires MEOMEOPLAYER_APKSIGNER_PATH.")
        }
        let pathOutput = try await client.shell(
            ["pm", "path", GuestHomeUpdate.packageName],
            maxOutputBytes: 128 * 1024
        )
        guard let remotePath = pathOutput
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .first(where: { $0.hasPrefix("package:") })
            .map({ String($0.dropFirst("package:".count)) }),
              !remotePath.isEmpty else {
            throw XCTSkip("The selected guest has no installed MeoMeoHome APK to compare.")
        }
        let localURL = reportDirectory.appendingPathComponent("home-baseline-\(configuration.instanceID.uuidString.lowercased()).apk")
        _ = try await client.pull(remotePath: remotePath, to: localURL)
        let output = try runProcess(
            apksigner,
            arguments: ["verify", "--verbose", "--print-certs", localURL.path]
        )
        let actual = output
            .split(whereSeparator: \.isNewline)
            .first(where: { $0.localizedCaseInsensitiveContains("certificate SHA-256 digest") })
            .flatMap { line -> String? in
                let value = String(line)
                guard let marker = value.range(of: "certificate SHA-256 digest:", options: .caseInsensitive) else {
                    return nil
                }
                return try? normalizedDigest(String(value[marker.upperBound...]))
            }
        guard actual == expected else {
            throw XCTSkip("The installed MeoMeoHome certificate did not match the explicitly supplied guest digest before install.")
        }
        return true
    }

    private static func captureHomeEvidence(
        client: ADBClient,
        reportDirectory: URL,
        instanceID: UUID
    ) async throws -> (path: String, sha256: String) {
        // `am start -n` expects the component's relative activity form here;
        // `package/MainActivity` is parsed as a different (nonexistent)
        // component on Android 16, while `package/.MainActivity` resolves to
        // the manifest's `dev.meomeoplayer.home.MainActivity`.
        _ = try await client.launch(package: GuestHomeUpdate.packageName, activity: ".MainActivity")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let png = try await client.screenshot()
        guard png.prefix(8).elementsEqual([137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw GuestUXIntegrationError.invalidScreenshot
        }
        let url = reportDirectory.appendingPathComponent("home-\(instanceID.uuidString.lowercased()).png")
        try png.write(to: url, options: [.atomic])
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        return (url.path, digest)
    }
}

private enum GuestUXIntegrationError: LocalizedError {
    case processFailed(String, String)
    case invalidScreenshot

    var errorDescription: String? {
        switch self {
        case .processFailed(let executable, let stderr):
            return "The ownership check process failed (\(executable)): \(stderr)"
        case .invalidScreenshot:
            return "ADB returned screenshot bytes without a valid PNG signature."
        }
    }
}
