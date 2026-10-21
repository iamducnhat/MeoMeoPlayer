import Foundation
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

private actor LightweightProfileFixtureRunner: ADBProcessRunner {
    let packages = GuestLightweightPolicy.canonicalSafePackages
    var disabled: Set<String> = []
    let failDisablePackage: String?

    init(failDisablePackage: String? = nil) {
        self.failDisablePackage = failDisablePackage
    }

    func run(executable: URL, arguments: [String]) async throws -> ADBProcessResult {
        let command = arguments.last ?? ""
        if command.contains("'cat' '/proc/sys/kernel/random/boot_id'") {
            return ADBProcessResult(exitCode: 0, stdout: Data("boot-fixture\n".utf8))
        }
        if command.contains("'pm' 'list' 'packages'") {
            let values: Set<String>
            if command.contains("'-s'") {
                values = packages
            } else if command.contains("'-e'") {
                values = packages.subtracting(disabled)
            } else if command.contains("'-d'") {
                values = disabled
            } else {
                values = packages
            }
            let output = values.sorted().map { "package:\($0)" }.joined(separator: "\n") + "\n"
            return ADBProcessResult(exitCode: 0, stdout: Data(output.utf8))
        }
        if command.contains("'pm' 'disable-user'") {
            guard let package = packages.first(where: { command.contains("'\($0)'") }) else {
                return ADBProcessResult(exitCode: 1, stderr: Data("unknown package\n".utf8))
            }
            if package == failDisablePackage {
                return ADBProcessResult(exitCode: 1, stderr: Data("fixture failure\n".utf8))
            }
            disabled.insert(package)
            return ADBProcessResult(exitCode: 0, stdout: Data("Package \(package) new state: disabled-user\n".utf8))
        }
        if command.contains("'pm' 'enable'") {
            guard let package = packages.first(where: { command.contains("'\($0)'") }) else {
                return ADBProcessResult(exitCode: 1, stderr: Data("unknown package\n".utf8))
            }
            disabled.remove(package)
            return ADBProcessResult(exitCode: 0, stdout: Data("Package \(package) new state: enabled\n".utf8))
        }
        return ADBProcessResult(exitCode: 0)
    }

    func disabledPackages() -> Set<String> { disabled }
}

final class GuestLightweightProfileTests: XCTestCase {
    private let instanceID = UUID(uuidString: "B4BAE524-7B1C-4A9C-A46E-2E4D9BCE49F0")!

    private func policy() throws -> GuestLightweightPolicy {
        let safe = GuestLightweightPolicy.canonicalSafePackages.sorted().map {
            GuestLightweightPolicyEntry(packageNames: [$0])
        }
        let keep = GuestLightweightPolicyEntry(
            packageNames: [
                "com.android.vending",
                "com.google.android.gms",
                "com.google.android.gsf",
                "com.android.systemui",
                "com.android.providers.media"
            ]
        )
        let policy = GuestLightweightPolicy(
            profile: "gaming_4gb",
            coreKeep: [keep],
            safeDisableUser: safe
        )
        try policy.validate()
        return policy
    }

    private func client(runner: LightweightProfileFixtureRunner) async -> ADBClient {
        let client = ADBClient(
            adb: URL(fileURLWithPath: "/fixture/adb"),
            serial: "emulator-5554",
            runner: runner
        )
        await client.setSessionFence(
            MemorySessionFence(
                instanceID: instanceID,
                sessionEpoch: UUID(uuidString: "E5D15EE1-4A77-4A26-AC4D-6B1D7EF4C24D")!,
                bootID: "boot-fixture"
            )
        )
        return client
    }

    func testPolicyRequiresExactlyTheEightReviewedUserPackages() throws {
        let policy = try policy()
        XCTAssertEqual(Set(policy.safePackageNames), GuestLightweightPolicy.canonicalSafePackages)

        let unsafe = GuestLightweightPolicy(
            profile: "gaming_4gb",
            coreKeep: [GuestLightweightPolicyEntry(packageNames: ["com.android.providers.media"])],
            safeDisableUser: [GuestLightweightPolicyEntry(packageNames: ["com.android.providers.media"])]
        )
        XCTAssertThrowsError(try unsafe.validate())
    }

    func testBundledPolicyBytesMatchProductPolicyAndDecode() throws {
        // Keep the test tied to the checked-in product and app resources. The
        // integration harness may use either copy, but they must be byte-for-
        // byte identical so the receipt digest describes the policy that the
        // packaged app and the future guest image actually share.
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // EmulatorCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repository root
        let productURL = repositoryRoot
            .appendingPathComponent("GuestOS/device/meomeo/meomeo_arm64/lightweight-policy.json")
        let bundledURL = repositoryRoot
            .appendingPathComponent("Sources/OrbitApp/Resources/lightweight-policy.json")
        let productData = try Data(contentsOf: productURL)
        let bundledData = try Data(contentsOf: bundledURL)
        XCTAssertEqual(bundledData, productData, "the packaged policy copy must match the product policy")

        let decoded = try GuestLightweightPolicy.load(data: bundledData)
        XCTAssertEqual(Set(decoded.safePackageNames), GuestLightweightPolicy.canonicalSafePackages)
        XCTAssertTrue(decoded.protectedPackageNames.contains("com.google.android.gms"))
    }

    func testApplyRecordsOnlyEnabledPackagesAndRestoreUsesReceipt() async throws {
        let runner = LightweightProfileFixtureRunner()
        let client = await client(runner: runner)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lightweight-profile-\(UUID().uuidString)", isDirectory: true)
        let profile = try GuestLightweightProfile(policy: try policy(), receiptDirectory: directory)

        let applied = try await profile.apply(to: client, instanceID: instanceID)
        XCTAssertFalse(applied.alreadyApplied)
        XCTAssertEqual(Set(applied.changedPackages), GuestLightweightPolicy.canonicalSafePackages)
        let disabledAfterApply = await runner.disabledPackages()
        XCTAssertEqual(disabledAfterApply, GuestLightweightPolicy.canonicalSafePackages)

        let repeated = try await profile.apply(to: client, instanceID: instanceID)
        XCTAssertTrue(repeated.alreadyApplied)

        let restored = try await profile.restore(from: client, instanceID: instanceID)
        XCTAssertEqual(Set(restored.restoredPackages), GuestLightweightPolicy.canonicalSafePackages)
        let disabledAfterRestore = await runner.disabledPackages()
        XCTAssertTrue(disabledAfterRestore.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    func testFailedApplyRollsBackAndWritesFailedReceipt() async throws {
        let failedPackage = "com.android.contacts"
        let runner = LightweightProfileFixtureRunner(failDisablePackage: failedPackage)
        let client = await client(runner: runner)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lightweight-profile-failure-\(UUID().uuidString)", isDirectory: true)
        let profile = try GuestLightweightProfile(policy: try policy(), receiptDirectory: directory)

        do {
            _ = try await profile.apply(to: client, instanceID: instanceID)
            XCTFail("A failed package-manager mutation must not report success.")
        } catch let error as GuestLightweightProfileError {
            guard case .transactionFailed = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        let disabledAfterFailure = await runner.disabledPackages()
        XCTAssertTrue(disabledAfterFailure.isEmpty)
        let receiptURL = directory
            .appendingPathComponent(instanceID.uuidString, isDirectory: true)
            .appendingPathComponent(GuestLightweightProfile.receiptFilename)
        let data = try Data(contentsOf: receiptURL)
        let receipt = try JSONDecoder().decode(GuestLightweightProfileReceipt.self, from: data)
        XCTAssertEqual(receipt.status, .failed)
        XCTAssertFalse(receipt.changedPackages.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }
}
