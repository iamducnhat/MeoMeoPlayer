import Foundation
import XCTest
@testable import EmulatorPlatform

final class ADBStartupPolicyTests: XCTestCase {
    func testPreflightLoadsOnlyVersionWithSelectedChildEnvironment() async throws {
        try await withExecutable("""
        [ "$#" = 1 ] && [ "$1" = version ] || exit 2
        [ "$MEOMEO_ADB_PREFLIGHT_TEST" = selected ] || exit 3
        printf 'Android Debug Bridge version 1.0.41\nVersion test\n'
        """) { adb in
            try await ADBStartupPolicy.validateExecutable(adb: adb, environment: ["MEOMEO_ADB_PREFLIGHT_TEST": "selected"])
        }
    }

    func testPreflightRejectsFailureEvenWithPlausibleVersion() async throws {
        try await withExecutable("printf 'Android Debug Bridge version 1.0.41\\n'; exit 7") { adb in
            do {
                try await ADBStartupPolicy.validateExecutable(adb: adb, environment: [:])
                XCTFail("A failing executable must not reach server startup.")
            } catch { }
        }
    }

    func testPreflightRejectsUnrecognizedOutput() async throws {
        try await withExecutable("printf 'unrelated executable\\n'") { adb in
            do {
                try await ADBStartupPolicy.validateExecutable(adb: adb, environment: [:])
                XCTFail("Unexpected executable output must fail validation.")
            } catch { }
        }
    }

    private func withExecutable(_ body: String, operation: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-adb-preflight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let adb = directory.appendingPathComponent("adb")
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: adb)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        try await operation(adb)
    }
}
