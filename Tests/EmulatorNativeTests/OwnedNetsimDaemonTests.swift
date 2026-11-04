import Foundation
import XCTest
@testable import EmulatorPlatform

#if canImport(Darwin)
import Darwin
#endif

/// Focused ownership tests for the process that QEMU launches outside its
/// own process lifetime. The fixture uses a copied system `sleep` binary named
/// `netsimd`; it exercises the same bounded `ps` identity path without
/// starting the Android engine.
final class OwnedNetsimDaemonTests: XCTestCase {
    func testCaptureRejectsPIDThatDoesNotMatchExpectedNetsimdBinary() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let owned = try ProcessRunner.launch(
            executable: fixture.netsimdURL,
            arguments: ["30"]
        )
        let unrelated = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"]
        )
        defer {
            owned.requestTerminate()
            unrelated.requestTerminate()
        }

        try fixture.writeIni(pid: unrelated.processID)
        do {
            _ = try await OwnedNetsimDaemon.capture(
                namespaceURL: fixture.namespaceURL,
                expectedExecutableURL: fixture.netsimdURL,
                timeout: 2
            )
            XCTFail("A PID whose executable is not the selected netsimd must be rejected")
        } catch let error as OwnedNetsimDaemon.CaptureError {
            guard case .invalidProcess = error else {
                XCTFail("Unexpected netsimd capture refusal: \(error)")
                return
            }
        }

        XCTAssertTrue(unrelated.isRunning, "Rejecting a mismatched PID must not signal the unrelated process")
        XCTAssertTrue(owned.isRunning, "Rejecting the ini must not signal the real netsimd candidate")
        _ = await owned.terminateAndDrain(grace: 1)
        _ = await unrelated.terminateAndDrain(grace: 1)
    }

    func testCleanupKillsOnlyCapturedDaemonAndRemovesExactIni() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        // Run the daemon outside the XCTest process so a normal SIGTERM is
        // observed as a real process disappearance rather than a child that
        // is waiting for the test harness to reap it.
        let ownedPID = try await fixture.launchDetachedNetsimd()
        let unrelated = try ProcessRunner.launch(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"]
        )
        defer {
            fixture.terminate(ownedPID)
            unrelated.requestTerminate()
        }

        try fixture.writeIni(pid: ownedPID)
        let captured = try await OwnedNetsimDaemon.capture(
            namespaceURL: fixture.namespaceURL,
            expectedExecutableURL: fixture.netsimdURL,
            timeout: 2
        )
        let daemon = try XCTUnwrap(captured)

        let report = await daemon.cleanup(terminationGrace: 1, forcedTerminationGrace: 1)
        XCTAssertTrue(report.processGone)
        XCTAssertTrue(report.iniRemoved)
        let reportError = report.error ?? "none"
        XCTAssertFalse(
            report.forced,
            "A normal SIGTERM cleanup must not claim forced termination (error=\(reportError), processGone=\(report.processGone), signalAttempted=\(report.signalAttempted))"
        )
        XCTAssertTrue(report.signalAttempted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.iniURL.path))
        XCTAssertTrue(unrelated.isRunning, "Cleanup must never signal another PID")
        _ = await unrelated.terminateAndDrain(grace: 1)
    }

    func testCaptureRejectsSymlinkedNetsimIni() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let owned = try ProcessRunner.launch(
            executable: fixture.netsimdURL,
            arguments: ["30"]
        )
        defer { owned.requestTerminate() }

        let outside = fixture.rootURL.appendingPathComponent("outside.ini")
        try Data("pid=\(owned.processID)\ngrpc.port=6550\n".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: fixture.iniURL, withDestinationURL: outside)

        do {
            _ = try await OwnedNetsimDaemon.capture(
                namespaceURL: fixture.namespaceURL,
                expectedExecutableURL: fixture.netsimdURL,
                timeout: 2
            )
            XCTFail("A symlinked netsim.ini must be rejected")
        } catch let error as OwnedNetsimDaemon.CaptureError {
            guard case .invalidIni = error else {
                XCTFail("Unexpected symlink refusal: \(error)")
                return
            }
        }
        _ = await owned.terminateAndDrain(grace: 1)
    }

    func testCleanupRefusesReplacedIniBeforeSignallingCapturedPID() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let owned = try ProcessRunner.launch(
            executable: fixture.netsimdURL,
            arguments: ["30"]
        )
        defer { owned.requestTerminate() }

        try fixture.writeIni(pid: owned.processID)
        let captured = try await OwnedNetsimDaemon.capture(
            namespaceURL: fixture.namespaceURL,
            expectedExecutableURL: fixture.netsimdURL,
            timeout: 2
        )
        let daemon = try XCTUnwrap(captured)

        let replacement = fixture.rootURL.appendingPathComponent("replacement.ini")
        try Data("pid=\(owned.processID)\ngrpc.port=6551\n".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: fixture.iniURL)
        try FileManager.default.createSymbolicLink(at: fixture.iniURL, withDestinationURL: replacement)

        let report = await daemon.cleanup(terminationGrace: 0.2, forcedTerminationGrace: 0.2)
        XCTAssertFalse(report.processGone)
        XCTAssertFalse(report.iniRemoved)
        XCTAssertFalse(report.signalAttempted)
        XCTAssertTrue(owned.isRunning, "A replaced ini must prevent signalling the captured PID")
        _ = await owned.terminateAndDrain(grace: 1)
    }
}

private extension OwnedNetsimDaemonTests {
    struct Fixture {
        let rootURL: URL
        let privateWorkURL: URL
        let namespaceURL: URL
        let iniURL: URL
        let netsimdURL: URL
        let pidFileURL: URL

        init() throws {
            rootURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("owned-netsimd-\(UUID().uuidString)", isDirectory: true)
            privateWorkURL = rootURL.appendingPathComponent("privatevalidationwork", isDirectory: true)
            namespaceURL = privateWorkURL.appendingPathComponent("netsim-private", isDirectory: true)
            iniURL = namespaceURL.appendingPathComponent("netsim.ini", isDirectory: false)
            netsimdURL = rootURL.appendingPathComponent("netsimd", isDirectory: false)
            pidFileURL = rootURL.appendingPathComponent("netsimd.pid", isDirectory: false)

            try FileManager.default.createDirectory(
                at: privateWorkURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.createDirectory(
                at: namespaceURL,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: "/bin/sleep"),
                to: netsimdURL
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: netsimdURL.path
            )

            // `/bin/sleep` is a platform-signed system binary. A byte-for-byte
            // copy keeps that platform signature, and macOS may asynchronously
            // SIGKILL the copy outside its system path (observed as `UE`),
            // racing the cleanup grace interval. Ad-hoc sign this private
            // fixture so it behaves as a normal test-owned executable while
            // preserving the exact path and process-identity checks under test.
            let signer = Process()
            signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signer.arguments = ["--force", "--sign", "-", netsimdURL.path]
            signer.standardOutput = FileHandle.nullDevice
            signer.standardError = FileHandle.nullDevice
            try signer.run()
            signer.waitUntilExit()
            guard signer.terminationStatus == 0 else {
                throw NSError(
                    domain: "OwnedNetsimDaemonTests",
                    code: Int(signer.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Could not ad-hoc sign the netsimd fixture"]
                )
            }
        }

        func writeIni(pid: Int32) throws {
            try Data("pid=\(pid)\ngrpc.port=6550\n".utf8).write(to: iniURL, options: [.atomic])
        }

        func launchDetachedNetsimd() async throws -> Int32 {
            let command = "\(netsimdURL.path) 30 >/dev/null 2>&1 & echo $! > \(pidFileURL.path)"
            let launcher = try ProcessRunner.launch(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", command]
            )
            let result = await launcher.result()
            guard result.status == 0 else {
                throw NSError(domain: "OwnedNetsimDaemonTests", code: Int(result.status))
            }
            let pidText = try String(contentsOf: pidFileURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pid = Int32(pidText), pid > 0 else {
                throw NSError(domain: "OwnedNetsimDaemonTests", code: 1)
            }
            return pid
        }

        func terminate(_ pid: Int32) {
#if canImport(Darwin)
            _ = Darwin.kill(pid, SIGTERM)
#else
            _ = kill(pid, SIGTERM)
#endif
        }

        func remove() {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }
}
