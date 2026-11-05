import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

private enum RootBrokerFixtureError: Error {
    case unexpectedInvocation
    case unexpectedCommand(String)
}

private struct RootBrokerFixtureRunner: ADBProcessRunner {
    let response: String
    let expectedShellCommand: String?
    let failIfInvoked: Bool

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        if failIfInvoked {
            throw RootBrokerFixtureError.unexpectedInvocation
        }
        if let expectedShellCommand, arguments.last != expectedShellCommand {
            throw RootBrokerFixtureError.unexpectedCommand(arguments.joined(separator: " "))
        }
        return ADBProcessResult(exitCode: 0, stdout: Data(response.utf8))
    }
}

private actor SequencedADBFixtureRunner: ADBProcessRunner {
    private var results: [ADBProcessResult]
    private let fallback: ADBProcessResult
    private var invocationCountValue = 0

    init(results: [ADBProcessResult], fallback: ADBProcessResult? = nil) {
        self.results = results
        self.fallback = fallback ?? results.last ?? ADBProcessResult(exitCode: 0)
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        invocationCountValue += 1
        if results.isEmpty { return fallback }
        return results.removeFirst()
    }

    func invocationCount() -> Int {
        invocationCountValue
    }
}

private actor BootStatusADBFixtureRunner: ADBProcessRunner {
    private let properties: [String: String]
    private var recordedArguments: [[String]] = []

    init(properties: [String: String]) {
        self.properties = properties
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        recordedArguments.append(arguments)
        switch arguments.last {
        case "'getprop' 'sys.boot_completed'":
            return ADBProcessResult(exitCode: 0, stdout: Data((properties["sys.boot_completed"] ?? "").utf8))
        case "'getprop' 'dev.bootcomplete'":
            return ADBProcessResult(exitCode: 0, stdout: Data((properties["dev.bootcomplete"] ?? "").utf8))
        case "'getprop'":
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data(repeating: 0x78, count: 512 * 1024 + 1)
            )
        default:
            return ADBProcessResult(exitCode: 0)
        }
    }

    func calls() -> [[String]] { recordedArguments }
}

final class ManagedGuestRootTests: XCTestCase {
    private static let validStatus = #"{"daemon":"meomeorootd","enabled":true,"root_only":true,"root_visible":true,"granted_uids":[]}"#

    private func client(
        response: String,
        expectedShellCommand: String? = nil,
        failIfInvoked: Bool = false
    ) -> ADBClient {
        ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: RootBrokerFixtureRunner(
                response: response,
                expectedShellCommand: expectedShellCommand,
                failIfInvoked: failIfInvoked
            ),
            serverPort: 5049
        )
    }

    func testStatusReturnsValidatedBrokerStateAndUsesStatusCommand() async throws {
        let client = client(
            response: #"{"daemon":"meomeorootd","enabled":true,"root_only":true,"root_visible":true,"granted_uids":[10123]}"#,
            expectedShellCommand: "'/system/bin/meomeo-rootctl' 'status'"
        )

        let status = try await client.managedRootStatus()
        XCTAssertEqual(status.daemon, "meomeorootd")
        XCTAssertTrue(status.enabled)
        XCTAssertTrue(status.rootOnly)
        XCTAssertTrue(status.rootVisible)
        XCTAssertEqual(status.grantedUIDs, [10123])
    }

    func testSuccessfulCommandWithoutEnabledAcknowledgementDoesNotProveRootEnabled() async {
        let client = client(response: #"{"daemon":"meomeorootd","enabled":false,"root_visible":true,"granted_uids":[]}"#)
        do {
            _ = try await client.configureManagedRoot(enabled: true)
            XCTFail("A zero command exit code must not substitute for enabled root.")
        } catch { }
    }

    func testUnrelatedBrokerResponseIsRejected() async {
        let client = client(response: #"{"daemon":"another-service","enabled":true,"root_visible":true,"granted_uids":[]}"#)
        do {
            _ = try await client.managedRootStatus()
            XCTFail("Only the managed guest broker may acknowledge root configuration.")
        } catch { }
    }

    func testDisableRequiresAndReturnsExplicitDisabledState() async throws {
        let client = client(response: #"{"daemon":"meomeorootd","enabled":false,"root_visible":true,"granted_uids":[10123]}"#)
        let status = try await client.configureManagedRoot(enabled: false)
        XCTAssertFalse(status.enabled)
        XCTAssertEqual(status.grantedUIDs, [10123])
    }

    func testGrantRequiresRequestedUIDInAcknowledgement() async {
        let client = client(
            response: #"{"daemon":"meomeorootd","enabled":true,"root_visible":true,"granted_uids":[]}"#,
            expectedShellCommand: "'/system/bin/meomeo-rootctl' 'grant' '10123'"
        )
        do {
            _ = try await client.grantManagedRoot(uid: 10123)
            XCTFail("A successful command without the requested UID must not grant root.")
        } catch let error as ManagedGuestRootError {
            XCTAssertEqual(error, .grantNotAcknowledged(10123))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRevokeRequiresRequestedUIDToBeAbsentFromAcknowledgement() async {
        let client = client(
            response: #"{"daemon":"meomeorootd","enabled":true,"root_visible":true,"granted_uids":[10123]}"#,
            expectedShellCommand: "'/system/bin/meomeo-rootctl' 'revoke' '10123'"
        )
        do {
            _ = try await client.revokeManagedRoot(uid: 10123)
            XCTFail("A successful command that still lists the UID must not revoke root.")
        } catch let error as ManagedGuestRootError {
            XCTAssertEqual(error, .revokeNotAcknowledged(10123))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMalformedBrokerPayloadIsRejected() async {
        let client = client(response: #"{"daemon":"meomeorootd","enabled":true,"root_visible":true,"granted_uids":"10123"}"#)
        do {
            _ = try await client.managedRootStatus()
            XCTFail("A non-array grant list must be rejected.")
        } catch let error as ManagedGuestRootError {
            XCTAssertEqual(error, .malformedStatus)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDuplicateOrNonApplicationUIDStatusIsRejected() async {
        let duplicate = client(response: #"{"daemon":"meomeorootd","enabled":true,"root_visible":true,"granted_uids":[10123,10123]}"#)
        do {
            _ = try await duplicate.managedRootStatus()
            XCTFail("Duplicate UID grants must be rejected.")
        } catch let error as ManagedGuestRootError {
            XCTAssertEqual(error, .duplicateUID(10123))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let systemUID = client(response: #"{"daemon":"meomeorootd","enabled":true,"root_visible":true,"granted_uids":[1000]}"#)
        do {
            _ = try await systemUID.managedRootStatus()
            XCTFail("System UID grants must not be exposed through the app grant API.")
        } catch let error as ManagedGuestRootError {
            XCTAssertEqual(error, .invalidUID(1000))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testInvalidApplicationUIDIsRejectedBeforeADB() async {
        let client = client(response: "", failIfInvoked: true)
        do {
            _ = try await client.grantManagedRoot(uid: 0)
            XCTFail("UID 0 must not be accepted as an app grant.")
        } catch let error as ManagedGuestRootError {
            XCTAssertEqual(error, .invalidUID(0))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testIsBootedRequiresExplicitCompletionProperty() async throws {
        let earlyStoppedRunner = BootStatusADBFixtureRunner(properties: [
            "sys.boot_completed": "0",
            "dev.bootcomplete": "0",
        ])
        let earlyStoppedClient = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: earlyStoppedRunner,
            serverPort: 5049
        )
        let completedRunner = BootStatusADBFixtureRunner(properties: [
            "sys.boot_completed": "1",
            "dev.bootcomplete": "1",
        ])
        let completedClient = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: completedRunner,
            serverPort: 5049
        )
        let earlyStoppedBooted = try await earlyStoppedClient.isBooted()
        XCTAssertFalse(earlyStoppedBooted)
        let completedBooted = try await completedClient.isBooted()
        XCTAssertTrue(completedBooted)

        let earlyCalls = await earlyStoppedRunner.calls()
        XCTAssertEqual(earlyCalls.compactMap { $0.last }, [
            "'getprop' 'sys.boot_completed'",
            "'getprop' 'dev.bootcomplete'",
        ])
        let completedCalls = await completedRunner.calls()
        XCTAssertEqual(completedCalls.compactMap { $0.last }, ["'getprop' 'sys.boot_completed'"])
    }

    func testIsBootedUsesLegacyFallbackAfterPrimaryPropertyIsNotComplete() async throws {
        let runner = BootStatusADBFixtureRunner(properties: [
            "sys.boot_completed": "0",
            "dev.bootcomplete": "1",
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        let booted = try await client.isBooted()
        XCTAssertTrue(booted)
        let calls = await runner.calls()
        XCTAssertEqual(calls.compactMap { $0.last }, [
            "'getprop' 'sys.boot_completed'",
            "'getprop' 'dev.bootcomplete'",
        ])
    }

    func testManagedRootReadyRetriesSocketNotReadyThenReturnsValidatedStatus() async throws {
        let runner = SequencedADBFixtureRunner(results: [
            ADBProcessResult(
                exitCode: 125,
                stderr: Data("meomeo-su: cannot connect to meomeorootd: No such file or directory\n".utf8)
            ),
            ADBProcessResult(
                exitCode: 125,
                stderr: Data("meomeo-su: cannot connect to meomeorootd: Connection refused\n".utf8)
            ),
            ADBProcessResult(exitCode: 0, stdout: Data(Self.validStatus.utf8)),
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        let status = try await client.waitForManagedRootReady(timeout: 1)
        XCTAssertEqual(status.daemon, "meomeorootd")
        XCTAssertTrue(status.rootOnly)
        XCTAssertTrue(status.rootVisible)
        let calls = await runner.invocationCount()
        XCTAssertEqual(calls, 3)
    }

    func testManagedRootReadyTimesOutWithoutInventingStatus() async {
        let transient = ADBProcessResult(
            exitCode: 125,
            stderr: Data("meomeo-su: cannot connect to meomeorootd: No such file or directory\n".utf8)
        )
        let runner = SequencedADBFixtureRunner(results: [transient], fallback: transient)
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        do {
            _ = try await client.waitForManagedRootReady(timeout: 0.25)
            XCTFail("A broker that never creates its socket must not produce a synthetic success.")
        } catch let error as ManagedGuestRootError {
            guard case .readinessTimedOut = error else {
                XCTFail("Unexpected managed root error: \(error)")
                return
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let calls = await runner.invocationCount()
        XCTAssertGreaterThan(calls, 1)
    }

    func testManagedRootReadyRejectsMalformedStatusWithoutRetry() async {
        let runner = SequencedADBFixtureRunner(results: [
            ADBProcessResult(exitCode: 0, stdout: Data("not-json\n".utf8)),
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        do {
            _ = try await client.waitForManagedRootReady(timeout: 1)
            XCTFail("Malformed broker JSON must fail immediately.")
        } catch let error as ManagedGuestRootError {
            XCTAssertEqual(error, .malformedStatus)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let calls = await runner.invocationCount()
        XCTAssertEqual(calls, 1)
    }

    func testManagedRootReadyRejectsBrokerAuthorizationFailureWithoutRetry() async {
        let runner = SequencedADBFixtureRunner(results: [
            ADBProcessResult(
                exitCode: 125,
                stderr: Data("root control requires the MeoMeoRoot manager\n".utf8)
            ),
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        do {
            _ = try await client.waitForManagedRootReady(timeout: 1)
            XCTFail("Broker authorization failures must not be retried as socket readiness.")
        } catch let error as ADBClientError {
            guard case .commandFailed(_, 125, _) = error else {
                XCTFail("Unexpected ADB error: \(error)")
                return
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let calls = await runner.invocationCount()
        XCTAssertEqual(calls, 1)
    }

    func testManagedRootReadyRejectsADBUnauthorizedWithoutRetry() async {
        let runner = SequencedADBFixtureRunner(results: [
            ADBProcessResult(
                exitCode: 1,
                stderr: Data("error: device unauthorized\n".utf8)
            ),
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        do {
            _ = try await client.waitForManagedRootReady(timeout: 1)
            XCTFail("ADB authorization denial must fail immediately.")
        } catch let error as ADBClientError {
            guard case .commandFailed(_, 1, _) = error else {
                XCTFail("Unexpected ADB error: \(error)")
                return
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let calls = await runner.invocationCount()
        XCTAssertEqual(calls, 1)
    }

    func testManagedRootReadyRejectsBootFenceChangeImmediately() async throws {
        let runner = SequencedADBFixtureRunner(results: [
            ADBProcessResult(exitCode: 0, stdout: Data("boot-one\n".utf8)),
            ADBProcessResult(exitCode: 0, stdout: Data(Self.validStatus.utf8)),
            ADBProcessResult(exitCode: 0, stdout: Data("boot-two\n".utf8)),
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            sessionFence: MemorySessionFence(
                instanceID: UUID(),
                sessionEpoch: UUID(),
                bootID: "boot-one"
            ),
            serverPort: 5049
        )

        do {
            _ = try await client.waitForManagedRootReady(timeout: 1)
            XCTFail("A changed guest boot must not be accepted as broker readiness.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .sessionChanged)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let calls = await runner.invocationCount()
        XCTAssertEqual(calls, 3)
    }

    func testManagedRootReadinessFenceRejectsNilToNonNilReplacement() async throws {
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: RootBrokerFixtureRunner(response: "", expectedShellCommand: nil, failIfInvoked: true),
            serverPort: 5049
        )
        let snapshot = await client.managedRootReadinessFenceSnapshot()
        await client.setSessionFence(MemorySessionFence(
            instanceID: UUID(),
            sessionEpoch: UUID(),
            bootID: "new-boot"
        ))

        do {
            try await client.verifyManagedRootReadinessFence(snapshot)
            XCTFail("A fence installed after a nil snapshot must invalidate the handshake.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .sessionChanged)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
