import Foundation
import XCTest
@testable import OrbitApp
import EmulatorPlatform

@MainActor
final class MacroControllerPersistenceTests: XCTestCase {
    func testPlaybackFenceRejectsQueuedGenerationAfterInvalidation() {
        let fence = MacroPlaybackGenerationFence()
        let token = fence.generation
        XCTAssertTrue(fence.accepts(token))

        fence.invalidate()

        XCTAssertFalse(fence.accepts(token), "queued playback must not reacquire contacts after Stop")
        XCTAssertGreaterThan(fence.generation, token)
    }

    func testStopStartLateRunCannotFinishReplacementRun() {
        let lease = MacroPlaybackRunLease()
        let stoppedRun = lease.begin()

        // MacroController.stop() invalidates the current run before the new
        // run is installed. The old task can still reach its completion
        // handler after that point.
        lease.invalidate()
        let replacementRun = lease.begin()

        XCTAssertFalse(lease.finishIfCurrent(stoppedRun))
        XCTAssertTrue(lease.isCurrent(replacementRun))
        XCTAssertTrue(lease.finishIfCurrent(replacementRun))
        XCTAssertNil(lease.currentID)
    }

    func testCleanupExhaustionReportsTouchAndKeyUncertaintyAfterThreeAttempts() {
        let release = TouchPoint(identifier: 7, x: 240, y: 480, pressure: 0)
        var touchAttempts = 0
        var keyAttempts = 0

        let outcome = MacroCleanupRecovery.run(
            touchReleases: [release],
            keyCodes: [42],
            sendTouch: { _ in
                touchAttempts += 1
                return false
            },
            sendKey: { _ in
                keyAttempts += 1
                return false
            }
        )

        XCTAssertEqual(touchAttempts, MacroCleanupRecovery.maximumAttempts)
        XCTAssertEqual(keyAttempts, MacroCleanupRecovery.maximumAttempts)
        XCTAssertEqual(
            outcome,
            .exhausted(unresolvedTouches: 1, unresolvedKeys: 1, attempts: 3)
        )
        XCTAssertTrue(outcome.requiresRecovery)
        XCTAssertTrue(outcome.userMessage.contains("Android may still have"))
        XCTAssertTrue(outcome.userMessage.contains("Restart Android"))
    }

    func testCleanupRecoveryReturnsReleasedOnlyAfterLocalEnqueueSucceeds() {
        let release = TouchPoint(identifier: 3, x: 100, y: 200, pressure: 0)
        var touchAttempts = 0
        var keyAttempts = 0

        let outcome = MacroCleanupRecovery.run(
            touchReleases: [release],
            keyCodes: [11],
            sendTouch: { _ in
                touchAttempts += 1
                return touchAttempts == 3
            },
            sendKey: { _ in
                keyAttempts += 1
                return keyAttempts == 2
            }
        )

        XCTAssertEqual(touchAttempts, 3)
        XCTAssertEqual(keyAttempts, 2)
        XCTAssertEqual(outcome, .released(touches: 1, keys: 1))
        XCTAssertFalse(outcome.requiresRecovery)
    }

    func testExhaustedCleanupCannotLetLateRunFinishReplacementLease() {
        let outcome = MacroCleanupRecovery.run(
            touchReleases: [TouchPoint(identifier: 5, x: 1, y: 1, pressure: 0)],
            keyCodes: [12],
            sendTouch: { _ in false },
            sendKey: { _ in false }
        )
        XCTAssertTrue(outcome.requiresRecovery)

        let lease = MacroPlaybackRunLease()
        let oldRun = lease.begin()
        lease.invalidate()
        let newRun = lease.begin()

        // The old run's cleanup result is diagnostic only. Its completion
        // guard must not publish over the replacement run's lease/state.
        XCTAssertFalse(lease.finishIfCurrent(oldRun))
        XCTAssertTrue(lease.isCurrent(newRun))
        XCTAssertTrue(lease.finishIfCurrent(newRun))
    }

    func testSaveFailureKeepsDraftAndLibraryState() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let deviceID = UUID()
        let macrosRoot = root.appendingPathComponent("Macros", isDirectory: true)
        try FileManager.default.createDirectory(at: macrosRoot, withIntermediateDirectories: true)

        // A regular file at the device directory path makes the controller's
        // createDirectory call fail without changing permissions or relying on
        // a machine-specific protected location.
        let blockedDirectory = macrosRoot.appendingPathComponent(deviceID.uuidString.lowercased())
        try Data("this is not a directory".utf8).write(to: blockedDirectory, options: .atomic)

        let controller = MacroController(deviceID: deviceID, storageBaseURL: root)
        controller.draftName = "Draft that must survive"
        controller.draftSource = "tap at 0.25, 0.75\n"
        let originalName = controller.draftName
        let originalSource = controller.draftSource

        controller.save()

        XCTAssertTrue(controller.documents.isEmpty)
        XCTAssertNil(controller.selectedID)
        XCTAssertEqual(controller.draftName, originalName)
        XCTAssertEqual(controller.draftSource, originalSource)
        XCTAssertEqual(controller.status, "")
        XCTAssertTrue(controller.error?.hasPrefix("Could not save macro:") == true)
    }

    func testDeleteSelectedRemovesOnlySelectedDocumentAndLoadsNext() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let deviceID = UUID()
        let controller = MacroController(deviceID: deviceID, storageBaseURL: root)
        controller.newMacro()
        guard let first = controller.documents.first else {
            return XCTFail("newMacro should commit a persisted document")
        }

        controller.newMacro()
        guard let second = controller.documents.first(where: { $0.id != first.id }) else {
            return XCTFail("newMacro should create a second persisted document")
        }
        controller.draftName = "Second"
        controller.draftSource = "tap at 0.75, 0.25\n"
        controller.save()
        let firstURL = root
            .appendingPathComponent("Macros", isDirectory: true)
            .appendingPathComponent(deviceID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(first.id.uuidString.lowercased())
            .appendingPathExtension("json")
        let secondURL = root
            .appendingPathComponent("Macros", isDirectory: true)
            .appendingPathComponent(deviceID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(second.id.uuidString.lowercased())
            .appendingPathExtension("json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))

        controller.select(first.id)
        controller.deleteSelected()

        XCTAssertNil(controller.documents.first(where: { $0.id == first.id }))
        XCTAssertNotNil(controller.documents.first(where: { $0.id == second.id }))
        XCTAssertEqual(controller.selectedID, second.id)
        XCTAssertEqual(controller.draftName, "Second")
        XCTAssertEqual(controller.draftSource, "tap at 0.75, 0.25\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
        XCTAssertTrue(controller.error == nil)
    }

    private func makeTemporaryStore() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeoMeoPlayer-MacroController-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
