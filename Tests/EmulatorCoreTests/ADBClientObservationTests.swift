import Foundation
import XCTest
@testable import EmulatorPlatform

private actor ObservationPropertyFixtureRunner: ADBProcessRunner {
    private let getpropExecutableDirectory: URL?
    private let filteredProperties: String?
    private var recordedArguments: [[String]] = []
    private var lastFilteredOutput = Data()

    init(
        getpropExecutableDirectory: URL? = nil,
        filteredProperties: String? = nil
    ) {
        self.getpropExecutableDirectory = getpropExecutableDirectory
        self.filteredProperties = filteredProperties
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        recordedArguments.append(arguments)
        let command = arguments.last ?? ""
        if command.contains("grep -E") {
            if let getpropExecutableDirectory {
                let result = try runGuestScriptLocally(command, path: getpropExecutableDirectory)
                lastFilteredOutput = result.stdout
                return result
            }
            lastFilteredOutput = Data((filteredProperties ?? "").utf8)
            return ADBProcessResult(exitCode: 0, stdout: lastFilteredOutput)
        }
        switch command {
        case "'getprop'":
            // A legacy whole-table request would exceed the public 512 KiB cap.
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data(repeating: 0x78, count: 512 * 1024 + 1)
            )
        case "'id'":
            return ADBProcessResult(exitCode: 0, stdout: Data("uid=0(root) gid=0(root) groups=0(root)\n".utf8))
        case "'cat' '/proc/sys/kernel/random/boot_id'":
            return ADBProcessResult(exitCode: 0, stdout: Data("observation-boot\n".utf8))
        case "'wm' 'size'":
            return ADBProcessResult(exitCode: 0, stdout: Data("Physical size: 1280x720\n".utf8))
        default:
            return ADBProcessResult(exitCode: 0)
        }
    }

    func calls() -> [[String]] { recordedArguments }
    func filteredOutput() -> Data { lastFilteredOutput }

    private func runGuestScriptLocally(_ command: String, path: URL) throws -> ADBProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(path.path):/usr/bin:/bin"
        process.environment = environment

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        return ADBProcessResult(
            exitCode: process.terminationStatus,
            stdout: stdout.fileHandleForReading.readDataToEndOfFile(),
            stderr: stderr.fileHandleForReading.readDataToEndOfFile()
        )
    }
}

final class ADBClientObservationTests: XCTestCase {
    private func client(runner: ObservationPropertyFixtureRunner) -> ADBClient {
        ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5594",
            runner: runner,
            serverPort: 5067
        )
    }

    func testObservationFiltersAWhitelistAndPreservesEmptyVersusMissingFallbacks() async throws {
        let fixture = try makeGetpropFixture(script: #"""
            #!/bin/sh
            i=0
            while [ "$i" -lt 30000 ]; do
                printf '[vendor.long.unrelated.%s]: [irrelevant property data that exceeds the old 512 KiB transfer limit]\n' "$i"
                i=$((i + 1))
            done
            printf '[ro.product.model]: [Pixel QA]\n'
            printf '[ro.build.version.release]: [16]\n'
            printf '[ro.build.version.sdk]: [36]\n'
            printf '[ro.ril.oem.imei]: [fallback-imei]\n'
            printf '[ro.hardware.egl]: []\n'
            printf '[ro.hardware.vulkan]: [ANGLE Metal]\n'
            """#)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let runner = ObservationPropertyFixtureRunner(getpropExecutableDirectory: fixture)

        let observation = try await client(runner: runner).observation()

        XCTAssertEqual(observation.model, "Pixel QA")
        XCTAssertEqual(observation.androidVersion, "16")
        XCTAssertEqual(observation.sdkVersion, "36")
        // Missing persist.radio.imei falls back to ro.ril.oem.imei.
        XCTAssertEqual(observation.imei, "fallback-imei")
        // Present-but-empty ro.hardware.egl remains empty, matching the old
        // full dictionary lookup instead of falling through to Vulkan.
        XCTAssertEqual(observation.renderer, "")
        XCTAssertEqual(observation.rootUID, "0")
        XCTAssertEqual(observation.bootID, "observation-boot")
        XCTAssertEqual(observation.screenSize, "Physical size: 1280x720")

        let calls = await runner.calls()
        let filterCommand = try XCTUnwrap(calls.first { $0.last?.contains("grep -E") == true }?.last)
        let expectedKeys = [
            "ro.product.model",
            "ro.build.version.release",
            "ro.build.version.sdk",
            "persist.radio.imei",
            "ro.ril.oem.imei",
            "ro.hardware.egl",
            "ro.hardware.vulkan",
        ]
        for key in expectedKeys {
            XCTAssertTrue(
                filterCommand.contains(NSRegularExpression.escapedPattern(for: key)),
                "The guest-side whitelist should include \(key)."
            )
        }
        XCTAssertTrue(filterCommand.contains("property_status=$?"))
        XCTAssertTrue(filterCommand.contains("filter_status=$?"))
        XCTAssertFalse(calls.contains { $0.last == "'getprop'" })
        let filteredResponse = String(decoding: await runner.filteredOutput(), as: UTF8.self)
        XCTAssertLessThanOrEqual(filteredResponse.utf8.count, 64 * 1024)
        XCTAssertFalse(filteredResponse.contains("vendor.long.unrelated"))
    }

    func testObservationKeepsTheFilteredOutputBounded() async throws {
        let runner = ObservationPropertyFixtureRunner(
            filteredProperties: String(repeating: "x", count: 64 * 1024 + 1)
        )

        do {
            _ = try await client(runner: runner).observation()
            XCTFail("An oversized selected-property response must be rejected.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .outputLimitExceeded)
        } catch {
            XCTFail("Unexpected observation error: \(error)")
        }
    }

    func testObservationPropagatesGuestGetpropFailure() async throws {
        let fixture = try makeGetpropFixture(script: #"""
            #!/bin/sh
            printf 'getprop failed\n' >&2
            exit 23
            """#)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let runner = ObservationPropertyFixtureRunner(getpropExecutableDirectory: fixture)

        do {
            _ = try await client(runner: runner).observation()
            XCTFail("A failed getprop call must not become a successful empty observation.")
        } catch let error as ADBClientError {
            guard case .commandFailed(_, let exitCode, let stderr) = error else {
                return XCTFail("Expected the guest command failure, got \(error).")
            }
            XCTAssertEqual(exitCode, 23)
            XCTAssertTrue(stderr.contains("getprop failed"))
        } catch {
            XCTFail("Unexpected observation error: \(error)")
        }
    }

    private func makeGetpropFixture(script: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adb-observation-getprop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("getprop")
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return root
    }

}
