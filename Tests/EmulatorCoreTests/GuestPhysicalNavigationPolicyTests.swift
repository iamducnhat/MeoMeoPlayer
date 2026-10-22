import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

private actor PhysicalNavigationFixtureRunner: ADBProcessRunner {
    private var mode: Int
    private var threeButtonEnabled: Bool
    private let threeButtonAvailable: Bool
    private var gesturalEnabled: Bool
    private var commands: [String] = []

    init(
        mode: Int,
        threeButtonEnabled: Bool,
        threeButtonAvailable: Bool = true,
        gesturalEnabled: Bool = true
    ) {
        self.mode = mode
        self.threeButtonEnabled = threeButtonEnabled
        self.threeButtonAvailable = threeButtonAvailable
        self.gesturalEnabled = gesturalEnabled
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        let command = arguments.last ?? ""
        commands.append(command)

        if command.contains("'cat' '/proc/sys/kernel/random/boot_id'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("physical-navigation-fixture\n".utf8))
        }
        if command.contains("'am' 'get-current-user'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("0\n".utf8))
        }
        if command.contains("'getprop' 'qemu.hw.mainkeys'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("1\n".utf8))
        }
        if command.contains("'cmd' 'overlay' 'lookup'") {
            if command.contains("config_navBarInteractionMode") {
                return ADBProcessResult(exitCode: 0, stdout: Data("\(mode)\n".utf8))
            }
            if command.contains("config_showNavigationBar") {
                return ADBProcessResult(exitCode: 0, stdout: Data("false\n".utf8))
            }
        }
        if command.contains("'cmd' 'overlay' 'list'") {
            let status = threeButtonEnabled ? "[x]" : "[ ]"
            let gesturalStatus = gesturalEnabled ? "[x]" : "[ ]"
            var output = "android\n\(gesturalStatus) com.android.internal.systemui.navbar.gestural\n"
            if threeButtonAvailable {
                output += "\(status) com.android.internal.systemui.navbar.threebutton\n"
            }
            return ADBProcessResult(exitCode: 0, stdout: Data(output.utf8))
        }
        if command.contains("'cmd' 'overlay' 'enable-exclusive'") {
            threeButtonEnabled = true
            gesturalEnabled = false
            mode = 0
            return ADBProcessResult(exitCode: 0, stdout: Data("\n".utf8))
        }
        return ADBProcessResult(exitCode: 0)
    }

    func recordedCommands() -> [String] {
        commands
    }
}

final class GuestPhysicalNavigationPolicyTests: XCTestCase {
    private let instanceID = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!
    private let sessionEpoch = UUID(uuidString: "B8D42B6D-2E96-4B4F-9A3C-8BFA8E64C76A")!

    func testParsesAOSPNavigationResourceAndRejectsAmbiguousOutput() {
        XCTAssertEqual(GuestPhysicalNavigationPolicy.navigationMode(from: "0\n"), 0)
        XCTAssertEqual(GuestPhysicalNavigationPolicy.navigationMode(from: "2\n"), 2)
        XCTAssertNil(GuestPhysicalNavigationPolicy.navigationMode(from: "0\n1\n"))
        XCTAssertNil(GuestPhysicalNavigationPolicy.navigationMode(from: "3\n"))
        XCTAssertEqual(GuestPhysicalNavigationPolicy.booleanResourceValue(from: "false\n"), false)
        XCTAssertEqual(GuestPhysicalNavigationPolicy.booleanResourceValue(from: "true\n"), true)
        XCTAssertNil(GuestPhysicalNavigationPolicy.booleanResourceValue(from: "false\ntrue\n"))
    }

    func testOverlayAvailabilityRequiresExactAOSPPackageLine() {
        let overlays = """
        android
        [x] com.android.internal.systemui.navbar.gestural
        [ ] com.android.internal.systemui.navbar.threebutton
        [x] com.android.internal.systemui.navbar.threebutton.extra
        [x] org.example.com.android.internal.systemui.navbar.threebutton
        """
        let package = GuestPhysicalNavigationPolicy.threeButtonOverlayPackage
        XCTAssertTrue(GuestPhysicalNavigationPolicy.hasAvailableOverlay(named: package, in: overlays))
        XCTAssertFalse(GuestPhysicalNavigationPolicy.isEnabledOverlay(named: package, in: overlays))
        XCTAssertTrue(GuestPhysicalNavigationPolicy.isEnabledOverlay(
            named: package,
            in: overlays.replacingOccurrences(of: "[ ] " + package, with: "[x] " + package)
        ))
        XCTAssertFalse(GuestPhysicalNavigationPolicy.hasAvailableOverlay(
            named: package,
            in: "android\n[x] com.android.internal.systemui.navbar.threebutton extra\n"
        ))
    }

    func testMigratesNonZeroModeWithExactExclusiveThreeButtonCommand() async throws {
        let runner = PhysicalNavigationFixtureRunner(mode: 2, threeButtonEnabled: false)
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-physical-navigation",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(MemorySessionFence(
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: "physical-navigation-fixture",
            configRevision: 1
        ))

        let result = try await GuestPhysicalNavigationPolicy().apply(to: client, instanceID: instanceID)
        XCTAssertEqual(result.usersChecked, [0])
        XCTAssertEqual(result.usersChanged, [0])
        let commands = await runner.recordedCommands()
        XCTAssertTrue(commands.contains {
            $0.contains("'cmd' 'overlay' 'enable-exclusive' '--user' '0' '--category' 'com.android.internal.systemui.navbar.threebutton'")
        })
    }

    func testModeZeroWithCleanBaseConfigurationDoesNotIssueOverlayMutation() async throws {
        let runner = PhysicalNavigationFixtureRunner(
            mode: 0,
            threeButtonEnabled: true,
            gesturalEnabled: false
        )
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-physical-navigation",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(MemorySessionFence(
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: "physical-navigation-fixture",
            configRevision: 1
        ))

        let result = try await GuestPhysicalNavigationPolicy().apply(to: client, instanceID: instanceID)
        XCTAssertEqual(result.usersChecked, [0])
        XCTAssertEqual(result.usersChanged, [])
        let commands = await runner.recordedCommands()
        XCTAssertFalse(commands.contains { $0.contains("'cmd' 'overlay' 'enable-exclusive'") })
    }

    func testModeZeroWithStaleGesturalOverlaySelectsThreeButton() async throws {
        let runner = PhysicalNavigationFixtureRunner(
            mode: 0,
            threeButtonEnabled: true,
            gesturalEnabled: true
        )
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-physical-navigation",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(MemorySessionFence(
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: "physical-navigation-fixture",
            configRevision: 1
        ))

        let result = try await GuestPhysicalNavigationPolicy().apply(to: client, instanceID: instanceID)
        XCTAssertEqual(result.usersChanged, [0])
        let commands = await runner.recordedCommands()
        XCTAssertTrue(commands.contains {
            $0.contains("'cmd' 'overlay' 'enable-exclusive' '--user' '0' '--category' 'com.android.internal.systemui.navbar.threebutton'")
        })
    }

    func testModeZeroWithAvailableButUnselectedThreeButtonSelectsIt() async throws {
        let runner = PhysicalNavigationFixtureRunner(
            mode: 0,
            threeButtonEnabled: false,
            gesturalEnabled: false
        )
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-physical-navigation",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(MemorySessionFence(
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: "physical-navigation-fixture",
            configRevision: 1
        ))

        let result = try await GuestPhysicalNavigationPolicy().apply(to: client, instanceID: instanceID)
        XCTAssertEqual(result.usersChanged, [0])
    }

    func testModeZeroWithStaleGesturalOverlayBlocksWithoutThreeButtonPackage() async throws {
        let runner = PhysicalNavigationFixtureRunner(
            mode: 0,
            threeButtonEnabled: false,
            threeButtonAvailable: false,
            gesturalEnabled: true
        )
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-physical-navigation",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(MemorySessionFence(
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: "physical-navigation-fixture",
            configRevision: 1
        ))

        do {
            _ = try await GuestPhysicalNavigationPolicy().apply(to: client, instanceID: instanceID)
            XCTFail("An active gestural overlay without the known physical-navigation overlay must block startup.")
        } catch let OrbitError.message(message) {
            XCTAssertTrue(message.contains("active AOSP gestural navigation overlay"))
            XCTAssertTrue(message.contains("three-button navigation overlay is unavailable"))
        }
    }

    func testMissingThreeButtonOverlayBlocksNonZeroModeWithoutGuessing() async throws {
        let runner = PhysicalNavigationFixtureRunner(
            mode: 2,
            threeButtonEnabled: false,
            threeButtonAvailable: false
        )
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-physical-navigation",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(MemorySessionFence(
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: "physical-navigation-fixture",
            configRevision: 1
        ))

        do {
            _ = try await GuestPhysicalNavigationPolicy().apply(to: client, instanceID: instanceID)
            XCTFail("A non-zero navigation mode without the known AOSP overlay must block startup.")
        } catch let OrbitError.message(message) {
            XCTAssertTrue(message.contains("three-button navigation overlay is unavailable"))
        }
        let commands = await runner.recordedCommands()
        XCTAssertFalse(commands.contains { $0.contains("'cmd' 'overlay' 'enable-exclusive'") })
    }
}
