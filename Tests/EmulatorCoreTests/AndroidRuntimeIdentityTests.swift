import EmulatorCore
@testable import EmulatorPlatform
import Foundation
import CryptoKit
import XCTest

final class AndroidRuntimeIdentityTests: XCTestCase {
    @MainActor
    func testProcessSnapshotUsesVerifiedExecutablePathWhenPSCommIsTruncated() throws {
        let engine = URL(fileURLWithPath: "/Users/nguyenducnhat/Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem/emulator/emulator")
        let avdName = "orbit_d53b5e9d29534c9faab02b74824b9e73"
        let truncatedComm = String(engine.path.prefix(15))
        let scanLine = "29222 501 Sun Oct 18 23:15:02 2026 \(truncatedComm) \(engine.path) -avd \(avdName) -qemu meomeoplayer.avd.home=/Users/nguyenducnhat/Library/Application Support/MeoMeoPlayer/Runtime/instances/D53B5E9D-2953-4C9F-AAB0-2B74824B9E73/avd-home"

        let scanSnapshot = try XCTUnwrap(AndroidRuntime.parseProcessSnapshot(scanLine))
        XCTAssertEqual(scanSnapshot.pid, 29222)
        XCTAssertEqual(scanSnapshot.uid, 501)
        XCTAssertEqual(scanSnapshot.executablePath.path, truncatedComm)
        XCTAssertTrue(scanSnapshot.arguments.contains(engine.path))

        // Per-PID verification supplies Darwin proc_pidpath separately. That
        // value is authoritative when the comm column was width-truncated.
        let perPIDLine = "29222 501 Sun Oct 18 23:15:02 2026 \(engine.path) -avd \(avdName) -qemu meomeoplayer.avd.home=/Users/nguyenducnhat/Library/Application Support/MeoMeoPlayer/Runtime/instances/D53B5E9D-2953-4C9F-AAB0-2B74824B9E73/avd-home"
        let verifiedSnapshot = try XCTUnwrap(
            AndroidRuntime.parseProcessSnapshot(perPIDLine, executablePath: engine)
        )
        XCTAssertEqual(verifiedSnapshot.executablePath.path, engine.standardizedFileURL.path)
        XCTAssertTrue(verifiedSnapshot.arguments.hasPrefix(engine.path))
        XCTAssertTrue(verifiedSnapshot.arguments.contains("-avd \(avdName)"))
        XCTAssertTrue(verifiedSnapshot.arguments.contains("meomeoplayer.avd.home="))
    }

    @MainActor
    func testSessionWrittenBeforeEngineSelectionRemainsReadable() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write(engineKeys: [:])
        let runtime = AndroidRuntime(baseDirectory: fixture.base)
        XCTAssertTrue(runtime.lingeringSessions.isEmpty,
                      "Persisted metadata must remain unverified until the async ownership scan completes.")
        XCTAssertTrue(runtime.discoverLingeringSessions().isEmpty)
        XCTAssertNil(runtime.engineIdentity(for: fixture.session))
    }

    @MainActor
    func testSourceEngineIdentitySurvivesAppRestartForBothMetadataSpellings() throws {
        for names in [["engine_path", "engine_sha256", "receipt_path"],
                      ["enginePath", "engineSHA256", "receiptPath"]] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            try fixture.write(engineKeys: [
                names[0]: fixture.engine.absoluteString,
                names[1]: String(repeating: "a", count: 64),
                names[2]: fixture.receipt.absoluteString,
            ])
            let reopened = AndroidRuntime(baseDirectory: fixture.base)
            let identity = try XCTUnwrap(reopened.engineIdentity(for: fixture.session))
            XCTAssertEqual(identity.enginePath, fixture.engine)
            XCTAssertEqual(identity.engineSHA256, String(repeating: "a", count: 64))
            XCTAssertEqual(identity.receiptPath, fixture.receipt)
        }
    }

    @MainActor
    func testObservedProcessExecutablePathRemainsSeparateFromSelectedLauncher() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let qemu = fixture.base.appendingPathComponent("managed/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless")
        try fixture.write(engineKeys: [
            "engine_path": fixture.engine.absoluteString,
            "process_executable_path": qemu.absoluteString,
        ])

        let runtime = AndroidRuntime(baseDirectory: fixture.base)
        let record = try XCTUnwrap(runtime.testPersistedSession(for: fixture.session.deviceID))
        XCTAssertEqual(record.enginePath?.standardizedFileURL.path, fixture.engine.standardizedFileURL.path)
        XCTAssertEqual(record.processExecutablePath?.standardizedFileURL.path, qemu.standardizedFileURL.path)
    }

    @MainActor
    func testNewSessionEpochCannotUsePreviousEngineIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write(engineKeys: ["engine_path": fixture.engine.absoluteString])
        let runtime = AndroidRuntime(baseDirectory: fixture.base)
        let differentEpoch = RuntimeSession(
            deviceID: fixture.session.deviceID,
            processID: fixture.session.processID,
            consolePort: fixture.session.consolePort,
            grpcPort: fixture.session.grpcPort,
            adbServerPort: fixture.session.adbServerPort,
            epoch: UUID(),
            startedAt: fixture.session.startedAt
        )
        XCTAssertNotNil(runtime.engineIdentity(for: fixture.session))
        XCTAssertNil(runtime.engineIdentity(for: differentEpoch))
        XCTAssertTrue(runtime.discoverLingeringSessions().isEmpty,
                      "A metadata fixture with a negative PID must never become an adopted process.")
    }

    @MainActor
    func testManagedDistributionIdentitySurvivesSessionMetadata() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let identity = AndroidRuntimeDistributionIdentity(
            releaseID: "2026.10.15",
            manifestSHA256: String(repeating: "a", count: 64),
            engineSHA256: String(repeating: "b", count: 64),
            adbSHA256: String(repeating: "c", count: 64),
            imageSHA256: String(repeating: "d", count: 64),
            packageRoot: fixture.base.appendingPathComponent("managed")
        )
        try fixture.write(engineKeys: [:], distribution: identity)
        let reopened = AndroidRuntime(baseDirectory: fixture.base)
        XCTAssertEqual(reopened.distributionIdentity(for: fixture.session), identity)
    }

    @MainActor
    func testLegacyDistributionIdentityDecodingDefaultsNativeTransportToFalse() throws {
        let json = Data("""
        {
          "release_id": "legacy",
          "manifest_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "engine_sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "adb_sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
          "image_sha256": "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
        }
        """.utf8)

        let identity = try JSONDecoder().decode(AndroidRuntimeDistributionIdentity.self, from: json)
        XCTAssertFalse(identity.nativeIOSurfaceTransportVerified)
        XCTAssertEqual(identity.inputDeviceContract, .stock)
    }

    @MainActor
    func testExplicitInputContractSurvivesSessionIdentityEncoding() throws {
        let identity = AndroidRuntimeDistributionIdentity(
            releaseID: "mixed-input",
            manifestSHA256: String(repeating: "a", count: 64),
            engineSHA256: String(repeating: "b", count: 64),
            adbSHA256: String(repeating: "c", count: 64),
            imageSHA256: String(repeating: "d", count: 64),
            inputDeviceContract: .explicitMixedInputV1
        )

        let roundTripped = try JSONDecoder().decode(
            AndroidRuntimeDistributionIdentity.self,
            from: JSONEncoder().encode(identity)
        )
        XCTAssertEqual(roundTripped, identity)
    }

    @MainActor
    func testNativeTransportOverridePrecedenceIsExplicitAndFailClosed() {
        XCTAssertTrue(
            AndroidRuntime.nativeIOSurfaceTransportEnabled(
                explicitOverride: "1",
                verifiedCapability: false
            )
        )
        XCTAssertFalse(
            AndroidRuntime.nativeIOSurfaceTransportEnabled(
                explicitOverride: "0",
                verifiedCapability: true
            )
        )
        XCTAssertTrue(
            AndroidRuntime.nativeIOSurfaceTransportEnabled(
                explicitOverride: nil,
                verifiedCapability: true
            )
        )
        XCTAssertFalse(
            AndroidRuntime.nativeIOSurfaceTransportEnabled(
                explicitOverride: nil,
                verifiedCapability: false
            )
        )
        XCTAssertFalse(
            AndroidRuntime.nativeIOSurfaceTransportEnabled(
                explicitOverride: "unexpected",
                verifiedCapability: false
            )
        )
    }

    @MainActor
    func testQALowRAMOverrideRequiresExactDeviceID() {
        let deviceID = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!
        let otherDeviceID = UUID(uuidString: "A53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!
        let key = AndroidRuntimeQALowRAMPolicy.environmentKey

        XCTAssertEqual(
            AndroidRuntimeQALowRAMPolicy.launchArguments(
                for: deviceID,
                environment: [:]
            ),
            [],
            "The QA selector must be opt-in and absent by default."
        )
        XCTAssertEqual(
            AndroidRuntimeQALowRAMPolicy.launchArguments(
                for: deviceID,
                environment: [key: "not-a-uuid"]
            ),
            [],
            "Malformed selectors must fail closed."
        )
        XCTAssertEqual(
            AndroidRuntimeQALowRAMPolicy.launchArguments(
                for: deviceID,
                environment: [key: otherDeviceID.uuidString]
            ),
            [],
            "A selector for another device must not affect this launch."
        )

        let matching = AndroidRuntimeQALowRAMPolicy.launchArguments(
            for: deviceID,
            environment: [key: deviceID.uuidString]
        )
#if DEBUG
        XCTAssertEqual(matching, ["-lowram"])
#else
        XCTAssertEqual(
            matching,
            [],
            "The QA memory-floor override must be compiled out of release builds."
        )
#endif
    }

    @MainActor
    func testManagedLaunchEnvironmentPinsPrivateADBEndpointForChildHelper() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        try await fixture.runtime.prepare(
            instance: fixture.instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: fixture.identity()
        )

        let selected = try fixture.runtime.testManagedLaunchEnvironment(
            sdk: fixture.sdk,
            instance: fixture.instance,
            adbServerPort: 5040
        )
        let selectedPort = try XCTUnwrap(selected["ANDROID_ADB_SERVER_PORT"])
        XCTAssertNotEqual(selectedPort, "5037")
        XCTAssertEqual(selected["ADB_LIBUSB"], "0")
        XCTAssertEqual(selected["ANDROID_ADB_SERVER_ADDRESS"], "127.0.0.1")
        XCTAssertEqual(
            selected["ADB_SERVER_SOCKET"],
            "tcp:127.0.0.1:\(selectedPort)"
        )
        XCTAssertNil(
            selected[AndroidRuntimeQALowRAMPolicy.environmentKey],
            "The host-only QA selector must not be added to the child launch environment."
        )

        // ProcessRunner.launch merges its per-child environment over the
        // caller's environment. Model a shell that has a stale default ADB
        // endpoint and verify that the managed launch contract wins without
        // mutating the host process environment.
        var inherited = ProcessInfo.processInfo.environment
        inherited["ADB_SERVER_SOCKET"] = "tcp:127.0.0.1:5037"
        inherited["ANDROID_ADB_SERVER_PORT"] = "5037"
        inherited["ANDROID_ADB_SERVER_ADDRESS"] = "10.0.0.7"
        inherited["ADB_LIBUSB"] = "1"
        let resolved = inherited.merging(selected) { _, managed in managed }

        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            environment: resolved,
            timeout: 3
        )
        XCTAssertEqual(result.status, 0)
        let childEnvironment = Dictionary(
            uniqueKeysWithValues: result.stdoutText
                .split(separator: "\n")
                .compactMap { line -> (String, String)? in
                    guard let separator = line.firstIndex(of: "=") else { return nil }
                    return (
                        String(line[..<separator]),
                        String(line[line.index(after: separator)...])
                    )
                }
        )
        XCTAssertEqual(childEnvironment["ANDROID_ADB_SERVER_PORT"], selectedPort)
        XCTAssertEqual(childEnvironment["ANDROID_ADB_SERVER_ADDRESS"], "127.0.0.1")
        XCTAssertEqual(childEnvironment["ADB_SERVER_SOCKET"], "tcp:127.0.0.1:\(selectedPort)")
        XCTAssertEqual(childEnvironment["ADB_LIBUSB"], "0")
    }

    @MainActor
    func testVerifiedDistributionIdentityUsesInventoryDigestUntilRuntimeValidation() throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        let before = fixture.verified.runtimeDistributionIdentity
        let adbEntry = try XCTUnwrap(
            fixture.verified.manifest.files.first {
                $0.path == "platform-tools/adb" && $0.kind == .regular
            }
        )
        XCTAssertEqual(before.adbSHA256, adbEntry.sha256)
        XCTAssertEqual(before.imageSHA256, fixture.imageInventorySHA256)

        // Identity is a snapshot of the already-verified inventory. Mutating
        // the file must not make a SwiftUI availability read hash it again;
        // the runtime validator remains responsible for rejecting the package.
        var changedADB = try Data(contentsOf: fixture.sdk.adb)
        changedADB[0] ^= 0xff
        try changedADB.write(to: fixture.sdk.adb, options: .atomic)
        XCTAssertEqual(fixture.verified.runtimeDistributionIdentity, before)

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.sdk.root)) { error in
            guard case ManagedAndroidSystemError.hashMismatch(path: "platform-tools/adb", _, _) = error else {
                return XCTFail("Expected the loader to reject the mutated ADB, got \(error)")
            }
        }
    }

    @MainActor
    func testManagedProcessExecutableFenceBindsInventoryQEMUAndRejectsSameNamedOutsidePath() throws {
        let fixture = try ManagedPrepareFixture(includeQEMUExecutables: true)
        defer { fixture.remove() }

        let allowed = try fixture.runtime.testVerifiedProcessExecutablePaths(
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: fixture.identity()
        )
        let launcher = fixture.sdk.emulator.standardizedFileURL
        let qemu = fixture.sdk.root
            .appendingPathComponent("emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless")
            .standardizedFileURL
        XCTAssertTrue(allowed.contains(launcher))
        XCTAssertTrue(allowed.contains(qemu), "The package-inventory QEMU path must be accepted after launcher exec.")
        XCTAssertTrue(
            AndroidRuntime.testManagedExecutableTransitionRequired(
                distribution: fixture.identity(),
                launcher: launcher,
                observed: launcher
            ),
            "A managed launcher's first image must be re-observed before metadata publication."
        )
        XCTAssertFalse(
            AndroidRuntime.testManagedExecutableTransitionRequired(
                distribution: fixture.identity(),
                launcher: launcher,
                observed: qemu
            ),
            "An already observed exact QEMU image does not need a launcher transition retry."
        )
        XCTAssertFalse(
            AndroidRuntime.testManagedExecutableTransitionRequired(
                distribution: nil,
                launcher: launcher,
                observed: launcher
            ),
            "Unmanaged/test launchers retain the original single ownership observation."
        )

        let unrelated = fixture.base
            .appendingPathComponent("qemu-system-aarch64-headless")
            .standardizedFileURL
        XCTAssertFalse(allowed.contains(unrelated), "A matching basename outside the selected package must not pass ownership.")

        // The allowed path is also content-bound. A post-verification change
        // to the selected QEMU must fail closed before ProcessRunner.launch.
        try Data("mutated-qemu".utf8).write(to: qemu, options: .atomic)
        XCTAssertThrowsError(
            try fixture.runtime.testVerifiedProcessExecutablePaths(
                sdk: fixture.sdk,
                image: fixture.image,
                distribution: fixture.identity()
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("process executable"))
        }
    }

    @MainActor
    func testManagedExecutableTransitionRequiresStableProcessIdentity() {
        let avdHome = URL(fileURLWithPath: "/tmp/meomeo-runtime/avd home")
        let replacementHome = URL(fileURLWithPath: "/tmp/meomeo-runtime/replacement avd home")

        XCTAssertTrue(
            AndroidRuntime.testProcessOwnershipIdentityMatchesAcrossExecutableTransition(
                initialPID: 4321,
                initialUID: 501,
                initialStartSignature: "Mon Oct 19 19:40:04 2026",
                initialAVDHome: avdHome,
                currentPID: 4321,
                currentUID: 501,
                currentStartSignature: "Mon Oct 19 19:40:04 2026",
                currentAVDHome: avdHome
            ),
            "The launcher-to-QEMU exec transition must retain the exact process identity."
        )
        XCTAssertFalse(
            AndroidRuntime.testProcessOwnershipIdentityMatchesAcrossExecutableTransition(
                initialPID: 4321,
                initialUID: 501,
                initialStartSignature: "Mon Oct 19 19:40:04 2026",
                initialAVDHome: avdHome,
                currentPID: 4322,
                currentUID: 501,
                currentStartSignature: "Mon Oct 19 19:40:04 2026",
                currentAVDHome: avdHome
            ),
            "A reused or replaced PID must not inherit the launcher's ownership fence."
        )
        XCTAssertFalse(
            AndroidRuntime.testProcessOwnershipIdentityMatchesAcrossExecutableTransition(
                initialPID: 4321,
                initialUID: 501,
                initialStartSignature: "Mon Oct 19 19:40:04 2026",
                initialAVDHome: avdHome,
                currentPID: 4321,
                currentUID: 501,
                currentStartSignature: "Mon Oct 19 19:40:05 2026",
                currentAVDHome: avdHome
            ),
            "A changed process-start signature must fail closed even when PID and markers match."
        )
        XCTAssertFalse(
            AndroidRuntime.testProcessOwnershipIdentityMatchesAcrossExecutableTransition(
                initialPID: 4321,
                initialUID: 501,
                initialStartSignature: "Mon Oct 19 19:40:04 2026",
                initialAVDHome: avdHome,
                currentPID: 4321,
                currentUID: 502,
                currentStartSignature: "Mon Oct 19 19:40:04 2026",
                currentAVDHome: avdHome
            ),
            "A changed UID must not pass the transition fence."
        )
        XCTAssertFalse(
            AndroidRuntime.testProcessOwnershipIdentityMatchesAcrossExecutableTransition(
                initialPID: 4321,
                initialUID: 501,
                initialStartSignature: "Mon Oct 19 19:40:04 2026",
                initialAVDHome: avdHome,
                currentPID: 4321,
                currentUID: 501,
                currentStartSignature: "Mon Oct 19 19:40:04 2026",
                currentAVDHome: replacementHome
            ),
            "A changed AVD home must not pass the transition fence."
        )
    }

    @MainActor
    func testPrepareWritesAndroidVsyncTargetWithoutHostDisplayClamp() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        var instance = fixture.instance
        instance.configuration.maxFPS = 240
        try await fixture.runtime.prepare(
            instance: instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: fixture.identity()
        )

        let avdName = "orbit_" + instance.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let configURL = fixture.runtime.dataDirectory(for: instance)
            .appendingPathComponent("avd-home/\(avdName).avd/config.ini")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(config.contains("hw.lcd.vsync=240\n"))
    }

    @MainActor
    func testManagedPreparePreservesSupportedLowDensityAndPhysicalKeys() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        var instance = fixture.instance
        instance.configuration.displayDPI = 72
        instance.configuration.displayWidth = 320
        instance.configuration.displayHeight = 240
        try await fixture.runtime.prepare(
            instance: instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: fixture.identity()
        )
        let avdName = "orbit_" + instance.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let configURL = fixture.runtime.dataDirectory(for: instance)
            .appendingPathComponent("avd-home/\(avdName).avd/config.ini")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(config.contains("hw.lcd.density=72\n"),
                      "The runtime must not silently replace the supported 72 DPI setting with 120 DPI.")
        XCTAssertTrue(config.contains("hw.lcd.width=320\n"))
        XCTAssertTrue(config.contains("hw.lcd.height=240\n"),
                      "A validated 240px display height must not silently become 320px in the AVD.")
        XCTAssertTrue(config.contains("hw.mainKeys=yes\n"),
                      "The managed guest uses the player's physical Back/Home/Recent controls.")
        XCTAssertTrue(config.contains("hw.device.name=meomeo_rectangular\n"),
                      "Selecting an Android identity must not install a Pixel camera-cutout skin.")
    }

    @MainActor
    func testManagedPrepareWritesTheAcceptedMemoryConfigurationWithoutNormalization() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        var instance = fixture.instance
        instance.configuration.memoryMB = 1_536
        try await fixture.runtime.prepare(
            instance: instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: fixture.identity()
        )

        let avdName = "orbit_" + instance.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let configURL = fixture.runtime.dataDirectory(for: instance)
            .appendingPathComponent("avd-home/\(avdName).avd/config.ini")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(
            config.contains("hw.ramSize=1536\n"),
            "The AVD must preserve the validated memory setting instead of silently normalizing it."
        )
    }

    @MainActor
    func testManagedPrepareRejectsBelowUpstreamUserdataFloorBeforeCreatingAVD() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        var instance = fixture.instance
        instance.configuration.diskGB = 4

        do {
            try await fixture.runtime.prepare(
                instance: instance,
                sdk: fixture.sdk,
                image: fixture.image,
                distribution: fixture.identity()
            )
            XCTFail("Managed API 36 preparation must reject a 4 GB data partition before creating an AVD")
        } catch let error as OrbitError {
            XCTAssertEqual(
                error.localizedDescription,
                "Android needs at least 6 GB of storage to set up. The current 4 GB setting is too small; choose 8 GB or more, then try again."
            )
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.runtime.dataDirectory(for: instance).path),
            "An unsupported storage request must fail before creating runtime data."
        )
    }

    func testAOSPUserdataFloorAndSafetyBudgetAreSharedByStoragePolicy() {
        XCTAssertEqual(
            AndroidRuntimeStoragePolicy.minimumDataPartitionGB(
                apiLevel: 36,
                imagePackage: ManagedAndroidSystem.packageID,
                imageVariant: "meomeo"
            ),
            6
        )
        XCTAssertNil(
            AndroidRuntimeStoragePolicy.minimumDataPartitionGB(
                apiLevel: 23,
                imagePackage: "system-images;android-23;default;arm64-v8a",
                imageVariant: "default"
            )
        )
        XCTAssertEqual(
            AndroidRuntimeStoragePolicy.minimumDataPartitionGB(
                apiLevel: 23,
                imagePackage: "system-images;android-23;google_apis_playstore;arm64-v8a",
                imageVariant: "google_apis_playstore"
            ),
            6
        )
        XCTAssertEqual(
            AndroidRuntimeStoragePolicy.requiredFreeMB(dataPartitionGB: 6),
            7_372.8,
            accuracy: 0.001
        )
    }

    @MainActor
    func testManagedPrepareRejectsTooSmallLogicalWorkspaceBeforeCreatingAVD() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        var instance = fixture.instance
        instance.configuration.displayWidth = 320
        instance.configuration.displayHeight = 240
        instance.configuration.displayDPI = 640

        do {
            try await fixture.runtime.prepare(
                instance: instance,
                sdk: fixture.sdk,
                image: fixture.image,
                distribution: fixture.identity()
            )
            XCTFail("Managed prepare must reject an 80x60dp logical workspace")
        } catch let error as DeviceConfigurationValidationError {
            guard case let .logicalWorkspaceTooSmall(widthDP, heightDP, minimumDP) = error else {
                return XCTFail("Expected logical workspace validation, got \(error)")
            }
            XCTAssertEqual(widthDP, 80.0, accuracy: 0.001)
            XCTAssertEqual(heightDP, 60.0, accuracy: 0.001)
            XCTAssertEqual(minimumDP, 225.0, accuracy: 0.001)
        } catch {
            XCTFail("Expected logical workspace validation, got \(error)")
        }

        let runtimeData = fixture.runtime.dataDirectory(for: instance)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: runtimeData.path),
            "The preflight must fail before creating an AVD directory."
        )
    }

    @MainActor
    func testManagedStartRejectsTooSmallLogicalWorkspaceBeforeLifecycleWork() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        var instance = fixture.instance
        instance.configuration.displayWidth = 320
        instance.configuration.displayHeight = 240
        instance.configuration.displayDPI = 640

        do {
            _ = try await fixture.runtime.start(
                instance: instance,
                sdk: fixture.sdk,
                image: fixture.image,
                distribution: fixture.identity()
            )
            XCTFail("Managed start must reject an 80x60dp logical workspace")
        } catch let error as DeviceConfigurationValidationError {
            guard case let .logicalWorkspaceTooSmall(widthDP, heightDP, minimumDP) = error else {
                return XCTFail("Expected logical workspace validation, got \(error)")
            }
            XCTAssertEqual(widthDP, 80.0, accuracy: 0.001)
            XCTAssertEqual(heightDP, 60.0, accuracy: 0.001)
            XCTAssertEqual(minimumDP, 225.0, accuracy: 0.001)
        } catch {
            XCTFail("Expected logical workspace validation, got \(error)")
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.runtime.dataDirectory(for: instance).path),
            "The start preflight must fail before creating runtime state."
        )
    }

    @MainActor
    func testChangedManagedImageBindingRefusesBeforeUserdataConfigRewrite() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        let first = fixture.identity()
        try await fixture.runtime.prepare(
            instance: fixture.instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: first
        )
        let avdName = "orbit_" + fixture.instance.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let configURL = fixture.runtime.dataDirectory(for: fixture.instance)
            .appendingPathComponent("avd-home/\(avdName).avd/config.ini")
        let before = try Data(contentsOf: configURL)
        let avdDirectory = configURL.deletingLastPathComponent()
        try Data([0x75, 0x73, 0x65, 0x72]).write(to: avdDirectory.appendingPathComponent("userdata-qemu.img"))

        var changed = first
        changed = AndroidRuntimeDistributionIdentity(
            releaseID: first.releaseID,
            manifestSHA256: first.manifestSHA256,
            engineSHA256: first.engineSHA256,
            adbSHA256: first.adbSHA256,
            imageSHA256: String(repeating: "e", count: 64),
            packageRoot: first.packageRoot
        )
        do {
            try await fixture.runtime.prepare(
                instance: fixture.instance,
                sdk: fixture.sdk,
                image: fixture.image,
                distribution: changed
            )
            XCTFail("A changed managed image binding must be rejected while userdata exists")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("distribution"))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), before)
    }

    @MainActor
    func testInputContractPromotionKeepsIdenticalManagedUserdata() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        let stock = fixture.identity()
        try await fixture.runtime.prepare(
            instance: fixture.instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: stock
        )

        let avdName = "orbit_" + fixture.instance.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let avdDirectory = fixture.runtime.dataDirectory(for: fixture.instance)
            .appendingPathComponent("avd-home/\(avdName).avd")
        let userDataURL = avdDirectory.appendingPathComponent("userdata-qemu.img")
        let userData = Data([0x75, 0x73, 0x65, 0x72])
        try userData.write(to: userDataURL)

        let explicit = AndroidRuntimeDistributionIdentity(
            releaseID: stock.releaseID,
            manifestSHA256: stock.manifestSHA256,
            engineSHA256: stock.engineSHA256,
            adbSHA256: stock.adbSHA256,
            imageSHA256: stock.imageSHA256,
            packageRoot: stock.packageRoot,
            nativeIOSurfaceTransportVerified: stock.nativeIOSurfaceTransportVerified,
            inputDeviceContract: .explicitMixedInputV1
        )
        try await fixture.runtime.prepare(
            instance: fixture.instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: explicit
        )

        XCTAssertEqual(
            try Data(contentsOf: userDataURL),
            userData,
            "Changing only the launch input contract must not migrate or replace userdata."
        )
    }

    @MainActor
    func testManagedUserdataWithoutPriorBindingRefusesManagedPrepare() async throws {
        let fixture = try ManagedPrepareFixture()
        defer { fixture.remove() }

        try await fixture.runtime.prepare(
            instance: fixture.instance,
            sdk: fixture.sdk,
            image: fixture.image,
            distribution: fixture.identity()
        )
        // Model persisted userdata from an older release whose applied
        // metadata predates the optional distribution binding.
        let metadataURL = fixture.runtime.dataDirectory(for: fixture.instance)
            .appendingPathComponent("runtime/applied-config.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any])
        metadata.removeValue(forKey: "distributionIdentity")
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL, options: .atomic)
        let avdName = "orbit_" + fixture.instance.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let avdDirectory = fixture.runtime.dataDirectory(for: fixture.instance)
            .appendingPathComponent("avd-home/\(avdName).avd")
        let configURL = avdDirectory.appendingPathComponent("config.ini")
        let before = try Data(contentsOf: configURL)
        try Data([0x75, 0x73, 0x65, 0x72]).write(to: avdDirectory.appendingPathComponent("userdata-qemu.img"))

        do {
            try await fixture.runtime.prepare(
                instance: fixture.instance,
                sdk: fixture.sdk,
                image: fixture.image,
                distribution: fixture.identity()
            )
            XCTFail("Managed prepare must reject userdata whose prior metadata has no binding")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("binding"))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), before)
    }
}

private extension AndroidRuntimeIdentityTests {
    struct Fixture {
        let base: URL
        let session: RuntimeSession
        let engine: URL
        let receipt: URL

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("meomeoplayer-session-identity-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            session = RuntimeSession(
                deviceID: UUID(), processID: -1,
                consolePort: 55_540, grpcPort: 55_541, adbServerPort: 55_542,
                startedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            engine = base.appendingPathComponent("artifact/emulator")
            receipt = base.appendingPathComponent("receipt.json")
        }

        func write(
            engineKeys: [String: String],
            distribution: AndroidRuntimeDistributionIdentity? = nil
        ) throws {
            let sessionData = try JSONEncoder().encode(session)
            let sessionObject = try JSONSerialization.jsonObject(with: sessionData)
            let directory = base.appendingPathComponent("instances/\(session.deviceID.uuidString)/runtime", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var record: [String: Any] = [
                "session": sessionObject,
                "avdName": "fixture-never-launched",
                "avdDirectory": base.appendingPathComponent("fixture.avd").absoluteString,
                "avdHome": base.appendingPathComponent("avd-home").absoluteString,
                "userHome": base.appendingPathComponent("user-home").absoluteString,
                "runtimeDirectory": directory.absoluteString,
                "adbServerPort": session.adbServerPort,
                "imageDirectory": base.appendingPathComponent("image").absoluteString,
            ]
            for (key, value) in engineKeys { record[key] = value }
            if let distribution {
                record["distribution_identity"] = try JSONSerialization.jsonObject(
                    with: JSONEncoder().encode(distribution)
                )
            }
            try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
                .write(to: directory.appendingPathComponent("session.json"), options: .atomic)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    @MainActor
    struct ManagedPrepareFixture {
        let base: URL
        let sdk: SDKInstallation
        let image: AndroidSystemImage
        let instance: DeviceInstance
        let runtime: AndroidRuntime
        let manifestSHA256: String
        let imageInventorySHA256: String
        let verified: VerifiedManagedAndroidSystem

        init(includeQEMUExecutables: Bool = false) throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("meomeoplayer-managed-prepare-\(UUID().uuidString)", isDirectory: true)
            let sdkRoot = base.appendingPathComponent("managed", isDirectory: true)
            let emulator = sdkRoot.appendingPathComponent("emulator/emulator")
            let adb = sdkRoot.appendingPathComponent("platform-tools/adb")
            let imageDirectory = sdkRoot.appendingPathComponent("system-images/android-36/meomeo/arm64-v8a", isDirectory: true)
            try FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: emulator.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: adb.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Fixture-only Mach-O prefix; the loader checks the host format but
            // this test never launches the file.
            try Data([0xcf, 0xfa, 0xed, 0xfe] + Array(repeating: 0x41, count: 64)).write(to: emulator)
            try Data("#!/bin/sh\n".utf8).write(to: adb)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: emulator.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
            if includeQEMUExecutables {
                for relativePath in [
                    "emulator/qemu/darwin-aarch64/qemu-system-aarch64",
                    "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
                ] {
                    let qemu = sdkRoot.appendingPathComponent(relativePath)
                    try FileManager.default.createDirectory(
                        at: qemu.deletingLastPathComponent(),
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    try Data("fixture-qemu-\(qemu.lastPathComponent)".utf8).write(to: qemu)
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: qemu.path)
                }
            }
            try Data("SystemImage.Abi=arm64-v8a\nSystemImage.TagId=meomeo\nAndroidVersion.ApiLevel=36\nPkg.Path=system-images;android-36;meomeo;arm64-v8a\n".utf8)
                .write(to: imageDirectory.appendingPathComponent("source.properties"))
            for name in [
                "kernel-ranchu", "kernel_cmdline.txt", "ramdisk.img", "system.img", "vendor.img",
                "userdata.img", "VerifiedBootParams.textproto", "advancedFeatures.ini", "encryptionkey.img",
                "build.prop", "NOTICE.txt"
            ] {
                let data = name == "build.prop"
                    ? Data("ro.build.version.sdk=36\n".utf8)
                    : Data(name.utf8)
                try data.write(to: imageDirectory.appendingPathComponent(name))
            }
            try FileManager.default.createDirectory(
                at: sdkRoot.appendingPathComponent("provenance", isDirectory: true),
                withIntermediateDirectories: true
            )
            let engineData = try Data(contentsOf: emulator)
            let engineHash = Self.sha256(engineData)
            try JSONSerialization.data(withJSONObject: [
                "schema": ManagedAndroidSystem.guestProvenanceSchema,
                "product": ManagedAndroidSystem.product,
                "product_id": ManagedAndroidSystem.productID,
                "variant": ManagedAndroidSystem.variant,
                "abi": ManagedAndroidSystem.abi,
                "source_tag": "android-16.0.0_r4",
                "google_bundle_status": "PREBAKED_IN_GUEST",
                "google_bundle_sha256": String(repeating: "c", count: 64),
                "root_service": "meomeorootd",
                "root_client": "su",
            ], options: [.sortedKeys]).write(
                to: sdkRoot.appendingPathComponent("provenance/guest-source.json"),
                options: .atomic
            )
            try JSONSerialization.data(withJSONObject: [
                "schema": ManagedAndroidSystem.hostProvenanceSchema,
                "product": ManagedAndroidSystem.product,
                "source_schema": ManagedAndroidSystem.hostSourceSchema,
                "source_sha256": String(repeating: "b", count: 64),
                "engine_path": "emulator/emulator",
                "engine_sha256": engineHash,
            ], options: [.sortedKeys]).write(
                to: sdkRoot.appendingPathComponent("provenance/host-source.json"),
                options: .atomic
            )
            sdk = SDKInstallation(root: sdkRoot, emulator: emulator, adb: adb)
            image = AndroidSystemImage(
                package: ManagedAndroidSystem.packageID,
                apiLevel: 36,
                variant: "meomeo",
                abi: "arm64-v8a",
                directory: imageDirectory
            )

            let allPaths = [
                "emulator/emulator",
                "platform-tools/adb",
                "provenance/guest-source.json",
                "provenance/host-source.json",
                "system-images/android-36/meomeo/arm64-v8a/source.properties",
                "system-images/android-36/meomeo/arm64-v8a/kernel-ranchu",
                "system-images/android-36/meomeo/arm64-v8a/kernel_cmdline.txt",
                "system-images/android-36/meomeo/arm64-v8a/ramdisk.img",
                "system-images/android-36/meomeo/arm64-v8a/system.img",
                "system-images/android-36/meomeo/arm64-v8a/vendor.img",
                "system-images/android-36/meomeo/arm64-v8a/userdata.img",
                "system-images/android-36/meomeo/arm64-v8a/VerifiedBootParams.textproto",
                "system-images/android-36/meomeo/arm64-v8a/advancedFeatures.ini",
                "system-images/android-36/meomeo/arm64-v8a/encryptionkey.img",
                "system-images/android-36/meomeo/arm64-v8a/build.prop",
                "system-images/android-36/meomeo/arm64-v8a/NOTICE.txt",
            ]
            let qemuPaths = includeQEMUExecutables ? [
                "emulator/qemu/darwin-aarch64/qemu-system-aarch64",
                "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
            ] : []
            let inventoryPaths = allPaths + qemuPaths
            let entries = inventoryPaths.map { path -> ManagedAndroidSystemFile in
                let url = sdkRoot.appendingPathComponent(path)
                let data = (try? Data(contentsOf: url)) ?? Data()
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return ManagedAndroidSystemFile(path: path, size: UInt64(data.count), sha256: digest)
            }
            let manifest = ManagedAndroidSystemManifest(
                releaseID: "fixture",
                guestSourceProvenance: ManagedAndroidProvenance(path: "provenance/guest-source.json", sha256: entries[2].sha256),
                hostSourceProvenance: ManagedAndroidProvenance(path: "provenance/host-source.json", sha256: entries[3].sha256),
                files: entries
            )
            let manifestData = try JSONEncoder().encode(manifest)
            try manifestData.write(to: sdkRoot.appendingPathComponent("system.json"))
            manifestSHA256 = SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined()
            let imagePrefix = "system-images/android-36/meomeo/arm64-v8a/"
            let records = entries
                .filter { $0.path.hasPrefix(imagePrefix) }
                .sorted { $0.path < $1.path }
                .map { [$0.path, $0.kind.rawValue, String($0.size), $0.sha256, $0.target ?? ""].joined(separator: "\u{1f}") }
                .joined(separator: "\n")
            imageInventorySHA256 = SHA256.hash(data: Data(records.utf8)).map { String(format: "%02x", $0) }.joined()

            var configuration = DeviceConfiguration()
            configuration.imagePackage = image.package
            configuration.cpuCount = 1
            configuration.memoryMB = 1024
            instance = DeviceInstance(name: "Managed binding fixture", configuration: configuration)
            runtime = AndroidRuntime(baseDirectory: base.appendingPathComponent("runtime", isDirectory: true))
            verified = try ManagedAndroidSystem.load(from: sdkRoot)
        }

        func identity(image: String? = nil) -> AndroidRuntimeDistributionIdentity {
            let hash = { (url: URL) -> String in
                let data = (try? Data(contentsOf: url)) ?? Data()
                return Self.sha256(data)
            }
            return AndroidRuntimeDistributionIdentity(
                releaseID: "fixture",
                manifestSHA256: manifestSHA256,
                engineSHA256: hash(sdk.emulator),
                adbSHA256: hash(sdk.adb),
                imageSHA256: image ?? imageInventorySHA256,
                packageRoot: sdk.root
            )
        }

        func remove() { try? FileManager.default.removeItem(at: base) }

        private static func sha256(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }
}
