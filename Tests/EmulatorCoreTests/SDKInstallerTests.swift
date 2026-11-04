import Foundation
import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

final class SDKInstallerTests: XCTestCase {
    func testImagePackageAllowlistAcceptsOnlyARM64SystemImages() {
        let valid = SDKImagePackageIdentity.parse("system-images;android-36.1;google_apis_playstore_ps16k;arm64-v8a")
        XCTAssertEqual(valid?.api, "android-36.1")
        XCTAssertEqual(valid?.abi, "arm64-v8a")

        let rejected = [
            "system-images;android-36;google_apis;x86_64",
            "system-images;android-36;google_apis;arm64",
            "system-images;android-36;../google_apis;arm64-v8a",
            "system-images;android-36;google_apis;arm64-v8a;extra",
            "platforms;android-36;default",
            "--list",
            "system-images;android-foo;google_apis;arm64-v8a"
        ]
        for package in rejected {
            XCTAssertNil(SDKImagePackageIdentity.parse(package), package)
        }
    }

    func testSDKManagerListParserMergesInstalledBeforeAvailableAndStripsANSI() {
        let output = """
        \u{001B}[32mInstalled packages:\u{001B}[0m
          Path | Version | Description | Location
          ------- | ------- | ------- | -------
          system-images;android-36;google_apis;arm64-v8a | 7 | Installed Google APIs | /sdk/system-images/android-36/google_apis/arm64-v8a
        Available Packages:
          Path | Version | Description | Location
          system-images;android-36;google_apis;arm64-v8a | 7 | Duplicate available row
          system-images;android-37;google_apis_playstore;arm64-v8a | 4 | Google Play
        Available Updates:
          system-images;android-36;google_apis;arm64-v8a | 8 | Update row
        """

        let catalog = SDKManagerListParser.parse(output)
        XCTAssertEqual(catalog.packages.map(\.package), [
            "system-images;android-36;google_apis;arm64-v8a",
            "system-images;android-37;google_apis_playstore;arm64-v8a"
        ])
        XCTAssertEqual(catalog.installed.count, 1)
        XCTAssertEqual(catalog.installed.first?.version, "7")
        XCTAssertEqual(catalog.available.first?.package, "system-images;android-37;google_apis_playstore;arm64-v8a")
    }

    func testSDKRootValidationAndDiscoveryDoNotRunTools() throws {
        let root = try makeSDKRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let installer = try SDKInstaller(sdkRoot: root, processRunner: RecordingSDKRunner())
        XCTAssertEqual(installer.installation.root, root.standardizedFileURL)
        XCTAssertNotNil(installer.installation.sdkmanager)

        let discovered = SDKInstaller.discover(
            environment: ["ANDROID_SDK_ROOT": root.path],
            homeDirectory: root.appendingPathComponent("not-home"),
            fileManager: .default
        )
        XCTAssertEqual(discovered.map(\.root), [root.standardizedFileURL])
    }

    func testInstallUsesOnlySelectedPackageAndStreamsProgress() async throws {
        let root = try makeSDKRoot(licenseIDs: ["android-sdk-license"])
        defer { try? FileManager.default.removeItem(at: root) }

        let package = "system-images;android-36.1;google_apis;arm64-v8a"
        let runner = RecordingSDKRunner(
            result: SDKProcessResult(exitCode: 0, stdout: "Downloading image\n", stderr: "Progress 100%\n")
        )
        runner.afterRun = {
            try? self.writePackageXML(
                root: root,
                package: package,
                licenseIDs: ["android-sdk-license"]
            )
        }
        let installer = try SDKInstaller(sdkRoot: root, processRunner: runner)
        let events = EventCollector()

        let image = try await installer.install(package: package) {
            events.append($0)
        }

        XCTAssertEqual(image.package, package)
        let request = try XCTUnwrap(runner.requests.first)
        XCTAssertEqual(request.arguments, ["--sdk_root=\(root.path)", package])
        XCTAssertFalse(request.arguments.contains("--licenses"))
        XCTAssertFalse(request.arguments.contains("--update"))
        XCTAssertEqual(request.environment["ANDROID_SDK_ROOT"], root.path)
        XCTAssertEqual(events.values.first, .started(package: package))
        XCTAssertTrue(events.values.contains { event in
            if case .output(package: package, _, _) = event { return true }
            return false
        })
        XCTAssertEqual(events.values.last, .completed(package: package))
    }

    func testInstallBlocksWhenLicenseIsNotAcceptedWithoutLaunchingProcess() async throws {
        let root = try makeSDKRoot(licenseIDs: [])
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = RecordingSDKRunner()
        let installer = try SDKInstaller(sdkRoot: root, processRunner: runner)

        do {
            _ = try await installer.install(package: "system-images;android-36;google_apis;arm64-v8a")
            XCTFail("Expected the missing local license to block installation")
        } catch let error as SDKInstallerError {
            guard case .licenseNotAccepted = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertTrue(runner.requests.isEmpty)
    }

    func testInstallTurnsSDKManagerLicenseOutputIntoActionableError() async throws {
        let root = try makeSDKRoot(licenseIDs: ["android-sdk-license"])
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = RecordingSDKRunner(result: SDKProcessResult(
            exitCode: 1,
            stderr: "Warning: License not accepted. Please accept licenses."
        ))
        let installer = try SDKInstaller(sdkRoot: root, processRunner: runner)

        do {
            _ = try await installer.install(package: "system-images;android-36;google_apis;arm64-v8a")
            XCTFail("Expected sdkmanager's license failure")
        } catch let error as SDKInstallerError {
            guard case .licenseNotAccepted(_, _, _, let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.lowercased().contains("sdkmanager"))
        }
    }

    func testRuntimeSupportStatesDoNotClaimGoogleOrCustomGuestControl() {
        let support = RuntimeSupport.sdkBackedPrototype
        XCTAssertEqual(support.androidSDK, .integrated)
        XCTAssertEqual(support.customGuest, .unavailable)
        XCTAssertEqual(support.identity, .configOnly)
        XCTAssertEqual(support.googleLicense, .readOnlyObservation)
        XCTAssertEqual(support.playIntegrity, .readOnlyObservation)
    }

    private func makeSDKRoot(licenseIDs: [String] = ["android-sdk-license"]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-sdk-installer-\(UUID().uuidString)", isDirectory: true)
        let directories = [
            "emulator",
            "platform-tools",
            "cmdline-tools/latest/bin",
            "licenses"
        ]
        for directory in directories {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(directory, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        for path in ["emulator/emulator", "platform-tools/adb", "cmdline-tools/latest/bin/sdkmanager"] {
            let url = root.appendingPathComponent(path)
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\n".utf8)))
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: url.path)
        }
        for licenseID in licenseIDs {
            XCTAssertTrue(FileManager.default.createFile(
                atPath: root.appendingPathComponent("licenses/\(licenseID)").path,
                contents: Data("accepted".utf8)
            ))
        }
        return root
    }

    private func writePackageXML(root: URL, package: String, licenseIDs: [String]) throws {
        guard let identity = SDKImagePackageIdentity.parse(package) else {
            XCTFail("Invalid test package")
            return
        }
        let directory = root
            .appendingPathComponent("system-images/\(identity.api)/\(identity.variant)/\(identity.abi)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let refs = licenseIDs.map { "<uses-license ref=\"\($0)\"/>" }.joined()
        let xml = """
        <repository>
          <localPackage path="\(package)">
            <revision><major>1</major></revision>
            <display-name>Test image</display-name>
            \(refs)
          </localPackage>
        </repository>
        """
        try xml.write(to: directory.appendingPathComponent("package.xml"), atomically: true, encoding: .utf8)
    }
}

private final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [SDKInstallProgress] = []

    func append(_ event: SDKInstallProgress) {
        lock.lock()
        values.append(event)
        lock.unlock()
    }
}

private final class RecordingSDKRunner: SDKProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [SDKProcessRequest] = []
    var result: SDKProcessResult
    var output: [SDKProcessOutputChunk]
    var afterRun: (() -> Void)?

    init(
        result: SDKProcessResult = SDKProcessResult(exitCode: 0),
        output: [SDKProcessOutputChunk] = [
            SDKProcessOutputChunk(stream: .stdout, text: "done\n")
        ]
    ) {
        self.result = result
        self.output = output
    }

    func run(
        _ request: SDKProcessRequest,
        onOutput: @escaping @Sendable (SDKProcessOutputChunk) -> Void
    ) async throws -> SDKProcessResult {
        let (chunks, hook, response) = lock.withLock {
            requests.append(request)
            return (output, afterRun, result)
        }
        for chunk in chunks {
            onOutput(chunk)
        }
        hook?()
        return response
    }
}
