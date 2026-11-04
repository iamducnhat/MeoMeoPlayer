import XCTest
import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Opt-in smoke for the verified MeoMeo Android distribution.
///
/// This is deliberately independent of `SDKDiscovery`: the package supplied
/// through `MEOMEOPLAYER_MANAGED_SYSTEM` contains both the source-built host
/// engine and the local ADB executable bound by `system.json`. The test owns a
/// fresh runtime directory, one AVD identity, and one private ADB server.
/// It observes the framework-resolved Store launcher and its local process only;
/// it does not sign in, download content, request a Play Integrity token, or
/// automate a game.
final class ManagedAndroidGuestSmokeTests: XCTestCase {
    @MainActor
    func testManagedAndroidGuestBootsWithRootBrokerAndStoreInventory() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let packagePath = environment["MEOMEOPLAYER_MANAGED_SYSTEM"], !packagePath.isEmpty else {
            throw XCTSkip("Set MEOMEOPLAYER_MANAGED_SYSTEM to an absolute verified MeoMeo Android package.")
        }
        guard packagePath.hasPrefix("/") else {
            throw SmokeError.message("MEOMEOPLAYER_MANAGED_SYSTEM must be an absolute package path.")
        }

        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let outputDirectory = repositoryRoot.appendingPathComponent("output/native", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let instanceID = UUID()
        let runtimeBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-managed-android-guest-smoke-\(instanceID.uuidString)", isDirectory: true)
        let reportURL: URL
        if let reportPath = environment["MEOMEOPLAYER_MANAGED_SMOKE_REPORT"], !reportPath.isEmpty {
            guard reportPath.hasPrefix("/") else {
                throw SmokeError.message("MEOMEOPLAYER_MANAGED_SMOKE_REPORT must be an absolute report path.")
            }
            reportURL = URL(fileURLWithPath: reportPath).standardizedFileURL
        } else {
            reportURL = outputDirectory.appendingPathComponent("managed-android-guest-smoke.json", isDirectory: false)
        }
        let probeAPKText = environment["MEOMEOPLAYER_ROOT_PROBE_APK"]
            ?? environment["MEOMEOPLAYER_MANAGED_ROOT_PROBE_APK"]
        let memoryProbeAPKText = environment["MEOMEOPLAYER_MEMORY_PROBE_APK"]
        let memoryProbeRequested = memoryProbeAPKText?.isEmpty == false

        var configuration = DeviceConfiguration()
        configuration.cpuCount = 4
        configuration.memoryMB = 4_096
        configuration.imagePackage = ManagedAndroidSystem.packageID
        // Keep the production default display profile so this smoke covers
        // the resolution users receive from a newly created device. The
        // isolated smoke still overrides only its own test settings below.
        configuration.audioEnabled = false
        configuration.quickBoot = false
        configuration.rootEnabled = true
        if let graphics = environment["MEOMEOPLAYER_MANAGED_SMOKE_GRAPHICS"] {
            guard ["auto", "host", "software", "lavapipe", "swiftshader", "swangle"].contains(graphics) else {
                throw SmokeError.message("The managed graphics probe requested an unsupported renderer.")
            }
            configuration.graphics = graphics
        }
        let instance = DeviceInstance(
            id: instanceID,
            name: "MeoMeoPlayer Managed Android Smoke",
            configuration: configuration,
            identity: .generated(preset: .pixel5)
        )

        var report: [String: Any] = [
            "schema": "meomeoplayer.managed-android-guest-smoke.v1",
            "status": "starting",
            "stage": "initializing",
            "package_path": URL(fileURLWithPath: packagePath).standardizedFileURL.path,
            "report_path": reportURL.path,
            "instance_id": instanceID.uuidString,
            "runtime_base": runtimeBase.path,
            "configuration": [
                "cpu_count": configuration.cpuCount,
                "memory_mb": configuration.memoryMB,
                "display_width": configuration.displayWidth,
                "display_height": configuration.displayHeight,
                "audio_enabled": configuration.audioEnabled,
                "quick_boot": configuration.quickBoot,
                "graphics": configuration.graphics,
            ],
            "claims": [
                "managed_package_verified": false,
                "distribution_fence_verified": false,
                "boot_fence_verified": false,
                "display_mmap_verified": false,
                "adb_uid_zero": false,
                "root_broker_verified": false,
                "su_uid_zero": false,
                "store_core_inventory": false,
                "store_launch_with_root_verified": false,
                "root_probe_acceptance": false,
                "memory_read_verified": false,
                "play_sign_in": false,
                "play_downloads": false,
                "play_integrity": false,
                "play_service_acceptance": false,
            ],
            "play_sign_in": [
                "status": "not_run",
                "reason": "This smoke never enters a Google account.",
            ],
            "play_downloads": [
                "status": "not_run",
                "reason": "This smoke never downloads an app or content.",
            ],
            "play_integrity": [
                "status": "not_run",
                "reason": "This smoke does not request a Play Integrity token or service verdict.",
            ],
            "play_service_acceptance": [
                "status": "not_run",
                "reason": "Package inventory is not a service-side acceptance result.",
            ],
            "store_launch": [
                "status": "not_run",
                "reason": "The Store launcher observation runs only after same-boot package inventory and root verification.",
                "authentication": "not_run",
                "downloads": "not_run",
                "play_integrity": "not_run",
                "service_acceptance": "not_run",
            ],
            "root_probe_acceptance": [
                "status": probeAPKText == nil || probeAPKText?.isEmpty == true ? "not_run" : "pending",
                "reason": probeAPKText == nil || probeAPKText?.isEmpty == true
                    ? "Set MEOMEOPLAYER_ROOT_PROBE_APK to opt into the repository root probe."
                    : "The existing check-managed-root-store.py probe will run after boot.",
            ],
            "memory_probe": [
                "status": memoryProbeRequested ? "pending" : "not_run",
                "apk_path": memoryProbeRequested
                    ? (URL(fileURLWithPath: memoryProbeAPKText ?? "").standardizedFileURL.path as Any)
                    : NSNull(),
                "reason": memoryProbeRequested
                    ? "The own memory probe will be installed and read after the guest boot fence is established."
                    : "Set MEOMEOPLAYER_MEMORY_PROBE_APK to opt into the bounded own-app memory read.",
            ],
            "memory_read": [
                "status": memoryProbeRequested ? "pending" : "not_run",
                "bytes": 0,
                "maps_retries": 0,
            ],
        ]
        try Self.writeReport(report, to: reportURL)

        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let bridge = DisplayBridge()
        var verifiedSystem: VerifiedManagedAndroidSystem?
        var session: RuntimeSession?
        var memoryProbeAPKURL: URL? = nil
        var rootReadinessFailurePending = false
        var bootIDForDiagnostics: String?
        var failure: String?

        do {
            guard !FileManager.default.fileExists(atPath: runtimeBase.path) else {
                throw SmokeError.message("The private smoke runtime directory already exists; refusing to reuse it.")
            }

            report["stage"] = "loading_package"
            try Self.writeReport(report, to: reportURL)
            let system = try ManagedAndroidSystem.load(
                from: URL(fileURLWithPath: packagePath, isDirectory: true).standardizedFileURL
            )
            verifiedSystem = system
            guard system.manifest.packageID == ManagedAndroidSystem.packageID,
                  system.image.package == ManagedAndroidSystem.packageID,
                  system.image.abi == ManagedAndroidSystem.abi else {
                throw SmokeError.message("The verified package metadata does not match the managed ARM64 Android identity.")
            }
            report["release_id"] = system.releaseID
            report["manifest_sha256"] = system.manifestSHA256
            report["engine_path"] = system.engineURL.path
            report["engine_sha256"] = system.engineSHA256
            report["adb_path"] = system.adbURL.path
            report["image_path"] = system.image.directory.path
            report["image_package"] = system.image.package
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["managed_package_verified": true]
            )
            try Self.writeReport(report, to: reportURL)

            if let memoryProbeAPKText, !memoryProbeAPKText.isEmpty {
                let validatedAPK = try Self.validatedMemoryProbeAPK(path: memoryProbeAPKText)
                memoryProbeAPKURL = validatedAPK
                report["memory_probe"] = [
                    "status": "pending",
                    "apk_path": validatedAPK.path,
                    "reason": "The own memory probe will be installed after the verified guest boot.",
                ]
                try Self.writeReport(report, to: reportURL)
            }

            let engineIdentity = AndroidRuntimeEngineIdentity(
                enginePath: system.engineURL,
                engineSHA256: system.engineSHA256
            )
            let distribution = system.runtimeDistributionIdentity
            report["distribution"] = [
                "release_id": distribution.releaseID,
                "manifest_sha256": distribution.manifestSHA256,
                "engine_sha256": distribution.engineSHA256,
                "adb_sha256": distribution.adbSHA256,
                "image_sha256": distribution.imageSHA256,
                "package_root": distribution.packageRoot?.path ?? "",
            ]

            report["stage"] = "preparing"
            try Self.writeReport(report, to: reportURL)
            try await runtime.prepare(
                instance: instance,
                sdk: system.sdk,
                image: system.image,
                engineIdentity: engineIdentity,
                distribution: distribution
            )

            report["stage"] = "starting"
            try Self.writeReport(report, to: reportURL)
            let started = try await runtime.start(
                instance: instance,
                sdk: system.sdk,
                image: system.image,
                engineIdentity: engineIdentity,
                distribution: distribution
            )
            session = started
            guard let recordedEngine = runtime.engineIdentity(for: started),
                  recordedEngine.enginePath.standardizedFileURL.path == system.engineURL.standardizedFileURL.path,
                  let recordedDistribution = runtime.distributionIdentity(for: started),
                  recordedDistribution == distribution else {
                throw SmokeError.message("The runtime session did not retain the verified engine and distribution binding.")
            }
            report["session"] = [
                "epoch": started.epoch.uuidString,
                "process_id": started.processID,
                "adb_serial": started.adbSerial,
                "adb_server_port": started.adbServerPort,
                "grpc_port": started.grpcPort,
            ]
            let runtimeLogURL = runtime.dataDirectory(for: instance)
                .appendingPathComponent("runtime/emulator.log", isDirectory: false)
            report["runtime_log"] = runtimeLogURL.path
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["distribution_fence_verified": true]
            )
            try Self.writeReport(report, to: reportURL)

            let client = ADBClient(
                adb: system.adbURL,
                serial: started.adbSerial,
                serverPort: started.adbServerPort
            )
            try await bridge.start(
                grpcPort: started.grpcPort,
                tokenFile: nil,
                discoveryDirectory: runtime.discoveryDirectory(session: started),
                preferMMap: true
            )

            report["stage"] = "booting"
            try Self.writeReport(report, to: reportURL)
            try await Self.waitForBoot(
                client: client,
                runtime: runtime,
                session: started,
                timeout: 600
            )
            let bootID = try await client.bootID()
            guard !bootID.isEmpty else { throw SmokeError.message("Managed Android returned an empty boot ID.") }
            bootIDForDiagnostics = bootID
            let observation = try await client.observation()
            guard observation.bootID.isEmpty || observation.bootID == bootID else {
                throw SmokeError.message("Managed Android returned inconsistent boot IDs during startup.")
            }
            await client.setSessionFence(.init(
                instanceID: instance.id,
                sessionEpoch: started.epoch,
                bootID: bootID,
                configRevision: 1
            ))
            try await Self.assertFence(
                client: client,
                runtime: runtime,
                session: started,
                bootID: bootID
            )
            report["boot"] = [
                "boot_id": bootID,
                "android_version": observation.androidVersion,
                "sdk_version": observation.sdkVersion,
                "reported_model": observation.model,
                "screen_size": observation.screenSize,
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["boot_fence_verified": true]
            )
            try Self.writeReport(report, to: reportURL)

            report["stage"] = "root_verifying"
            try Self.writeReport(report, to: reportURL)
            let adbRoot = try await client.root()
            guard adbRoot.uid == 0, adbRoot.isRoot else {
                throw SmokeError.message("Managed Android did not provide actual ADB UID 0.")
            }
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: bootID)
            rootReadinessFailurePending = true
            let initialBroker = try await client.waitForManagedRootReady(timeout: 30)
            rootReadinessFailurePending = false
            _ = try initialBroker.validated()
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: bootID)
            let broker = try await client.configureManagedRoot(enabled: true)
            _ = try broker.validated()
            guard broker.enabled, broker.rootOnly, broker.rootVisible else {
                throw SmokeError.message("The managed root broker did not acknowledge a visible root-only enabled state.")
            }
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: bootID)
            let suOutput = try await client.shell([
                "/system/bin/su", "-c", "id -u",
            ], maxOutputBytes: 4 * 1024)
            let suUID = suOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard suUID == "0" else {
                throw SmokeError.message("The managed root broker did not execute su as UID 0 (got \(suUID)).")
            }
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: bootID)
            report["root_broker"] = [
                "initial": Self.brokerDictionary(initialBroker),
                "enabled": Self.brokerDictionary(broker),
                "adb_uid": adbRoot.uid ?? -1,
                "su_uid": Int(suUID) ?? -1,
                "su_command": "/system/bin/su -c id -u",
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: [
                    "adb_uid_zero": true,
                    "root_broker_verified": true,
                    "su_uid_zero": true,
                ]
            )
            try Self.writeReport(report, to: reportURL)

            if let memoryProbeAPKURL {
                report["stage"] = "memory_reading"
                report["memory_probe"] = [
                    "status": "installing",
                    "apk_path": memoryProbeAPKURL.path,
                    "package": "dev.orbit.memoryprobe",
                ]
                report["memory_read"] = [
                    "status": "running",
                    "bytes": 0,
                    "maps_retries": 0,
                ]
                try Self.writeReport(report, to: reportURL)
                let memoryRead = try await Self.runMemoryProbe(
                    apkURL: memoryProbeAPKURL,
                    client: client,
                    runtime: runtime,
                    session: started,
                    bootID: bootID
                )
                report["memory_read"] = memoryRead
                report["memory_probe"] = [
                    "status": "verified",
                    "apk_path": memoryProbeAPKURL.path,
                    "package": "dev.orbit.memoryprobe",
                    "cleanup": "removed_with_fresh_runtime_reset",
                ]
                report["memory_read_verified"] = true
                report["claims"] = Self.updatedClaims(
                    report["claims"],
                    values: ["memory_read_verified": true]
                )
                try Self.writeReport(report, to: reportURL)
            }

            report["stage"] = "display_verifying"
            try Self.writeReport(report, to: reportURL)
            try await Self.waitForDisplay(
                bridge: bridge,
                runtime: runtime,
                session: started,
                timeout: 120
            )
            let frameURL = outputDirectory.appendingPathComponent(
                "managed-android-guest-frame-\(instanceID.uuidString).png",
                isDirectory: false
            )
            let displayFrame = try Self.saveMMAPFrame(
                bridge: bridge,
                frame: nil,
                expectedWidth: configuration.displayWidth,
                expectedHeight: configuration.displayHeight,
                destinationURL: frameURL,
                label: "managed guest"
            )
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: bootID)
            report["display"] = displayFrame
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["display_mmap_verified": true]
            )
            // Capture renderer evidence while the owned guest and its host log
            // are still alive. This is observational only: a missing line or
            // an unavailable diagnostic must not turn a successful boot/store
            // smoke into a graphics claim or change its pass/fail semantics.
            report["graphics_observation"] = await Self.captureGraphicsObservation(
                requestedRenderer: configuration.graphics,
                runtimeLogURL: runtimeLogURL,
                client: client,
                bootID: bootID
            )
            try Self.writeReport(report, to: reportURL)

            report["stage"] = "store_inventory"
            try Self.writeReport(report, to: reportURL)
            let storeInventory = try await Self.collectStoreInventory(
                client: client,
                runtime: runtime,
                session: started,
                bootID: bootID
            )
            report["store_inventory"] = storeInventory
            let storeComplete = storeInventory["all_core_packages_installed"] as? Bool == true
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["store_core_inventory": storeComplete]
            )
            try Self.writeReport(report, to: reportURL)

            guard storeComplete else {
                throw SmokeError.message("The same-boot Store/GMS/GSF inventory is incomplete; Store launch observation was not attempted.")
            }

            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: bootID)
            guard bridge.usesSharedMemory, bridge.image != nil else {
                throw SmokeError.message("The Store launch could not capture the pre-launch MMAP frame reference.")
            }

            report["stage"] = "store_launch"
            report["store_launch"] = [
                "status": "resolving_activity",
                "package": Self.storePackage,
                "intent_action": "android.intent.action.MAIN",
                "intent_category": "android.intent.category.LAUNCHER",
                "authentication": "not_run",
                "downloads": "not_run",
                "play_integrity": "not_run",
                "service_acceptance": "not_run",
                "note": "A framework-resolved launcher may redirect to Google sign-in. This smoke accepts that expected flow without requiring an account, exact activity name, download, or service verdict.",
            ]
            try Self.writeReport(report, to: reportURL)
            var storeLaunch = try await Self.observeStoreLaunch(
                client: client,
                runtime: runtime,
                session: started,
                bootID: bootID
            )

            // Take the baseline after launch and root continuity checks, so
            // even a frame received during launcher resolution cannot pass.
            guard let frameAfterStoreLaunch = bridge.image else {
                throw SmokeError.message("The MMAP bridge lost its picture after Store launch.")
            }
            // Wait for a different CGImage instance from the same MMAP bridge
            // run. A fixed sleep would only prove that time passed, not that a
            // post-launch frame arrived.
            let freshStoreFrame = try await Self.waitForFreshMMAPFrame(
                bridge: bridge,
                previousFrame: frameAfterStoreLaunch,
                expectedWidth: configuration.displayWidth,
                expectedHeight: configuration.displayHeight,
                client: client,
                runtime: runtime,
                session: started,
                bootID: bootID,
                timeout: 10
            )
            let storeFrameURL = outputDirectory.appendingPathComponent(
                "managed-android-guest-store-launch-frame-\(instanceID.uuidString).png",
                isDirectory: false
            )
            var storeFrame = try Self.saveMMAPFrame(
                bridge: bridge,
                frame: freshStoreFrame,
                expectedWidth: configuration.displayWidth,
                expectedHeight: configuration.displayHeight,
                destinationURL: storeFrameURL,
                label: "post-Store-launch"
            )
            storeFrame["fresh_image_instance"] = true
            storeFrame["fresh_frame_timeout_seconds"] = 10
            storeLaunch["mmap_frame"] = storeFrame
            storeLaunch["screenshot_note"] = "A new CGImage instance was observed on the same MMAP bridge run after Store launch and saved for root manual inspection."
            report["store_launch"] = storeLaunch
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["store_launch_with_root_verified": true]
            )
            try Self.writeReport(report, to: reportURL)

            if let probeAPKText, !probeAPKText.isEmpty {
                report["stage"] = "root_probe_acceptance"
                report["root_probe_acceptance"] = [
                    "status": "running",
                    "apk_path": URL(fileURLWithPath: probeAPKText).standardizedFileURL.path,
                ]
                try Self.writeReport(report, to: reportURL)
                let acceptance = try await Self.runRootStoreAcceptance(
                    repositoryRoot: repositoryRoot,
                    probeAPKPath: probeAPKText,
                    system: system,
                    client: client,
                    runtime: runtime,
                    session: started,
                    bootID: bootID,
                    outputDirectory: outputDirectory,
                    instanceID: instanceID
                )
                report["root_probe_acceptance"] = acceptance
                guard Self.rootProbeClaimsPassed(acceptance) else {
                    throw SmokeError.message("The managed root/store probe did not verify all three same-guest grant stages.")
                }
                report["claims"] = Self.updatedClaims(
                    report["claims"],
                    values: ["root_probe_acceptance": true]
                )
                try Self.writeReport(report, to: reportURL)
            }

            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: bootID)
            if memoryProbeRequested {
                guard report["memory_read_verified"] as? Bool == true,
                      (report["memory_read"] as? [String: Any])?["status"] as? String == "complete",
                      (report["memory_read"] as? [String: Any])?["bytes"] as? Int == 32 else {
                    throw SmokeError.message("The requested own-app memory probe did not produce a verified 32-byte read.")
                }
            }
            report["status"] = "passed"
            report["stage"] = "complete"
        } catch {
            failure = error.localizedDescription
            report["status"] = "failed"
            report["stage"] = "failed"
            report["error"] = failure ?? "Managed Android smoke failed."
        }

        if failure != nil {
            let acceptanceReportURL = outputDirectory.appendingPathComponent(
                "managed-root-store-acceptance-\(instanceID.uuidString).json"
            )
            if var acceptance = try? Self.readBoundedJSON(at: acceptanceReportURL) {
                acceptance["report_path"] = acceptanceReportURL.path
                report["root_probe_acceptance"] = acceptance
            }
            report["display_transport_diagnostics"] = [
                "status": bridge.status,
                "uses_shared_memory": bridge.usesSharedMemory,
                "has_image": bridge.image != nil,
                "fps": bridge.fps,
                "width": Int(bridge.frameSize.width),
                "height": Int(bridge.frameSize.height),
                "last_error": bridge.lastError ?? "",
                "mmap_fallback": bridge.mmapFallbackDiagnostic ?? "",
            ]
            let rootProbeFailed = (report["root_probe_acceptance"] as? [String: Any])?["status"] as? String == "failed"
            if rootReadinessFailurePending || rootProbeFailed {
                report["root_readiness_diagnostics"] = await Self.captureRootReadinessDiagnostics(
                    verifiedSystem: verifiedSystem,
                    runtime: runtime,
                    session: session,
                    expectedBootID: bootIDForDiagnostics,
                    reportURL: reportURL,
                    instanceID: instanceID
                )
            }
            report["guest_logcat_diagnostics"] = await Self.captureFailureGuestLogcat(
                verifiedSystem: verifiedSystem,
                runtime: runtime,
                session: session,
                reportURL: reportURL,
                instanceID: instanceID
            )
        }

        // The guest probes must run while the owned guest is alive. Stop the
        // runtime next so AndroidRuntime can flush its final emulator output,
        // then preserve that host log before reset removes the runtime tree.
        // Drain RuntimeBridge before asking AndroidRuntime to stop QEMU. This
        // keeps the display channel from racing the emulator's own orderly
        // shutdown and makes the final process status observable.
        await bridge.stopAndDrain()
        var cleanup: [String: Any] = [
            "attempted": true,
            "runtime_stopped": false,
            "runtime_exit_status": NSNull(),
            "runtime_reset": false,
            "runtime_removed": false,
            "errors": [],
        ]
        var cleanupErrors: [String] = []
        if let system = verifiedSystem {
            let ownedSession = session ?? runtime.discoverLingeringSessions().first(where: { $0.deviceID == instance.id })
            if let ownedSession {
                do {
                    try await runtime.stop(session: ownedSession, sdk: system.sdk)
                    cleanup["runtime_stopped"] = true
                } catch {
                    cleanupErrors.append("runtime stop: \(error.localizedDescription)")
                }
            }
        }
        if let exitStatus = runtime.lastProcessExitStatuses[instance.id] {
            // Keep the real status in the report. A native crash or signal is
            // evidence, not a cleanup success, and must not be normalized to
            // zero by the smoke harness.
            cleanup["runtime_exit_status"] = Int(exitStatus)
            if exitStatus != 0 {
                cleanupErrors.append("runtime exit status: \(exitStatus), expected 0")
            }
        } else if cleanup["runtime_stopped"] as? Bool == true {
            cleanupErrors.append("runtime stop completed without an observed process exit status")
        }
        if failure != nil {
            report["failure_diagnostics"] = Self.preserveFailureDiagnostics(
                runtimeBase: runtimeBase,
                reportURL: reportURL,
                instanceID: instanceID
            )
        }
        do {
            try runtime.reset(instance: instance)
            cleanup["runtime_reset"] = true
        } catch {
            cleanupErrors.append("runtime reset: \(error.localizedDescription)")
        }
        if cleanup["runtime_reset"] as? Bool == true,
           !runtime.discoverLingeringSessions().contains(where: { $0.deviceID == instance.id }) {
            do {
                if FileManager.default.fileExists(atPath: runtimeBase.path) {
                    try FileManager.default.removeItem(at: runtimeBase)
                }
                cleanup["runtime_removed"] = true
            } catch {
                cleanupErrors.append("runtime directory removal: \(error.localizedDescription)")
            }
        }
        cleanup["avd_cleaned"] = cleanup["runtime_reset"] as? Bool == true
        cleanup["runtime_cleaned"] = cleanup["runtime_removed"] as? Bool == true
        cleanup["errors"] = cleanupErrors
        report["cleanup"] = cleanup
        if memoryProbeRequested {
            var memoryProbe = report["memory_probe"] as? [String: Any] ?? [:]
            memoryProbe["guest_cleanup"] = cleanup["runtime_reset"] as? Bool == true
                ? "removed_with_fresh_runtime_reset"
                : "not_verified"
            report["memory_probe"] = memoryProbe
        }
        if !cleanupErrors.isEmpty {
            report["status"] = "failed"
            report["cleanup_error"] = cleanupErrors.joined(separator: "; ")
            if failure == nil { failure = cleanupErrors.joined(separator: "; ") }
        }
        try Self.writeReport(report, to: reportURL)

        if let failure {
            XCTFail("Managed Android guest smoke failed: \(failure). Report: \(reportURL.path)")
        }
    }
}

private extension ManagedAndroidGuestSmokeTests {
    enum SmokeError: Error, LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let value): return value
            }
        }
    }

    static let googlePackages = [
        "com.android.vending",
        "com.google.android.gms",
        "com.google.android.gsf",
    ]
    static let storePackage = "com.android.vending"

    @MainActor
    static func waitForBoot(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        timeout: TimeInterval
    ) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if (try? await client.isBooted()) == true { return }
            guard runtime.activeSessions[session.deviceID]?.epoch == session.epoch,
                  runtime.isRunning(session: session) else {
                throw SmokeError.message("Managed Android exited while booting.")
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw SmokeError.message("Managed Android did not boot within \(Int(timeout)) seconds.")
    }

    @MainActor
    static func waitForDisplay(
        bridge: DisplayBridge,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        timeout: TimeInterval
    ) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if bridge.image != nil && bridge.usesSharedMemory { return }
            if bridge.image != nil,
               let diagnostic = bridge.mmapFallbackDiagnostic,
               diagnostic.localizedCaseInsensitiveContains("pipe") {
                throw SmokeError.message("Managed Android fell back from MMAP display: \(diagnostic)")
            }
            guard runtime.activeSessions[session.deviceID]?.epoch == session.epoch,
                  runtime.isRunning(session: session) else {
                throw SmokeError.message("Managed Android exited while waiting for MMAP display.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw SmokeError.message("Managed Android produced no MMAP display frame within \(Int(timeout)) seconds (bridge: \(bridge.status), shared memory: \(bridge.usesSharedMemory), diagnostic: \(bridge.mmapFallbackDiagnostic ?? bridge.lastError ?? "none")).")
    }

    @MainActor
    static func saveMMAPFrame(
        bridge: DisplayBridge,
        frame: CGImage?,
        expectedWidth: Int,
        expectedHeight: Int,
        destinationURL: URL,
        label: String
    ) throws -> [String: Any] {
        guard bridge.usesSharedMemory else {
            throw SmokeError.message("The \(label) display frame did not use the MMAP transport.")
        }
        guard let frame = frame ?? bridge.image,
              frame.width == expectedWidth,
              frame.height == expectedHeight else {
            throw SmokeError.message(
                "The \(label) MMAP frame did not match \(expectedWidth)x\(expectedHeight)."
            )
        }
        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw SmokeError.message("The \(label) MMAP frame destination could not be created.")
        }
        CGImageDestinationAddImage(destination, frame, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw SmokeError.message("The \(label) MMAP frame could not be saved.")
        }
        return [
            "transport": "mmap",
            "width": frame.width,
            "height": frame.height,
            "frame_path": destinationURL.path,
        ]
    }

    @MainActor
    static func waitForFreshMMAPFrame(
        bridge: DisplayBridge,
        previousFrame: CGImage,
        expectedWidth: Int,
        expectedHeight: Int,
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        timeout: TimeInterval
    ) async throws -> CGImage {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            guard bridge.usesSharedMemory else {
                throw SmokeError.message("The MMAP transport was lost while waiting for a post-launch Store frame.")
            }
            if let frame = bridge.image {
                guard frame.width == expectedWidth, frame.height == expectedHeight else {
                    throw SmokeError.message(
                        "The post-launch MMAP frame did not match \(expectedWidth)x\(expectedHeight)."
                    )
                }
                if frame !== previousFrame {
                    return frame
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw SmokeError.message(
            "The MMAP bridge did not produce a new post-launch Store frame within \(Int(timeout)) seconds."
        )
    }

    /// Observe the framework-resolved Store launcher in the already-rooted
    /// guest. This deliberately stops at launch/process/root continuity: it
    /// never signs in, downloads content, requests an Integrity token, or
    /// turns a local launch into a service-side acceptance claim.
    @MainActor
    static func observeStoreLaunch(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String
    ) async throws -> [String: Any] {
        let resolveCommand = [
            "cmd", "package", "resolve-activity", "--brief", "--user", "0",
            "-a", "android.intent.action.MAIN",
            "-c", "android.intent.category.LAUNCHER",
            storePackage,
        ]
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        let resolutionOutput: String
        do {
            resolutionOutput = try await client.shell(resolveCommand, maxOutputBytes: 64 * 1024)
        } catch {
            throw SmokeError.message(
                "The Android framework could not resolve the MAIN/LAUNCHER activity for \(storePackage): \(error.localizedDescription)"
            )
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        guard let activity = parseResolvedActivity(resolutionOutput, package: storePackage) else {
            throw SmokeError.message(
                "The Android framework returned no \(storePackage) MAIN/LAUNCHER activity. Output: \(boundedReportText(resolutionOutput))"
            )
        }

        let startCommand = ["am", "start", "-W", "-n", activity]
        let startOutput: String
        do {
            startOutput = try await client.shell(startCommand, maxOutputBytes: 128 * 1024)
        } catch {
            throw SmokeError.message(
                "The resolved Store activity \(activity) could not be started: \(error.localizedDescription)"
            )
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        guard amStartSucceeded(startOutput) else {
            throw SmokeError.message(
                "Android rejected the resolved Store launch for \(activity); expected Status: ok. Output: \(boundedReportText(startOutput))"
            )
        }

        let pids = try await waitForPackageProcess(
            package: storePackage,
            client: client,
            runtime: runtime,
            session: session,
            bootID: bootID,
            timeout: 45
        )
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)

        let broker: ManagedGuestRootStatus
        do {
            broker = try await client.managedRootStatus()
            _ = try broker.validated()
        } catch {
            throw SmokeError.message(
                "The managed root broker was not valid after Store launch: \(error.localizedDescription)"
            )
        }
        guard broker.enabled, broker.rootOnly, broker.rootVisible else {
            throw SmokeError.message("The managed root broker lost its enabled root-only visible state after Store launch.")
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)

        let suOutput: String
        do {
            suOutput = try await client.shell([
                "/system/bin/su", "-c", "id -u",
            ], maxOutputBytes: 4 * 1024)
        } catch {
            throw SmokeError.message(
                "The managed root broker could not execute su after Store launch: \(error.localizedDescription)"
            )
        }
        let suUID = suOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard suUID == "0" else {
            throw SmokeError.message("The managed root broker returned su UID \(suUID) after Store launch; expected UID 0.")
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)

        return [
            "status": "observed_and_root_persisted",
            "package": storePackage,
            "resolved_activity": activity,
            "resolution": [
                "command": resolveCommand,
                "action": "android.intent.action.MAIN",
                "category": "android.intent.category.LAUNCHER",
                "output": boundedReportText(resolutionOutput),
            ],
            "launch": [
                "command": startCommand,
                "status": "ok",
                "timeout_seconds": 30,
                "output": boundedReportText(startOutput),
            ],
            "process": [
                "pids": pids.map { Int($0) },
                "stable_samples": 3,
                "stability_rule": "at_least_one_common_pid_across_three_consecutive_samples",
                "poll_interval_seconds": 1,
                "timeout_seconds": 45,
            ],
            "root_after_launch": Self.brokerDictionary(broker),
            "su_uid_after_launch": Int(suUID) ?? -1,
            "su_command": "/system/bin/su -c id -u",
            "boot_id": bootID,
            "session_epoch": session.epoch.uuidString,
            "same_boot_fence_verified": true,
            "authentication": "not_run",
            "downloads": "not_run",
            "play_integrity": "not_run",
            "service_acceptance": "not_run",
            "note": "A sign-in redirect or other expected launcher activity is allowed; exact activity identity and Google account state are not asserted.",
        ]
    }

    @MainActor
    static func waitForPackageProcess(
        package: String,
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        timeout: TimeInterval
    ) async throws -> [Int32] {
        let requiredStableSamples = 3
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var stableSamples = 0
        var commonPIDs: Set<Int32> = []
        var lastPIDs: [Int32] = []
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            let output = (try? await client.shell(["pidof", package], maxOutputBytes: 4 * 1024)) ?? ""
            let pids = parseProcessIDs(output)
            if pids.isEmpty {
                stableSamples = 0
                commonPIDs.removeAll(keepingCapacity: true)
                lastPIDs = []
            } else if stableSamples == 0 {
                stableSamples = 1
                commonPIDs = Set(pids)
                lastPIDs = pids
            } else {
                let overlap = commonPIDs.intersection(pids)
                if overlap.isEmpty {
                    // A non-empty sample after a PID replacement is a new
                    // process observation, not another stable sample.
                    stableSamples = 1
                    commonPIDs = Set(pids)
                } else {
                    stableSamples += 1
                    commonPIDs = overlap
                }
                lastPIDs = pids
                if stableSamples >= requiredStableSamples {
                    return commonPIDs.sorted()
                }
            }
            try await Task.sleep(for: .seconds(1))
        }
        let pidText = lastPIDs.isEmpty ? "none" : lastPIDs.map { String($0) }.joined(separator: ",")
        throw SmokeError.message(
            "The Store process did not remain present for \(requiredStableSamples) samples within \(Int(timeout)) seconds (last PIDs: \(pidText))."
        )
    }

    static func parseResolvedActivity(_ output: String, package: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            let value = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix(package + "/") else { continue }
            let activity = String(value.dropFirst(package.count + 1))
            guard !activity.isEmpty else { continue }
            return value
        }
        return nil
    }

    static func amStartSucceeded(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { return false }
            return String(fields[0]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "status"
                && String(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ok"
        }
    }

    static func parseProcessIDs(_ output: String) -> [Int32] {
        Set(output.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) })
            .filter { $0 > 0 }
            .sorted()
    }

    static func boundedReportText(_ value: String, maximumCharacters: Int = 2_000) -> String {
        guard value.count > maximumCharacters else { return value }
        return String(value.prefix(maximumCharacters)) + "\n...[truncated]"
    }

    /// Capture renderer evidence without turning a diagnostic gap into a
    /// runtime acceptance claim. The host engine's own log is authoritative
    /// for backend selection; SurfaceFlinger output is retained as a separate
    /// guest-side observation. The log read is a bounded tail so this helper
    /// cannot copy an unbounded emulator transcript into the report.
    @MainActor
    static func captureGraphicsObservation(
        requestedRenderer: String,
        runtimeLogURL: URL,
        client: ADBClient,
        bootID: String
    ) async -> [String: Any] {
        let maximumLogBytes = 512 * 1024
        let capture = readBoundedTextTail(at: runtimeLogURL, maximumBytes: maximumLogBytes)
        let logLines = capture.text.split(whereSeparator: \.isNewline).map(String.init)

        func firstLine(containing marker: String) -> String {
            logLines.first(where: { $0.contains(marker) })
                .map { boundedReportText($0) }
                ?? "unavailable"
        }

        let selectionLine = logLines.first(where: {
            $0.contains("emuglConfig_init:")
                && $0.contains("vulkan_mode_selected:")
                && $0.contains("gles_mode_selected:")
        })
        let selectedVulkan = selectionLine.flatMap {
            valueAfterGraphicsMarker("vulkan_mode_selected:", in: $0)
        }
        let selectedGLES = selectionLine.flatMap {
            valueAfterGraphicsMarker("gles_mode_selected:", in: $0)
        }

        var hostEngine: [String: Any] = [
            "path": runtimeLogURL.path,
            "status": capture.status,
            "maximum_tail_bytes": maximumLogBytes,
            "tail_bytes": capture.bytes,
            "tail_truncated": capture.truncated,
            "selection_line": selectionLine.map { boundedReportText($0) } ?? "unavailable",
            "selected_vulkan_backend": selectedVulkan ?? "unavailable",
            "selected_gles_backend": selectedGLES ?? "unavailable",
            "icd_line": firstLine(containing: "Setting ICD filenames for the loader"),
            "vulkan_device_line": firstLine(containing: "Selecting Vulkan device:"),
            "external_memory_line": firstLine(containing: "Using Vulkan externalMemoryMode:"),
            "graphics_adapter_vendor_line": firstLine(containing: "Graphics Adapter Vendor"),
            "graphics_adapter_line": logLines.first(where: {
                $0.contains("Graphics Adapter ") && !$0.contains("Graphics Adapter Vendor")
            }).map { boundedReportText($0) } ?? "unavailable",
            "graphics_api_line": firstLine(containing: "Graphics API Version"),
            // This is deliberately an observation field. A requested mode is
            // never treated as evidence that a host device was selected.
            "selection_observed_from_engine_log": selectionLine != nil,
            "hardware_claim": "not_claimed",
        ]
        if let error = capture.error {
            hostEngine["error"] = error
        }

        var surfaceFlinger: [String: Any] = [
            "command": ["dumpsys", "SurfaceFlinger"],
            "status": "unavailable",
            "gles": "unavailable",
            "gles_lines": [String](),
            "boot_id": bootID,
        ]
        do {
            let compositor = try await client.shell(
                ["dumpsys", "SurfaceFlinger"],
                maxOutputBytes: maximumLogBytes
            )
            let compositorLines = compositor.split(whereSeparator: \.isNewline).map(String.init)
            let glesLines = compositorLines.filter {
                $0.range(of: "GLES", options: [.caseInsensitive]) != nil
            }
            surfaceFlinger["status"] = glesLines.isEmpty
                ? "captured_without_gles_line"
                : "captured"
            surfaceFlinger["output_bytes"] = compositor.utf8.count
            surfaceFlinger["output_truncated"] = compositor.utf8.count >= maximumLogBytes
            let rendererLine = glesLines.first(where: {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("GLES:")
            }) ?? glesLines.first
            surfaceFlinger["gles"] = rendererLine.map { boundedReportText($0) } ?? "unavailable"
            surfaceFlinger["gles_lines"] = glesLines.prefix(16).map { boundedReportText($0) }
        } catch {
            surfaceFlinger["error"] = error.localizedDescription
        }

        return [
            "status": (capture.status == "captured"
                || (surfaceFlinger["status"] as? String) == "captured")
                ? "captured"
                : "unavailable",
            "requested_renderer": requestedRenderer,
            "boot_id": bootID,
            "host_engine": hostEngine,
            "surfaceflinger": surfaceFlinger,
            "observation_only": true,
            "note": "Backend and device fields come from runtime evidence; the requested renderer alone does not establish hardware selection, game performance, or external service acceptance.",
        ]
    }

    static func valueAfterGraphicsMarker(_ marker: String, in line: String) -> String? {
        guard let range = line.range(of: marker) else { return nil }
        let remainder = line[range.upperBound...]
        let value = remainder.split(whereSeparator: { $0 == " " || $0 == "\t" }).first
        guard let value, !value.isEmpty else { return nil }
        return String(value)
    }

    static func readBoundedTextTail(
        at url: URL,
        maximumBytes: Int
    ) -> (status: String, text: String, bytes: Int, truncated: Bool, error: String?) {
        guard maximumBytes > 0 else {
            return ("unavailable", "", 0, false, "The bounded log size must be positive.")
        }
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else {
            return ("unavailable", "", 0, false, "Runtime log does not exist: \(url.path)")
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let fileSize = try handle.seekToEnd()
            let maximum = UInt64(maximumBytes)
            let offset = fileSize > maximum ? fileSize - maximum : 0
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: maximumBytes) ?? Data()
            return (
                "captured",
                String(decoding: data, as: UTF8.self),
                data.count,
                fileSize > maximum,
                nil
            )
        } catch {
            return ("unavailable", "", 0, false, error.localizedDescription)
        }
    }

    static func validatedMemoryProbeAPK(path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw SmokeError.message("MEOMEOPLAYER_MEMORY_PROBE_APK must be an absolute APK path.")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path),
              let attributes = try? manager.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw SmokeError.message("The own memory probe APK is not a regular file: \(url.path)")
        }
        return url
    }

    /// Capture a small, read-only root-daemon readiness bundle before the
    /// disposable runtime is stopped. Every probe is tied to this smoke's
    /// private ADB server, active runtime session, and expected guest boot id.
    /// The transcript is bounded and dmesg is diagnostic-only: a permission
    /// failure there is recorded rather than treated as a smoke failure.
    @MainActor
    static func captureRootReadinessDiagnostics(
        verifiedSystem: VerifiedManagedAndroidSystem?,
        runtime: AndroidRuntime,
        session: RuntimeSession?,
        expectedBootID: String?,
        reportURL: URL,
        instanceID: UUID,
        maximumBytes: Int = 512 * 1024,
        timeout: TimeInterval = 8
    ) async -> [String: Any] {
        guard let verifiedSystem, let session,
              let expectedBootID,
              !expectedBootID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ["status": "skipped", "reason": "The smoke did not retain a boot fence for diagnostics."]
        }
        guard maximumBytes > 0, timeout > 0, timeout.isFinite else {
            return ["status": "failed", "error": "Root readiness diagnostic bounds are invalid."]
        }
        guard session.deviceID == instanceID,
              session.processID > 0,
              (5_038...65_535).contains(session.adbServerPort),
              runtime.activeSessions[session.deviceID] == session,
              runtime.isRunning(session: session),
              runtime.discoverLingeringSessions().contains(session) else {
            return ["status": "skipped", "reason": "The smoke session is no longer the active owned runtime."]
        }

        let client = ADBClient(
            adb: verifiedSystem.adbURL,
            serial: session.adbSerial,
            runner: ProcessRunnerADBAdapter(timeout: timeout, outputLimit: maximumBytes),
            sessionFence: MemorySessionFence(
                instanceID: session.deviceID,
                sessionEpoch: session.epoch,
                bootID: expectedBootID
            ),
            serverPort: session.adbServerPort
        )
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let probes: [(label: String, command: [String], maximumBytes: Int)] = [
            // Kernel/init evidence gets first claim on the diagnostic budget;
            // a broad logcat tail must never consume it before dmesg returns.
            ("dmesg", ["dmesg"], 192 * 1024),
            ("sys.boot_completed", ["getprop", "sys.boot_completed"], 8 * 1024),
            ("dev.bootcomplete", ["getprop", "dev.bootcomplete"], 8 * 1024),
            ("init.svc.meomeorootd", ["getprop", "init.svc.meomeorootd"], 8 * 1024),
            ("root_socket", ["ls", "-lZ", "/dev/socket/meomeorootd"], 8 * 1024),
            ("root_daemon_pid", ["pidof", "meomeorootd"], 8 * 1024),
            (
                "logcat_root_tags",
                [
                    "logcat", "-b", "all", "-d", "-t", "2000", "-s",
                    "init:V", "meomeorootd:V", "libc:V", "DEBUG:V", "*:S",
                ],
                192 * 1024
            ),
            ("logcat_all_tail", ["logcat", "-b", "all", "-d", "-t", "2000"], 64 * 1024),
        ]

        var transcript = Data()
        var records: [[String: Any]] = []
        var errors: [String] = []
        var ownershipLost = false

        func appendTranscript(_ text: String) {
            guard transcript.count < maximumBytes else { return }
            let remaining = maximumBytes - transcript.count
            transcript.append(Data(text.utf8).prefix(remaining))
        }

        func ownsCurrentBoot() async -> Bool {
            guard runtime.activeSessions[session.deviceID] == session,
                  runtime.isRunning(session: session),
                  runtime.discoverLingeringSessions().contains(session) else {
                return false
            }
            guard let currentBootID = try? await client.bootID() else { return false }
            return currentBootID == expectedBootID
        }

        for probe in probes {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                errors.append("The root readiness diagnostic deadline expired before \(probe.label).")
                break
            }
            guard await ownsCurrentBoot() else {
                ownershipLost = true
                errors.append("The owned guest session or boot id changed before \(probe.label).")
                break
            }

            let startedAt = ProcessInfo.processInfo.systemUptime
            do {
                let output = try await client.shell(probe.command, maxOutputBytes: probe.maximumBytes)
                let outputData = Data(output.utf8)
                let label = "\n=== \(probe.label) :: \(probe.command.joined(separator: " ")) ===\n"
                appendTranscript(label)
                appendTranscript(output)
                records.append([
                    "label": probe.label,
                    "status": "captured",
                    "bytes": outputData.count,
                    "maximum_bytes": probe.maximumBytes,
                    "query_truncated": outputData.count >= probe.maximumBytes,
                    "transcript_truncated": transcript.count >= maximumBytes,
                    "elapsed_ms": Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000),
                ])
            } catch {
                let message = error.localizedDescription
                appendTranscript("\n=== \(probe.label) :: error ===\n\(message)\n")
                records.append([
                    "label": probe.label,
                    "status": "failed",
                    "maximum_bytes": probe.maximumBytes,
                    "error": message,
                    "elapsed_ms": Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000),
                ])
                errors.append("\(probe.label): \(message)")
            }

            guard await ownsCurrentBoot() else {
                ownershipLost = true
                errors.append("The owned guest session or boot id changed after \(probe.label).")
                break
            }
        }

        let manager = FileManager.default
        let parent = reportURL.deletingLastPathComponent().standardizedFileURL
        let destinationURL = parent.appendingPathComponent(
            "managed-android-root-readiness-\(instanceID.uuidString).log",
            isDirectory: false
        )
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            guard !manager.fileExists(atPath: destinationURL.path) else {
                throw SmokeError.message("The unique root readiness diagnostic path already exists.")
            }
            guard manager.createFile(
                atPath: destinationURL.path,
                contents: transcript,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw SmokeError.message("The root readiness diagnostic file could not be created.")
            }
            let attributes = try manager.attributesOfItem(atPath: destinationURL.path)
            guard let permissions = attributes[.posixPermissions] as? NSNumber,
                  permissions.intValue & 0o777 == 0o600 else {
                throw SmokeError.message("The root readiness diagnostic file was not created with private 0600 permissions.")
            }
        } catch {
            errors.append("Could not preserve root readiness diagnostics: \(error.localizedDescription)")
            try? manager.removeItem(at: destinationURL)
            return [
                "status": "failed",
                "records": records,
                "bytes": transcript.count,
                "maximum_bytes": maximumBytes,
                "errors": errors,
            ]
        }

        return [
            "status": ownershipLost ? "skipped" : (errors.isEmpty ? "captured" : "partial"),
            "path": destinationURL.path,
            "bytes": transcript.count,
            "maximum_bytes": maximumBytes,
            "timeout_seconds": timeout,
            "records": records,
            "errors": errors,
        ]
    }

    /// Capture only this smoke's guest log buffers before the disposable
    /// runtime is stopped/reset. The ownership checks intentionally happen
    /// before constructing ADB, so a stale session can never cause a command
    /// to be sent to another emulator or to the default ADB server.
    @MainActor
    static func captureFailureGuestLogcat(
        verifiedSystem: VerifiedManagedAndroidSystem?,
        runtime: AndroidRuntime,
        session: RuntimeSession?,
        reportURL: URL,
        instanceID: UUID
    ) async -> [String: Any] {
        guard let verifiedSystem, let session else {
            return ["status": "skipped"]
        }
        guard session.processID > 0,
              (5_038...65_535).contains(session.adbServerPort),
              runtime.activeSessions[session.deviceID] == session,
              runtime.isRunning(session: session),
              runtime.discoverLingeringSessions().contains(session) else {
            return ["status": "skipped"]
        }

        let maximumBytes = 512 * 1024
        let logcatClient = ADBClient(
            adb: verifiedSystem.adbURL,
            serial: session.adbSerial,
            runner: ProcessRunnerADBAdapter(
                timeout: 8,
                outputLimit: maximumBytes
            ),
            serverPort: session.adbServerPort
        )
        let logcat: String
        do {
            logcat = try await logcatClient.shell([
                "logcat", "-b", "main",
                "-b", "system",
                "-b", "crash",
                "-d", "-t", "400",
            ], maxOutputBytes: maximumBytes)
        } catch {
            return [
                "status": "failed",
                "error": error.localizedDescription,
            ]
        }

        let data = Data(logcat.utf8)
        guard data.count <= maximumBytes else {
            return [
                "status": "failed",
                "error": "Guest logcat exceeded the 512 KiB diagnostic bound.",
            ]
        }

        let manager = FileManager.default
        let parent = reportURL.deletingLastPathComponent().standardizedFileURL
        let destinationURL = parent.appendingPathComponent(
            "managed-android-guest-logcat-\(instanceID.uuidString).log",
            isDirectory: false
        )
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            guard !manager.fileExists(atPath: destinationURL.path) else {
                throw SmokeError.message("The unique guest logcat diagnostic path already exists.")
            }
            guard manager.createFile(
                atPath: destinationURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw SmokeError.message("The guest logcat diagnostic file could not be created.")
            }
            let attributes = try manager.attributesOfItem(atPath: destinationURL.path)
            guard let permissions = attributes[.posixPermissions] as? NSNumber,
                  permissions.intValue & 0o777 == 0o600 else {
                throw SmokeError.message("The guest logcat diagnostic file was not created with private 0600 permissions.")
            }
            return [
                "status": "captured",
                "path": destinationURL.path,
            ]
        } catch {
            try? manager.removeItem(at: destinationURL)
            return [
                "status": "failed",
                "error": error.localizedDescription,
            ]
        }
    }

    /// Preserve only bounded engine log tails before the disposable runtime is
    /// removed. This is intentionally host-local: it never calls ADB, reads
    /// guest logcat, follows symlinks, or traverses outside this smoke's
    /// runtime directory.
    static func preserveFailureDiagnostics(
        runtimeBase: URL,
        reportURL: URL,
        instanceID: UUID,
        maximumFiles: Int = 8,
        maximumTailBytes: Int = 512 * 1024
    ) -> [String: Any] {
        let manager = FileManager.default
        let root = runtimeBase.standardizedFileURL
        let rootResolved = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = rootResolved.path.hasSuffix("/") ? rootResolved.path : rootResolved.path + "/"
        let rootPathPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let diagnosticsDirectory = reportURL.deletingLastPathComponent()
            .appendingPathComponent("managed-guest-diagnostics-\(instanceID.uuidString)", isDirectory: true)
        var result: [String: Any] = [
            "status": "starting",
            "runtime_base": root.path,
            "directory": diagnosticsDirectory.path,
            "maximum_files": maximumFiles,
            "maximum_tail_bytes": maximumTailBytes,
            "original_paths": [],
            "copied_paths": [],
            "files": [],
            "errors": [],
        ]
        var originalPaths: [String] = []
        var copiedPaths: [String] = []
        var fileRecords: [[String: Any]] = []
        var errors: [String] = []

        guard maximumFiles > 0, maximumTailBytes > 0 else {
            result["status"] = "failed"
            result["errors"] = ["Diagnostic bounds must be positive."]
            return result
        }
        guard manager.fileExists(atPath: root.path) else {
            result["status"] = "unavailable"
            result["errors"] = ["Owned runtime directory does not exist: \(root.path)"]
            return result
        }
        do {
            try manager.createDirectory(at: diagnosticsDirectory, withIntermediateDirectories: true)
        } catch {
            result["status"] = "failed"
            result["errors"] = ["Could not create diagnostics directory: \(error.localizedDescription)"]
            return result
        }

        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
        ]
        var candidates: [(url: URL, relativePath: String, byteCount: UInt64)] = []
        if let enumerator = manager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: []
        ) {
            for case let url as URL in enumerator {
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                guard resolved.path.hasPrefix(rootPrefix) else {
                    if let values = try? url.resourceValues(forKeys: [.isDirectoryKey]), values.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                    errors.append("Could not inspect \(url.path)")
                    continue
                }
                if values.isSymbolicLink == true {
                    if values.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                guard values.isRegularFile == true,
                      url.pathExtension.lowercased() == "log" else {
                    continue
                }
                guard url.path.hasPrefix(rootPathPrefix) else { continue }
                let relativePath = String(url.path.dropFirst(rootPathPrefix.count))
                let components = relativePath.split(separator: "/").map(String.init)
                guard !components.isEmpty,
                      components.allSatisfy({ $0 != "." && $0 != ".." }),
                      !Self.isSensitiveDiagnosticPath(components) else {
                    continue
                }
                candidates.append((
                    url: url,
                    relativePath: relativePath,
                    byteCount: UInt64(values.fileSize ?? 0)
                ))
            }
        } else {
            errors.append("Could not enumerate owned runtime directory: \(root.path)")
        }

        candidates.sort { $0.relativePath < $1.relativePath }
        if candidates.count > maximumFiles {
            errors.append("Diagnostic file limit reached; skipped \(candidates.count - maximumFiles) additional log files.")
        }

        for candidate in candidates.prefix(maximumFiles) {
            let destination = diagnosticsDirectory.appendingPathComponent(candidate.relativePath, isDirectory: false)
            var record: [String: Any] = [
                "original_path": candidate.url.path,
                "copied_path": destination.path,
                "original_bytes": String(candidate.byteCount),
            ]
            originalPaths.append(candidate.url.path)
            do {
                let values = try candidate.url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true else {
                    throw SmokeError.message("Log changed to a non-regular or symbolic file before copying.")
                }
                let parent = destination.deletingLastPathComponent()
                try manager.createDirectory(at: parent, withIntermediateDirectories: true)
                let handle = try FileHandle(forReadingFrom: candidate.url)
                defer { try? handle.close() }
                let fileSize = try handle.seekToEnd()
                let offset = fileSize > UInt64(maximumTailBytes)
                    ? fileSize - UInt64(maximumTailBytes)
                    : 0
                try handle.seek(toOffset: offset)
                let tail = try handle.read(upToCount: maximumTailBytes) ?? Data()
                try tail.write(to: destination, options: .atomic)
                let digest = SHA256.hash(data: tail)
                    .map { String(format: "%02x", $0) }
                    .joined()
                record["bytes"] = tail.count
                record["tail_bytes"] = tail.count
                record["tail_sha256"] = digest
                record["truncated"] = fileSize > UInt64(maximumTailBytes)
                copiedPaths.append(destination.path)
            } catch {
                record["error"] = error.localizedDescription
                errors.append("\(candidate.url.path): \(error.localizedDescription)")
            }
            fileRecords.append(record)
        }

        result["original_paths"] = originalPaths
        result["copied_paths"] = copiedPaths
        result["files"] = fileRecords
        result["errors"] = errors
        result["status"] = errors.isEmpty
            ? (fileRecords.isEmpty ? "no_log_files" : "copied")
            : (fileRecords.isEmpty ? "failed" : "partial")

        do {
            let manifestURL = diagnosticsDirectory.appendingPathComponent("manifest.json", isDirectory: false)
            try writeReport(result, to: manifestURL)
            result["manifest_path"] = manifestURL.path
        } catch {
            let message = "Could not write diagnostics manifest: \(error.localizedDescription)"
            errors.append(message)
            result["errors"] = errors
            result["status"] = fileRecords.isEmpty ? "failed" : "partial"
        }
        return result
    }

    static func isSensitiveDiagnosticPath(_ components: [String]) -> Bool {
        let sensitiveTokens = [
            "token", "credential", "secret", "password", "passwd", "auth",
            "cookie", "keystore", "private", "config", "userdata", "user-data",
            "account", "accounts", "keychain", ".pem", ".key",
        ]
        return components.contains { component in
            let lower = component.lowercased()
            return sensitiveTokens.contains { lower == $0 || lower.contains($0) }
        }
    }

    @MainActor
    static func waitForMemoryProbePID(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        timeout: TimeInterval
    ) async throws -> Int32 {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            if let output = try? await client.shell(
                ["pidof", "dev.orbit.memoryprobe"],
                maxOutputBytes: 64 * 1024
            ),
               let first = output.split(whereSeparator: \.isWhitespace).first,
               let pid = Int32(first),
               pid > 0 {
                return pid
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw SmokeError.message("Own memory probe did not start within \(Int(timeout)) seconds.")
    }

    @MainActor
    static func runMemoryProbe(
        apkURL: URL,
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String
    ) async throws -> [String: Any] {
        let fence = MemorySessionFence(
            instanceID: session.deviceID,
            sessionEpoch: session.epoch,
            bootID: bootID,
            configRevision: 1
        )
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        // The runtime is a fresh private guest. Removing a stale package first
        // keeps this probe deterministic if a failed install left a package in
        // the disposable data directory; this can never touch another guest.
        _ = try? await client.uninstall("dev.orbit.memoryprobe")
        _ = try await client.install(apkURL)
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        _ = try await client.shell([
            "am", "start", "-W", "-n",
            "dev.orbit.memoryprobe/dev.orbit.memoryprobe.MainActivity",
        ], maxOutputBytes: 128 * 1024)
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        let pid = try await waitForMemoryProbePID(
            client: client,
            runtime: runtime,
            session: session,
            bootID: bootID,
            timeout: 60
        )
        let process = try await client.process(pid: pid, session: fence)
        guard process.commandLine?.hasPrefix("dev.orbit.memoryprobe") == true else {
            throw SmokeError.message("The memory probe PID was not owned by dev.orbit.memoryprobe.")
        }

        var memoryResult: (region: MemoryRegion, read: MemoryRead)?
        var mapsAttempts = 0
        // ART may add mappings just after launch. Retry only the explicit
        // mapping-change fence; PID, start-time, boot, and before/after maps
        // checks remain mandatory for every read attempt.
        while memoryResult == nil && mapsAttempts < 30 {
            mapsAttempts += 1
            do {
                try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
                let mapped = try await client.refreshMaps(for: process)
                guard let libc = mapped.regions.first(where: {
                    $0.isReadable && $0.fileOffset == 0 && ($0.pathname?.contains("libc.so") == true)
                }) else {
                    throw SmokeError.message("The memory probe has no readable libc ELF mapping.")
                }
                let read = try await client.readMemory(
                    process: mapped.process,
                    address: libc.startAddress,
                    length: 32
                )
                memoryResult = (libc, read)
            } catch ADBClientError.mappingChanged {
                if mapsAttempts == 30 { throw ADBClientError.mappingChanged }
                try await Task.sleep(for: .milliseconds(250))
            }
        }

        guard let (libc, read) = memoryResult else {
            throw ADBClientError.mappingChanged
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        guard read.status == .complete,
              read.returnedBytes == 32,
              Array(read.data.prefix(4)) == [0x7f, 0x45, 0x4c, 0x46] else {
            throw SmokeError.message("The fenced own-app memory read was not a complete 32-byte ELF header.")
        }
        return [
            "target": "own dev.orbit.memoryprobe process",
            "package": "dev.orbit.memoryprobe",
            "pid": Int(pid),
            "start_time_ticks": String(process.startTimeTicks),
            "boot_id": bootID,
            "library": libc.pathname ?? "",
            "address": String(format: "0x%llx", libc.startAddress),
            "bytes": read.returnedBytes,
            "status": read.status.rawValue,
            "consistency": read.consistency.rawValue,
            "maps_refresh_attempts": mapsAttempts,
            "maps_retries": max(0, mapsAttempts - 1),
            "prefix": read.data.prefix(4).map { String(format: "%02x", $0) }.joined(),
        ]
    }

    @MainActor
    static func assertFence(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String
    ) async throws {
        guard runtime.activeSessions[session.deviceID]?.epoch == session.epoch,
              runtime.isRunning(session: session) else {
            throw SmokeError.message("The managed Android runtime session epoch changed or stopped.")
        }
        let currentBootID = try await client.bootID()
        guard currentBootID == bootID else {
            throw SmokeError.message("The managed Android guest boot ID changed during the smoke.")
        }
    }

    @MainActor
    static func collectStoreInventory(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String
    ) async throws -> [String: Any] {
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        let packageOutput = try await client.shell(["pm", "list", "packages", "-U"], maxOutputBytes: 2 * 1_048_576)
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        let records = parsePackageInventory(packageOutput)
        var packages: [String: Any] = [:]
        var activities: [String: Any] = [:]
        for package in googlePackages {
            let record = records[package] ?? PackageRecord(package: package, uids: [], raw: [])
            let unambiguous = record.uids.count == 1
            let paths: [String]
            let activity: String?
            if records[package] != nil, unambiguous {
                paths = (try? await client.shell(["pm", "path", package], maxOutputBytes: 64 * 1024))?
                    .split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.hasPrefix("package:") } ?? []
                try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
                let resolution = (try? await client.shell([
                    "cmd", "package", "resolve-activity", "--brief", package,
                ], maxOutputBytes: 64 * 1024)) ?? ""
                activity = resolution.split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .last(where: { $0.hasPrefix(package + "/") })
                try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            } else {
                paths = []
                activity = nil
            }
            packages[package] = [
                "package": package,
                "uids": record.uids,
                "uid": record.uids.count == 1 ? record.uids[0] : NSNull(),
                "ambiguous_uid": !unambiguous,
                "installed": records[package] != nil && unambiguous,
                "paths": paths,
            ]
            activities[package] = activity ?? NSNull()
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        let complete = googlePackages.allSatisfy { package in
            guard let record = packages[package] as? [String: Any] else { return false }
            return record["installed"] as? Bool == true
                && !(record["paths"] as? [String] ?? []).isEmpty
        }
        return [
            "status": complete ? "complete_inventory" : "partial",
            "boot_id": bootID,
            "packages": packages,
            "activities": activities,
            "all_core_packages_installed": complete,
            "sign_in": "not_run",
            "downloads": "not_run",
            "play_integrity": "not_run",
        ]
    }

    struct PackageRecord {
        let package: String
        let uids: [UInt32]
        let raw: [String]
    }

    static func parsePackageInventory(_ output: String) -> [String: PackageRecord] {
        var uids: [String: Set<UInt32>] = [:]
        var raw: [String: [String]] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let value = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("package:") else { continue }
            let fields = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = fields.first else { continue }
            let package = String(first.dropFirst("package:".count))
            guard package.range(of: "^[A-Za-z][A-Za-z0-9_]*(?:\\.[A-Za-z][A-Za-z0-9_]*)+$", options: .regularExpression) != nil else { continue }
            raw[package, default: []].append(value)
            for field in fields.dropFirst() where field.hasPrefix("uid:") {
                if let uid = UInt32(field.dropFirst("uid:".count)) {
                    uids[package, default: []].insert(uid)
                }
            }
        }
        return raw.mapValues { value in
            let package = value.first.flatMap { line in
                let first = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first ?? ""
                return String(first.dropFirst("package:".count))
            } ?? ""
            return PackageRecord(package: package, uids: (uids[package] ?? []).sorted(), raw: value)
        }
    }

    @MainActor
    static func runRootStoreAcceptance(
        repositoryRoot: URL,
        probeAPKPath: String,
        system: VerifiedManagedAndroidSystem,
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        outputDirectory: URL,
        instanceID: UUID
    ) async throws -> [String: Any] {
        guard probeAPKPath.hasPrefix("/") else {
            throw SmokeError.message("The root probe APK path must be absolute.")
        }
        let probeURL = URL(fileURLWithPath: probeAPKPath).standardizedFileURL
        let manager = FileManager.default
        guard manager.fileExists(atPath: probeURL.path),
              let attributes = try? manager.attributesOfItem(atPath: probeURL.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw SmokeError.message("The root probe APK is not a regular file: \(probeURL.path)")
        }
        let scriptURL = repositoryRoot.appendingPathComponent("Scripts/check-managed-root-store.py", isDirectory: false)
        guard manager.isExecutableFile(atPath: URL(fileURLWithPath: "/usr/bin/env").path),
              manager.fileExists(atPath: scriptURL.path) else {
            throw SmokeError.message("The managed root/store acceptance script or /usr/bin/env is missing.")
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        let childReportURL = outputDirectory.appendingPathComponent(
            "managed-root-store-acceptance-\(instanceID.uuidString).json",
            isDirectory: false
        )
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [
                "python3",
                scriptURL.path,
                "--live",
                "--adb", system.adbURL.path,
                "--serial", session.adbSerial,
                "--adb-server-port", String(session.adbServerPort),
                "--root-probe-apk", probeURL.path,
                "--report", childReportURL.path,
            ],
            timeout: 180
        )
        var childReport = try readBoundedJSON(at: childReportURL)
        childReport["harness_process_exit_code"] = result.status
        childReport["harness_adb_serial"] = session.adbSerial
        childReport["harness_adb_server_port"] = session.adbServerPort
        if result.status != 0,
           childReport["status"] as? String != "partial" {
            let stderr = String(decoding: result.stderr.prefix(4 * 1024), as: UTF8.self)
            let diagnostic = childReport["error"] as? String ?? stderr
            throw SmokeError.message("The managed root/store acceptance script failed (exit \(result.status)): \(diagnostic). Report: \(childReportURL.path)")
        }
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        return childReport
    }

    static func rootProbeClaimsPassed(_ report: [String: Any]) -> Bool {
        guard let claims = report["claims"] as? [String: Any] else { return false }
        return claims["app_uid_denied_before_grant"] as? Bool == true
            && claims["app_uid_root_after_grant"] as? Bool == true
            && claims["app_uid_denied_after_revoke"] as? Bool == true
    }

    static func brokerDictionary(_ status: ManagedGuestRootStatus) -> [String: Any] {
        [
            "daemon": status.daemon,
            "enabled": status.enabled,
            "root_only": status.rootOnly,
            "root_visible": status.rootVisible,
            "granted_uids": status.grantedUIDs,
        ]
    }

    static func updatedClaims(_ value: Any?, values: [String: Any]) -> [String: Any] {
        var claims = value as? [String: Any] ?? [:]
        for (key, replacement) in values { claims[key] = replacement }
        return claims
    }

    static func readBoundedJSON(at url: URL, maximumBytes: Int = 2 * 1_048_576) throws -> [String: Any] {
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size >= 0, size <= maximumBytes else {
            throw SmokeError.message("The acceptance report is missing or exceeds its bounded size limit: \(url.path)")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else {
            throw SmokeError.message("The acceptance report exceeded its bounded size limit: \(url.path)")
        }
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SmokeError.message("The acceptance report is not a JSON object: \(url.path)")
        }
        return value
    }

    static func writeReport(_ report: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
