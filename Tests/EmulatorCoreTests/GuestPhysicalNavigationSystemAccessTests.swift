import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

/// A narrow fake for the system-access wrapper. It models only the ADB
/// identity and physical-navigation commands used by this policy, including
/// the protected property that is hidden from the initial shell identity.
private actor PhysicalNavigationSystemAccessFixtureRunner: ADBProcessRunner {
    private let bootID = "physical-navigation-system-access-fixture"
    private let failNavigation: Bool
    private let holdNavigationFailure: Bool

    private var uid: Int
    private var commands: [String] = []
    private var qemuPropertyReads: [String] = []
    private var navigationFailureStarted = false
    private var navigationFailureWaiter: CheckedContinuation<Void, Never>?
    private var navigationFailureRelease: CheckedContinuation<Void, Never>?

    init(
        initialUID: Int,
        failNavigation: Bool = false,
        holdNavigationFailure: Bool = false
    ) {
        self.uid = initialUID
        self.failNavigation = failNavigation
        self.holdNavigationFailure = holdNavigationFailure
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        let command = arguments.last ?? ""
        commands.append(command)

        if command == "root" {
            uid = 0
            return ADBProcessResult(exitCode: 0, stdout: Data("restarting adbd as root\n".utf8))
        }
        if command == "unroot" {
            uid = 2_000
            return ADBProcessResult(exitCode: 0, stdout: Data("restarting adbd as non root\n".utf8))
        }
        if command.contains("'cat' '/proc/sys/kernel/random/boot_id'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("\(bootID)\n".utf8))
        }
        if command == "'id'" {
            let identityName = uid == 0 ? "root" : "shell"
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data("uid=\(uid)(\(identityName)) gid=\(uid)(\(identityName)) groups=\(uid)\n".utf8)
            )
        }
        if command == "'getprop'" {
            let adbdRoot = uid == 0 ? "1" : "0"
            let output = "[service.adb.root]: [\(adbdRoot)]\n[ro.debuggable]: [1]\n"
            return ADBProcessResult(exitCode: 0, stdout: Data(output.utf8))
        }
        if command.contains("'getprop' 'qemu.hw.mainkeys'") {
            let value = uid == 0 ? "1" : ""
            qemuPropertyReads.append(value)
            return ADBProcessResult(exitCode: 0, stdout: Data("\(value)\n".utf8))
        }
        if command.contains("'am' 'get-current-user'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("0\n".utf8))
        }
        if command.contains("'cmd' 'overlay' 'list'") {
            if failNavigation {
                navigationFailureStarted = true
                navigationFailureWaiter?.resume()
                navigationFailureWaiter = nil
                if holdNavigationFailure {
                    await withCheckedContinuation { continuation in
                        navigationFailureRelease = continuation
                    }
                }
                return ADBProcessResult(
                    exitCode: 1,
                    stderr: Data("fixture navigation lookup failed\n".utf8)
                )
            }
            return ADBProcessResult(
                exitCode: 0,
                stdout: Data("android\n[x] com.android.internal.systemui.navbar.threebutton\n[ ] com.android.internal.systemui.navbar.gestural\n".utf8)
            )
        }
        if command.contains("'cmd' 'overlay' 'lookup'") {
            if command.contains("config_navBarInteractionMode") {
                return ADBProcessResult(exitCode: 0, stdout: Data("0\n".utf8))
            }
            if command.contains("config_showNavigationBar") {
                return ADBProcessResult(exitCode: 0, stdout: Data("false\n".utf8))
            }
        }
        return ADBProcessResult(exitCode: 0)
    }

    func waitForNavigationFailureStart() async {
        if navigationFailureStarted { return }
        await withCheckedContinuation { continuation in
            navigationFailureWaiter = continuation
        }
    }

    func releaseNavigationFailure() {
        navigationFailureRelease?.resume()
        navigationFailureRelease = nil
    }

    func recordedCommands() -> [String] { commands }
    func qemuPropertyValues() -> [String] { qemuPropertyReads }
    func currentUID() -> Int { uid }
}

final class GuestPhysicalNavigationSystemAccessTests: XCTestCase {
    private let instanceID = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!
    private let sessionEpoch = UUID(uuidString: "B8D42B6D-2E96-4B4F-9A3C-8BFA8E64C76A")!

    private func client(
        runner: PhysicalNavigationSystemAccessFixtureRunner,
        bootID: String = "physical-navigation-system-access-fixture"
    ) async -> ADBClient {
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-physical-navigation-system-access",
            runner: runner,
            serverPort: 5057
        )
        await client.setSessionFence(MemorySessionFence(
            instanceID: instanceID,
            sessionEpoch: sessionEpoch,
            bootID: bootID,
            configRevision: 1
        ))
        return client
    }

    func testShellIdentityGainsProtectedPropertyThenRestoresAfterNavigation() async throws {
        let runner = PhysicalNavigationSystemAccessFixtureRunner(initialUID: 2_000)
        let client = await client(runner: runner)
        let initialProperty = try await client.getProperty("qemu.hw.mainkeys")
        XCTAssertNil(initialProperty)

        let result = try await GuestPhysicalNavigationPolicy().applyWithSystemAccess(
            to: client,
            instanceID: instanceID
        )

        XCTAssertEqual(result.usersChecked, [0])
        XCTAssertEqual(result.usersChanged, [])
        let propertyValues = await runner.qemuPropertyValues()
        let currentUID = await runner.currentUID()
        XCTAssertEqual(propertyValues, ["", "1"])
        XCTAssertEqual(currentUID, 2_000)

        let commands = await runner.recordedCommands()
        XCTAssertEqual(commands.filter { $0 == "root" }.count, 1)
        XCTAssertEqual(commands.filter { $0 == "unroot" }.count, 1)
    }

    func testAlreadyRootDoesNotIssueAdditionalADBIdentityChanges() async throws {
        let runner = PhysicalNavigationSystemAccessFixtureRunner(initialUID: 0)
        let client = await client(runner: runner)

        _ = try await GuestPhysicalNavigationPolicy().applyWithSystemAccess(
            to: client,
            instanceID: instanceID
        )

        let commands = await runner.recordedCommands()
        XCTAssertFalse(commands.contains("root"))
        XCTAssertFalse(commands.contains("unroot"))
        let currentUID = await runner.currentUID()
        let propertyValues = await runner.qemuPropertyValues()
        XCTAssertEqual(currentUID, 0)
        XCTAssertEqual(propertyValues, ["1"])
    }

    func testSessionChangeBeforeFailureCleanupDoesNotUnrootReplacementGuest() async throws {
        let runner = PhysicalNavigationSystemAccessFixtureRunner(
            initialUID: 2_000,
            failNavigation: true,
            holdNavigationFailure: true
        )
        let client = await client(runner: runner)
        let operation = Task {
            try await GuestPhysicalNavigationPolicy().applyWithSystemAccess(
                to: client,
                instanceID: instanceID
            )
        }

        await runner.waitForNavigationFailureStart()
        let replacementInstanceID = UUID(uuidString: "0B9F5DE2-4AA3-4A2C-9D15-7A79C0A9659F")!
        await client.setSessionFence(MemorySessionFence(
            instanceID: replacementInstanceID,
            sessionEpoch: UUID(),
            bootID: "replacement-guest-boot",
            configRevision: 1
        ))
        await runner.releaseNavigationFailure()

        do {
            _ = try await operation.value
            XCTFail("The navigation fixture must fail before cleanup.")
        } catch {
            // Preserve the original navigation error; cleanup is best effort
            // and must stop at the changed fence.
        }

        let commands = await runner.recordedCommands()
        XCTAssertEqual(commands.filter { $0 == "root" }.count, 1)
        XCTAssertFalse(commands.contains("unroot"))
        let currentUID = await runner.currentUID()
        XCTAssertEqual(currentUID, 0)
    }
}
