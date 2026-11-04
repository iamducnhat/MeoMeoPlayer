import Foundation
import XCTest
@testable import EmulatorPlatform

private enum PackagePathFixtureError: Error, Equatable, Sendable {
    case transport
}

private actor PackagePathFixtureRunner: ADBProcessRunner {
    private let result: ADBProcessResult?
    private let failure: PackagePathFixtureError?
    private var recordedArguments: [[String]] = []

    init(result: ADBProcessResult) {
        self.result = result
        self.failure = nil
    }

    init(failure: PackagePathFixtureError) {
        self.result = nil
        self.failure = failure
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        recordedArguments.append(arguments)
        if let failure { throw failure }
        return result ?? ADBProcessResult(exitCode: 1)
    }

    func calls() -> [[String]] {
        recordedArguments
    }
}

final class ADBClientPackagePathTests: XCTestCase {
    private func client(runner: PackagePathFixtureRunner) -> ADBClient {
        ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5594",
            runner: runner,
            serverPort: 5067
        )
    }

    func testPackagePathReturnsOnePathForSuccessfulQuery() async throws {
        let runner = PackagePathFixtureRunner(
            result: ADBProcessResult(
                exitCode: 0,
                stdout: Data("package:/system/app/Example/Example.apk\n".utf8)
            )
        )
        let path = try await client(runner: runner).packagePath("com.example.app")

        XCTAssertEqual(path, "package:/system/app/Example/Example.apk")
        let calls = await runner.calls()
        XCTAssertEqual(calls.first?.last, "'pm' 'path' 'com.example.app'")
    }

    func testPackagePathReturnsNilForEmptyExitOneAbsence() async throws {
        let runner = PackagePathFixtureRunner(result: ADBProcessResult(exitCode: 1))

        let path = try await client(runner: runner).packagePath("com.example.app")

        XCTAssertNil(path)
    }

    func testPackagePathRejectsExitOneWithOutput() async throws {
        let runner = PackagePathFixtureRunner(
            result: ADBProcessResult(
                exitCode: 1,
                stdout: Data("package not found\n".utf8)
            )
        )

        do {
            _ = try await client(runner: runner).packagePath("com.example.app")
            XCTFail("Nonempty exit-one output must not be treated as absence.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .invalidOutput)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPackagePathRejectsSuccessfulQueryWithMultiplePaths() async throws {
        let runner = PackagePathFixtureRunner(
            result: ADBProcessResult(
                exitCode: 0,
                stdout: Data("package:/system/app/Example/base.apk\npackage:/system/app/Example/config.apk\n".utf8)
            )
        )

        do {
            _ = try await client(runner: runner).packagePath("com.example.app")
            XCTFail("A typed single-path query must reject multiple output lines.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .invalidOutput)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPackagePathRejectsOtherExitCodes() async throws {
        let runner = PackagePathFixtureRunner(
            result: ADBProcessResult(
                exitCode: 7,
                stderr: Data("transport failed\n".utf8)
            )
        )

        do {
            _ = try await client(runner: runner).packagePath("com.example.app")
            XCTFail("An exit code other than zero or one must fail.")
        } catch let error as ADBClientError {
            XCTAssertEqual(
                error,
                .commandFailed(
                    arguments: ["shell", "'pm' 'path' 'com.example.app'"],
                    exitCode: 7,
                    stderr: "transport failed\n"
                )
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPackagePathPropagatesTransportFailure() async throws {
        let runner = PackagePathFixtureRunner(failure: .transport)

        do {
            _ = try await client(runner: runner).packagePath("com.example.app")
            XCTFail("A transport failure must not become package absence.")
        } catch let error as PackagePathFixtureError {
            XCTAssertEqual(error, .transport)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPackagePathPreservesOutputLimit() async throws {
        let runner = PackagePathFixtureRunner(
            result: ADBProcessResult(
                exitCode: 0,
                stdout: Data("package:/system/app/Example/Example.apk\n".utf8)
            )
        )

        do {
            _ = try await client(runner: runner).packagePath("com.example.app", maxOutputBytes: 8)
            XCTFail("The bounded query must reject output above its cap.")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .outputLimitExceeded)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
