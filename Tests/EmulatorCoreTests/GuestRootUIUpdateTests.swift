import CryptoKit
import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

private enum RootUIInstallOutcome: Sendable {
    case success
    case explicitFailure
}

/// A small ADB transport fixture for the updater's package/digest contract.
/// It models only the commands the updater is allowed to issue; no generic
/// fake shell or root protocol is involved.
private actor RootUIFixtureRunner: ADBProcessRunner {
    private static let packagePath = "package:/system/priv-app/MeoMeoRoot/MeoMeoRoot.apk\n"
    private static let bootID = "boot-root-ui-fixture"

    private var digest: String?
    private var packageInstalled: Bool
    private let installOutcome: RootUIInstallOutcome
    private let blockInstall: Bool
    private var installStarted = false
    private var installWaiter: CheckedContinuation<Void, Never>?
    private var installRelease: CheckedContinuation<Void, Never>?
    private var installCount = 0
    private var lastInstallArguments: [String] = []
    private var settingsPutCount = 0
    private var commands: [String] = []

    init(
        digest: String? = nil,
        packageInstalled: Bool = false,
        installOutcome: RootUIInstallOutcome = .success,
        blockInstall: Bool = false
    ) {
        self.digest = digest
        self.packageInstalled = packageInstalled
        self.installOutcome = installOutcome
        self.blockInstall = blockInstall
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        if arguments.contains("install") {
            installCount += 1
            lastInstallArguments = arguments
            if blockInstall {
                installStarted = true
                installWaiter?.resume()
                installWaiter = nil
                await withCheckedContinuation { continuation in
                    installRelease = continuation
                }
            }
            switch installOutcome {
            case .success:
                packageInstalled = true
                return ADBProcessResult(exitCode: 0, stdout: Data("Success\n".utf8))
            case .explicitFailure:
                return ADBProcessResult(
                    exitCode: 1,
                    stderr: Data("INSTALL_FAILED_UPDATE_INCOMPATIBLE\n".utf8)
                )
            }
        }

        let command = arguments.last ?? ""
        commands.append(command)

        if command.contains("'cat' '/proc/sys/kernel/random/boot_id'") {
            return ADBProcessResult(exitCode: 0, stdout: Data(Self.bootID.utf8))
        }
        if command.contains("'settings' 'get' 'secure' '\(GuestRootUIUpdate.digestSetting)'") {
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data(((digest ?? "null") + "\n").utf8)
            )
        }
        if command.contains("'settings' 'put' 'secure' '\(GuestRootUIUpdate.digestSetting)'") {
            let quoted = command.split(separator: "'").map(String.init)
            if let keyIndex = quoted.firstIndex(of: GuestRootUIUpdate.digestSetting),
               keyIndex + 2 < quoted.count {
                digest = quoted[keyIndex + 2]
            }
            settingsPutCount += 1
            return ADBProcessResult(exitCode: 0, stdout: Data("OK\n".utf8))
        }
        if command.contains("'pm' 'path' '\(GuestRootUIUpdate.packageName)'") {
            let output = packageInstalled ? Self.packagePath : "package not found\n"
            return ADBProcessResult(exitCode: 0, stdout: Data(output.utf8))
        }

        return ADBProcessResult(exitCode: 0)
    }

    func waitForInstallStart() async {
        if installStarted { return }
        await withCheckedContinuation { continuation in
            installWaiter = continuation
        }
    }

    func releaseInstall() {
        installRelease?.resume()
        installRelease = nil
    }

    func recordedDigest() -> String? { digest }
    func installedPackage() -> Bool { packageInstalled }
    func installCallCount() -> Int { installCount }
    func lastInstallCommand() -> [String] { lastInstallArguments }
    func settingsPutCallCount() -> Int { settingsPutCount }
    func recordedCommands() -> [String] { commands }
}

final class GuestRootUIUpdateTests: XCTestCase {
    private let instanceID = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!

    private func apk() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-root-ui-\(UUID().uuidString).apk")
        try Data("root-ui-fixture\n".utf8).write(to: url, options: .atomic)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func client(
        runner: RootUIFixtureRunner,
        instanceID: UUID = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!,
        sessionEpoch: UUID = UUID(uuidString: "B8D42B6D-2E96-4B4F-9A3C-8BFA8E64C76A")!,
        bootID: String = "boot-root-ui-fixture"
    ) async -> ADBClient {
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-root-ui",
            runner: runner,
            serverPort: 5049
        )
        await client.setSessionFence(
            MemorySessionFence(
                instanceID: instanceID,
                sessionEpoch: sessionEpoch,
                bootID: bootID,
                configRevision: 1
            )
        )
        return client
    }

    private func expectedDigest(for url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testInstanceMismatchRefusesBeforeAnyADBMutation() async throws {
        let runner = RootUIFixtureRunner()
        let storedInstance = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!
        let requestedInstance = UUID(uuidString: "1B0DCE21-9D00-4E3F-93F3-A8E9C1585C7A")!
        let client = await client(runner: runner, instanceID: storedInstance)

        do {
            _ = try await GuestRootUIUpdate().updateIfNeeded(
                from: try apk(),
                to: client,
                instanceID: requestedInstance
            )
            XCTFail("An updater must reject a fence owned by another emulator instance.")
        } catch let error as GuestRootUIUpdateError {
            XCTAssertEqual(error, .sessionFenceMismatch(expected: requestedInstance, actual: storedInstance))
        }
        let installCount = await runner.installCallCount()
        let commands = await runner.recordedCommands()
        XCTAssertEqual(installCount, 0)
        XCTAssertTrue(commands.isEmpty)
    }

    func testSessionRestartDuringInstallPreventsDigestCommit() async throws {
        let runner = RootUIFixtureRunner(blockInstall: true)
        let client = await client(runner: runner)
        let file = try apk()
        let update = GuestRootUIUpdate()
        let task = Task {
            try await update.updateIfNeeded(from: file, to: client, instanceID: instanceID)
        }

        await runner.waitForInstallStart()
        await client.setSessionFence(
            MemorySessionFence(
                instanceID: instanceID,
                sessionEpoch: UUID(uuidString: "9A3D6C53-2D6B-4E07-8D99-1E7D0E9E9440")!,
                bootID: "boot-root-ui-restarted",
                configRevision: 2
            )
        )
        await runner.releaseInstall()

        do {
            _ = try await task.value
            XCTFail("A session restart during install must invalidate the update.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .sessionChanged)
        }
        let installedPackage = await runner.installedPackage()
        let recordedDigest = await runner.recordedDigest()
        let settingsPutCount = await runner.settingsPutCallCount()
        XCTAssertTrue(installedPackage)
        XCTAssertNil(recordedDigest, "The secure digest must not be committed after a stale install.")
        XCTAssertEqual(settingsPutCount, 0)
    }

    func testInstallFailureDoesNotRecordDigest() async throws {
        let runner = RootUIFixtureRunner(installOutcome: .explicitFailure)
        let client = await client(runner: runner)

        do {
            _ = try await GuestRootUIUpdate().updateIfNeeded(
                from: try apk(),
                to: client,
                instanceID: instanceID
            )
            XCTFail("An incompatible platform-signed replacement must fail.")
        } catch let error as ADBClientError {
            guard case .commandFailed(_, 1, let stderr) = error else {
                XCTFail("Unexpected ADB error: \(error)")
                return
            }
            XCTAssertTrue(stderr.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE"))
        }
        let recordedDigest = await runner.recordedDigest()
        let settingsPutCount = await runner.settingsPutCallCount()
        let installCount = await runner.installCallCount()
        XCTAssertNil(recordedDigest)
        XCTAssertEqual(settingsPutCount, 0)
        XCTAssertEqual(installCount, 1)
    }

    func testMatchingDigestAndPackageIsIdempotent() async throws {
        let file = try apk()
        let digest = try expectedDigest(for: file)
        let runner = RootUIFixtureRunner(digest: digest, packageInstalled: true)
        let client = await client(runner: runner)

        let result = try await GuestRootUIUpdate().updateIfNeeded(
            from: file,
            to: client,
            instanceID: instanceID
        )

        XCTAssertFalse(result.installedAPK)
        XCTAssertEqual(result.previousRecordedDigest, digest)
        XCTAssertEqual(result.apkSHA256, digest)
        XCTAssertEqual(result.installedPackagePaths, ["/system/priv-app/MeoMeoRoot/MeoMeoRoot.apk"])
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(settingsPutCount, 0)
    }

    func testSuccessfulReplacementRecordsDigestOnlyAfterPackageVerification() async throws {
        let file = try apk()
        let digest = try expectedDigest(for: file)
        let runner = RootUIFixtureRunner()
        let client = await client(runner: runner)

        let result = try await GuestRootUIUpdate().updateIfNeeded(
            from: file,
            to: client,
            instanceID: instanceID
        )

        XCTAssertTrue(result.installedAPK)
        XCTAssertEqual(result.previousRecordedDigest, nil)
        let recordedDigest = await runner.recordedDigest()
        let installCount = await runner.installCallCount()
        let installCommand = await runner.lastInstallCommand()
        let settingsPutCount = await runner.settingsPutCallCount()
        XCTAssertEqual(recordedDigest, digest)
        XCTAssertEqual(installCount, 1)
        XCTAssertTrue(installCommand.contains("-r"), "Replacement must use PackageManager's signer/lineage check.")
        XCTAssertFalse(installCommand.contains("-g"), "Root UI updater must not grant install-time permissions.")
        XCTAssertEqual(settingsPutCount, 1)
        XCTAssertFalse(result.installedPackagePaths.isEmpty)
    }
}
