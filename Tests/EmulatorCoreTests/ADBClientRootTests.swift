import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

private actor RootTransitionFixtureRunner: ADBProcessRunner {
    private let rootRequest: ADBProcessResult
    private var identities: [String]
    private var bootIDs: [String]
    private var recordedArguments: [[String]] = []

    init(
        rootRequest: ADBProcessResult,
        identities: [String],
        bootIDs: [String] = ["boot-fixture"]
    ) {
        self.rootRequest = rootRequest
        self.identities = identities
        self.bootIDs = bootIDs
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        recordedArguments.append(arguments)
        guard let command = arguments.last else {
            return ADBProcessResult(exitCode: 1, stderr: Data("missing command\n".utf8))
        }

        switch command {
        case "root":
            return rootRequest
        case "'id'":
            let identity = identities.isEmpty ? "uid=2000(shell) gid=2000(shell) groups=2000\n" : identities.removeFirst()
            return ADBProcessResult(exitCode: 0, stdout: Data(identity.utf8))
        case "'getprop' 'service.adb.root'":
            return ADBProcessResult(exitCode: 0, stdout: Data("1\n".utf8))
        case "'getprop' 'ro.debuggable'":
            return ADBProcessResult(exitCode: 0, stdout: Data("1\n".utf8))
        case "'getprop'":
            // Any unrelated property table is intentionally larger than
            // rootStatus/getProperties' public 512 KiB output bound.
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data(repeating: 0x78, count: 512 * 1024 + 1)
            )
        case "'cat' '/proc/sys/kernel/random/boot_id'":
            let bootID = bootIDs.isEmpty ? "boot-fixture" : bootIDs.removeFirst()
            return ADBProcessResult(exitCode: 0, stdout: Data(bootID.utf8))
        default:
            return ADBProcessResult(exitCode: 0)
        }
    }

    func calls() -> [[String]] {
        recordedArguments
    }
}

final class ADBClientRootTests: XCTestCase {
    private let shellIdentity = "uid=2000(shell) gid=2000(shell) groups=2000\n"
    private let rootIdentity = "uid=0(root) gid=0(root) groups=0(root)\n"

    private func client(
        runner: RootTransitionFixtureRunner,
        sessionFence: MemorySessionFence? = nil
    ) -> ADBClient {
        ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5594",
            runner: runner,
            sessionFence: sessionFence,
            serverPort: 5067
        )
    }

    func testSuccessfulRootWaitsForUIDZeroAfterStaleShellIdentity() async throws {
        let runner = RootTransitionFixtureRunner(
            rootRequest: ADBProcessResult(exitCode: 0),
            identities: [shellIdentity, rootIdentity]
        )
        let client = client(runner: runner)

        let status = try await client.root()

        XCTAssertEqual(status.uid, 0)
        XCTAssertTrue(status.isRoot)
        let calls = await runner.calls()
        XCTAssertEqual(calls.filter { $0.last == "'id'" }.count, 2)
        XCTAssertEqual(calls.first?.last, "root")
    }

    func testDeniedRootRequestReturnsObservedNonRootStatus() async throws {
        let runner = RootTransitionFixtureRunner(
            rootRequest: ADBProcessResult(
                exitCode: 1,
                stderr: Data("adbd cannot run as root in production builds\n".utf8)
            ),
            identities: [shellIdentity]
        )
        let client = client(runner: runner)

        let status = try await client.root()

        XCTAssertEqual(status.uid, 2000)
        XCTAssertFalse(status.isRoot)
        let calls = await runner.calls()
        XCTAssertEqual(calls.filter { $0.last == "'id'" }.count, 1)
    }

    func testZeroExitProductionDenialReturnsObservedNonRootStatus() async throws {
        let runner = RootTransitionFixtureRunner(
            rootRequest: ADBProcessResult(
                exitCode: 0,
                stdout: Data("adbd cannot run as root in production builds\n".utf8)
            ),
            identities: [shellIdentity]
        )
        let client = client(runner: runner)

        let status = try await client.root()

        XCTAssertEqual(status.uid, 2000)
        XCTAssertFalse(status.isRoot)
        let calls = await runner.calls()
        XCTAssertEqual(calls.filter { $0.last == "'id'" }.count, 1)
    }

    func testRootRejectsBootFenceChangeAfterUIDReadback() async throws {
        let session = MemorySessionFence(
            instanceID: UUID(),
            sessionEpoch: UUID(),
            bootID: "boot-old"
        )
        let runner = RootTransitionFixtureRunner(
            rootRequest: ADBProcessResult(exitCode: 0),
            identities: [shellIdentity],
            // The first value is the pre-request fence check, the second is
            // rootStatus's own boot read, and the third is the post-read fence
            // check that must reject the replacement guest.
            bootIDs: ["boot-old", "boot-old", "boot-new"]
        )
        let client = client(runner: runner, sessionFence: session)

        do {
            _ = try await client.root()
            XCTFail("A replacement guest must not satisfy an old root request.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .sessionChanged)
        } catch {
            XCTFail("Unexpected root transition error: \(error)")
        }
    }

    func testRootStatusQueriesOnlyTheTwoRootProperties() async throws {
        let runner = RootTransitionFixtureRunner(
            rootRequest: ADBProcessResult(exitCode: 0),
            identities: [rootIdentity]
        )
        let status = try await client(runner: runner).rootStatus()

        XCTAssertEqual(status.uid, 0)
        XCTAssertTrue(status.isRoot)
        XCTAssertEqual(status.adbdIsRoot, true)
        XCTAssertEqual(status.roDebuggable, true)
        XCTAssertEqual(status.bootID, "boot-fixture")

        let calls = await runner.calls()
        XCTAssertTrue(calls.contains { $0.last == "'getprop' 'service.adb.root'" })
        XCTAssertTrue(calls.contains { $0.last == "'getprop' 'ro.debuggable'" })
        XCTAssertFalse(calls.contains { $0.last == "'getprop'" })
    }

    func testPublicGetPropertiesStillRejectsAnOversizedFullTable() async throws {
        let runner = RootTransitionFixtureRunner(
            rootRequest: ADBProcessResult(exitCode: 0),
            identities: []
        )

        do {
            _ = try await client(runner: runner).getProperties()
            XCTFail("The public full-table query must retain its 512 KiB bound.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .outputLimitExceeded)
        } catch {
            XCTFail("Unexpected getProperties error: \(error)")
        }
    }

    func testRootCancellationStopsTheBoundedTransitionPoll() async throws {
        let runner = RootTransitionFixtureRunner(
            rootRequest: ADBProcessResult(exitCode: 0),
            identities: [shellIdentity]
        )
        let client = client(runner: runner)
        let transition = Task {
            try await client.root()
        }

        for _ in 0..<200 {
            let calls = await runner.calls()
            if calls.contains(where: { $0.last == "root" }) {
                break
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        transition.cancel()

        do {
            _ = try await transition.value
            XCTFail("Cancelling a root transition must not wait for its timeout.")
        } catch is CancellationError {
            // Expected: cancellation is checked before and during the poll.
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
    }
}
