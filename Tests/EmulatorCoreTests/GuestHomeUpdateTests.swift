import CryptoKit
import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

/// A narrowly scoped transport fixture for the HOME updater. It models the
/// fenced ADB calls used by the updater and deliberately does not expose a
/// generic guest command interpreter.
private actor GuestHomeFixtureRunner: ADBProcessRunner {
    private let packagePath: String
    private let replacementDigest: String
    private let replacementVersionCode: UInt64
    private let replacementVersionName: String
    private let blockHash: Bool
    private let failHomeDispatch: Bool

    private var recordedDigest: String?
    private var installedDigest: String
    private var installedVersionCode: UInt64
    private var installedVersionName: String
    private var packageInstalled: Bool
    private var initializedHome: Bool
    private var installCount = 0
    private var hashCount = 0
    private var settingsPutCount = 0
    private var initializedPutCount = 0
    private var homeDispatchCount = 0
    private var hashStarted = false
    private var hashWaiter: CheckedContinuation<Void, Never>?
    private var hashRelease: CheckedContinuation<Void, Never>?
    private var commands: [String] = []

    init(
        packagePath: String = "/system/product/priv-app/MeoMeoHome/MeoMeoHome.apk",
        recordedDigest: String?,
        installedDigest: String,
        replacementDigest: String,
        installedVersionCode: UInt64 = 2026102507,
        installedVersionName: String = "0.9.26",
        replacementVersionCode: UInt64 = 2026102507,
        replacementVersionName: String = "0.9.26",
        packageInstalled: Bool = true,
        blockHash: Bool = false,
        initializedHome: Bool = true,
        failHomeDispatch: Bool = false
    ) {
        self.packagePath = packagePath
        self.recordedDigest = recordedDigest
        self.installedDigest = installedDigest
        self.replacementDigest = replacementDigest
        self.installedVersionCode = installedVersionCode
        self.installedVersionName = installedVersionName
        self.replacementVersionCode = replacementVersionCode
        self.replacementVersionName = replacementVersionName
        self.packageInstalled = packageInstalled
        self.blockHash = blockHash
        self.initializedHome = initializedHome
        self.failHomeDispatch = failHomeDispatch
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        if arguments.contains("install") {
            installCount += 1
            packageInstalled = true
            installedDigest = replacementDigest
            installedVersionCode = replacementVersionCode
            installedVersionName = replacementVersionName
            return ADBProcessResult(exitCode: 0, stdout: Data("Success\n".utf8))
        }

        let command = arguments.last ?? ""
        commands.append(command)

        if command.contains("'cat' '/proc/sys/kernel/random/boot_id'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("boot-home-update-fixture\n".utf8))
        }
        if command.contains("'settings' 'get' 'secure' '\(GuestHomeUpdate.digestSetting)'") {
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data(((recordedDigest ?? "null") + "\n").utf8)
            )
        }
        if command.contains("'settings' 'get' 'secure' '\(GuestHomeUpdate.initializedSetting)'") {
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data((initializedHome ? "1\n" : "null\n").utf8)
            )
        }
        if command.contains("'settings' 'put' 'secure' '\(GuestHomeUpdate.digestSetting)'") {
            recordedDigest = replacementDigest
            settingsPutCount += 1
            return ADBProcessResult(exitCode: 0, stdout: Data("OK\n".utf8))
        }
        if command.contains("'settings' 'put' 'secure' '\(GuestHomeUpdate.initializedSetting)'") {
            initializedHome = true
            initializedPutCount += 1
            return ADBProcessResult(exitCode: 0, stdout: Data("OK\n".utf8))
        }
        if command.contains("'pm' 'path' '\(GuestHomeUpdate.packageName)'") {
            let output = packageInstalled ? "package:\(packagePath)\n" : "package not found\n"
            return ADBProcessResult(exitCode: 0, stdout: Data(output.utf8))
        }
        if command.contains("'dumpsys' 'package' '\(GuestHomeUpdate.packageName)'") {
            let output = """
            Packages:
              Package [\(GuestHomeUpdate.packageName)] (fixture):
                versionCode=\(installedVersionCode) minSdk=27 targetSdk=36
                versionName=\(installedVersionName)
            """
            return ADBProcessResult(exitCode: 0, stdout: Data(output.utf8))
        }
        if command.contains("'cmd' 'package' 'set-home-activity'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("Success\n".utf8))
        }
        if command.contains("'cmd' 'package' 'resolve-activity'") {
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data("\(GuestHomeUpdate.activityName)\n".utf8)
            )
        }
        if command.contains("'input' 'keyevent' '3'") {
            homeDispatchCount += 1
            if failHomeDispatch {
                return ADBProcessResult(
                    exitCode: 1,
                    stderr: Data("input HOME dispatch failed\n".utf8)
                )
            }
            return ADBProcessResult(exitCode: 0, stdout: Data("OK\n".utf8))
        }
        if command.contains("'/system/bin/sha256sum'") {
            hashCount += 1
            if blockHash {
                hashStarted = true
                hashWaiter?.resume()
                hashWaiter = nil
                await withCheckedContinuation { continuation in
                    hashRelease = continuation
                }
            }
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data("\(installedDigest)  \(packagePath)\n".utf8)
            )
        }
        return ADBProcessResult(exitCode: 0)
    }

    func waitForHashStart() async {
        if hashStarted { return }
        await withCheckedContinuation { continuation in
            hashWaiter = continuation
        }
    }

    func releaseHash() {
        hashRelease?.resume()
        hashRelease = nil
    }

    func installCallCount() -> Int { installCount }
    func hashCallCount() -> Int { hashCount }
    func settingsPutCallCount() -> Int { settingsPutCount }
    func initializedPutCallCount() -> Int { initializedPutCount }
    func homeDispatchCallCount() -> Int { homeDispatchCount }
    func recordedDigestValue() -> String? { recordedDigest }
    func recordedCommands() -> [String] { commands }
}

final class GuestHomeUpdateTests: XCTestCase {
    private let instanceID = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!
    private let sessionEpoch = UUID(uuidString: "B8D42B6D-2E96-4B4F-9A3C-8BFA8E64C76A")!

    private func apk() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let url = directory.appendingPathComponent("MeoMeoHome.apk")
        try Data("home-v2-fixture\n".utf8).write(to: url, options: .atomic)
        let digest = try digest(of: url)
        let receipt: [String: Any] = [
            "schema": "meomeoplayer.android-app-resource-proof.v1",
            "status": "PASSED",
            "platform_cert_sha256": String(repeating: "c", count: 64),
            "apps": [
                "home": [
                    "apk_sha256": digest,
                    "package": GuestHomeUpdate.packageName,
                    "signer_cert_sha256": String(repeating: "c", count: 64),
                    "v3_verified": true,
                    "version_code": 2026102507,
                    "version_name": "0.9.26"
                ]
            ],
            "source_contracts": [
                "home": [
                    "manifest_path": "/fixture/GuestTools/MeoMeoHome/AndroidManifest.xml",
                    "manifest_sha256": String(repeating: "d", count: 64),
                    "package": GuestHomeUpdate.packageName,
                    "version_code": 2026102507,
                    "version_name": "0.9.26"
                ]
            ]
        ]
        let receiptData = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        try receiptData.write(
            to: directory.appendingPathComponent("MeoMeoAppResourceValidation.json"),
            options: .atomic
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return url
    }

    private func digest(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func client(runner: GuestHomeFixtureRunner) async -> ADBClient {
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-home-update",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(
            MemorySessionFence(
                instanceID: instanceID,
                sessionEpoch: sessionEpoch,
                bootID: "boot-home-update-fixture",
                configRevision: 1
            )
        )
        return client
    }

    func testRecordedDigestCannotMaskFallbackAPKAndReinstallsBeforeCommit() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let fallbackDigest = String(repeating: "a", count: 64)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: expected,
            installedDigest: fallbackDigest,
            replacementDigest: expected,
            installedVersionCode: 2026102504,
            installedVersionName: "0.9.23"
        )
        let client = await client(runner: runner)

        let result = try await GuestHomeUpdate().updateIfNeeded(
            from: file,
            to: client,
            instanceID: instanceID
        )

        XCTAssertTrue(result.installedAPK)
        XCTAssertEqual(result.apkSHA256, expected)
        XCTAssertEqual(result.installedPackagePaths, [
            "/system/product/priv-app/MeoMeoHome/MeoMeoHome.apk"
        ])
        let hashCount = await runner.hashCallCount()
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        let recordedDigest = await runner.recordedDigestValue()
        XCTAssertEqual(hashCount, 2, "The stale receipt must be checked before and after install.")
        XCTAssertEqual(installCount, 1)
        XCTAssertEqual(settingsPutCount, 1)
        XCTAssertEqual(recordedDigest, expected)
    }

    func testSessionDisconnectDuringInstalledDigestCheckPreventsInstallAndCommit() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let staleDigest = String(repeating: "b", count: 64)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: expected,
            installedDigest: staleDigest,
            replacementDigest: expected,
            installedVersionCode: 2026102504,
            installedVersionName: "0.9.23",
            blockHash: true
        )
        let client = await client(runner: runner)
        let task = Task {
            try await GuestHomeUpdate().updateIfNeeded(
                from: file,
                to: client,
                instanceID: instanceID
            )
        }

        await runner.waitForHashStart()
        await client.setSessionFence(
            MemorySessionFence(
                instanceID: instanceID,
                sessionEpoch: UUID(uuidString: "9A3D6C53-2D6B-4E07-8D99-1E7D0E9E9440")!,
                bootID: "boot-home-update-restarted",
                configRevision: 2
            )
        )
        await runner.releaseHash()

        do {
            _ = try await task.value
            XCTFail("A guest restart during APK verification must invalidate the update.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .sessionChanged)
        }
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        let recordedDigest = await runner.recordedDigestValue()
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(settingsPutCount, 0)
        XCTAssertEqual(recordedDigest, expected)
    }

    func testInitialHomeDispatchPrecedesInitializationCommit() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: expected,
            installedDigest: expected,
            replacementDigest: expected,
            initializedHome: false
        )
        let client = await client(runner: runner)

        let result = try await GuestHomeUpdate().updateIfNeeded(
            from: file,
            to: client,
            instanceID: instanceID
        )

        XCTAssertTrue(result.initializedHome)
        let dispatchCount = await runner.homeDispatchCallCount()
        let initializedPutCount = await runner.initializedPutCallCount()
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(initializedPutCount, 1)
        let commands = await runner.recordedCommands()
        guard let dispatchIndex = commands.firstIndex(where: {
            $0.contains("'input' 'keyevent' '3'")
        }) else {
            XCTFail("The first HOME initialization must dispatch KEYCODE_HOME.")
            return
        }
        guard let commitIndex = commands.firstIndex(where: {
            $0.contains("'settings' 'put' 'secure' '\(GuestHomeUpdate.initializedSetting)'")
        }) else {
            XCTFail("The initialization receipt must be written after the HOME dispatch.")
            return
        }
        XCTAssertLessThan(dispatchIndex, commitIndex)
    }

    func testFailedHomeDispatchDoesNotCommitInitialization() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: expected,
            installedDigest: expected,
            replacementDigest: expected,
            initializedHome: false,
            failHomeDispatch: true
        )
        let client = await client(runner: runner)

        do {
            _ = try await GuestHomeUpdate().updateIfNeeded(
                from: file,
                to: client,
                instanceID: instanceID
            )
            XCTFail("A failed HOME dispatch must prevent the initialization receipt.")
        } catch let error as ADBClientError {
            guard case .commandFailed(_, 1, let stderr) = error else {
                XCTFail("Unexpected ADB error: \(error)")
                return
            }
            XCTAssertTrue(stderr.contains("input HOME dispatch failed"))
        }

        let dispatchCount = await runner.homeDispatchCallCount()
        let initializedPutCount = await runner.initializedPutCallCount()
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(initializedPutCount, 0)
        let commands = await runner.recordedCommands()
        XCTAssertFalse(commands.contains {
            $0.contains("'settings' 'put' 'secure' '\(GuestHomeUpdate.initializedSetting)'")
        })
    }

    func testPackageManagerPathOutsideAllowlistIsRejectedBeforeHashing() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let runner = GuestHomeFixtureRunner(
            packagePath: "/data/local/tmp/MeoMeoHome.apk",
            recordedDigest: expected,
            installedDigest: expected,
            replacementDigest: expected
        )
        let client = await client(runner: runner)

        do {
            _ = try await GuestHomeUpdate().updateIfNeeded(
                from: file,
                to: client,
                instanceID: instanceID
            )
            XCTFail("An APK path outside the PackageManager allowlist must be rejected.")
        } catch let error as GuestHomeUpdateError {
            guard case .packageVerificationFailed(let detail) = error else {
                XCTFail("Unexpected updater error: \(error)")
                return
            }
            XCTAssertTrue(detail.contains("outside the guest allowlist"))
        }
        let hashCount = await runner.hashCallCount()
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        XCTAssertEqual(hashCount, 0)
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(settingsPutCount, 0)
    }

    func testHigherInstalledHomeVersionRefusesDowngrade() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: String(repeating: "a", count: 64),
            installedDigest: String(repeating: "b", count: 64),
            replacementDigest: expected,
            installedVersionCode: 2026102508,
            installedVersionName: "0.9.27"
        )
        let client = await client(runner: runner)

        do {
            _ = try await GuestHomeUpdate().updateIfNeeded(
                from: file,
                to: client,
                instanceID: instanceID
            )
            XCTFail("A higher installed Home version must never be downgraded.")
        } catch let error as GuestHomeUpdateError {
            XCTAssertEqual(
                error,
                .installedPackageIsNewer(
                    installedVersionCode: 2026102508,
                    installedVersionName: "0.9.27",
                    bundledVersionCode: 2026102507,
                    bundledVersionName: "0.9.26"
                )
            )
        }
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(settingsPutCount, 0)
    }

    func testSameVersionDifferentDigestRespectsInstalledDistribution() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: String(repeating: "a", count: 64),
            installedDigest: String(repeating: "b", count: 64),
            replacementDigest: expected
        )
        let client = await client(runner: runner)

        do {
            _ = try await GuestHomeUpdate().updateIfNeeded(
                from: file,
                to: client,
                instanceID: instanceID
            )
            XCTFail("A same-version byte mismatch must preserve the installed distribution image.")
        } catch let error as GuestHomeUpdateError {
            XCTAssertEqual(
                error,
                .sameVersionDifferentDigest(versionCode: 2026102507, versionName: "0.9.26")
            )
        }
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(settingsPutCount, 0)
    }

    func testMissingHomePackageInstallsAndVerifiesVersion() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: nil,
            installedDigest: String(repeating: "a", count: 64),
            replacementDigest: expected,
            packageInstalled: false
        )
        let client = await client(runner: runner)

        let result = try await GuestHomeUpdate().updateIfNeeded(
            from: file,
            to: client,
            instanceID: instanceID
        )

        XCTAssertTrue(result.installedAPK)
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        let recordedDigest = await runner.recordedDigestValue()
        XCTAssertEqual(installCount, 1)
        XCTAssertEqual(settingsPutCount, 1)
        XCTAssertEqual(recordedDigest, expected)
    }

    func testPostInstallDigestMismatchIsRejected() async throws {
        let file = try apk()
        let expected = try digest(of: file)
        let replacementDigest = String(repeating: "e", count: 64)
        let runner = GuestHomeFixtureRunner(
            recordedDigest: nil,
            installedDigest: String(repeating: "a", count: 64),
            replacementDigest: replacementDigest,
            installedVersionCode: 2026102504,
            installedVersionName: "0.9.23"
        )
        let client = await client(runner: runner)

        do {
            _ = try await GuestHomeUpdate().updateIfNeeded(
                from: file,
                to: client,
                instanceID: instanceID
            )
            XCTFail("A post-install digest mismatch must not commit the secure receipt.")
        } catch let error as GuestHomeUpdateError {
            guard case .packageVerificationFailed(let detail) = error else {
                XCTFail("Unexpected updater error: \(error)")
                return
            }
            XCTAssertTrue(detail.contains("sha256sum"))
        }
        let installCount = await runner.installCallCount()
        let settingsPutCount = await runner.settingsPutCallCount()
        let recordedDigest = await runner.recordedDigestValue()
        XCTAssertEqual(installCount, 1)
        XCTAssertEqual(settingsPutCount, 0)
        XCTAssertNil(recordedDigest)
        XCTAssertEqual(expected.count, 64)
    }
}
