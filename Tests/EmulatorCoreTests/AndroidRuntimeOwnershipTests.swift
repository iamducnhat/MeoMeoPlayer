import Foundation
import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Regression coverage for cross-process AVD ownership. These tests exercise
/// the kernel lease and metadata fences without launching an Android guest.
@MainActor
final class AndroidRuntimeOwnershipTests: XCTestCase {
    func testConcurrentRuntimeActorsCannotAcquireTheSameAVDLease() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let first = AndroidRuntime(baseDirectory: fixture.base)
        let second = AndroidRuntime(baseDirectory: fixture.base)
        let firstLease = try first.testAcquireAVDLaunchLease(at: fixture.leaseURL)

        XCTAssertThrowsError(try second.testAcquireAVDLaunchLease(at: fixture.leaseURL)) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("Another MeoMeoPlayer process") ||
                error.localizedDescription.contains("ownership lease"),
                "Unexpected concurrent lease error: \(error)"
            )
        }

        // A re-entrant acquisition from the same actor is refused as well;
        // callers must retain the first descriptor rather than deadlocking on
        // a second open file description.
        XCTAssertThrowsError(try first.testAcquireAVDLaunchLease(at: fixture.leaseURL))

        firstLease.release()
        let secondLease = try second.testAcquireAVDLaunchLease(at: fixture.leaseURL)
        secondLease.release()
    }

    func testMetadataWriteFailurePreservesPreviousFence() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = AndroidRuntime(baseDirectory: fixture.base)
        try FileManager.default.createDirectory(
            at: fixture.metadataDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let original = fixture.persistedSession(epoch: UUID())
        try runtime.testWritePersistedSession(original)
        let originalBytes = try Data(contentsOf: fixture.metadataURL)

        // Atomic replacement must fail closed when the runtime directory is
        // no longer writable. The previous epoch remains the recovery fence.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: fixture.metadataDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: fixture.metadataDirectory.path
            )
        }
        var replacement = original
        replacement.session.epoch = UUID()
        XCTAssertThrowsError(try runtime.testWritePersistedSession(replacement))
        XCTAssertEqual(try Data(contentsOf: fixture.metadataURL), originalBytes)
        XCTAssertEqual(runtime.testPersistedSession(for: original.session.deviceID)?.session, original.session)
    }

    func testStaleExitEpochCannotRemoveNewerSessionMetadata() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = AndroidRuntime(baseDirectory: fixture.base)
        try FileManager.default.createDirectory(
            at: fixture.metadataDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let older = fixture.persistedSession(epoch: UUID())
        var current = older
        current.session.epoch = UUID()
        try runtime.testWritePersistedSession(current)

        XCTAssertFalse(runtime.testRemoveSessionMetadataIfMatches(session: older.session))
        XCTAssertNotNil(runtime.testPersistedSession(for: current.session.deviceID))
        XCTAssertTrue(runtime.testRemoveSessionMetadataIfMatches(session: current.session))
        XCTAssertNil(runtime.testPersistedSession(for: current.session.deviceID))
    }

    func testFreshRuntimeRefusesResetForLivePersistedSessionAndClearsStoppedRecord() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let writer = AndroidRuntime(baseDirectory: fixture.base)
        try FileManager.default.createDirectory(
            at: fixture.metadataDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let sentinelDirectory = fixture.base
            .appendingPathComponent("instances/\(fixture.deviceID.uuidString)/user-home", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sentinelDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let sentinel = sentinelDirectory.appendingPathComponent("reset-sentinel.txt")
        try Data("preserve while the guest is live".utf8).write(to: sentinel)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer {
            if child.isRunning {
                child.terminate()
            }
            child.waitUntilExit()
        }

        var persisted = fixture.persistedSession(epoch: UUID())
        persisted.session.processID = child.processIdentifier
        try writer.testWritePersistedSession(persisted)

        // This object has an empty lingeringSessions cache by construction;
        // the refusal must come from the exact persisted session record.
        let reopened = AndroidRuntime(baseDirectory: fixture.base)
        let instance = DeviceInstance(id: fixture.deviceID)
        XCTAssertThrowsError(try reopened.reset(instance: instance)) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("live process") &&
                error.localizedDescription.contains("stop it before resetting"),
                "Unexpected live-session reset error: \(error)"
            )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        child.terminate()
        child.waitUntilExit()
        XCTAssertNoThrow(try reopened.reset(instance: instance))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
    }
}

private extension AndroidRuntimeOwnershipTests {
    struct Fixture {
        let base: URL
        let deviceID: UUID

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("meomeoplayer-ownership-\(UUID().uuidString)", isDirectory: true)
            deviceID = UUID()
            try FileManager.default.createDirectory(
                at: base,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }

        var metadataDirectory: URL {
            base.appendingPathComponent("instances/\(deviceID.uuidString)/runtime", isDirectory: true)
        }

        var metadataURL: URL {
            metadataDirectory.appendingPathComponent("session.json")
        }

        var leaseURL: URL {
            base.appendingPathComponent("instances/\(deviceID.uuidString)/runtime/avd.launch.lock")
        }

        func persistedSession(epoch: UUID) -> AndroidRuntime.PersistedSession {
            let avdName = "orbit_\(deviceID.uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
            let avdDirectory = base.appendingPathComponent("instances/\(deviceID.uuidString)/avd-home/\(avdName).avd", isDirectory: true)
            let avdHome = avdDirectory.deletingLastPathComponent()
            let userHome = base.appendingPathComponent("instances/\(deviceID.uuidString)/user-home", isDirectory: true)
            let runtimeDirectory = metadataDirectory
            let session = RuntimeSession(
                deviceID: deviceID,
                processID: 12_345,
                consolePort: 55_554,
                grpcPort: 85_54,
                adbServerPort: 50_38,
                epoch: epoch
            )
            return AndroidRuntime.PersistedSession(
                session: session,
                avdName: avdName,
                avdDirectory: avdDirectory,
                avdHome: avdHome,
                userHome: userHome,
                runtimeDirectory: runtimeDirectory,
                adbServerPort: session.adbServerPort,
                imageDirectory: base.appendingPathComponent("image", isDirectory: true),
                imagePackage: "system-images;android-36;meomeo;arm64-v8a",
                sdkRoot: base.appendingPathComponent("sdk", isDirectory: true),
                adbPath: base.appendingPathComponent("sdk/platform-tools/adb"),
                processUID: 501,
                processStartSignature: "Sun Oct 18 00:00:00 2026",
                enginePath: base.appendingPathComponent("sdk/emulator/emulator")
            )
        }

        func remove() {
            try? FileManager.default.removeItem(at: base)
        }
    }
}
