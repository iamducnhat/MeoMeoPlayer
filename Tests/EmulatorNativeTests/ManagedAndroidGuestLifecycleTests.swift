import XCTest
import Foundation
import CryptoKit
import Combine
import IOSurface
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Long-running native lifecycle coverage for the managed Android guest.
///
/// This test is deliberately opt-in. It launches the real Swift
/// `AndroidRuntime` and `DisplayBridge`, uses the package's own ADB client for
/// a bounded Home/Settings workload, and never installs an APK or opens an
/// online game. Its purpose is to catch a native renderer/lifecycle failure
/// that a short boot smoke cannot expose.
final class ManagedAndroidGuestLifecycleTests: XCTestCase {
    @MainActor
    func testManagedAndroidLongHardwareLifecycle() async throws {
        try await runLongHardwareLifecycle(policy: .managedGoogleStore)
    }

    @MainActor
    func testAOSPAndroidNativeIOSurfaceLifecycle() async throws {
        try await runLongHardwareLifecycle(policy: .aospOnly)
    }

    @MainActor
    private func runLongHardwareLifecycle(policy: LifecycleDistributionPolicy) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment[policy.runEnvironment] == "1" else {
            throw XCTSkip(policy.optInMessage)
        }
        guard let packageText = environment[policy.packageEnvironment], !packageText.isEmpty else {
            throw LifecycleError.message(
                "Set \(policy.packageEnvironment) to an absolute verified MeoMeo Android package."
            )
        }
        guard packageText.hasPrefix("/") else {
            throw LifecycleError.message("\(policy.packageEnvironment) must be an absolute package path.")
        }
        // Resolve the harness-only storage override before creating any
        // runtime object or private runtime directory. This keeps malformed
        // requests outside the Android startup path and preserves the
        // production/runtime six-GB floor.
        let managedDiskGB = try Self.managedDiskGB(from: environment)
        let duration = try policy.duration(from: environment)
        let workloadMode = try policy.workloadMode(from: environment)
        let transport = try policy.transport(from: environment)
        if transport == .iosurface {
            guard environment["MEOMEOPLAYER_IOSURFACE"] == "1" else {
                throw LifecycleError.message(
                    "IOSurface lifecycle mode requires MEOMEOPLAYER_IOSURFACE=1; the production/default lifecycle remains MMAP."
                )
            }
            guard duration >= Self.minimumNativeIOSurfaceDuration else {
                throw LifecycleError.message(
                    "IOSurface lifecycle mode requires at least \(Int(Self.minimumNativeIOSurfaceDuration)) seconds for a fresh candidate proof."
                )
            }
        }
        let runtimeBridgeScript = try Self.optionalAbsoluteURL(
            environment["ORBIT_RUNTIME_BRIDGE"],
            variable: "ORBIT_RUNTIME_BRIDGE"
        )
        let runtimePython = try Self.optionalAbsoluteURL(
            environment["ORBIT_RUNTIME_PYTHON"],
            variable: "ORBIT_RUNTIME_PYTHON"
        )

        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let outputDirectory = repositoryRoot.appendingPathComponent("output/native", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let instanceID = UUID()
        let packageURL = URL(fileURLWithPath: packageText, isDirectory: true).standardizedFileURL
        let runtimeBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-managed-android-long-\(instanceID.uuidString)", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: runtimeBase.path) else {
            throw LifecycleError.message("The private long-run runtime directory already exists; refusing to reuse it.")
        }
        let reportURL: URL
        if let reportText = environment[policy.reportEnvironment], !reportText.isEmpty {
            guard reportText.hasPrefix("/") else {
                throw LifecycleError.message("\(policy.reportEnvironment) must be an absolute report path.")
            }
            reportURL = URL(fileURLWithPath: reportText).standardizedFileURL
        } else {
            reportURL = outputDirectory.appendingPathComponent(policy.defaultReportFilename)
        }

        let diagnosticsBefore = Self.snapshotDiagnosticReports()
        let childDiagnosticsBefore = Self.snapshotRuntimeDiagnostics(at: runtimeBase)
        let crashpadMetadataBefore = Self.snapshotCrashpadMetadata(at: runtimeBase)
        let startedAt = ProcessInfo.processInfo.systemUptime

        var configuration = DeviceConfiguration()
        configuration.cpuCount = 4
        configuration.memoryMB = 4_096
        configuration.diskGB = managedDiskGB
        configuration.imagePackage = ManagedAndroidSystem.packageID
        configuration.displayWidth = 1_600
        configuration.displayHeight = 900
        configuration.displayDPI = 240
        configuration.maxFPS = 60
        configuration.graphics = "host"
        configuration.rootEnabled = true
        configuration.quickBoot = false
        configuration.audioEnabled = false

        let instance = DeviceInstance(
            id: instanceID,
            name: "MeoMeoPlayer Native Lifecycle \(instanceID.uuidString.prefix(8))",
            configuration: configuration,
            identity: .generated(preset: .pixel5)
        )

        var report: [String: Any] = [
            "schema": "meomeoplayer.managed-android-long-lifecycle.v1",
            "distribution_policy": policy.rawValue,
            "distribution_mode_expected": policy.expectedDistributionMode.rawValue,
            "status": "starting",
            "stage": "initializing",
            "package_path": packageURL.path,
            "report_path": reportURL.path,
            "runtime_base": runtimeBase.path,
            "instance_id": instanceID.uuidString,
            "duration_requested_seconds": duration,
            "duration_bound_seconds": Self.maximumDuration,
            "storage": Self.managedDiskEvidence(for: managedDiskGB),
            "transport_requested": transport.rawValue,
            "workload_mode": workloadMode.rawValue,
            "workload": [
                "online_games": false,
                "mode": workloadMode.rawValue,
                "contexts": workloadMode.expectedContextNames,
                "context_interval_seconds": Self.contextInterval,
                "transport": transport.workloadName,
            ],
            "configuration": [
                "cpu_count": configuration.cpuCount,
                "memory_mb": configuration.memoryMB,
                "disk_gb_requested": managedDiskGB,
                "disk_gb_effective": configuration.diskGB,
                "display_width": configuration.displayWidth,
                "display_height": configuration.displayHeight,
                "graphics": configuration.graphics,
                "root_enabled": configuration.rootEnabled,
                "quick_boot": configuration.quickBoot,
                "transport": transport.rawValue,
            ],
            "claims": [
                "managed_package_verified": false,
                "distribution_manifest_verified": false,
                "google_core_packages_absent": false,
                "browser_package_verified": false,
                "canonical_package_unchanged": false,
                "boot_fence_verified": false,
                "root_uid_zero": false,
                "display_mmap_verified": false,
                "display_iosurface_verified": false,
                "frame_sequence_progressed": false,
                "angle_metal_hardware_verified": false,
                "no_software_renderer_observed": false,
                "guest_anr_free": false,
                "runtime_exit_status_zero": false,
                "netsim_process_gone": false,
                "netsim_ini_removed": false,
                "netsim_forced": false,
            ],
            "canonical_before": NSNull(),
            "canonical_after": NSNull(),
            "diagnostics_before": [
                "macos": diagnosticsBefore,
                "runtime_artifacts": childDiagnosticsBefore,
                "crashpad_metadata": crashpadMetadataBefore,
            ],
        ]
        try Self.writeReport(report, to: reportURL)

        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let bridge = DisplayBridge()
        var verifiedSystem: VerifiedManagedAndroidSystem?
        var session: RuntimeSession?
        var runtimeLogURL: URL?
        var failure: String?
        var cleanupErrors: [String] = []
        var canonicalBefore: CanonicalPackageSnapshot?
        var guestANRClient: ADBClient?
        var guestANRBegin: GuestANRLogGate.Snapshot?
        var guestANRGateComplete = false
        var adbRootAttempted = false

        do {
            report["stage"] = "loading_package"
            try Self.writeReport(report, to: reportURL)
            let system = try ManagedAndroidSystem.load(from: packageURL)
            verifiedSystem = system
            canonicalBefore = try Self.canonicalSnapshot(system)
            report["canonical_before"] = canonicalBefore?.dictionary ?? [:]
            guard system.manifest.packageID == ManagedAndroidSystem.packageID,
                  system.image.package == ManagedAndroidSystem.packageID,
                  system.image.abi == ManagedAndroidSystem.abi else {
                throw LifecycleError.message("The verified package is not the managed ARM64 MeoMeo Android distribution.")
            }
            let distributionEvidence = try Self.distributionManifestEvidence(
                system: system,
                policy: policy
            )

            let engineDirectory = system.engineURL.deletingLastPathComponent()
            let markerURL = engineDirectory.appendingPathComponent("lib64/meomeo-angle-metal.json")
            guard FileManager.default.fileExists(atPath: markerURL.path) else {
                throw LifecycleError.message("The managed engine has no ANGLE/Metal compatibility declaration.")
            }
            let marker = try Self.readANGLEMetalMarker(at: markerURL)
            let graphicsEnvironment = try HostGraphicsPolicy.environment(
                renderer: configuration.graphics,
                engineDirectory: engineDirectory
            )
            guard marker.backend == "angle-metal",
                  graphicsEnvironment["ANGLE_DEFAULT_PLATFORM"] == "metal",
                  graphicsEnvironment["ANDROID_EGL_ON_EGL"] == "1" else {
                throw LifecycleError.message("The host graphics policy did not select the verified ANGLE/Metal path.")
            }
            report["managed_system"] = [
                "release_id": system.releaseID,
                "manifest_sha256": system.manifestSHA256,
                "engine_sha256": system.engineSHA256,
                "engine_path": system.engineURL.path,
                "adb_path": system.adbURL.path,
                "image_path": system.image.directory.path,
                "distribution_mode": system.distributionMode.rawValue,
                "distribution_evidence": distributionEvidence,
            ]
            report["graphics_declaration"] = [
                "path": markerURL.path,
                "schema": marker.schema,
                "backend": marker.backend,
                "environment": graphicsEnvironment,
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: [
                    "managed_package_verified": true,
                    "distribution_manifest_verified": true,
                ]
            )
            try Self.writeReport(report, to: reportURL)

            let engineIdentity = AndroidRuntimeEngineIdentity(
                enginePath: system.engineURL,
                engineSHA256: system.engineSHA256
            )
            let distribution = system.runtimeDistributionIdentity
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
            let logURL = runtime.dataDirectory(for: instance)
                .appendingPathComponent("runtime/emulator.log", isDirectory: false)
            runtimeLogURL = logURL
            report["session"] = [
                "epoch": started.epoch.uuidString,
                "process_id": started.processID,
                "console_port": started.consolePort,
                "grpc_port": started.grpcPort,
                "adb_server_port": started.adbServerPort,
                "adb_serial": started.adbSerial,
                "surface_service_name": started.surfaceServiceName ?? "",
                "surface_service_name_present": started.surfaceServiceName?.isEmpty == false,
                "surface_server_pid": started.processID,
            ]
            try Self.writeReport(report, to: reportURL)

            let client = ADBClient(
                adb: system.adbURL,
                serial: started.adbSerial,
                serverPort: started.adbServerPort
            )
            guestANRClient = client
            if transport == .iosurface {
                guard let serviceName = started.surfaceServiceName, !serviceName.isEmpty else {
                    throw LifecycleError.message(
                        "IOSurface lifecycle mode was requested, but the managed runtime did not publish a surface service name."
                    )
                }
                guard started.processID > 0 else {
                    throw LifecycleError.message(
                        "IOSurface lifecycle mode was requested, but the managed runtime PID is invalid."
                    )
                }
            }
            // Match the production startup order: the display client must not
            // race a fresh guest's boot and service namespace setup. In
            // particular, the IOSurface client resolves the per-launch Mach
            // service through the process bootstrap port; connecting before
            // boot identity/fence verification made a cold-start lookup race
            // indistinguishable from a real transport failure.
            report["stage"] = "booting"
            try Self.writeReport(report, to: reportURL)
            try await Self.waitForBoot(client: client, runtime: runtime, session: started, timeout: 600)
            let currentBootID = try await client.bootID()
            guard !currentBootID.isEmpty else {
                throw LifecycleError.message("The guest returned an empty boot ID.")
            }
            await client.setSessionFence(.init(
                instanceID: instance.id,
                sessionEpoch: started.epoch,
                bootID: currentBootID,
                configRevision: 1
            ))
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: currentBootID)
            let anrBegin = try await GuestANRLogGate.capture(client: client)
            guestANRBegin = anrBegin
            report["guest_anr_gate"] = [
                "state": "begin_captured",
                "target_packages": GuestANRLogGate.targetPackages.sorted(),
                "begin": anrBegin.dictionary,
            ]
            try Self.writeReport(report, to: reportURL)
            guard anrBegin.targetANRLines.isEmpty else {
                throw LifecycleError.message(
                    "Guest am_anr boot gate observed \(anrBegin.targetANRLines.count) target ANR(s)."
                )
            }
            report["boot"] = [
                "boot_id": currentBootID,
                "fence": "instance + session epoch + boot id",
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["boot_fence_verified": true]
            )
            try Self.writeReport(report, to: reportURL)

            report["stage"] = "connecting_display"
            if transport == .iosurface {
                report["iosurface_diagnostics"] = Self.iosurfaceDiagnostics(
                    serviceName: started.surfaceServiceName,
                    serverPID: started.processID,
                    bridge: bridge,
                    runtimeLogURL: runtimeLogURL
                )
            }
            try Self.writeReport(report, to: reportURL)
            try await bridge.start(
                grpcPort: started.grpcPort,
                tokenFile: nil,
                discoveryDirectory: runtime.discoveryDirectory(session: started),
                preferMMap: transport == .mmap,
                maxFPS: configuration.maxFPS,
                runtimeBridgeScript: runtimeBridgeScript,
                runtimePython: runtimePython,
                surfaceServiceName: transport == .iosurface ? started.surfaceServiceName : nil,
                surfaceServerPID: transport == .iosurface ? started.processID : nil
            )
            if transport == .iosurface {
                report["iosurface_diagnostics"] = Self.iosurfaceDiagnostics(
                    serviceName: started.surfaceServiceName,
                    serverPID: started.processID,
                    bridge: bridge,
                    runtimeLogURL: runtimeLogURL
                )
            }

            report["stage"] = "root_verifying"
            try Self.writeReport(report, to: reportURL)
            adbRootAttempted = true
            let root = try await client.root()
            guard root.uid == 0, root.isRoot else {
                throw LifecycleError.message("The managed Android guest did not provide ADB UID 0.")
            }
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: currentBootID)
            report["root"] = ["adb_uid": root.uid ?? -1, "is_root": root.isRoot]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["root_uid_zero": true]
            )
            try Self.writeReport(report, to: reportURL)

            report["stage"] = "selecting_product_home"
            try Self.writeReport(report, to: reportURL)
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: currentBootID)
            report["home"] = try await Self.selectProductHome(client: client)
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: currentBootID)
            try Self.writeReport(report, to: reportURL)

            report["stage"] = policy.runtimeDistributionVerificationStage
            try Self.writeReport(report, to: reportURL)
            switch policy {
            case .managedGoogleStore:
                // Keep the historical managed test contract unchanged: its
                // package must expose the pre-baked Play Store package.
                let playStore = try await Self.playStoreEvidence(client: client)
                report["play_store"] = playStore
            case .aospOnly:
                // AOSP-only packages deliberately have no Google core package.
                // The product browser and Android Settings provide the bounded
                // system-surface entry points used by this diagnostic.
                let aospEvidence = try await Self.aospRuntimeDistributionEvidence(client: client)
                report["aosp_runtime_distribution"] = aospEvidence
                report["claims"] = Self.updatedClaims(
                    report["claims"],
                    values: [
                        "google_core_packages_absent": true,
                        "browser_package_verified": true,
                    ]
                )
            }
            try Self.writeReport(report, to: reportURL)

            report["stage"] = "display_verifying"
            try Self.writeReport(report, to: reportURL)
            let observedDisplaySize = try await Self.waitForDisplay(
                bridge: bridge,
                runtime: runtime,
                session: started,
                transport: transport,
                expectedWidth: configuration.displayWidth,
                expectedHeight: configuration.displayHeight,
                timeout: 120
            )
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: currentBootID)
            report["display"] = [
                "transport": transport.rawValue,
                "uses_shared_memory": transport == .mmap && bridge.usesSharedMemory,
                "uses_iosurface": transport == .iosurface && bridge.frameStore.surfaceFrame != nil,
                "width": observedDisplaySize.width,
                "height": observedDisplaySize.height,
                "frame_sequence": Int(bridge.frameSequence),
                "last_frame_arrival_uptime": bridge.lastFrameArrivalUptime,
                "fps": bridge.fps,
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: transport == .mmap
                    ? ["display_mmap_verified": true]
                    : ["display_iosurface_verified": true]
            )
            try Self.writeReport(report, to: reportURL)

            report["stage"] = "renderer_verifying"
            try Self.writeReport(report, to: reportURL)
            let rendererProof = try await Self.rendererProof(
                runtimeLogURL: logURL,
                client: client,
                bootID: currentBootID
            )
            report["renderer_proof"] = rendererProof.dictionary
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: [
                    "angle_metal_hardware_verified": true,
                    "no_software_renderer_observed": true,
                ]
            )
            try Self.writeReport(report, to: reportURL)

            report["stage"] = workloadMode.startStage
            try Self.writeReport(report, to: reportURL)
            let workload: [String: Any]
            switch workloadMode {
            case .homeSettings:
                workload = try await Self.runHomeSettingsWorkload(
                    client: client,
                    runtime: runtime,
                    session: started,
                    bootID: currentBootID,
                    bridge: bridge,
                    transport: transport,
                    duration: duration,
                    expectedWidth: configuration.displayWidth,
                    expectedHeight: configuration.displayHeight,
                    onProgress: { progress in
                        report["progress"] = progress
                        try? Self.writeReport(report, to: reportURL)
                    }
                )
            case .systemSurfaces:
                workload = try await Self.runSystemSurfacesWorkload(
                    client: client,
                    runtime: runtime,
                    session: started,
                    bootID: currentBootID,
                    bridge: bridge,
                    transport: transport,
                    duration: duration,
                    expectedWidth: configuration.displayWidth,
                    expectedHeight: configuration.displayHeight,
                    diagnosticsDirectory: reportURL.deletingLastPathComponent()
                        .appendingPathComponent(
                            ".meomeoplayer-system-surface-\(instanceID.uuidString)",
                            isDirectory: true
                        ),
                    onProgress: { progress in
                        report["progress"] = progress
                        try? Self.writeReport(report, to: reportURL)
                    }
                )
            }
            report["workload"] = workload
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["frame_sequence_progressed": true]
            )
            report["stage"] = "completed_guest_workload"
            try Self.writeReport(report, to: reportURL)
            guard let anrBegin = guestANRBegin else {
                throw LifecycleError.message("Guest am_anr gate had no boot snapshot.")
            }
            let anrEnd = try await GuestANRLogGate.capture(client: client)
            let anrEvaluation = GuestANRLogGate.evaluate(begin: anrBegin, end: anrEnd)
            report["guest_anr_gate"] = anrEvaluation.dictionary
            guestANRGateComplete = true
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["guest_anr_free": anrEvaluation.passed]
            )
            try Self.writeReport(report, to: reportURL)
            guard anrEvaluation.passed else {
                throw LifecycleError.message(anrEvaluation.failureSummary)
            }
        } catch {
            failure = error.localizedDescription
            report["status"] = "failed"
            report["stage"] = "failed"
            report["error"] = failure ?? "Managed Android long lifecycle failed."
            if transport == .iosurface {
                // Keep the private, exact per-launch service token and the
                // bounded lookup context in the external report. This makes a
                // bootstrap lookup failure distinguishable from renderer or
                // software-fallback evidence without putting runtime-private
                // identifiers in source control or weakening the IOSurface
                // acceptance gate.
                report["iosurface_diagnostics"] = Self.iosurfaceDiagnostics(
                    serviceName: session?.surfaceServiceName,
                    serverPID: session?.processID,
                    bridge: bridge,
                    runtimeLogURL: runtimeLogURL
                )
            }
            try? Self.writeReport(report, to: reportURL)
        }

        if !guestANRGateComplete,
           let anrBegin = guestANRBegin,
           let client = guestANRClient {
            do {
                let anrEnd = try await GuestANRLogGate.capture(client: client)
                let anrEvaluation = GuestANRLogGate.evaluate(begin: anrBegin, end: anrEnd)
                report["guest_anr_gate"] = anrEvaluation.dictionary
                guestANRGateComplete = true
                report["claims"] = Self.updatedClaims(
                    report["claims"],
                    values: ["guest_anr_free": anrEvaluation.passed]
                )
                if !anrEvaluation.passed, failure == nil {
                    failure = anrEvaluation.failureSummary
                }
            } catch {
                report["guest_anr_gate_error"] = error.localizedDescription
                if failure == nil { failure = error.localizedDescription }
            }
            try? Self.writeReport(report, to: reportURL)
        }

        if failure != nil, let system = verifiedSystem {
            // Capture failure-only guest ANR traces and the paired host-QEMU
            // stack while the exact owned session is still available. The
            // collector cannot change any acceptance claim or the original
            // failure; runtime teardown remains below it.
            report["failure_diagnostics"] = await NativeGuestFailureDiagnostics.capture(
                system: system,
                runtime: runtime,
                session: session,
                instance: instance,
                runtimeBase: runtimeBase,
                reportURL: reportURL,
                adbRootWasAttempted: adbRootAttempted,
                directoryPrefix: "managed-android-long-failure"
            )
            try? Self.writeReport(report, to: reportURL)
        }

        // Drain the native display bridge before stopping QEMU. The order is
        // part of the regression: an active gRPC callback must not race the
        // emulator's orderly service shutdown.
        await bridge.stopAndDrain()

        var cleanup: [String: Any] = [
            "runtime_stopped": false,
            "runtime_exit_status": NSNull(),
            "runtime_reset": false,
            "runtime_removed": false,
            "runtime_log_preserved": false,
            "netsim_cleanup": NSNull(),
            "errors": [],
        ]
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
            cleanup["runtime_exit_status"] = Int(exitStatus)
            if exitStatus == 0 {
                report["claims"] = Self.updatedClaims(
                    report["claims"],
                    values: ["runtime_exit_status_zero": true]
                )
            } else {
                cleanupErrors.append("runtime exit status: \(exitStatus), expected 0")
            }
        } else if session != nil {
            cleanupErrors.append("runtime stop completed without an observed process exit status")
        }

        if let netsimReport = runtime.lastNetsimCleanupReports[instance.id] {
            var netsimDictionary = netsimReport.dictionary
            netsimDictionary["observed"] = true
            cleanup["netsim_cleanup"] = netsimDictionary
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: [
                    "netsim_process_gone": netsimReport.processGone,
                    "netsim_ini_removed": netsimReport.iniRemoved,
                    "netsim_forced": netsimReport.forced,
                ]
            )
            if !netsimReport.processGone {
                cleanupErrors.append("owned netsimd process did not disappear after bounded cleanup")
            }
            if !netsimReport.iniRemoved {
                cleanupErrors.append("owned netsim.ini was not removed")
            }
            if let netsimError = netsimReport.error {
                cleanupErrors.append("netsimd cleanup: \(netsimError)")
            }
        } else if let netsimError = runtime.lastNetsimCleanupErrors[instance.id] {
            cleanup["netsim_cleanup"] = [
                "observed": false,
                "process_gone": NSNull(),
                "ini_removed": false,
                "forced": false,
                "error": netsimError,
            ]
            cleanupErrors.append("netsimd ownership capture: \(netsimError)")
        } else {
            // No netsim.ini means the native run did not observe a daemon;
            // do not invent a daemon exit status or claim that a nonexistent
            // artifact was cleaned.
            cleanup["netsim_cleanup"] = [
                "observed": false,
                "process_gone": NSNull(),
                "ini_removed": NSNull(),
                "forced": false,
            ]
        }

        if let runtimeLogURL {
            do {
                let preservedURL = reportURL.deletingLastPathComponent().appendingPathComponent(
                    "managed-android-long-emulator-\(instanceID.uuidString).log"
                )
                if FileManager.default.fileExists(atPath: runtimeLogURL.path),
                   !FileManager.default.fileExists(atPath: preservedURL.path) {
                    try FileManager.default.copyItem(at: runtimeLogURL, to: preservedURL)
                    cleanup["runtime_log_preserved"] = true
                    cleanup["runtime_log_copy"] = preservedURL.path
                }
            } catch {
                cleanupErrors.append("preserve runtime log: \(error.localizedDescription)")
            }
        }

        let childDiagnosticsAfter = Self.snapshotRuntimeDiagnostics(at: runtimeBase)
        let crashpadMetadataAfter = Self.snapshotCrashpadMetadata(at: runtimeBase)
        let newChildDiagnostics = Array(Set(childDiagnosticsAfter).subtracting(childDiagnosticsBefore)).sorted()
        let macDiagnosticsAfter = Self.snapshotDiagnosticReports()
        let newMacDiagnostics = Array(Set(macDiagnosticsAfter).subtracting(diagnosticsBefore)).sorted()
        let processMarker = session.map { String($0.processID) } ?? ""
        let instanceMarker = instanceID.uuidString.lowercased()
        let compactInstanceMarker = instanceMarker.replacingOccurrences(of: "-", with: "")
        let engineMacDiagnostics = newMacDiagnostics.filter { item in
            let lower = item.lowercased()
            return (!processMarker.isEmpty && lower.contains(processMarker))
                || lower.contains(instanceMarker)
                || lower.contains(compactInstanceMarker)
                || lower.contains("qemu")
                || lower.contains("emulator")
                || lower.contains("meomeoplayer")
        }
        report["diagnostics_after_stop"] = [
            "macos": macDiagnosticsAfter,
            "new_macos_reports": newMacDiagnostics,
            "new_engine_reports": engineMacDiagnostics,
            "runtime_artifacts": childDiagnosticsAfter,
            "crashpad_metadata": crashpadMetadataAfter,
            "new_runtime_artifacts": newChildDiagnostics,
        ]
        if !newChildDiagnostics.isEmpty {
            cleanupErrors.append("new child IPS/crashpad/minidump artifacts: \(newChildDiagnostics.joined(separator: ", "))")
        }
        if !engineMacDiagnostics.isEmpty {
            cleanupErrors.append("new emulator diagnostic reports: \(engineMacDiagnostics.joined(separator: ", "))")
        }

        if let verifiedSystem {
            do {
                let after = try Self.canonicalSnapshot(
                    try ManagedAndroidSystem.load(from: verifiedSystem.root)
                )
                report["canonical_after"] = after.dictionary
                if let canonicalBefore, after == canonicalBefore {
                    report["claims"] = Self.updatedClaims(
                        report["claims"],
                        values: ["canonical_package_unchanged": true]
                    )
                } else {
                    cleanupErrors.append("canonical managed package identity changed during the run")
                }
            } catch {
                cleanupErrors.append("canonical package revalidation: \(error.localizedDescription)")
            }
        }

        if failure == nil && cleanupErrors.isEmpty {
            do {
                try runtime.reset(instance: instance)
                cleanup["runtime_reset"] = true
                if FileManager.default.fileExists(atPath: runtimeBase.path) {
                    try FileManager.default.removeItem(at: runtimeBase)
                }
                cleanup["runtime_removed"] = true
            } catch {
                cleanupErrors.append("runtime reset/removal: \(error.localizedDescription)")
            }
        } else {
            // Keep the private runtime tree on failure. The copied bounded log
            // and this path make a native crash inspectable without touching
            // the canonical system package.
            cleanup["runtime_preserved_for_failure"] = runtimeBase.path
        }

        cleanup["errors"] = cleanupErrors
        report["cleanup"] = cleanup
        if !cleanupErrors.isEmpty {
            report["status"] = "failed"
            report["cleanup_error"] = cleanupErrors.joined(separator: "; ")
            if failure == nil { failure = cleanupErrors.joined(separator: "; ") }
        }
        if failure == nil {
            report["status"] = "passed"
            report["stage"] = "complete"
        } else {
            report["status"] = "failed"
            report["stage"] = "failed"
            report["error"] = failure ?? "Managed Android long lifecycle failed."
        }
        report["elapsed_seconds"] = ProcessInfo.processInfo.systemUptime - startedAt
        try Self.writeReport(report, to: reportURL)

        if let failure {
            XCTFail("\(policy.displayName) long lifecycle failed: \(failure). Report: \(reportURL.path)")
        }
    }
}

extension ManagedAndroidGuestLifecycleTests {
    func testManagedAndroidLongSmokeDiskDefaultsToSixteenGB() throws {
        let diskGB = try Self.managedDiskGB(from: [:])
        XCTAssertEqual(diskGB, 16)
        XCTAssertEqual(
            Self.managedDiskEvidence(for: diskGB)["disk_gb_effective"],
            16
        )
    }

    func testManagedAndroidLongSmokeDiskAcceptsSupportedBoundariesAndWhitespace() throws {
        for (raw, expected) in [("6", 6), (" 8 ", 8), ("64", 64)] {
            let diskGB = try Self.managedDiskGB(from: [
                Self.managedDiskEnvironment: raw
            ])
            XCTAssertEqual(diskGB, expected, "raw value: \(raw)")
            let evidence = Self.managedDiskEvidence(for: diskGB)
            XCTAssertEqual(evidence["disk_gb_requested"], expected)
            XCTAssertEqual(evidence["disk_gb_effective"], expected)
        }
    }

    func testManagedAndroidLongSmokeDiskRejectsValuesOutsideTheRuntimeContract() {
        for raw in ["", "5", "65", "0", "-1", "6.0", "six"] {
            XCTAssertThrowsError(
                try Self.managedDiskGB(from: [
                    Self.managedDiskEnvironment: raw
                ])
            ) { error in
                let message = error.localizedDescription
                XCTAssertTrue(
                    message.contains("between 6 and 64 GB"),
                    "raw value: \(raw), error: \(message)"
                )
            }
        }
    }

    func testAOSPPolicyPinsIOSurfaceSystemSurfacesAndNineHundredSecondMinimum() throws {
        let policy = Self.LifecycleDistributionPolicy.aospOnly
        XCTAssertEqual(policy.expectedDistributionMode, .aospOnly)
        XCTAssertEqual(
            try policy.duration(from: [:]),
            Self.minimumNativeIOSurfaceDuration
        )
        XCTAssertEqual(try policy.workloadMode(from: [:]), .systemSurfaces)
        XCTAssertEqual(try policy.transport(from: [:]), .iosurface)

        XCTAssertThrowsError(
            try policy.duration(from: [
                "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_DURATION_SECONDS": "899"
            ])
        )
        XCTAssertThrowsError(
            try policy.workloadMode(from: [
                "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_WORKLOAD_MODE": "home-settings"
            ])
        )
        XCTAssertThrowsError(
            try policy.transport(from: [
                "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_TRANSPORT": "mmap"
            ])
        )
    }

    func testIOSurfacePixelProbeSamplesInteriorBeyondBlackBorder() throws {
        let width = 24
        let height = 16
        let bytesPerRow = width * 4 + 16
        let properties: [String: Any] = [
            kIOSurfaceWidth as String: width,
            kIOSurfaceHeight as String: height,
            kIOSurfaceBytesPerRow as String: bytesPerRow,
            kIOSurfaceBytesPerElement as String: 4,
            kIOSurfaceAllocSize as String: bytesPerRow * height,
            kIOSurfacePixelFormat as String: IOSurfaceSnapshot.rgbaPixelFormat,
        ]
        guard let surface = IOSurfaceCreate(properties as CFDictionary) else {
            throw XCTSkip("The host did not create an IOSurface fixture")
        }
        do {
            guard IOSurfaceLock(surface, [], nil) == kIOReturnSuccess else {
                throw XCTSkip("The host did not lock an IOSurface fixture")
            }
            defer { _ = IOSurfaceUnlock(surface, [], nil) }
            let baseAddress = IOSurfaceGetBaseAddress(surface)
            guard baseAddress != UnsafeMutableRawPointer(bitPattern: 0) else {
                throw XCTSkip("The IOSurface fixture has no base address")
            }
            let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
            for index in 0..<(bytesPerRow * height) {
                bytes[index] = 0
            }
            // Leave a black border around the fixture while filling only the
            // interior. The padded stride makes row-boundary mistakes visible.
            for y in 2..<(height - 2) {
                for x in 2..<(width - 2) {
                    let offset = y * bytesPerRow + x * 4
                    bytes[offset] = 18
                    bytes[offset + 1] = 52
                    bytes[offset + 2] = 86
                    bytes[offset + 3] = 255
                }
            }
        }

        let sample = try XCTUnwrap(
            Self.sampleIOSurfacePixels(
                surface: surface,
                sequence: 17,
                generation: 3,
                context: "settings",
                contextTransitionCount: 4,
                elapsedSeconds: 45,
                targetFraction: 0.5
            )
        )
        XCTAssertGreaterThan(sample["nonzero_bytes"] as? Int ?? 0, 0)
        XCTAssertEqual(sample["sampled_bytes"] as? Int, 3 * 4 * 4 * 4)
        XCTAssertEqual(sample["nonzero_bytes"] as? Int, sample["sampled_bytes"] as? Int)
        XCTAssertEqual(sample["sequence"] as? Int, 17)
        XCTAssertEqual(sample["context"] as? String, "settings")
        XCTAssertEqual(sample["context_transition_count"] as? Int, 4)
        XCTAssertEqual(sample["target_fraction"] as? Double, 0.5)
        let regions = try XCTUnwrap(sample["sample_regions"] as? [[String: Int]])
        XCTAssertEqual(regions.count, 3)
        XCTAssertTrue(regions.allSatisfy { region in
            guard let x = region["x"],
                  let y = region["y"],
                  let regionWidth = region["width"],
                  let regionHeight = region["height"] else {
                return false
            }
            return x > 0
                && y > 0
                && x + regionWidth < width
                && y + regionHeight < height
        })
    }

    func testSystemSurfaceSnapshotParserRequiresNativeVisibleWindow() {
        let statusBar = """
            mQsExpanded=true
            qsExpandedFraction: 1.0
            """
        let visibleShade = """
              Window #2 Window{abc u0 NotificationShade}:
                mHasSurface=true isReadyForDisplay()=true
                isVisible=true
            """
        let quickSettings = Self.systemSurfaceSnapshot(
            expectation: .quickSettings,
            statusBarOutput: statusBar,
            windowsOutput: visibleShade
        )
        XCTAssertTrue(quickSettings.accepted, "\(quickSettings.dictionary)")
        XCTAssertTrue(quickSettings.statusMarkers.contains("mQsExpanded=true"))
        XCTAssertTrue(quickSettings.windowVisible)

        let hiddenShade = visibleShade.replacingOccurrences(of: "isVisible=true", with: "isVisible=false")
        let hiddenQuickSettings = Self.systemSurfaceSnapshot(
            expectation: .quickSettings,
            statusBarOutput: statusBar,
            windowsOutput: hiddenShade
        )
        XCTAssertFalse(hiddenQuickSettings.accepted)

        let notifications = Self.systemSurfaceSnapshot(
            expectation: .notifications,
            statusBarOutput: "isPanelExpanded()=true\nmExpandedFraction=1.0",
            windowsOutput: visibleShade
        )
        XCTAssertTrue(notifications.accepted, "\(notifications.dictionary)")
        XCTAssertTrue(notifications.statusMarkers.contains("isPanelExpanded()=true"))

        let visibleVolume = """
              Window #3 Window{def u0 VolumeDialog}:
                mHasSurface=true isReadyForDisplay()=true
                isVisible=true
            """
        let volume = Self.systemSurfaceSnapshot(
            expectation: .volume,
            statusBarOutput: "",
            windowsOutput: visibleVolume
        )
        XCTAssertTrue(volume.accepted, "\(volume.dictionary)")
        XCTAssertEqual(volume.windowName, "VolumeDialog")

        let validQuickSettingsHierarchy = """
            <hierarchy rotation="0">
              <node package="com.android.systemui" class="android.view.View" bounds="[0,0][1600,900]" visible-to-user="true">
                <node package="com.android.systemui" resource-id="com.android.systemui:id/qs_frame" bounds="[0,0][1600,900]" visible-to-user="true" />
                <node package="com.android.systemui" resource-id="com.android.systemui:id/quick_settings_container" bounds="[0,128][1600,900]" visible-to-user="true" />
                <node package="com.android.systemui" resource-id="com.android.systemui:id/expanded_qs_scroll_view" bounds="[0,128][1600,660]" visible-to-user="true" />
              </node>
            </hierarchy>
            """
        let semanticQuickSettings = Self.systemSurfaceSnapshot(
            expectation: .quickSettings,
            statusBarOutput: "",
            windowsOutput: visibleShade,
            hierarchyOutput: validQuickSettingsHierarchy
        )
        XCTAssertTrue(semanticQuickSettings.accepted, "\(semanticQuickSettings.dictionary)")
        XCTAssertTrue(semanticQuickSettings.statusMarkers.isEmpty)
        XCTAssertTrue(semanticQuickSettings.semanticEvidence?.accepted == true)
        XCTAssertEqual(
            semanticQuickSettings.semanticEvidence?.source,
            "UiAutomator XML hierarchy"
        )

        let wrongPackageHierarchy = validQuickSettingsHierarchy
            .replacingOccurrences(of: "com.android.systemui", with: "dev.meomeoplayer.home")
        let wrongPackageQuickSettings = Self.systemSurfaceSnapshot(
            expectation: .quickSettings,
            statusBarOutput: "",
            windowsOutput: visibleShade,
            hierarchyOutput: wrongPackageHierarchy
        )
        XCTAssertFalse(wrongPackageQuickSettings.accepted)
        XCTAssertFalse(wrongPackageQuickSettings.semanticEvidence?.accepted == true)
        XCTAssertTrue(
            wrongPackageQuickSettings.semanticEvidence?.reason?.contains("com.android.systemui") == true
        )

        let hiddenWindowQuickSettings = Self.systemSurfaceSnapshot(
            expectation: .quickSettings,
            statusBarOutput: "",
            windowsOutput: hiddenShade,
            hierarchyOutput: validQuickSettingsHierarchy
        )
        XCTAssertFalse(hiddenWindowQuickSettings.accepted)
        XCTAssertTrue(hiddenWindowQuickSettings.semanticEvidence?.accepted == true)

        let genericShadeHierarchy = """
            <hierarchy rotation="0">
              <node package="com.android.systemui" class="android.view.View" bounds="[0,0][1600,900]" visible-to-user="true">
                <node package="com.android.systemui" resource-id="com.android.systemui:id/notification_panel" bounds="[0,0][1600,900]" visible-to-user="true" />
              </node>
            </hierarchy>
            """
        let genericShadeQuickSettings = Self.systemSurfaceSnapshot(
            expectation: .quickSettings,
            statusBarOutput: "",
            windowsOutput: visibleShade,
            hierarchyOutput: genericShadeHierarchy
        )
        XCTAssertFalse(genericShadeQuickSettings.accepted)
        XCTAssertTrue(
            genericShadeQuickSettings.semanticEvidence?.reason?.contains("qs_frame") == true
        )

        let validNotificationsHierarchy = """
            <hierarchy rotation="0">
              <node package="com.android.systemui" class="android.view.View" bounds="[0,0][1600,900]" visible-to-user="true">
                <node package="com.android.systemui" resource-id="com.android.systemui:id/notification_stack_scroller" bounds="[0,96][1600,900]" visible-to-user="true" />
              </node>
            </hierarchy>
            """
        let semanticNotifications = Self.systemSurfaceSnapshot(
            expectation: .notifications,
            statusBarOutput: "",
            windowsOutput: visibleShade,
            hierarchyOutput: validNotificationsHierarchy
        )
        XCTAssertTrue(semanticNotifications.accepted, "\(semanticNotifications.dictionary)")
        XCTAssertTrue(semanticNotifications.semanticEvidence?.accepted == true)

        let genericShadeNotifications = Self.systemSurfaceSnapshot(
            expectation: .notifications,
            statusBarOutput: "",
            windowsOutput: visibleShade,
            hierarchyOutput: genericShadeHierarchy
        )
        XCTAssertFalse(genericShadeNotifications.accepted)
        XCTAssertTrue(
            genericShadeNotifications.semanticEvidence?.reason?.contains("notification_stack_scroller") == true
        )

        let volumeIgnoresHierarchy = Self.systemSurfaceSnapshot(
            expectation: .volume,
            statusBarOutput: "",
            windowsOutput: visibleVolume,
            hierarchyOutput: genericShadeHierarchy
        )
        XCTAssertNil(volumeIgnoresHierarchy.semanticEvidence)
        XCTAssertTrue(volumeIgnoresHierarchy.accepted)
    }

    func testTerminalProgressKeepsMeasuredEndpointWhenPeriodicSamplePrecedesIt() {
        let frameArrival: [String: Any] = [
            "published_frame_count": 3,
            "sequence_start": 42,
            "sequence_end": 44,
            "sequence_delta": 2,
        ]
        let progress = Self.terminalWorkloadProgress(
            mode: .systemSurfaces,
            elapsed: 900.039,
            requestedDuration: 900,
            frameArrival: frameArrival,
            pollSamples: 3_600,
            lastSequence: 44,
            maximumPollGap: 0.25,
            contexts: [["name": "home"]],
            transport: .iosurface
        )

        XCTAssertEqual(progress["status"] as? String, "completed")
        XCTAssertEqual(progress["terminal"] as? Bool, true)
        XCTAssertEqual(progress["elapsed_seconds"] as? Double, 900.039)
        XCTAssertEqual(progress["requested_duration_seconds"] as? Double, 900)
        XCTAssertEqual(progress["stage"] as? String, "system_surfaces_workload")
        let retainedFrames = progress["frame_arrival"] as? [String: Any]
        XCTAssertEqual(retainedFrames?["sequence_end"] as? Int, 44)
        XCTAssertEqual(retainedFrames?["published_frame_count"] as? Int, 3)
    }
}

private extension ManagedAndroidGuestLifecycleTests {
    enum LifecycleDistributionPolicy: String {
        case managedGoogleStore = "google-prebaked"
        case aospOnly = "aosp-only"

        var runEnvironment: String {
            switch self {
            case .managedGoogleStore:
                return "MEOMEOPLAYER_RUN_MANAGED_ANDROID_LONG_SMOKE"
            case .aospOnly:
                return "MEOMEOPLAYER_RUN_AOSP_ANDROID_IOSURFACE_LIFECYCLE"
            }
        }

        var packageEnvironment: String {
            switch self {
            case .managedGoogleStore:
                return "MEOMEOPLAYER_MANAGED_SYSTEM"
            case .aospOnly:
                return "MEOMEOPLAYER_AOSP_SYSTEM"
            }
        }

        var reportEnvironment: String {
            switch self {
            case .managedGoogleStore:
                return "MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_REPORT"
            case .aospOnly:
                return "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_REPORT"
            }
        }

        var defaultReportFilename: String {
            switch self {
            case .managedGoogleStore:
                return "managed-android-long-lifecycle.json"
            case .aospOnly:
                return "aosp-android-iosurface-lifecycle.json"
            }
        }

        var displayName: String {
            switch self {
            case .managedGoogleStore:
                return "Managed Android"
            case .aospOnly:
                return "AOSP Android IOSurface"
            }
        }

        var optInMessage: String {
            switch self {
            case .managedGoogleStore:
                return "Set MEOMEOPLAYER_RUN_MANAGED_ANDROID_LONG_SMOKE=1 to run the bounded native lifecycle test."
            case .aospOnly:
                return "Set MEOMEOPLAYER_RUN_AOSP_ANDROID_IOSURFACE_LIFECYCLE=1 to run the bounded AOSP-only IOSurface lifecycle diagnostic."
            }
        }

        var expectedDistributionMode: ManagedAndroidDistributionMode {
            switch self {
            case .managedGoogleStore:
                return .googlePrebaked
            case .aospOnly:
                return .aospOnly
            }
        }

        var runtimeDistributionVerificationStage: String {
            switch self {
            case .managedGoogleStore:
                return "play_store_verifying"
            case .aospOnly:
                return "aosp_distribution_verifying"
            }
        }

        func duration(from environment: [String: String]) throws -> TimeInterval {
            switch self {
            case .managedGoogleStore:
                return try ManagedAndroidGuestLifecycleTests.longDuration(from: environment)
            case .aospOnly:
                return try ManagedAndroidGuestLifecycleTests.aospDuration(from: environment)
            }
        }

        func workloadMode(from environment: [String: String]) throws -> LifecycleWorkloadMode {
            switch self {
            case .managedGoogleStore:
                return try ManagedAndroidGuestLifecycleTests.workloadMode(from: environment)
            case .aospOnly:
                return try ManagedAndroidGuestLifecycleTests.aospWorkloadMode(from: environment)
            }
        }

        func transport(from environment: [String: String]) throws -> LifecycleTransport {
            switch self {
            case .managedGoogleStore:
                return try ManagedAndroidGuestLifecycleTests.lifecycleTransport(from: environment)
            case .aospOnly:
                return try ManagedAndroidGuestLifecycleTests.aospTransport(from: environment)
            }
        }
    }

    static let managedDiskEnvironment = "MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_DISK_GB"
    static let defaultManagedDiskGB = 16
    static let minimumManagedDiskGB = 6
    static let maximumManagedDiskGB = 64
    static let maximumDuration: TimeInterval = 7_200
    static let minimumDuration: TimeInterval = 30
    static let minimumNativeIOSurfaceDuration: TimeInterval = 900
    static let contextInterval: TimeInterval = 10
    static let frameStallLimit: TimeInterval = 10
    static let nativePixelProbeLimit = 3
    static let nativePixelProbeFractions: [Double] = [0.10, 0.50, 0.90]

    enum LifecycleWorkloadMode: String {
        case homeSettings = "home-settings"
        case systemSurfaces = "system-surfaces"

        var expectedContextNames: [String] {
            switch self {
            case .homeSettings:
                return ["home", "settings"]
            case .systemSurfaces:
                return ["home", "quick-settings", "notifications", "volume", "settings"]
            }
        }

        var startStage: String {
            switch self {
            case .homeSettings:
                return "home_settings_workload"
            case .systemSurfaces:
                return "system_surfaces_workload"
            }
        }
    }

    enum LifecycleTransport: String {
        case mmap
        case iosurface

        var workloadName: String {
            switch self {
            case .mmap: return "native DisplayBridge MMAP"
            case .iosurface: return "native DisplayBridge IOSurface"
            }
        }
    }

    /// The physical dimensions of the frame that satisfied the display gate.
    /// This is deliberately separate from DisplayBridge.frameSize, which is
    /// the logical presentation size and can remain zero until an orientation
    /// transform has been published.
    struct ObservedDisplaySize: Equatable {
        let width: Int
        let height: Int
    }

    /// Build the terminal progress sample from measurements taken after the
    /// workload's end guards. Sharing this projection between both workload
    /// modes keeps the 30-second periodic schedule from becoming the final
    /// progress receipt. Callers provide the measured elapsed value and
    /// recorder dictionary; this helper never rounds, clamps, or synthesizes
    /// either one.
    static func terminalWorkloadProgress(
        mode: LifecycleWorkloadMode,
        elapsed: TimeInterval,
        requestedDuration: TimeInterval,
        frameArrival: [String: Any],
        pollSamples: Int,
        lastSequence: UInt64,
        maximumPollGap: TimeInterval,
        contexts: [[String: Any]],
        transport: LifecycleTransport,
        transitions: [[String: Any]]? = nil,
        pixelProbe: [String: Any]? = nil
    ) -> [String: Any] {
        var progress: [String: Any] = [
            "status": "completed",
            "stage": mode.startStage,
            "mode": mode.rawValue,
            "terminal": true,
            "elapsed_seconds": elapsed,
            "requested_duration_seconds": requestedDuration,
            "frame_arrival": frameArrival,
            "poll_observation": [
                "sample_count": pollSamples,
                "last_sequence": Int(lastSequence),
                "maximum_poll_gap_seconds": maximumPollGap,
            ],
            "contexts": contexts,
            "online_games": false,
            "transport": transport.workloadName,
        ]
        if let transitions {
            progress["transitions"] = transitions
        }
        if let pixelProbe {
            progress["pixel_probe"] = pixelProbe
        }
        return progress
    }

    enum LifecycleError: Error, LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let message): return message
            }
        }
    }

    struct ANGLEMetalMarker {
        let schema: String
        let backend: String
    }

    struct CanonicalPackageSnapshot: Equatable {
        let root: String
        let manifestSHA256: String
        let engineSHA256: String
        let markerSHA256: String
        let adbSHA256: String
        let imageSHA256: String
        let inventoryCount: Int

        var dictionary: [String: Any] {
            [
                "root": root,
                "manifest_sha256": manifestSHA256,
                "engine_sha256": engineSHA256,
                "angle_metal_marker_sha256": markerSHA256,
                "adb_sha256": adbSHA256,
                "image_sha256": imageSHA256,
                "inventory_count": inventoryCount,
            ]
        }
    }

    struct RendererProof {
        let hostLog: String
        let surfaceFlinger: String
        let hardwareEvidence: Bool
        let angleEvidence: Bool
        let metalEvidence: Bool
        let softwareEvidence: [String]

        var dictionary: [String: Any] {
            [
                "hardware_evidence": hardwareEvidence,
                "angle_evidence": angleEvidence,
                "metal_evidence": metalEvidence,
                "software_markers": softwareEvidence,
                "host_log_tail": hostLog,
                "surfaceflinger_renderer_lines": surfaceFlinger,
            ]
        }
    }

    enum SystemSurfaceExpectation: String {
        case quickSettings = "quick-settings"
        case notifications
        case volume

        var windowName: String {
            switch self {
            case .quickSettings, .notifications:
                return "NotificationShade"
            case .volume:
                return "VolumeDialog"
            }
        }

        var action: String {
            switch self {
            case .quickSettings:
                return "cmd statusbar expand-settings"
            case .notifications:
                return "cmd statusbar expand-notifications"
            case .volume:
                return "input keyevent 24"
            }
        }

        var statusMarkerPatterns: [(label: String, patterns: [String])] {
            switch self {
            case .quickSettings:
                return [
                    ("mQsExpanded=true", ["mqsexpanded=true"]),
                    ("isQsExpanded=true", ["isqsexpanded=true"]),
                    ("qsExpandedFraction=1.0", ["qsexpandedfraction=1.0", "qsexpandedfraction:1.0"]),
                ]
            case .notifications:
                return [
                    ("isPanelExpanded()=true", ["ispanelexpanded()=true"]),
                    ("mExpandedFraction=1.0", ["mexpandedfraction=1.0", "mexpandedfraction:1.0"]),
                    ("shadeExpanded=true", ["shadeexpanded=true", "shadeexpanded:true"]),
                    ("mExpandedVisible=true", ["mexpandedvisible=true"]),
                ]
            case .volume:
                return []
            }
        }
    }

    struct UiAutomatorAnchorObservation {
        let resourceID: String
        let packageName: String
        let visibleToUser: Bool
        let bounds: [Int]?

        var hasPositiveBounds: Bool {
            guard let bounds, bounds.count == 4 else { return false }
            return bounds[2] > bounds[0] && bounds[3] > bounds[1]
        }

        var dictionary: [String: Any] {
            [
                "resource_id": resourceID,
                "package": packageName,
                "visible_to_user": visibleToUser,
                "bounds": bounds ?? NSNull(),
                "positive_bounds": hasPositiveBounds,
            ]
        }
    }

    struct UiAutomatorSemanticEvidence {
        let source: String
        let expectedPackage: String
        let requiredAnchors: [String]
        let systemUIPackagePresent: Bool
        let anchors: [UiAutomatorAnchorObservation]
        let accepted: Bool
        let reason: String?

        var dictionary: [String: Any] {
            [
                "source": source,
                "expected_package": expectedPackage,
                "required_anchors": requiredAnchors,
                "systemui_package_present": systemUIPackagePresent,
                "anchors": anchors.map(\.dictionary),
                "accepted": accepted,
                "reason": reason ?? NSNull(),
            ]
        }

        var failureSummary: String {
            let anchorSummary = anchors.map { anchor in
                let bounds = anchor.bounds?.map(String.init).joined(separator: ",") ?? "missing"
                return "\(anchor.resourceID)=visible:\(anchor.visibleToUser),positive:\(anchor.hasPositiveBounds),bounds:\(bounds)"
            }.joined(separator: ";")
            return "package=\(systemUIPackagePresent), required=\(requiredAnchors), anchors=[\(anchorSummary)], reason=\(reason ?? "none")"
        }
    }

    private final class UiAutomatorAnchorParser: NSObject, XMLParserDelegate {
        private let candidateResourceIDs: Set<String>
        private let systemUIPackage = "com.android.systemui"
        private var visibilityStack: [Bool] = []
        private var packageStack: [String] = []

        var systemUIPackagePresent = false
        var anchors: [UiAutomatorAnchorObservation] = []

        init(candidateResourceIDs: Set<String>) {
            self.candidateResourceIDs = candidateResourceIDs
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard elementName == "node" else { return }
            let parentVisible = visibilityStack.last ?? true
            let visibleToUser = parentVisible && attributeDict["visible-to-user"] != "false"
            let packageName = attributeDict["package"] ?? packageStack.last ?? ""
            visibilityStack.append(visibleToUser)
            packageStack.append(packageName)
            if visibleToUser && packageName == systemUIPackage {
                systemUIPackagePresent = true
            }

            let resourceID = attributeDict["resource-id"] ?? ""
            guard candidateResourceIDs.contains(resourceID) else { return }
            anchors.append(
                UiAutomatorAnchorObservation(
                    resourceID: resourceID,
                    packageName: packageName,
                    visibleToUser: visibleToUser,
                    bounds: Self.parseBounds(attributeDict["bounds"])
                )
            )
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard elementName == "node" else { return }
            _ = visibilityStack.popLast()
            _ = packageStack.popLast()
        }

        static func parseBounds(_ raw: String?) -> [Int]? {
            guard let raw else { return nil }
            let normalized = raw
                .replacingOccurrences(of: "[", with: " ")
                .replacingOccurrences(of: "]", with: " ")
                .replacingOccurrences(of: ",", with: " ")
            let values = normalized.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
                .compactMap { Int($0) }
            guard values.count == 4 else { return nil }
            return values
        }
    }

    static func uiAutomatorSemanticEvidence(
        expectation: SystemSurfaceExpectation,
        hierarchyOutput: String?
    ) -> UiAutomatorSemanticEvidence? {
        guard expectation != .volume, let hierarchyOutput else { return nil }
        let requiredAnchors: [String]
        let candidateResourceIDs: Set<String>
        switch expectation {
        case .quickSettings:
            requiredAnchors = [
                "com.android.systemui:id/qs_frame or com.android.systemui:id/quick_settings_container",
                "com.android.systemui:id/expanded_qs_scroll_view",
            ]
            candidateResourceIDs = [
                "com.android.systemui:id/qs_frame",
                "com.android.systemui:id/quick_settings_container",
                "com.android.systemui:id/expanded_qs_scroll_view",
            ]
        case .notifications:
            // Pinned Android 16 r4 AOSP status_bar_expanded.xml includes
            // notification_stack_scroll_layout, whose root id is
            // notification_stack_scroller. This is the notification surface
            // anchor, rather than a generic shade or panel node.
            requiredAnchors = ["com.android.systemui:id/notification_stack_scroller"]
            candidateResourceIDs = ["com.android.systemui:id/notification_stack_scroller"]
        case .volume:
            return nil
        }

        let parser = UiAutomatorAnchorParser(candidateResourceIDs: candidateResourceIDs)
        let xmlParser = XMLParser(data: Data(hierarchyOutput.utf8))
        xmlParser.delegate = parser
        let parsed = xmlParser.parse()
        let parseError = parsed ? nil : (xmlParser.parserError?.localizedDescription ?? "XML parser rejected hierarchy")
        let visiblePositive = parser.anchors.filter {
            $0.packageName == "com.android.systemui"
                && $0.visibleToUser
                && $0.hasPositiveBounds
        }
        let hasFrameOrContainer = visiblePositive.contains {
            $0.resourceID.hasSuffix("/qs_frame") || $0.resourceID.hasSuffix("/quick_settings_container")
        }
        let hasExpandedScroll = visiblePositive.contains {
            $0.resourceID.hasSuffix("/expanded_qs_scroll_view")
        }
        let hasNotificationStack = visiblePositive.contains {
            $0.resourceID.hasSuffix("/notification_stack_scroller")
        }
        let accepted: Bool
        switch expectation {
        case .quickSettings:
            accepted = parsed && parser.systemUIPackagePresent && hasFrameOrContainer && hasExpandedScroll
        case .notifications:
            accepted = parsed && parser.systemUIPackagePresent && hasNotificationStack
        case .volume:
            accepted = false
        }
        let reason: String?
        if accepted {
            reason = nil
        } else if let parseError {
            reason = "invalid UiAutomator XML: \(parseError)"
        } else if !parser.systemUIPackagePresent {
            reason = "hierarchy has no visible com.android.systemui package"
        } else if expectation == .quickSettings && !hasFrameOrContainer {
            reason = "hierarchy has no visible positive qs_frame or quick_settings_container"
        } else if expectation == .quickSettings && !hasExpandedScroll {
            reason = "hierarchy has no visible positive expanded_qs_scroll_view"
        } else if expectation == .notifications && !hasNotificationStack {
            reason = "hierarchy has no visible positive notification_stack_scroller"
        } else {
            reason = "UiAutomator hierarchy did not satisfy the scoped SystemUI anchor contract"
        }
        return UiAutomatorSemanticEvidence(
            source: "UiAutomator XML hierarchy",
            expectedPackage: "com.android.systemui",
            requiredAnchors: requiredAnchors,
            systemUIPackagePresent: parser.systemUIPackagePresent,
            anchors: parser.anchors,
            accepted: accepted,
            reason: reason
        )
    }

    struct SystemSurfaceSnapshot {
        let expectation: SystemSurfaceExpectation
        let statusMarkers: [String]
        let semanticEvidence: UiAutomatorSemanticEvidence?
        let windowName: String
        let windowBlockPresent: Bool
        let windowHasSurface: Bool
        let windowReady: Bool
        let windowVisible: Bool

        var accepted: Bool {
            let windowAccepted = windowBlockPresent && windowHasSurface && windowReady && windowVisible
            switch expectation {
            case .quickSettings, .notifications:
                return windowAccepted && (!statusMarkers.isEmpty || semanticEvidence?.accepted == true)
            case .volume:
                return windowAccepted
            }
        }

        var dictionary: [String: Any] {
            [
                "expectation": expectation.rawValue,
                "action": expectation.action,
                "status_markers": statusMarkers,
                "window_name": windowName,
                "window_block_present": windowBlockPresent,
                "window_has_surface": windowHasSurface,
                "window_ready_for_display": windowReady,
                "window_visible": windowVisible,
                "accepted": accepted,
                "semantic_fallback": semanticEvidence?.dictionary ?? NSNull(),
                "semantic_source": semanticEvidence == nil
                    ? "dumpsys statusbar + dumpsys window windows"
                    : "dumpsys statusbar + dumpsys window windows + UiAutomator XML hierarchy",
            ]
        }

        var failureSummary: String {
            let semantic = semanticEvidence.map { ", semantic={\($0.failureSummary)}" } ?? ""
            return "status_markers=\(statusMarkers), window=\(windowName), block=\(windowBlockPresent), has_surface=\(windowHasSurface), ready=\(windowReady), visible=\(windowVisible)\(semantic)"
        }
    }

    static func systemSurfaceSnapshot(
        expectation: SystemSurfaceExpectation,
        statusBarOutput: String,
        windowsOutput: String,
        hierarchyOutput: String? = nil
    ) -> SystemSurfaceSnapshot {
        let statusMarkers: [String] = expectation.statusMarkerPatterns.compactMap { marker in
            let rawPattern = marker.patterns[0]
            let key: String
            if let first = rawPattern.split(separator: "=", maxSplits: 1).first {
                key = String(first)
            } else if let first = rawPattern.split(separator: ":", maxSplits: 1).first {
                key = String(first)
            } else {
                key = rawPattern
            }
            guard let line = firstNormalizedStatusLine(statusBarOutput, containing: key) else {
                return nil
            }
            let isFraction = marker.label.lowercased().contains("fraction")
            let matched = isFraction
                ? line.contains("=1.0") || line.contains(":1.0")
                : line.contains("=true") || line.contains(":true")
            return matched ? marker.label : nil
        }
        let semanticEvidence = statusMarkers.isEmpty
            ? uiAutomatorSemanticEvidence(expectation: expectation, hierarchyOutput: hierarchyOutput)
            : nil
        let windowBlock = namedWindowBlock(expectation.windowName, in: windowsOutput)
        let normalizedWindow = windowBlock?
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
            ?? ""
        return SystemSurfaceSnapshot(
            expectation: expectation,
            statusMarkers: statusMarkers,
            semanticEvidence: semanticEvidence,
            windowName: expectation.windowName,
            windowBlockPresent: windowBlock != nil,
            windowHasSurface: normalizedWindow.contains("mhassurface=true"),
            windowReady: normalizedWindow.contains("isreadyfordisplay()=true"),
            windowVisible: normalizedWindow.contains("isvisible=true")
        )
    }

    static func firstNormalizedStatusLine(_ output: String, containing key: String) -> String? {
        let normalizedKey = key.lowercased().replacingOccurrences(of: " ", with: "")
        return output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "") }
            .first { $0.contains(normalizedKey) }
    }

    static func namedWindowBlock(_ name: String, in output: String) -> String? {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lowerName = name.lowercased()
        guard let start = lines.firstIndex(where: { line in
            let lower = line.lowercased()
            return lower.contains("window #") && lower.contains(lowerName)
        }) else {
            return nil
        }
        var end = lines.count
        if start + 1 < lines.count {
            for index in (start + 1)..<lines.count where lines[index].lowercased().contains("window #") {
                end = index
                break
            }
        }
        return lines[start..<end].joined(separator: "\n")
    }

    static func namedWindowIsVisible(_ name: String, in output: String) -> Bool {
        guard let block = namedWindowBlock(name, in: output) else { return false }
        return block
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .contains("isvisible=true")
    }

    /// UiAutomator is used only as a bounded semantic fallback for Compose
    /// SystemUI builds that omit the legacy dumpsys status markers. Keep the
    /// hierarchy in the guest's private temporary area and give each poll a
    /// fresh path so a stale XML file cannot be mistaken for current state.
    static let maxUiAutomatorHierarchyBytes = 512 * 1024

    @MainActor
    static func fetchUiAutomatorHierarchy(
        client: ADBClient,
        session: RuntimeSession
    ) async throws -> String {
        let remotePath = "/data/local/tmp/meomeoplayer-system-surface-\(session.epoch.uuidString)-\(UUID().uuidString).xml"
        do {
            _ = try await client.shell(
                ["uiautomator", "dump", "--compressed", remotePath],
                maxOutputBytes: 64 * 1024
            )
            let data = try await client.readRemoteFile(
                remotePath,
                maxBytes: maxUiAutomatorHierarchyBytes
            )
            guard !data.isEmpty else {
                throw LifecycleError.message("UiAutomator returned an empty hierarchy.")
            }
            guard let hierarchy = String(data: data, encoding: .utf8), !hierarchy.isEmpty else {
                throw LifecycleError.message("UiAutomator returned a non-UTF-8 hierarchy.")
            }
            _ = try? await client.shell(["rm", "-f", remotePath], maxOutputBytes: 16 * 1024)
            return hierarchy
        } catch {
            _ = try? await client.shell(["rm", "-f", remotePath], maxOutputBytes: 16 * 1024)
            throw error
        }
    }

    /// Persist a bounded failure sample outside the public lifecycle report.
    /// The report contains only the minimal parsed anchor metadata; the raw
    /// XML is retained here solely to make an unrecognized guest state
    /// debuggable on the next run.
    static func storeSystemSurfaceFailureDiagnostics(
        directory: URL?,
        expectation: SystemSurfaceExpectation,
        snapshot: SystemSurfaceSnapshot?,
        hierarchyOutput: String?,
        fallbackError: String?
    ) -> [String] {
        guard let directory else { return [] }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try manager.setAttributes(
                [.posixPermissions: NSNumber(value: 0o700)],
                ofItemAtPath: directory.path
            )
            let stem = "system-surface-\(expectation.rawValue)-\(UUID().uuidString)"
            var paths = [String]()
            let metadata: [String: Any] = [
                "schema": "meomeoplayer.system-surface-failure.v1",
                "expectation": expectation.rawValue,
                "snapshot": snapshot?.dictionary ?? NSNull(),
                "hierarchy_bytes": hierarchyOutput.map { $0.utf8.count } ?? 0,
                "hierarchy_source": hierarchyOutput == nil ? NSNull() : "UiAutomator XML hierarchy",
                "fallback_error": fallbackError ?? NSNull(),
            ]
            let metadataURL = directory.appendingPathComponent("\(stem).json")
            let metadataData = try JSONSerialization.data(
                withJSONObject: metadata,
                options: [.prettyPrinted, .sortedKeys]
            )
            try metadataData.write(to: metadataURL, options: [.atomic])
            try manager.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: metadataURL.path
            )
            paths.append(metadataURL.path)

            if let hierarchyOutput {
                let hierarchyURL = directory.appendingPathComponent("\(stem).xml")
                let hierarchyData = Data(hierarchyOutput.utf8)
                guard hierarchyData.count <= maxUiAutomatorHierarchyBytes else {
                    return paths
                }
                try hierarchyData.write(to: hierarchyURL, options: [.atomic])
                try manager.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o600)],
                    ofItemAtPath: hierarchyURL.path
                )
                paths.append(hierarchyURL.path)
            }
            return paths
        } catch {
            return []
        }
    }

    static func statusBarReportsExpanded(_ output: String) -> Bool {
        let booleanKeys = [
            "mqsexpanded",
            "isqsexpanded",
            "ispanelexpanded()",
            "shadeexpanded:",
            "mexpandedvisible",
        ]
        if booleanKeys.contains(where: { key in
            guard let line = firstNormalizedStatusLine(output, containing: key) else { return false }
            return line.contains("=true") || line.contains(":true")
        }) {
            return true
        }
        let fractionKeys = ["qsexpandedfraction", "mexpandedfraction", "shadeexpandedfraction"]
        return fractionKeys.contains { key in
            guard let line = firstNormalizedStatusLine(output, containing: key) else { return false }
            return line.contains("=1.0") || line.contains(":1.0")
        }
    }

    @MainActor
    static func waitForSystemSurface(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        expectation: SystemSurfaceExpectation,
        timeout: TimeInterval = 6,
        diagnosticsDirectory: URL? = nil
    ) async throws -> [String: Any] {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var polls = 0
        var lastSnapshot: SystemSurfaceSnapshot?
        var lastHierarchyOutput: String?
        var lastFallbackError: String?
        while true {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            let statusBar = try await client.shell(["dumpsys", "statusbar"], maxOutputBytes: 1 * 1_048_576)
            let windows = try await client.shell(["dumpsys", "window", "windows"], maxOutputBytes: 256 * 1024)
            let legacySnapshot = systemSurfaceSnapshot(
                expectation: expectation,
                statusBarOutput: statusBar,
                windowsOutput: windows
            )
            var snapshot = legacySnapshot
            if expectation != .volume && legacySnapshot.statusMarkers.isEmpty {
                // A Compose SystemUI build can expose a real surface while
                // omitting the legacy statusbar markers. Query the current
                // hierarchy only for that case; never make this extra ADB
                // request for VolumeDialog or for a legacy-positive sample.
                lastHierarchyOutput = nil
                do {
                    let hierarchy = try await fetchUiAutomatorHierarchy(
                        client: client,
                        session: session
                    )
                    lastHierarchyOutput = hierarchy
                    lastFallbackError = nil
                    snapshot = systemSurfaceSnapshot(
                        expectation: expectation,
                        statusBarOutput: statusBar,
                        windowsOutput: windows,
                        hierarchyOutput: hierarchy
                    )
                } catch {
                    lastFallbackError = String(error.localizedDescription.prefix(512))
                }
            } else {
                lastHierarchyOutput = nil
                lastFallbackError = nil
            }
            polls += 1
            lastSnapshot = snapshot
            if snapshot.accepted {
                var result = snapshot.dictionary
                result["poll_count"] = polls
                result["elapsed_seconds"] = ProcessInfo.processInfo.systemUptime - startedAt
                return result
            }
            if ProcessInfo.processInfo.systemUptime - startedAt >= timeout {
                let diagnosticPaths = storeSystemSurfaceFailureDiagnostics(
                    directory: diagnosticsDirectory,
                    expectation: expectation,
                    snapshot: lastSnapshot,
                    hierarchyOutput: lastHierarchyOutput,
                    fallbackError: lastFallbackError
                )
                let diagnosticSuffix = diagnosticPaths.isEmpty
                    ? ""
                    : " Diagnostics: \(diagnosticPaths.joined(separator: ", "))."
                let fallbackSuffix = lastFallbackError.map {
                    " UiAutomator fallback: \($0)."
                } ?? ""
                throw LifecycleError.message(
                    "The native \(expectation.rawValue) action returned, but its SystemUI/window semantic state was not accepted within \(Int(timeout)) seconds (\(lastSnapshot?.failureSummary ?? "no snapshot")).\(fallbackSuffix)\(diagnosticSuffix)"
                )
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    @MainActor
    static func collapseSystemSurfaces(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        timeout: TimeInterval = 5
    ) async throws -> [String: Any] {
        let startedAt = ProcessInfo.processInfo.systemUptime
        _ = try await client.shell(["cmd", "statusbar", "collapse"], maxOutputBytes: 64 * 1024)
        var polls = 0
        var lastState: [String: Any] = [:]
        while true {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            let statusBar = try await client.shell(["dumpsys", "statusbar"], maxOutputBytes: 1 * 1_048_576)
            let windows = try await client.shell(["dumpsys", "window", "windows"], maxOutputBytes: 256 * 1024)
            let shadeVisible = namedWindowIsVisible("NotificationShade", in: windows)
            let volumeVisible = namedWindowIsVisible("VolumeDialog", in: windows)
            let expanded = statusBarReportsExpanded(statusBar)
            polls += 1
            lastState = [
                "statusbar_reports_expanded": expanded,
                "notification_shade_visible": shadeVisible,
                "volume_dialog_visible": volumeVisible,
            ]
            if !expanded && !shadeVisible && !volumeVisible {
                return [
                    "stage": "collapsed",
                    "action": "cmd statusbar collapse",
                    "poll_count": polls,
                    "elapsed_seconds": ProcessInfo.processInfo.systemUptime - startedAt,
                    "final_state": lastState,
                    "semantic_source": "dumpsys statusbar + dumpsys window windows",
                ]
            }
            if ProcessInfo.processInfo.systemUptime - startedAt >= timeout {
                throw LifecycleError.message(
                    "SystemUI did not collapse before the next workload context (\(lastState))."
                )
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    @MainActor
    static func exerciseSystemSurface(
        _ expectation: SystemSurfaceExpectation,
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        diagnosticsDirectory: URL? = nil
    ) async throws -> [String: Any] {
        try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
        switch expectation {
        case .quickSettings:
            _ = try await client.shell(["cmd", "statusbar", "expand-settings"], maxOutputBytes: 64 * 1024)
        case .notifications:
            _ = try await client.shell(["cmd", "statusbar", "expand-notifications"], maxOutputBytes: 64 * 1024)
        case .volume:
            try await client.keyEvent(24)
        }
        return try await waitForSystemSurface(
            client: client,
            runtime: runtime,
            session: session,
            bootID: bootID,
            expectation: expectation,
            diagnosticsDirectory: diagnosticsDirectory
        )
    }

    @MainActor
    static func runSystemSurfacesWorkload(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        bridge: DisplayBridge,
        transport: LifecycleTransport,
        duration: TimeInterval,
        expectedWidth: Int,
        expectedHeight: Int,
        diagnosticsDirectory: URL? = nil,
        onProgress: @escaping @MainActor ([String: Any]) -> Void
    ) async throws -> [String: Any] {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let deadline = startedAt + duration
        var contexts = [[String: Any]]()
        var transitions = [[String: Any]]()
        let frameSequenceStart = bridge.frameSequence
        let recorder = FrameArrivalRecorder(
            initialSequence: frameSequenceStart,
            initialArrivalUptime: bridge.lastFrameArrivalUptime
        )
        let frameSubscription = bridge.frameStore.$image.sink { _ in
            recorder.record(
                sequence: bridge.frameSequence,
                arrivalUptime: bridge.lastFrameArrivalUptime
            )
        }
        defer { frameSubscription.cancel() }
        var lastObservedSequence = frameSequenceStart
        var lastPollUptime = startedAt
        var pollSamples = 0
        var maximumPollGap: TimeInterval = 0
        var nextContext = startedAt + contextInterval
        var nextProgress = startedAt + 30
        var nextCycleIndex = 0
        var lastPixelProbeSequence = UInt64(0)
        var pixelProbeSamples = [[String: Any]]()
        var nextPixelProbeFractionIndex = 0
        var lastPixelProbeContextCount = 0

        func visitBaseContext(_ name: String) async throws {
            guard name == "home" || name == "settings" else {
                throw LifecycleError.message("Unknown base system-surface context \(name).")
            }
            let collapsed = try await collapseSystemSurfaces(
                client: client,
                runtime: runtime,
                session: session,
                bootID: bootID
            )
            transitions.append(collapsed)
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            switch name {
            case "home":
                try await client.keyEvent(3)
            case "settings":
                _ = try await client.shell(
                    ["am", "start", "-a", "android.settings.SETTINGS"],
                    maxOutputBytes: 64 * 1024
                )
            default:
                break
            }
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            contexts.append([
                "name": name,
                "stage": "accepted",
                "elapsed_seconds": ProcessInfo.processInfo.systemUptime - startedAt,
                "frame_sequence": Int(bridge.frameSequence),
                "semantic_source": "fenced ADB action",
            ])
        }

        func visitSurface(_ expectation: SystemSurfaceExpectation) async throws {
            let surface = try await exerciseSystemSurface(
                expectation,
                client: client,
                runtime: runtime,
                session: session,
                bootID: bootID,
                diagnosticsDirectory: diagnosticsDirectory
            )
            contexts.append([
                "name": expectation.rawValue,
                "stage": "accepted",
                "elapsed_seconds": ProcessInfo.processInfo.systemUptime - startedAt,
                "frame_sequence": Int(bridge.frameSequence),
                "surface": surface,
            ])
            transitions.append(try await collapseSystemSurfaces(
                client: client,
                runtime: runtime,
                session: session,
                bootID: bootID
            ))
        }

        // Exercise every required surface before the long interval. This
        // makes a 30-second local run meaningful while the 900-second mode
        // continues cycling them under the same blur/render load.
        try await visitBaseContext("home")
        try await visitSurface(.quickSettings)
        try await visitSurface(.notifications)
        try await visitSurface(.volume)
        try await visitBaseContext("settings")

        let cycle = ["home", "quick-settings", "notifications", "volume", "settings"]
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            switch transport {
            case .mmap:
                guard bridge.usesSharedMemory,
                      let image = bridge.image,
                      image.width == expectedWidth,
                      image.height == expectedHeight,
                      bridge.mmapFallbackDiagnostic == nil,
                      bridge.lastError == nil else {
                    throw LifecycleError.message("MMAP display transport was lost during the system-surfaces workload.")
                }
            case .iosurface:
                guard let frame = bridge.frameStore.surfaceFrame,
                      frame.metadata.width == expectedWidth,
                      frame.metadata.height == expectedHeight,
                      bridge.lastError == nil else {
                    throw LifecycleError.message("IOSurface display transport was lost during the system-surfaces workload.")
                }
            }

            let now = ProcessInfo.processInfo.systemUptime
            pollSamples += 1
            maximumPollGap = max(maximumPollGap, now - lastPollUptime)
            lastPollUptime = now
            let sequence = bridge.frameSequence
            recorder.record(sequence: sequence, arrivalUptime: bridge.lastFrameArrivalUptime)
            let contextTransitionCount = contexts.count

            if transport == .iosurface,
               nextPixelProbeFractionIndex < min(
                   Self.nativePixelProbeLimit,
                   Self.nativePixelProbeFractions.count
               ),
               contextTransitionCount > lastPixelProbeContextCount,
               now - startedAt >= duration * Self.nativePixelProbeFractions[nextPixelProbeFractionIndex],
               let frame = bridge.frameStore.surfaceFrame,
               frame.metadata.sequence > lastPixelProbeSequence {
                let context = contexts.last?["name"] as? String ?? "unknown"
                let targetFraction = Self.nativePixelProbeFractions[nextPixelProbeFractionIndex]
                if let sample = Self.sampleIOSurfacePixels(
                    frame: frame,
                    context: context,
                    contextTransitionCount: contextTransitionCount,
                    elapsedSeconds: now - startedAt,
                    targetFraction: targetFraction
                ) {
                    pixelProbeSamples.append(sample)
                    lastPixelProbeSequence = frame.metadata.sequence
                    lastPixelProbeContextCount = contextTransitionCount
                    nextPixelProbeFractionIndex += 1
                }
            }

            if sequence > lastObservedSequence {
                lastObservedSequence = sequence
            } else if now - max(bridge.lastFrameArrivalUptime, startedAt) > frameStallLimit {
                throw LifecycleError.message("The display frame sequence stalled for more than \(Int(frameStallLimit)) seconds during the system-surfaces workload.")
            }

            if now >= nextContext {
                let next = cycle[nextCycleIndex % cycle.count]
                nextCycleIndex += 1
                switch next {
                case "home", "settings":
                    try await visitBaseContext(next)
                case "quick-settings":
                    try await visitSurface(.quickSettings)
                case "notifications":
                    try await visitSurface(.notifications)
                case "volume":
                    try await visitSurface(.volume)
                default:
                    throw LifecycleError.message("Unknown system-surfaces cycle context \(next).")
                }
                repeat { nextContext += contextInterval } while nextContext <= now
            }

            if now >= nextProgress {
                onProgress([
                    "status": "running",
                    "stage": "system_surfaces_workload",
                    "mode": LifecycleWorkloadMode.systemSurfaces.rawValue,
                    "elapsed_seconds": now - startedAt,
                    "requested_duration_seconds": duration,
                    "frame_arrival": recorder.dictionary,
                    "poll_observation": [
                        "sample_count": pollSamples,
                        "last_sequence": Int(lastObservedSequence),
                        "maximum_poll_gap_seconds": maximumPollGap,
                    ],
                    "contexts": contexts,
                    "transitions": transitions,
                    "online_games": false,
                    "transport": transport.workloadName,
                ])
                repeat { nextProgress += 30 } while nextProgress <= now
            }
            try await Task.sleep(for: .milliseconds(250))
        }

        let loopElapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard loopElapsed >= duration - 1 else {
            throw LifecycleError.message("The system-surfaces workload ended early after \(String(format: "%.2f", loopElapsed)) seconds.")
        }
        guard recorder.publishedFrameCount > 0, bridge.frameSequence > frameSequenceStart else {
            throw LifecycleError.message("The display frame sequence did not progress during the system-surfaces workload.")
        }
        if transport == .iosurface {
            let nonzeroSamples = pixelProbeSamples.filter {
                ($0["nonzero_bytes"] as? Int ?? 0) > 0
            }.count
            guard pixelProbeSamples.count > 0, nonzeroSamples > 0 else {
                throw LifecycleError.message(
                    "The IOSurface frame sequence progressed, but the system-surfaces pixel probe observed no nonzero samples."
                )
            }
        }
        let requiredContexts = LifecycleWorkloadMode.systemSurfaces.expectedContextNames
        guard requiredContexts.allSatisfy({ required in
            contexts.contains(where: { $0["name"] as? String == required })
        }) else {
            throw LifecycleError.message("The system-surfaces workload did not accept every required Home/QS/notification/volume/Settings context.")
        }
        guard !transitions.isEmpty else {
            throw LifecycleError.message("The system-surfaces workload recorded no collapse transitions.")
        }

        // Capture the terminal receipt after every end guard. The loop's
        // 30-second cadence may have emitted its last sample at 870 s for a
        // 900 s run; the final callback must carry the actual measured end
        // time and the recorder's current frame state instead of that stale
        // periodic sample.
        let terminalSequence = bridge.frameSequence
        recorder.record(
            sequence: terminalSequence,
            arrivalUptime: bridge.lastFrameArrivalUptime
        )
        lastObservedSequence = max(lastObservedSequence, terminalSequence)
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        let terminalPixelProbe = transport == .iosurface
            ? Self.pixelProbeDictionary(samples: pixelProbeSamples)
            : nil
        onProgress(Self.terminalWorkloadProgress(
            mode: .systemSurfaces,
            elapsed: elapsed,
            requestedDuration: duration,
            frameArrival: recorder.dictionary,
            pollSamples: pollSamples,
            lastSequence: lastObservedSequence,
            maximumPollGap: maximumPollGap,
            contexts: contexts,
            transport: transport,
            transitions: transitions,
            pixelProbe: terminalPixelProbe
        ))

        var result: [String: Any] = [
            "mode": LifecycleWorkloadMode.systemSurfaces.rawValue,
            "duration_seconds": elapsed,
            "requested_duration_seconds": duration,
            "frame_arrival": recorder.dictionary,
            "poll_observation": [
                "sample_count": pollSamples,
                "last_sequence": Int(lastObservedSequence),
                "maximum_poll_gap_seconds": maximumPollGap,
                "measurement": "250 ms lifecycle polling; not per-frame jitter",
            ],
            "contexts": contexts,
            "transitions": transitions,
            "online_games": false,
            "transport": transport.workloadName,
        ]
        if transport == .iosurface {
            result["pixel_probe"] = Self.pixelProbeDictionary(samples: pixelProbeSamples)
        }
        return result
    }

    /// MainActor-local observer for the DisplayBridge's published image.
    /// DisplayBridge coalesces transport frames before publishing, so the
    /// sequence and monotonic arrival timestamp are captured at the actual
    /// presentation callback rather than inferred from a polling timer.
    @MainActor
    final class FrameArrivalRecorder {
        private static let histogramBounds: [(label: String, upperMilliseconds: Double)] = [
            ("0-1", 1),
            ("1-2", 2),
            ("2-4", 4),
            ("4-8", 8),
            ("8-12", 12),
            ("12-16", 16),
            ("16-20", 20),
            ("20-33", 33),
            ("33-50", 50),
            ("50-100", 100),
            ("100-250", 250),
            ("250-500", 500),
            ("500-1000", 1_000),
            ("1000+", .infinity),
        ]
        private static let maximumIntervalSamples = 32_768

        private var intervalSamples = [Double]()
        private var intervalWriteIndex = 0
        private var histogram = Dictionary(uniqueKeysWithValues: histogramBounds.map { ($0.label, 0) })
        private(set) var publishedFrameCount = 0
        private(set) var sequenceDelta = UInt64(0)
        private(set) var sequenceGaps = UInt64(0)
        private(set) var firstSequence: UInt64
        private(set) var lastSequence: UInt64
        private(set) var firstArrivalUptime: TimeInterval
        private(set) var lastArrivalUptime: TimeInterval
        private(set) var maximumIntervalMilliseconds: Double = 0

        init(initialSequence: UInt64, initialArrivalUptime: TimeInterval) {
            firstSequence = initialSequence
            lastSequence = initialSequence
            firstArrivalUptime = initialArrivalUptime
            lastArrivalUptime = initialArrivalUptime
            intervalSamples.reserveCapacity(Self.maximumIntervalSamples)
        }

        func record(sequence: UInt64, arrivalUptime: TimeInterval) {
            guard sequence > lastSequence,
                  arrivalUptime.isFinite,
                  arrivalUptime > 0 else { return }
            let delta = sequence - lastSequence
            publishedFrameCount += 1
            sequenceDelta &+= delta
            if delta > 1 { sequenceGaps &+= delta - 1 }
            if firstSequence == 0 { firstSequence = sequence }
            if lastArrivalUptime > 0, arrivalUptime > lastArrivalUptime {
                let intervalMilliseconds = (arrivalUptime - lastArrivalUptime) * 1_000
                maximumIntervalMilliseconds = max(maximumIntervalMilliseconds, intervalMilliseconds)
                if intervalSamples.count < Self.maximumIntervalSamples {
                    intervalSamples.append(intervalMilliseconds)
                } else {
                    intervalSamples[intervalWriteIndex] = intervalMilliseconds
                    intervalWriteIndex = (intervalWriteIndex + 1) % Self.maximumIntervalSamples
                }
                if let bucket = Self.histogramBounds.first(where: { intervalMilliseconds < $0.upperMilliseconds }) {
                    histogram[bucket.label, default: 0] += 1
                }
            }
            lastSequence = sequence
            if firstArrivalUptime == 0 { firstArrivalUptime = arrivalUptime }
            lastArrivalUptime = arrivalUptime
        }

        var dictionary: [String: Any] {
            let sorted = intervalSamples.sorted()
            func quantile(_ fraction: Double) -> Any {
                guard !sorted.isEmpty else { return NSNull() }
                let index = min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction))
                return sorted[index]
            }
            return [
                "measurement": "DisplayFrameStore presentation callbacks plus transport polling",
                "published_frame_count": publishedFrameCount,
                "sequence_start": Int(firstSequence),
                "sequence_end": Int(lastSequence),
                "sequence_delta": Int(sequenceDelta),
                "sequence_gap_count": Int(sequenceGaps),
                "interval_sample_count": intervalSamples.count,
                "interval_sample_window": Self.maximumIntervalSamples,
                "interval_histogram_ms": histogram,
                "p50_ms": quantile(0.50),
                "p95_ms": quantile(0.95),
                "p99_ms": quantile(0.99),
                "max_ms": intervalSamples.isEmpty ? NSNull() : maximumIntervalMilliseconds,
                "first_arrival_uptime": firstArrivalUptime,
                "last_arrival_uptime": lastArrivalUptime,
            ]
        }
    }

    static func managedDiskGB(from environment: [String: String]) throws -> Int {
        guard let rawValue = environment[managedDiskEnvironment] else {
            return defaultManagedDiskGB
        }
        let raw = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(raw),
              value >= minimumManagedDiskGB,
              value <= maximumManagedDiskGB else {
            let displayedValue = rawValue.isEmpty ? "<empty>" : rawValue
            throw LifecycleError.message(
                "\(managedDiskEnvironment) must be an integer between \(minimumManagedDiskGB) and \(maximumManagedDiskGB) GB; received \(displayedValue)."
            )
        }
        return value
    }

    static func managedDiskEvidence(for diskGB: Int) -> [String: Int] {
        [
            "disk_gb_requested": diskGB,
            "disk_gb_effective": diskGB,
            "minimum_disk_gb": minimumManagedDiskGB,
            "maximum_disk_gb": maximumManagedDiskGB,
        ]
    }

    static func longDuration(from environment: [String: String]) throws -> TimeInterval {
        let raw = environment["MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_DURATION_SECONDS"] ?? "3600"
        guard let value = TimeInterval(raw), value.isFinite,
              value >= minimumDuration, value <= maximumDuration else {
            throw LifecycleError.message(
                "MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_DURATION_SECONDS must be between \(Int(minimumDuration)) and \(Int(maximumDuration)) seconds."
            )
        }
        return value
    }

    static func workloadMode(from environment: [String: String]) throws -> LifecycleWorkloadMode {
        let raw = (
            environment["MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_WORKLOAD_MODE"]
                ?? environment["MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_WORKLOAD"]
                ?? LifecycleWorkloadMode.homeSettings.rawValue
        )
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")

        guard let mode = LifecycleWorkloadMode(rawValue: raw) else {
            throw LifecycleError.message(
                "MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_WORKLOAD_MODE must be home-settings or system-surfaces."
            )
        }
        return mode
    }

    static func lifecycleTransport(from environment: [String: String]) throws -> LifecycleTransport {
        let raw = environment["MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_TRANSPORT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            ?? LifecycleTransport.mmap.rawValue
        guard let transport = LifecycleTransport(rawValue: raw) else {
            throw LifecycleError.message(
                "MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_TRANSPORT must be mmap or iosurface."
            )
        }
        return transport
    }

    static func aospDuration(from environment: [String: String]) throws -> TimeInterval {
        let key = "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_DURATION_SECONDS"
        let raw = environment[key] ?? String(Int(minimumNativeIOSurfaceDuration))
        guard let value = TimeInterval(raw), value.isFinite,
              value >= minimumNativeIOSurfaceDuration,
              value <= maximumDuration else {
            throw LifecycleError.message(
                "\(key) must be between \(Int(minimumNativeIOSurfaceDuration)) and \(Int(maximumDuration)) seconds."
            )
        }
        return value
    }

    static func aospWorkloadMode(from environment: [String: String]) throws -> LifecycleWorkloadMode {
        let keys = [
            "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_WORKLOAD_MODE",
            "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_WORKLOAD",
        ]
        for key in keys {
            guard let rawValue = environment[key], !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let normalized = rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: "-")
            guard normalized == LifecycleWorkloadMode.systemSurfaces.rawValue else {
                throw LifecycleError.message(
                    "AOSP IOSurface lifecycle workload is fixed to system-surfaces; \(key) cannot select \(normalized)."
                )
            }
        }
        return .systemSurfaces
    }

    static func aospTransport(from environment: [String: String]) throws -> LifecycleTransport {
        let key = "MEOMEOPLAYER_AOSP_ANDROID_IOSURFACE_LIFECYCLE_TRANSPORT"
        if let rawValue = environment[key], !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized == LifecycleTransport.iosurface.rawValue else {
                throw LifecycleError.message(
                    "AOSP IOSurface lifecycle transport is fixed to iosurface; \(key) cannot select \(normalized)."
                )
            }
        }
        return .iosurface
    }

    static func optionalAbsoluteURL(_ value: String?, variable: String) throws -> URL? {
        guard let value, !value.isEmpty else { return nil }
        guard value.hasPrefix("/") else {
            throw LifecycleError.message("\(variable) must be an absolute resource path when provided.")
        }
        return URL(fileURLWithPath: value).standardizedFileURL
    }

    static func writeReport(_ report: [String: Any], to url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: [.atomic])
    }

    static func updatedClaims(_ current: Any?, values: [String: Bool]) -> [String: Any] {
        var claims = current as? [String: Any] ?? [:]
        for (key, value) in values { claims[key] = value }
        return claims
    }

    static func readANGLEMetalMarker(at url: URL) throws -> ANGLEMetalMarker {
        struct Declaration: Decodable {
            let schema: String
            let backend: String
        }
        let declaration = try JSONDecoder().decode(Declaration.self, from: Data(contentsOf: url))
        guard declaration.schema == "meomeoplayer.angle-metal-loader.v1" else {
            throw LifecycleError.message("Unexpected ANGLE/Metal declaration schema: \(declaration.schema)")
        }
        return ANGLEMetalMarker(schema: declaration.schema, backend: declaration.backend)
    }

    static func canonicalSnapshot(_ system: VerifiedManagedAndroidSystem) throws -> CanonicalPackageSnapshot {
        let marker = system.engineURL
            .deletingLastPathComponent()
            .appendingPathComponent("lib64/meomeo-angle-metal.json")
        let markerDigest = SHA256.hash(data: try Data(contentsOf: marker))
            .map { String(format: "%02x", $0) }
            .joined()
        let distribution = system.runtimeDistributionIdentity
        return CanonicalPackageSnapshot(
            root: system.root.standardizedFileURL.path,
            manifestSHA256: system.manifestSHA256,
            engineSHA256: system.engineSHA256,
            markerSHA256: markerDigest,
            adbSHA256: distribution.adbSHA256,
            imageSHA256: distribution.imageSHA256,
            inventoryCount: system.manifest.files.count
        )
    }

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
                throw LifecycleError.message("The managed Android process exited while booting.")
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw LifecycleError.message("Managed Android did not boot within \(Int(timeout)) seconds.")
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
            throw LifecycleError.message("The owned runtime session is no longer active.")
        }
        guard (try? await client.bootID()) == bootID else {
            throw LifecycleError.message("The Android boot fence changed during the native lifecycle run.")
        }
    }

    /// Record only bounded, runtime-private IOSurface lookup evidence in the
    /// external lifecycle report. The transport API deliberately keeps the
    /// numeric bootstrap port opaque, so the report states that limitation
    /// instead of pretending that a service-name match proves namespace
    /// identity. The report is written to the caller-selected private path;
    /// no service token is embedded in source or package metadata.
    @MainActor
    static func iosurfaceDiagnostics(
        serviceName: String?,
        serverPID: Int32?,
        bridge: DisplayBridge,
        runtimeLogURL: URL?
    ) -> [String: Any] {
        var evidence: [String: Any] = [
            "transport": "iosurface",
            "service_name": serviceName ?? "",
            "service_name_present": serviceName?.isEmpty == false,
            "server_pid": serverPID.map { Int($0) } ?? NSNull(),
            "server_pid_present": serverPID.map { $0 > 0 } ?? false,
            "bridge_status": bridge.status,
            "bridge_last_error": bridge.lastError ?? NSNull(),
            "mmap_fallback_diagnostic": bridge.mmapFallbackDiagnostic ?? NSNull(),
            "fallback_policy": "IOSurface-only; no MMAP or software-rendering fallback",
            "bootstrap_scope": [
                "server_registration": "bootstrap_register(process bootstrap_port, exact service name)",
                "client_lookup": "bootstrap_look_up(process bootstrap_port, exact service name)",
                "numeric_bootstrap_port": NSNull(),
                "numeric_port_reason": "The current native transport API does not expose the process bootstrap-port identity to Swift diagnostics.",
                "namespace_match_verified": false,
                "namespace_match_reason": "Requires matching server/client bootstrap-port evidence; service-name presence alone is insufficient.",
            ],
        ]
        if let runtimeLogURL {
            evidence["runtime_log_path"] = runtimeLogURL.path
            let lines = readBoundedTail(at: runtimeLogURL, maximumBytes: 128 * 1024)
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter { line in
                    let lower = line.lowercased()
                    return lower.contains("iosurface")
                        || lower.contains("bootstrap")
                        || lower.contains("surface service")
                        || lower.contains("surface transport")
                }
            evidence["runtime_log_evidence"] = Array(lines.suffix(64))
        } else {
            evidence["runtime_log_evidence"] = []
        }
        return evidence
    }

    @MainActor
    static func selectProductHome(client: ADBClient) async throws -> [String: Any] {
        // The inherited goldfish image can contain another HOME provider.
        // Exercise the actual product launcher in this disposable test guest,
        // rather than accidentally soaking a resolver or the AOSP launcher.
        let paths = try await client.shell(
            ["pm", "path", GuestHomeUpdate.packageName], maxOutputBytes: 64 * 1024
        ).split(whereSeparator: \.isNewline).map(String.init)
            .filter { $0.hasPrefix("package:/") }
        guard !paths.isEmpty else {
            throw LifecycleError.message("The managed guest has no installed MeoMeoHome package.")
        }
        _ = try await client.shell([
            "cmd", "package", "set-home-activity", "--user", "0", GuestHomeUpdate.activityName
        ], maxOutputBytes: 64 * 1024)
        let resolved = try await client.shell([
            "cmd", "package", "resolve-activity", "--brief", "--user", "0",
            "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"
        ], maxOutputBytes: 64 * 1024)
        let components = resolved.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let expectedComponents: Set<String> = [
            GuestHomeUpdate.activityName,
            "\(GuestHomeUpdate.packageName)/\(GuestHomeUpdate.packageName).MainActivity"
        ]
        guard let component = components.first(where: { expectedComponents.contains($0) }) else {
            throw LifecycleError.message("The disposable guest HOME did not resolve to MeoMeoHome: \(resolved)")
        }
        let metadata = try await client.shell(
            ["dumpsys", "package", GuestHomeUpdate.packageName], maxOutputBytes: 256 * 1024
        )
        guard let version = metadata.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { $0.hasPrefix("versionCode=") }) else {
            throw LifecycleError.message("MeoMeoHome has no package version evidence.")
        }
        try await client.keyEvent(3)
        return [
            "package": GuestHomeUpdate.packageName,
            "paths": paths,
            "resolved_component": component,
            "version_evidence": version,
            "default_home_selected": true,
            "physical_home_event_sent": true,
            "scope": "Preinstalled product HOME selected in the disposable lifecycle guest; no APK installation."
        ]
    }

    @MainActor
    static func playStoreEvidence(client: ADBClient) async throws -> [String: Any] {
        let paths = try await client.shell(
            ["pm", "path", "com.android.vending"],
            maxOutputBytes: 64 * 1024
        )
        let packagePaths = paths
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.hasPrefix("package:/") }
        guard !packagePaths.isEmpty else {
            throw LifecycleError.message("The managed Android guest did not expose com.android.vending through ADB.")
        }
        return [
            "package": "com.android.vending",
            "paths": packagePaths,
            "evidence": "pm path com.android.vending",
        ]
    }

    static func distributionManifestEvidence(
        system: VerifiedManagedAndroidSystem,
        policy: LifecycleDistributionPolicy
    ) throws -> [String: Any] {
        guard system.distributionMode == policy.expectedDistributionMode else {
            throw LifecycleError.message(
                "The verified package distribution mode \(system.distributionMode.rawValue) does not satisfy \(policy.expectedDistributionMode.rawValue)."
            )
        }
        let provenanceURL = system.packageRoot.appendingPathComponent(
            system.manifest.guestSourceProvenance.path,
            isDirectory: false
        )
        let provenanceData = try Data(contentsOf: provenanceURL)
        guard let provenance = try JSONSerialization.jsonObject(with: provenanceData) as? [String: Any],
              let googleStatus = provenance["google_bundle_status"] as? String else {
            throw LifecycleError.message("The verified guest provenance record is not a JSON object with google_bundle_status.")
        }

        switch policy {
        case .managedGoogleStore:
            guard googleStatus == "PREBAKED_IN_GUEST" else {
                throw LifecycleError.message(
                    "The managed lifecycle requires google_bundle_status=PREBAKED_IN_GUEST; received \(googleStatus)."
                )
            }
            guard let googleHash = provenance["google_bundle_sha256"] as? String, !googleHash.isEmpty else {
                throw LifecycleError.message("The managed lifecycle requires a hash-bound Google bundle record.")
            }
            return [
                "distribution_mode": system.distributionMode.rawValue,
                "google_bundle_status": googleStatus,
                "google_bundle_sha256": googleHash,
                "provenance_path": provenanceURL.path,
            ]

        case .aospOnly:
            guard googleStatus == ManagedAndroidSystem.aospOnlyGoogleBundleStatus,
                  provenance["distribution_mode"] as? String == ManagedAndroidSystem.aospOnlyDistributionMode,
                  provenance["google_bundle_sha256"] is NSNull else {
                throw LifecycleError.message(
                    "The AOSP lifecycle requires AOSP_ONLY provenance with EXCLUDED_FROM_BUILD and a null Google bundle hash."
                )
            }
            guard let auditPath = provenance["distribution_audit_path"] as? String,
                  auditPath == ManagedAndroidSystem.aospOnlyAuditRelativePath,
                  let auditHash = provenance["distribution_audit_sha256"] as? String,
                  !auditHash.isEmpty else {
                throw LifecycleError.message("The AOSP lifecycle requires the hash-bound AOSP distribution audit path and digest.")
            }
            let auditURL = system.packageRoot.appendingPathComponent(auditPath, isDirectory: false)
            let auditData = try Data(contentsOf: auditURL)
            guard let audit = try JSONSerialization.jsonObject(with: auditData) as? [String: Any],
                  audit["schema"] as? String == ManagedAndroidSystem.aospOnlyDistributionAuditSchema,
                  audit["status"] as? String == "PASSED",
                  audit["distribution_mode"] as? String == ManagedAndroidSystem.aospOnlyDistributionMode,
                  audit["google_bundle_status"] as? String == ManagedAndroidSystem.aospOnlyGoogleBundleStatus,
                  audit["no_google_apks"] as? Bool == true,
                  audit["google_apk_count"] as? Int == 0 else {
                throw LifecycleError.message("The AOSP distribution audit did not retain its no-Google proof.")
            }
            return [
                "distribution_mode": system.distributionMode.rawValue,
                "google_bundle_status": googleStatus,
                "google_bundle_sha256": NSNull(),
                "distribution_audit_path": auditPath,
                "distribution_audit_sha256": auditHash,
                "distribution_audit_schema": audit["schema"] as? String ?? "",
                "distribution_audit_status": audit["status"] as? String ?? "",
                "provenance_path": provenanceURL.path,
            ]
        }
    }

    @MainActor
    static func aospRuntimeDistributionEvidence(client: ADBClient) async throws -> [String: Any] {
        let corePackages = [
            "com.android.vending",
            "com.google.android.gms",
            "com.google.android.gsf",
        ]
        let packageList = try await client.shell(
            ["pm", "list", "packages"],
            maxOutputBytes: 256 * 1024
        )
        let installedPackages = Set(
            packageList
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter { $0.hasPrefix("package:") }
        )
        var coreEvidence: [String: Any] = [:]
        for package in corePackages {
            guard !installedPackages.contains("package:\(package)") else {
                throw LifecycleError.message(
                    "The AOSP-only guest lists a forbidden Google core package \(package)."
                )
            }
            let path = try await client.packagePath(package)
            guard path == nil else {
                throw LifecycleError.message(
                    "The AOSP-only guest exposes a forbidden Google core package \(package): \(path ?? "unknown path")."
                )
            }
            coreEvidence[package] = []
        }

        let browserPackage = "dev.meomeoplayer.browser"
        guard let browserPath = try await client.packagePath(browserPackage) else {
            throw LifecycleError.message("The AOSP-only guest has no installed MeoMeoBrowser package for system-surface diagnostics.")
        }
        let browserPaths = [browserPath]

        let settingsPackage = "com.android.settings"
        guard let settingsPath = try await client.packagePath(settingsPackage) else {
            throw LifecycleError.message("The AOSP-only guest has no Android Settings package for system-surface diagnostics.")
        }
        let settingsPaths = [settingsPath]

        return [
            "google_core_packages": coreEvidence,
            "google_core_packages_absent": true,
            "package_list_checked": true,
            "package_list_line_count": installedPackages.count,
            "browser_package": browserPackage,
            "browser_paths": browserPaths,
            "settings_package": settingsPackage,
            "settings_paths": settingsPaths,
            "evidence": "pm path checks before the native system-surfaces workload",
        ]
    }

    @MainActor
    static func waitForDisplay(
        bridge: DisplayBridge,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        transport: LifecycleTransport,
        expectedWidth: Int,
        expectedHeight: Int,
        timeout: TimeInterval
    ) async throws -> ObservedDisplaySize {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            switch transport {
            case .mmap:
                if bridge.usesSharedMemory,
                   let image = bridge.image,
                   image.width == expectedWidth,
                   image.height == expectedHeight {
                    guard bridge.mmapFallbackDiagnostic == nil,
                          bridge.lastError == nil else {
                        throw LifecycleError.message(
                            "The display bridge reported MMAP fallback/error: \(bridge.mmapFallbackDiagnostic ?? bridge.lastError ?? "unknown")"
                        )
                    }
                    return ObservedDisplaySize(width: image.width, height: image.height)
                }
            case .iosurface:
                if let frame = bridge.frameStore.surfaceFrame,
                   frame.metadata.width == expectedWidth,
                   frame.metadata.height == expectedHeight {
                    guard bridge.lastError == nil else {
                        throw LifecycleError.message(
                            "The IOSurface display bridge reported an error: \(bridge.lastError ?? "unknown")"
                        )
                    }
                    return ObservedDisplaySize(
                        width: frame.metadata.width,
                        height: frame.metadata.height
                    )
                }
            }
            guard runtime.activeSessions[session.deviceID]?.epoch == session.epoch,
                  runtime.isRunning(session: session) else {
                throw LifecycleError.message("The managed Android process exited while waiting for \(transport.rawValue) display.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw LifecycleError.message(
            "The native display did not produce a \(expectedWidth)x\(expectedHeight) \(transport.rawValue) frame within \(Int(timeout)) seconds (bridge \(bridge.status), diagnostic \(bridge.mmapFallbackDiagnostic ?? bridge.lastError ?? "none"))."
        )
    }

    @MainActor
    static func rendererProof(
        runtimeLogURL: URL,
        client: ADBClient,
        bootID: String
    ) async throws -> RendererProof {
        let hostLog = readBoundedTail(at: runtimeLogURL, maximumBytes: 512 * 1024)
        let surface: String
        do {
            surface = try await client.shell(["dumpsys", "SurfaceFlinger"], maxOutputBytes: 512 * 1024)
        } catch {
            throw LifecycleError.message("SurfaceFlinger renderer evidence failed: \(error.localizedDescription)")
        }
        let hostLower = hostLog.lowercased()
        let surfaceLower = surface.lowercased()
        let combined = hostLower + "\n" + surfaceLower
        let softwareMarkers = [
            "swiftshader", "lavapipe", "llvmpipe", "softpipe",
            "software rasterizer", "cpu renderer", "software rendering",
        ].filter { combined.contains($0) }
        let hardware = hostLower.contains("apple") && hostLower.contains("m3")
        let angle = combined.contains("angle")
        let metal = combined.contains("metal")
        let glesLines = surface.split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter {
                let lower = $0.lowercased()
                return lower.contains("gles") || lower.contains("renderer") || lower.contains("angle") || lower.contains("metal")
            }
            .prefix(32)
            .map { String($0.prefix(2_000)) }
            .joined(separator: "\n")
        let proof = RendererProof(
            hostLog: String(hostLog.suffix(32 * 1024)),
            surfaceFlinger: glesLines,
            hardwareEvidence: hardware,
            angleEvidence: angle,
            metalEvidence: metal,
            softwareEvidence: softwareMarkers
        )
        guard hardware else {
            throw LifecycleError.message("The runtime log did not identify the Apple M3 host GPU.")
        }
        guard angle, metal else {
            throw LifecycleError.message("The runtime log/SurfaceFlinger output did not prove ANGLE on Metal (boot \(bootID)).")
        }
        guard softwareMarkers.isEmpty else {
            throw LifecycleError.message("A software renderer marker was observed: \(softwareMarkers.joined(separator: ", ")).")
        }
        return proof
    }

    @MainActor
    static func runHomeSettingsWorkload(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        bootID: String,
        bridge: DisplayBridge,
        transport: LifecycleTransport,
        duration: TimeInterval,
        expectedWidth: Int,
        expectedHeight: Int,
        onProgress: @escaping @MainActor ([String: Any]) -> Void
    ) async throws -> [String: Any] {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let deadline = startedAt + duration
        var contexts: [[String: Any]] = []
        let frameSequenceStart = bridge.frameSequence
        let recorder = FrameArrivalRecorder(
            initialSequence: frameSequenceStart,
            initialArrivalUptime: bridge.lastFrameArrivalUptime
        )
        let frameSubscription = bridge.frameStore.$image.sink { _ in
            recorder.record(
                sequence: bridge.frameSequence,
                arrivalUptime: bridge.lastFrameArrivalUptime
            )
        }
        defer { frameSubscription.cancel() }
        var lastObservedSequence = frameSequenceStart
        var lastPollUptime = startedAt
        var pollSamples = 0
        var maximumPollGap: TimeInterval = 0
        var nextContext = startedAt + min(2, max(1, duration / 4))
        var nextProgress = startedAt + 30
        var lastPixelProbeSequence = UInt64(0)
        var pixelProbeSamples = [[String: Any]]()
        var nextPixelProbeFractionIndex = 0
        var lastPixelProbeContextCount = 0

        func validateTransportFrame() throws {
            switch transport {
            case .mmap:
                guard bridge.usesSharedMemory,
                      let image = bridge.image,
                      image.width == expectedWidth,
                      image.height == expectedHeight,
                      bridge.mmapFallbackDiagnostic == nil,
                      bridge.lastError == nil else {
                    throw LifecycleError.message(
                        "MMAP display transport was lost during the Home/Settings workload."
                    )
                }
            case .iosurface:
                guard let frame = bridge.frameStore.surfaceFrame,
                      frame.metadata.width == expectedWidth,
                      frame.metadata.height == expectedHeight,
                      bridge.lastError == nil else {
                    throw LifecycleError.message(
                        "IOSurface display transport was lost during the Home/Settings workload."
                    )
                }
            }
        }

        func waitForFreshFrame(
            after commandSequence: UInt64,
            contextName: String,
            commandStartedAt: TimeInterval
        ) async throws {
            let transitionDeadline = min(deadline, commandStartedAt + frameStallLimit)
            while true {
                try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
                try validateTransportFrame()
                let observedSequence = bridge.frameSequence
                if observedSequence > commandSequence {
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                if now >= transitionDeadline {
                    throw LifecycleError.message(
                        "The \(transport.workloadName) frame sequence did not advance within "
                            + "\(Int(frameStallLimit)) seconds after the commanded \(contextName) "
                            + "Home/Settings transition (baseline \(commandSequence), observed \(observedSequence))."
                    )
                }
                try await Task.sleep(for: .milliseconds(250))
            }
        }

        func visit(_ name: String, requiresFreshFrame: Bool) async throws {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            let commandSequence = bridge.frameSequence
            let commandStartedAt = ProcessInfo.processInfo.systemUptime
            switch name {
            case "home":
                try await client.keyEvent(3)
            case "settings":
                _ = try await client.shell(["am", "start", "-a", "android.settings.SETTINGS"], maxOutputBytes: 64 * 1024)
            default:
                throw LifecycleError.message("Unknown lifecycle context \(name).")
            }
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            if requiresFreshFrame {
                try await waitForFreshFrame(
                    after: commandSequence,
                    contextName: name,
                    commandStartedAt: commandStartedAt
                )
            }
            contexts.append([
                "name": name,
                "elapsed_seconds": ProcessInfo.processInfo.systemUptime - startedAt,
                "frame_sequence": Int(bridge.frameSequence),
                "fresh_frame_required": requiresFreshFrame,
            ])
        }

        // Establish both contexts before the long interval so a short local
        // opt-in run still exercises the same guest surfaces as the 3600 s
        // candidate used for the native crash regression.
        try await visit("home", requiresFreshFrame: false)
        try await visit("settings", requiresFreshFrame: true)
        nextContext = startedAt + contextInterval

        while ProcessInfo.processInfo.systemUptime < deadline {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            try validateTransportFrame()
            let now = ProcessInfo.processInfo.systemUptime
            pollSamples += 1
            maximumPollGap = max(maximumPollGap, now - lastPollUptime)
            lastPollUptime = now
            let sequence = bridge.frameSequence
            // The IOSurface path intentionally has no CGImage publisher. Keep
            // the same arrival report by sampling the bridge's published
            // sequence/timestamp at the bounded polling cadence. This records
            // real transport progress and never synthesizes a frame.
            recorder.record(
                sequence: sequence,
                arrivalUptime: bridge.lastFrameArrivalUptime
            )
            let contextTransitionCount = contexts.count
            if transport == .iosurface,
               nextPixelProbeFractionIndex < min(
                   Self.nativePixelProbeLimit,
                   Self.nativePixelProbeFractions.count
               ),
               contextTransitionCount > lastPixelProbeContextCount,
               now - startedAt >= duration * Self.nativePixelProbeFractions[nextPixelProbeFractionIndex],
               let frame = bridge.frameStore.surfaceFrame,
               frame.metadata.sequence > lastPixelProbeSequence {
                let context = contexts.last?["name"] as? String ?? "unknown"
                let targetFraction = Self.nativePixelProbeFractions[nextPixelProbeFractionIndex]
                if let sample = Self.sampleIOSurfacePixels(
                    frame: frame,
                    context: context,
                    contextTransitionCount: contextTransitionCount,
                    elapsedSeconds: now - startedAt,
                    targetFraction: targetFraction
                ) {
                    pixelProbeSamples.append(sample)
                    lastPixelProbeSequence = frame.metadata.sequence
                    lastPixelProbeContextCount = contextTransitionCount
                    nextPixelProbeFractionIndex += 1
                }
            }
            if sequence > lastObservedSequence {
                lastObservedSequence = sequence
            }
            if now >= nextContext, contexts.count < Int(duration / contextInterval) + 4 {
                try await visit(
                    contexts.count.isMultiple(of: 2) ? "home" : "settings",
                    requiresFreshFrame: true
                )
                nextContext += contextInterval
            }
            if now >= nextProgress {
                var progress: [String: Any] = [
                    "status": "running",
                    "elapsed_seconds": now - startedAt,
                    "requested_duration_seconds": duration,
                    "frame_arrival": recorder.dictionary,
                    "poll_observation": [
                        "sample_count": pollSamples,
                        "last_sequence": Int(lastObservedSequence),
                        "maximum_poll_gap_seconds": maximumPollGap,
                    ],
                    "contexts": contexts,
                    "online_games": false,
                    "transport": transport.workloadName,
                ]
                if transport == .iosurface {
                    progress["pixel_probe"] = Self.pixelProbeDictionary(samples: pixelProbeSamples)
                }
                onProgress(progress)
                repeat { nextProgress += 30 } while nextProgress <= now
            }
            try await Task.sleep(for: .milliseconds(250))
        }

        let loopElapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard loopElapsed >= duration - 1 else {
            throw LifecycleError.message("The native workload ended early after \(String(format: "%.2f", loopElapsed)) seconds.")
        }
        guard recorder.publishedFrameCount > 0, bridge.frameSequence > frameSequenceStart else {
            throw LifecycleError.message(
                "The \(transport.workloadName) frame sequence did not progress during the workload."
            )
        }
        if transport == .iosurface {
            let nonzeroSamples = pixelProbeSamples.filter {
                ($0["nonzero_bytes"] as? Int ?? 0) > 0
            }.count
            guard pixelProbeSamples.count > 0, nonzeroSamples > 0 else {
                throw LifecycleError.message(
                    "The IOSurface frame sequence progressed, but the bounded pixel probe observed no nonzero samples."
                )
            }
        }
        guard contexts.contains(where: { $0["name"] as? String == "home" }),
              contexts.contains(where: { $0["name"] as? String == "settings" }) else {
            throw LifecycleError.message("The Home/Settings context workload did not visit both surfaces.")
        }

        // Emit a terminal receipt after the end guards. A 30-second periodic
        // callback can legitimately precede the requested endpoint; this
        // callback records the real measured elapsed time and current frame
        // recorder state without changing either value.
        let terminalSequence = bridge.frameSequence
        recorder.record(
            sequence: terminalSequence,
            arrivalUptime: bridge.lastFrameArrivalUptime
        )
        lastObservedSequence = max(lastObservedSequence, terminalSequence)
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        let terminalPixelProbe = transport == .iosurface
            ? Self.pixelProbeDictionary(samples: pixelProbeSamples)
            : nil
        onProgress(Self.terminalWorkloadProgress(
            mode: .homeSettings,
            elapsed: elapsed,
            requestedDuration: duration,
            frameArrival: recorder.dictionary,
            pollSamples: pollSamples,
            lastSequence: lastObservedSequence,
            maximumPollGap: maximumPollGap,
            contexts: contexts,
            transport: transport,
            pixelProbe: terminalPixelProbe
        ))

        var result: [String: Any] = [
            "duration_seconds": elapsed,
            "requested_duration_seconds": duration,
            "frame_arrival": recorder.dictionary,
            "poll_observation": [
                "sample_count": pollSamples,
                "last_sequence": Int(lastObservedSequence),
                "maximum_poll_gap_seconds": maximumPollGap,
                "measurement": "250 ms lifecycle polling; not per-frame jitter",
            ],
            "contexts": contexts,
            "online_games": false,
            "transport": transport.workloadName,
        ]
        if transport == .iosurface {
            result["pixel_probe"] = Self.pixelProbeDictionary(samples: pixelProbeSamples)
        }
        return result
    }

    struct PixelProbeRegion: Equatable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        var dictionary: [String: Int] {
            [
                "x": x,
                "y": y,
                "width": width,
                "height": height,
            ]
        }
    }

    /// Select three small regions well inside the guest surface. A black
    /// window border or rounded-corner mask can legitimately occupy the outer
    /// rows and columns, so the probe must not use only x=0 row starts.
    static func interiorProbeRegions(width: Int, height: Int) -> [PixelProbeRegion] {
        guard width > 0, height > 0 else { return [] }
        let sampleWidth = min(4, width)
        let sampleHeight = min(4, height)
        let maxX = width - sampleWidth
        let maxY = height - sampleHeight
        let xPositions = [
            max(0, min(maxX, width / 3 - sampleWidth / 2)),
            max(0, min(maxX, width / 2 - sampleWidth / 2)),
            max(0, min(maxX, (width / 3) * 2 + (width % 3 >= 2 ? 1 : 0) - sampleWidth / 2)),
        ]
        let yPositions = [
            max(0, min(maxY, height / 3 - sampleHeight / 2)),
            max(0, min(maxY, height / 2 - sampleHeight / 2)),
            max(0, min(maxY, (height / 3) * 2 + (height % 3 >= 2 ? 1 : 0) - sampleHeight / 2)),
        ]
        var regions = [PixelProbeRegion]()
        for index in 0..<min(xPositions.count, yPositions.count) {
            let region = PixelProbeRegion(
                x: xPositions[index],
                y: yPositions[index],
                width: sampleWidth,
                height: sampleHeight
            )
            if !regions.contains(region) {
                regions.append(region)
            }
        }
        return regions
    }

    /// Read only a few bounded bytes from a leased IOSurface as a diagnostic
    /// liveness check. The production display path remains zero-copy: this
    /// helper is used by the opt-in lifecycle proof only and never constructs
    /// a CGImage or copies a complete frame to the CPU.
    static func sampleIOSurfacePixels(
        frame: IOSurfaceDisplayFrame,
        context: String,
        contextTransitionCount: Int,
        elapsedSeconds: TimeInterval,
        targetFraction: Double
    ) -> [String: Any]? {
        sampleIOSurfacePixels(
            surface: frame.surface,
            sequence: frame.metadata.sequence,
            generation: frame.metadata.generation,
            context: context,
            contextTransitionCount: contextTransitionCount,
            elapsedSeconds: elapsedSeconds,
            targetFraction: targetFraction
        )
    }

    /// Raw-surface form used by the focused regression test. It deliberately
    /// reads only three bounded interior regions and validates every
    /// row/stride calculation before touching the surface bytes.
    static func sampleIOSurfacePixels(
        surface: IOSurfaceRef,
        sequence: UInt64 = 0,
        generation: UInt64 = 0,
        context: String = "test",
        contextTransitionCount: Int = 0,
        elapsedSeconds: TimeInterval = 0,
        targetFraction: Double = 0
    ) -> [String: Any]? {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        guard width > 0,
              height > 0,
              width <= Int.max / 4,
              bytesPerRow >= width * 4,
              height <= Int.max / bytesPerRow else {
            return nil
        }
        let allocationSize = IOSurfaceGetAllocSize(surface)
        let sourceBytes = bytesPerRow * height
        guard allocationSize >= sourceBytes else { return nil }
        let baseAddress = IOSurfaceGetBaseAddress(surface)
        guard baseAddress != UnsafeMutableRawPointer(bitPattern: 0) else {
            return nil
        }
        guard IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else {
            return nil
        }
        defer { _ = IOSurfaceUnlock(surface, .readOnly, nil) }

        let regions = interiorProbeRegions(width: width, height: height)
        guard !regions.isEmpty else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(regions.reduce(into: 0) { total, region in
            total += region.width * region.height * 4
        })
        for region in regions {
            guard region.x >= 0,
                  region.y >= 0,
                  region.x <= width - region.width,
                  region.y <= height - region.height,
                  region.width <= Int.max / 4 else {
                return nil
            }
            let rowBytes = region.width * 4
            for row in 0..<region.height {
                guard row <= Int.max / bytesPerRow else { return nil }
                let rowOffset = (region.y + row) * bytesPerRow
                let columnOffset = region.x * 4
                guard rowOffset <= allocationSize,
                      columnOffset <= allocationSize - rowOffset,
                      rowBytes <= allocationSize - rowOffset - columnOffset else {
                    return nil
                }
                let rowPointer = baseAddress.advanced(by: rowOffset + columnOffset)
                bytes.append(contentsOf: UnsafeBufferPointer(
                    start: rowPointer.assumingMemoryBound(to: UInt8.self),
                    count: rowBytes
                ))
            }
        }
        guard !bytes.isEmpty else { return nil }
        let nonzero = bytes.reduce(into: 0) { count, byte in
            if byte != 0 { count += 1 }
        }
        let digest = SHA256.hash(data: Data(bytes))
            .map { String(format: "%02x", $0) }
            .joined()
        return [
            "sequence": Int(sequence),
            "generation": Int(generation),
            "width": width,
            "height": height,
            "sampled_bytes": bytes.count,
            "nonzero_bytes": nonzero,
            "sample_sha256": digest,
            "sample_regions": regions.map(\.dictionary),
            "context": context,
            "context_transition_count": contextTransitionCount,
            "elapsed_seconds": elapsedSeconds,
            "target_fraction": targetFraction,
        ]
    }

    static func pixelProbeDictionary(samples: [[String: Any]]) -> [String: Any] {
        let nonzero = samples.filter { ($0["nonzero_bytes"] as? Int ?? 0) > 0 }.count
        return [
            "mode": "bounded IOSurface diagnostic readback",
            "sample_limit": nativePixelProbeLimit,
            "target_fractions": nativePixelProbeFractions,
            "sample_count": samples.count,
            "nonzero_sample_count": nonzero,
            "samples": samples,
            "sampling_policy": "three interior regions after context transitions at bounded workload fractions",
            "production_path": "no CPU frame copy; no CGImage conversion",
        ]
    }

    static func readBoundedTail(at url: URL, maximumBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return "" }
        let maximum = UInt64(maximumBytes)
        try? handle.seek(toOffset: size > maximum ? size - maximum : 0)
        let data = (try? handle.read(upToCount: maximumBytes)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func snapshotDiagnosticReports() -> [String] {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        return snapshotFiles(
            at: root,
            matching: { url in
                let lower = url.lastPathComponent.lowercased()
                return lower.hasSuffix(".ips") || lower.hasSuffix(".crash")
            }
        )
    }

    static func snapshotRuntimeDiagnostics(at root: URL) -> [String] {
        snapshotFiles(at: root) { url in
            let lower = url.lastPathComponent.lowercased()
            return lower.hasSuffix(".ips") || lower.hasSuffix(".crash")
                || lower.hasSuffix(".dmp") || lower.hasSuffix(".dump")
                || lower.hasSuffix(".mdmp") || lower.hasSuffix(".minidump")
        }
    }

    /// Crashpad keeps small bookkeeping databases and metadata beside actual
    /// dumps. Record that directory state separately, but only treat concrete
    /// diagnostic/dump artifacts as a crash result.
    static func snapshotCrashpadMetadata(at root: URL) -> [String] {
        snapshotFiles(at: root) { url in
            let components = url.pathComponents.map { $0.lowercased() }
            guard components.contains(where: { $0 == "crashpad" || $0.contains("crashpad") }) else {
                return false
            }
            let lower = url.lastPathComponent.lowercased()
            return lower.hasSuffix(".db") || lower.hasSuffix(".sqlite")
                || lower.hasSuffix(".json") || lower.hasSuffix(".meta")
                || lower.hasSuffix(".lock")
        }
    }

    static func snapshotFiles(at root: URL, matching: (URL) -> Bool) -> [String] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path),
              let enumerator = manager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else { return [] }
        var result: [String] = []
        for case let url as URL in enumerator {
            guard matching(url),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let relative = url.path.hasPrefix(root.path + "/")
                ? String(url.path.dropFirst(root.path.count + 1))
                : url.lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            result.append("\(relative) [\(size) bytes]")
        }
        return result.sorted()
    }
}
