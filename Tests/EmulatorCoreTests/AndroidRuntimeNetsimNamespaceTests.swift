import Foundation
import XCTest
@testable import EmulatorPlatform

final class AndroidRuntimeNetsimNamespaceTests: XCTestCase {
    @MainActor
    func testEachLaunchGetsDistinctPrivateNamespaceAndTrailingSlashEnvironment() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-netsim-swift-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtime,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let first = try AndroidRuntime.makePrivateValidationTemporaryDirectory(
            runtimeDirectory: runtime,
            sessionID: UUID()
        )
        let second = try AndroidRuntime.makePrivateValidationTemporaryDirectory(
            runtimeDirectory: runtime,
            sessionID: UUID()
        )
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.deletingLastPathComponent().lastPathComponent, "privatevalidationwork")
        XCTAssertEqual(second.deletingLastPathComponent().lastPathComponent, "privatevalidationwork")
        XCTAssertEqual(try AndroidRuntime.privateValidationTemporaryDirectoryEnvironmentValue(first).last, "/")
        XCTAssertEqual(try AndroidRuntime.privateValidationTemporaryDirectoryEnvironmentValue(second).last, "/")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: second.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    @MainActor
    func testReplacedNamespaceSymlinkIsRejected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-netsim-swift-symlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtime,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let namespace = try AndroidRuntime.makePrivateValidationTemporaryDirectory(
            runtimeDirectory: runtime,
            sessionID: UUID()
        )
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try FileManager.default.removeItem(at: namespace)
        try FileManager.default.createSymbolicLink(at: namespace, withDestinationURL: outside)

        XCTAssertThrowsError(try AndroidRuntime.validatedPrivateValidationTemporaryDirectory(namespace))
    }

    @MainActor
    func testPendingCleanupRetriesAfterRecordedProcessIsGone() async throws {
        let fixture = try makePendingCleanupFixture("process-gone")
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let process = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"]
        )
        let pid = process.processID
        _ = await process.terminateAndDrain(grace: 1)

        let deviceID = UUID()
        let epoch = UUID()
        fixture.runtime.testRecordPendingNetsimCleanup(
            deviceID: deviceID,
            sessionEpoch: epoch,
            namespace: fixture.namespace,
            expectedExecutable: fixture.expectedExecutable,
            recordedPID: pid,
            canReconcileAbsentRecord: true,
            message: "initial cleanup capture failed"
        )

        let cleared = await fixture.runtime.testReconcilePendingNetsimCleanup(deviceID: deviceID)
        XCTAssertTrue(cleared)
        XCTAssertNil(fixture.runtime.testPendingNetsimCleanupEpoch(for: deviceID))
        XCTAssertNil(fixture.runtime.lastNetsimCleanupErrors[deviceID])
    }

    @MainActor
    func testPendingCleanupRetriesTransientIniCaptureFailure() async throws {
        let fixture = try makePendingCleanupFixture("transient-ini")
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let process = try ProcessRunner.launch(
            executable: fixture.expectedExecutable,
            arguments: ["30"]
        )
        defer { process.requestTerminate() }

        let ini = fixture.namespace.appendingPathComponent("netsim.ini", isDirectory: false)
        try Data("pid=\(process.processID)\n".utf8).write(to: ini, options: [.atomic])

        let deviceID = UUID()
        let epoch = UUID()
        fixture.runtime.testRecordPendingNetsimCleanup(
            deviceID: deviceID,
            sessionEpoch: epoch,
            namespace: fixture.namespace,
            expectedExecutable: fixture.expectedExecutable,
            recordedPID: process.processID,
            canReconcileAbsentRecord: false,
            message: "initial netsim.ini capture failed"
        )

        let diagnosticURL = fixture.runtime.testNetsimCleanupDiagnosticURL(for: deviceID)
        let initialDiagnostic = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: diagnosticURL),
                options: [.fragmentsAllowed]
            ) as? [String: Any]
        )
        XCTAssertEqual(initialDiagnostic["session_epoch"] as? String, epoch.uuidString)
        XCTAssertEqual(initialDiagnostic["namespace"] as? String, fixture.namespace.absoluteString)
        XCTAssertEqual(initialDiagnostic["expected_executable"] as? String, fixture.expectedExecutable.absoluteString)
        XCTAssertEqual((initialDiagnostic["recorded_pid"] as? NSNumber)?.intValue, Int(process.processID))
        XCTAssertEqual(initialDiagnostic["can_reconcile_absent_record"] as? Bool, false)
        XCTAssertEqual(initialDiagnostic["message"] as? String, "initial netsim.ini capture failed")

        let blockedByInvalidIni = await fixture.runtime.testReconcilePendingNetsimCleanup(deviceID: deviceID)
        XCTAssertFalse(blockedByInvalidIni)
        XCTAssertTrue(process.isRunning, "A transient ini read failure must not signal the captured process")
        XCTAssertEqual(fixture.runtime.testPendingNetsimCleanupEpoch(for: deviceID), epoch)

        let failedDiagnostic = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: diagnosticURL),
                options: [.fragmentsAllowed]
            ) as? [String: Any]
        )
        XCTAssertTrue((failedDiagnostic["message"] as? String)?.contains("capture:") == true)
        XCTAssertTrue(failedDiagnostic["last_report"] is NSNull || failedDiagnostic["last_report"] == nil)

        try Data("pid=\(process.processID)\ngrpc.port=6550\n".utf8).write(to: ini, options: [.atomic])
        let cleared = await fixture.runtime.testReconcilePendingNetsimCleanup(deviceID: deviceID)
        XCTAssertTrue(cleared)
        XCTAssertFalse(process.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ini.path))
        XCTAssertNil(fixture.runtime.lastNetsimCleanupErrors[deviceID])
    }

    @MainActor
    func testCancelledParentStillCompletesNetsimCaptureAndCleanup() async throws {
        let fixture = try makePendingCleanupFixture("cancelled-parent")
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let process = try ProcessRunner.launch(
            executable: fixture.expectedExecutable,
            arguments: ["30"]
        )
        defer { process.requestTerminate() }

        let ini = fixture.namespace.appendingPathComponent("netsim.ini", isDirectory: false)
        try Data("pid=\(process.processID)\ngrpc.port=6550\n".utf8).write(to: ini, options: [.atomic])

        let captureTask = Task { @MainActor in
            await fixture.runtime.testCaptureNetsimUncancelled(
                namespace: fixture.namespace,
                expectedExecutable: fixture.expectedExecutable
            )
        }
        captureTask.cancel()
        let capturedResult = await captureTask.value
        let captured = try XCTUnwrap(capturedResult)

        let cleanupTask = Task { @MainActor in
            await fixture.runtime.testCleanupNetsimUncancelled(captured)
        }
        cleanupTask.cancel()
        let report = await cleanupTask.value

        XCTAssertTrue(report.processGone)
        XCTAssertTrue(report.iniRemoved)
        XCTAssertNil(report.error)
        XCTAssertFalse(process.isRunning)
    }

    @MainActor
    func testPendingCleanupDoesNotSignalForeignPID() async throws {
        let fixture = try makePendingCleanupFixture("foreign-pid")
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let foreign = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"]
        )
        defer { foreign.requestTerminate() }

        let ini = fixture.namespace.appendingPathComponent("netsim.ini", isDirectory: false)
        try Data("pid=\(foreign.processID)\ngrpc.port=6550\n".utf8).write(to: ini, options: [.atomic])

        let deviceID = UUID()
        let epoch = UUID()
        fixture.runtime.testRecordPendingNetsimCleanup(
            deviceID: deviceID,
            sessionEpoch: epoch,
            namespace: fixture.namespace,
            expectedExecutable: fixture.expectedExecutable,
            recordedPID: foreign.processID,
            canReconcileAbsentRecord: false,
            message: "foreign PID must remain outside the cleanup fence"
        )

        let blockedByForeignPID = await fixture.runtime.testReconcilePendingNetsimCleanup(deviceID: deviceID)
        XCTAssertFalse(blockedByForeignPID)
        XCTAssertTrue(foreign.isRunning, "A PID whose executable is not the selected netsimd must not be signalled")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ini.path))
        XCTAssertEqual(fixture.runtime.testPendingNetsimCleanupEpoch(for: deviceID), epoch)
    }

    @MainActor
    func testNewEpochCannotReplaceAnOlderPendingCleanup() async throws {
        let fixture = try makePendingCleanupFixture("epoch-fence")
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let process = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"]
        )
        defer { process.requestTerminate() }

        let deviceID = UUID()
        let oldEpoch = UUID()
        let newEpoch = UUID()
        fixture.runtime.testRecordPendingNetsimCleanup(
            deviceID: deviceID,
            sessionEpoch: oldEpoch,
            namespace: fixture.namespace,
            expectedExecutable: fixture.expectedExecutable,
            recordedPID: process.processID,
            canReconcileAbsentRecord: true,
            message: "old session cleanup remains unverified"
        )
        fixture.runtime.testRecordPendingNetsimCleanup(
            deviceID: deviceID,
            sessionEpoch: newEpoch,
            namespace: fixture.namespace,
            expectedExecutable: fixture.expectedExecutable,
            recordedPID: nil,
            canReconcileAbsentRecord: false,
            message: "replacement session must not clear the old record"
        )

        XCTAssertEqual(fixture.runtime.testPendingNetsimCleanupEpoch(for: deviceID), oldEpoch)
        let blockedByOldProcess = await fixture.runtime.testReconcilePendingNetsimCleanup(deviceID: deviceID)
        XCTAssertFalse(blockedByOldProcess)
        XCTAssertEqual(fixture.runtime.testPendingNetsimCleanupEpoch(for: deviceID), oldEpoch)
        XCTAssertTrue(process.isRunning)
    }

    @MainActor
    private func makePendingCleanupFixture(_ name: String) throws -> (
        root: URL,
        runtime: AndroidRuntime,
        namespace: URL,
        expectedExecutable: URL
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-netsim-pending-\(name)-\(UUID().uuidString)", isDirectory: true)
        let runtimeDirectory = root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let runtime = AndroidRuntime(baseDirectory: runtimeDirectory)
        let namespace = try AndroidRuntime.makePrivateValidationTemporaryDirectory(
            runtimeDirectory: runtimeDirectory,
            sessionID: UUID()
        )
        let expectedExecutable = root.appendingPathComponent("netsimd", isDirectory: false)
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: "/bin/sleep"),
            to: expectedExecutable
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: expectedExecutable.path
        )
        return (root, runtime, namespace, expectedExecutable)
    }
}
