import Foundation
import XCTest
@testable import EmulatorCore
import EmulatorPlatform

private final class RecordingADBRunner: ADBProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedArguments: [[String]] = []
    private var queuedResults: [ADBProcessResult]

    init(results: [ADBProcessResult] = [ADBProcessResult(exitCode: 0)]) {
        self.queuedResults = results
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        lock.withLock {
            recordedArguments.append(arguments)
            if queuedResults.isEmpty { return ADBProcessResult(exitCode: 0) }
            return queuedResults.removeFirst()
        }
    }

    func calls() -> [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recordedArguments
    }
}

final class MemoryParsingTests: XCTestCase {
    private let session = MemorySessionFence(
        instanceID: UUID(uuidString: "B4B2D9A8-13CB-4D83-A4C5-5D2FC99F8E10")!,
        sessionEpoch: UUID(uuidString: "0A8D5D5E-6A70-45A7-9E0B-1D6F5E6C0B20")!,
        bootID: "8f0d88ce-1d8a-4d9b-9ac0-56b7d6bf2f61",
        configRevision: 1
    )

    func testProcStatUsesStartTimeAndHandlesParenthesisInCommandName() throws {
        let stat = "1234 (worker)with)paren) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 424242"

        let process = try MemoryProcess.parseProcStat(
            stat,
            session: session,
            uid: 1000,
            commandLine: "worker --fixture",
            mapsGeneration: 7
        )

        XCTAssertEqual(process.pid, 1234)
        XCTAssertEqual(process.startTimeTicks, 424242)
        XCTAssertEqual(process.state, "S")
        XCTAssertEqual(process.uid, 1000)
        XCTAssertEqual(process.mapsGeneration, 7)
        XCTAssertEqual(process.session, session)
    }

    func testMapsParserPreservesPathAndGeneration() throws {
        let maps = """
        00400000-00452000 r-xp 00000000 08:02 1234 /system/bin/app_process64
        00652000-00653000 rw-p 00052000 08:02 1234 [anon:dalvik-main space]
        7f000000-7f010000 r--s 00000000 00:00 0
        """

        let regions = try MemoryRegion.parseMaps(maps, mapsGeneration: 19)

        XCTAssertEqual(regions.count, 3)
        XCTAssertEqual(regions[0].startAddress, 0x0040_0000)
        XCTAssertEqual(regions[0].endAddress, 0x0045_2000)
        XCTAssertEqual(regions[0].permissions, "r-xp")
        XCTAssertTrue(regions[0].isReadable)
        XCTAssertFalse(regions[0].isWritable)
        XCTAssertTrue(regions[0].isExecutable)
        XCTAssertEqual(regions[0].pathname, "/system/bin/app_process64")
        XCTAssertEqual(regions[1].pathname, "[anon:dalvik-main space]")
        XCTAssertEqual(regions[2].inode, 0)
        XCTAssertEqual(regions.allSatisfy { $0.mapsGeneration == 19 }, true)
    }

    func testMalformedMapsLineIsRejected() {
        XCTAssertThrowsError(try MemoryRegion.parseMaps("not-a-maps-record")) { error in
            XCTAssertEqual(error as? MemoryParsingError, .malformedMapsLine(lineNumber: 1))
        }
    }

    func testReadResultRequiresSameSessionAndIsBounded() throws {
        let process = MemoryProcess(
            pid: 77,
            startTimeTicks: 101,
            session: session,
            mapsGeneration: 3
        )
        let complete = try MemoryRead(
            session: session,
            process: process,
            address: 0x1000,
            requestedBytes: 4,
            data: Data([1, 2, 3, 4])
        )
        XCTAssertEqual(complete.status, .complete)
        XCTAssertEqual(complete.returnedBytes, 4)

        let otherSession = MemorySessionFence(
            instanceID: session.instanceID,
            sessionEpoch: UUID(),
            bootID: session.bootID,
            configRevision: session.configRevision
        )
        XCTAssertThrowsError(try MemoryRead(
            session: otherSession,
            process: process,
            address: 0x1000,
            requestedBytes: 4,
            data: Data([1, 2, 3, 4])
        ))
        XCTAssertThrowsError(try MemoryRead(
            session: session,
            process: process,
            address: 0x1000,
            requestedBytes: MemoryRead.maxBytes + 1,
            data: Data()
        ))
    }

    func testPartialReadCarriesExplicitStatusAndError() throws {
        let process = MemoryProcess(
            pid: 77,
            startTimeTicks: 101,
            session: session,
            mapsGeneration: 3
        )
        let partial = try MemoryRead(
            session: session,
            process: process,
            address: 0x2000,
            requestedBytes: 8,
            data: Data([0xAA, 0xBB]),
            status: .partial,
            errorCode: .partial
        )

        XCTAssertEqual(partial.status, .partial)
        XCTAssertEqual(partial.errorCode, .partial)
        XCTAssertEqual(partial.returnedBytes, 2)
    }

    func testRuntimeSessionBridgeKeepsExactEpochUUID() {
        let runtime = RuntimeSession(
            deviceID: session.instanceID,
            processID: 42,
            consolePort: 5554,
            grpcPort: 8554,
            adbServerPort: 5038,
            epoch: session.sessionEpoch
        )

        let fence = MemorySessionFence(session: runtime, bootID: session.bootID)

        XCTAssertEqual(fence.instanceID, runtime.deviceID)
        XCTAssertEqual(fence.sessionEpoch, runtime.epoch)
        XCTAssertEqual(fence.bootID, session.bootID)
        XCTAssertEqual(fence.configRevision, 1)
    }

    func testADBUsesConfiguredServerAndDirectExecOutForRemoteFiles() async throws {
        let runner = RecordingADBRunner(results: [
            ADBProcessResult(exitCode: 0, stdout: Data([0x89, 0x50])),
            ADBProcessResult(exitCode: 0, stdout: Data([0x41, 0x42]))
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/sdk/platform-tools/adb"),
            serial: "emulator-5554",
            runner: runner,
            serverPort: 5038
        )

        let screenshot = try await client.screenshot()
        let remoteFile = try await client.readRemoteFile("/proc/self/cmdline", maxBytes: 64)
        XCTAssertEqual(screenshot, Data([0x89, 0x50]))
        XCTAssertEqual(remoteFile, Data([0x41, 0x42]))

        XCTAssertEqual(runner.calls(), [
            ["-H", "127.0.0.1", "-P", "5038", "-s", "emulator-5554", "exec-out", "screencap", "-p"],
            ["-H", "127.0.0.1", "-P", "5038", "-s", "emulator-5554", "exec-out", "cat", "/proc/self/cmdline"]
        ])
    }

    func testShellQuotesEachGuestArgumentAsData() async throws {
        let runner = RecordingADBRunner()
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/sdk/platform-tools/adb"),
            serial: "emulator-5554",
            runner: runner,
            serverPort: 5038
        )

        _ = try await client.shell(["cat", "/tmp/a b; echo unsafe"])

        XCTAssertEqual(
            runner.calls().first,
            ["-H", "127.0.0.1", "-P", "5038", "-s", "emulator-5554", "shell", "'cat' '/tmp/a b; echo unsafe'"]
        )
    }

    func testDefaultServerKeepsLegacyArgumentsWithoutLoopbackOverride() async throws {
        let runner = RecordingADBRunner()
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/sdk/platform-tools/adb"),
            serial: "emulator-5554",
            runner: runner
        )

        _ = try await client.shell(["id"])

        XCTAssertEqual(
            runner.calls().first,
            ["-s", "emulator-5554", "shell", "'id'"]
        )
    }

    func testProcessListingRejectsClearedSessionFenceBeforeTransport() async throws {
        let runner = RecordingADBRunner()
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/sdk/platform-tools/adb"),
            serial: "emulator-5554",
            runner: runner,
            sessionFence: session,
            serverPort: 5038
        )

        await client.setSessionFence(nil)

        do {
            _ = try await client.processes(session: session)
            XCTFail("A cleared session fence must reject process reads")
        } catch {
            XCTAssertEqual(error as? ADBClientError, .sessionNotReady)
        }
        XCTAssertTrue(runner.calls().isEmpty)
    }
}
