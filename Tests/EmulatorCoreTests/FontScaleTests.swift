import Foundation
import XCTest
@testable import EmulatorCore
import EmulatorPlatform

private actor FontScaleADBFixtureRunner: ADBProcessRunner {
    private var results: [ADBProcessResult]
    private var recordedArguments: [[String]] = []

    init(results: [ADBProcessResult]) {
        self.results = results
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        recordedArguments.append(arguments)
        guard results.isEmpty == false else {
            return ADBProcessResult(exitCode: 0)
        }
        return results.removeFirst()
    }

    func calls() -> [[String]] {
        recordedArguments
    }
}

final class FontScaleTests: XCTestCase {
    func testFontScaleRangeIsExplicitAndDoesNotSilentlyClamp() {
        XCTAssertEqual(DeviceConfiguration.defaultFontScale, 1.0)
        XCTAssertEqual(DeviceConfiguration.fontScaleRange, 0.85...2.0)
        XCTAssertEqual(DeviceConfiguration.fontScaleLabel(1.75), "175%")
        XCTAssertEqual(DeviceConfiguration.serializedFontScale(1.75), "1.75")

        for value in [0.849, 2.001, Double.nan, Double.infinity, -Double.infinity] {
            var configuration = DeviceConfiguration()
            configuration.fontScale = value
            XCTAssertTrue(
                configuration.validationErrors().contains {
                    if case let .invalidValue(field, _, _) = $0 { return field == .fontScale }
                    return false
                },
                "Expected \(value) to be rejected without clamping"
            )
        }
    }

    func testFontScaleIsPersistedAndLegacyProfilesDefaultToAndroidDefault() throws {
        var configuration = DeviceConfiguration()
        configuration.fontScale = 1.75

        let encoded = try JSONEncoder().encode(configuration)
        let current = try JSONDecoder().decode(DeviceConfiguration.self, from: encoded)
        XCTAssertEqual(current.fontScale, 1.75, accuracy: 0.0001)

        var legacyObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        legacyObject.removeValue(forKey: "fontScale")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let legacy = try JSONDecoder().decode(DeviceConfiguration.self, from: legacyData)
        XCTAssertEqual(legacy.fontScale, DeviceConfiguration.defaultFontScale, accuracy: 0.0001)
    }

    func testFontScaleChangeIsStoppedOnly() throws {
        var changed = DeviceConfiguration()
        changed.fontScale = 1.5
        XCTAssertEqual(changed.changedFields(from: DeviceConfiguration()), [.fontScale])
        XCTAssertTrue(DeviceConfigurationField.fontScale.requiresStopped)

        XCTAssertThrowsError(try changed.validateChange(from: DeviceConfiguration(), phase: .running)) { error in
            guard case let DeviceConfigurationValidationError.requiresStopped(fields, phase) = error else {
                return XCTFail("Expected a stopped-only font-scale change, got \(error)")
            }
            XCTAssertEqual(fields, [.fontScale])
            XCTAssertEqual(phase, .running)
        }
    }

    func testApplySystemFontScaleUsesPrivateADBAndReadback() async throws {
        let runner = FontScaleADBFixtureRunner(results: [
            ADBProcessResult(exitCode: 0),
            ADBProcessResult(exitCode: 0, stdout: Data("1.75\n".utf8)),
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        let applied = try await client.applySystemFontScale(1.75)
        XCTAssertEqual(applied, 1.75, accuracy: 0.0001)

        let calls = await runner.calls()
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(Array(calls[0].prefix(6)), ["-H", "127.0.0.1", "-P", "5049", "-s", "emulator-5598"])
        XCTAssertEqual(calls[0].last, "'settings' '--user' '0' 'put' 'system' 'font_scale' '1.75'")
        XCTAssertEqual(calls[1].last, "'settings' '--user' '0' 'get' 'system' 'font_scale'")
    }

    func testApplySystemFontScaleRejectsInvalidInputBeforeADB() async {
        let runner = FontScaleADBFixtureRunner(results: [])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        do {
            _ = try await client.applySystemFontScale(2.01)
            XCTFail("A value above the supported range must be rejected before adb")
        } catch let error as ADBClientError {
            XCTAssertEqual(error, .invalidArgument(name: "fontScale"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let calls = await runner.calls()
        XCTAssertTrue(calls.isEmpty)
    }

    func testApplySystemFontScaleRejectsUntrustedReadback() async throws {
        let runner = FontScaleADBFixtureRunner(results: [
            ADBProcessResult(exitCode: 0),
            ADBProcessResult(exitCode: 0, stdout: Data("1.50\n".utf8)),
        ])
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture-not-executed/adb"),
            serial: "emulator-5598",
            runner: runner,
            serverPort: 5049
        )

        do {
            _ = try await client.applySystemFontScale(1.75)
            XCTFail("A mismatched provider readback must not be accepted")
        } catch let error as ADBClientError {
            guard case let .fontScaleReadbackMismatch(requested, observed) = error else {
                return XCTFail("Expected a font-scale readback error, got \(error)")
            }
            XCTAssertEqual(requested, 1.75, accuracy: 0.0001)
            XCTAssertEqual(observed, "1.50")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
