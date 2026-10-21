import XCTest
import Foundation
import CryptoKit
import Combine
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
        let environment = ProcessInfo.processInfo.environment
        guard environment["MEOMEOPLAYER_RUN_MANAGED_ANDROID_LONG_SMOKE"] == "1" else {
            throw XCTSkip("Set MEOMEOPLAYER_RUN_MANAGED_ANDROID_LONG_SMOKE=1 to run the bounded native lifecycle test.")
        }
        guard let packageText = environment["MEOMEOPLAYER_MANAGED_SYSTEM"], !packageText.isEmpty else {
            throw LifecycleError.message("Set MEOMEOPLAYER_MANAGED_SYSTEM to an absolute verified MeoMeo Android package.")
        }
        guard packageText.hasPrefix("/") else {
            throw LifecycleError.message("MEOMEOPLAYER_MANAGED_SYSTEM must be an absolute package path.")
        }
        let duration = try Self.longDuration(from: environment)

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
        if let reportText = environment["MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_REPORT"], !reportText.isEmpty {
            guard reportText.hasPrefix("/") else {
                throw LifecycleError.message("MEOMEOPLAYER_MANAGED_ANDROID_LONG_SMOKE_REPORT must be an absolute report path.")
            }
            reportURL = URL(fileURLWithPath: reportText).standardizedFileURL
        } else {
            reportURL = outputDirectory.appendingPathComponent("managed-android-long-lifecycle.json")
        }

        let diagnosticsBefore = Self.snapshotDiagnosticReports()
        let childDiagnosticsBefore = Self.snapshotRuntimeDiagnostics(at: runtimeBase)
        let crashpadMetadataBefore = Self.snapshotCrashpadMetadata(at: runtimeBase)
        let startedAt = ProcessInfo.processInfo.systemUptime

        var configuration = DeviceConfiguration()
        configuration.cpuCount = 4
        configuration.memoryMB = 4_096
        configuration.diskGB = 16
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
            "status": "starting",
            "stage": "initializing",
            "package_path": packageURL.path,
            "report_path": reportURL.path,
            "runtime_base": runtimeBase.path,
            "instance_id": instanceID.uuidString,
            "duration_requested_seconds": duration,
            "duration_bound_seconds": Self.maximumDuration,
            "workload": [
                "online_games": false,
                "contexts": ["home", "settings"],
                "context_interval_seconds": Self.contextInterval,
            ],
            "configuration": [
                "cpu_count": configuration.cpuCount,
                "memory_mb": configuration.memoryMB,
                "display_width": configuration.displayWidth,
                "display_height": configuration.displayHeight,
                "graphics": configuration.graphics,
                "root_enabled": configuration.rootEnabled,
                "quick_boot": configuration.quickBoot,
            ],
            "claims": [
                "managed_package_verified": false,
                "canonical_package_unchanged": false,
                "boot_fence_verified": false,
                "root_uid_zero": false,
                "display_mmap_verified": false,
                "frame_sequence_progressed": false,
                "angle_metal_hardware_verified": false,
                "no_software_renderer_observed": false,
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
            ]
            report["graphics_declaration"] = [
                "path": markerURL.path,
                "schema": marker.schema,
                "backend": marker.backend,
                "environment": graphicsEnvironment,
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["managed_package_verified": true]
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
            ]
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
                preferMMap: true,
                maxFPS: configuration.maxFPS
            )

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
            report["boot"] = [
                "boot_id": currentBootID,
                "fence": "instance + session epoch + boot id",
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["boot_fence_verified": true]
            )
            try Self.writeReport(report, to: reportURL)

            report["stage"] = "root_verifying"
            try Self.writeReport(report, to: reportURL)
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

            report["stage"] = "display_verifying"
            try Self.writeReport(report, to: reportURL)
            try await Self.waitForDisplay(
                bridge: bridge,
                runtime: runtime,
                session: started,
                expectedWidth: configuration.displayWidth,
                expectedHeight: configuration.displayHeight,
                timeout: 120
            )
            try await Self.assertFence(client: client, runtime: runtime, session: started, bootID: currentBootID)
            report["display"] = [
                "transport": "mmap",
                "uses_shared_memory": bridge.usesSharedMemory,
                "width": Int(bridge.frameSize.width),
                "height": Int(bridge.frameSize.height),
                "frame_sequence": Int(bridge.frameSequence),
                "last_frame_arrival_uptime": bridge.lastFrameArrivalUptime,
                "fps": bridge.fps,
            ]
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["display_mmap_verified": true]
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

            report["stage"] = "home_settings_workload"
            try Self.writeReport(report, to: reportURL)
            let workload = try await Self.runHomeSettingsWorkload(
                client: client,
                runtime: runtime,
                session: started,
                bootID: currentBootID,
                bridge: bridge,
                duration: duration,
                expectedWidth: configuration.displayWidth,
                expectedHeight: configuration.displayHeight,
                onProgress: { progress in
                    report["progress"] = progress
                    try? Self.writeReport(report, to: reportURL)
                }
            )
            report["workload"] = workload
            report["claims"] = Self.updatedClaims(
                report["claims"],
                values: ["frame_sequence_progressed": true]
            )
            report["stage"] = "completed_guest_workload"
            try Self.writeReport(report, to: reportURL)
        } catch {
            failure = error.localizedDescription
            report["status"] = "failed"
            report["stage"] = "failed"
            report["error"] = failure ?? "Managed Android long lifecycle failed."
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
            XCTFail("Managed Android long lifecycle failed: \(failure). Report: \(reportURL.path)")
        }
    }
}

private extension ManagedAndroidGuestLifecycleTests {
    static let maximumDuration: TimeInterval = 7_200
    static let minimumDuration: TimeInterval = 30
    static let contextInterval: TimeInterval = 10
    static let frameStallLimit: TimeInterval = 10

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
                "measurement": "DisplayFrameStore.$image presentation callbacks",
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

    @MainActor
    static func waitForDisplay(
        bridge: DisplayBridge,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        expectedWidth: Int,
        expectedHeight: Int,
        timeout: TimeInterval
    ) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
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
                return
            }
            guard runtime.activeSessions[session.deviceID]?.epoch == session.epoch,
                  runtime.isRunning(session: session) else {
                throw LifecycleError.message("The managed Android process exited while waiting for MMAP display.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw LifecycleError.message(
            "The native display did not produce a \(expectedWidth)x\(expectedHeight) MMAP frame within \(Int(timeout)) seconds (bridge \(bridge.status), diagnostic \(bridge.mmapFallbackDiagnostic ?? bridge.lastError ?? "none"))."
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

        func visit(_ name: String) async throws {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            switch name {
            case "home":
                try await client.keyEvent(3)
            case "settings":
                _ = try await client.shell(["am", "start", "-a", "android.settings.SETTINGS"], maxOutputBytes: 64 * 1024)
            default:
                throw LifecycleError.message("Unknown lifecycle context \(name).")
            }
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            contexts.append([
                "name": name,
                "elapsed_seconds": ProcessInfo.processInfo.systemUptime - startedAt,
                "frame_sequence": Int(bridge.frameSequence),
            ])
        }

        // Establish both contexts before the long interval so a short local
        // opt-in run still exercises the same guest surfaces as the 3600 s
        // candidate used for the native crash regression.
        try await visit("home")
        try await visit("settings")
        nextContext = startedAt + contextInterval

        while ProcessInfo.processInfo.systemUptime < deadline {
            try await assertFence(client: client, runtime: runtime, session: session, bootID: bootID)
            guard bridge.usesSharedMemory,
                  let image = bridge.image,
                  image.width == expectedWidth,
                  image.height == expectedHeight,
                  bridge.mmapFallbackDiagnostic == nil,
                  bridge.lastError == nil else {
                throw LifecycleError.message("MMAP display transport was lost during the Home/Settings workload.")
            }
            let now = ProcessInfo.processInfo.systemUptime
            pollSamples += 1
            maximumPollGap = max(maximumPollGap, now - lastPollUptime)
            lastPollUptime = now
            let sequence = bridge.frameSequence
            if sequence > lastObservedSequence {
                lastObservedSequence = sequence
            } else if now - max(bridge.lastFrameArrivalUptime, startedAt) > frameStallLimit {
                throw LifecycleError.message("The MMAP frame sequence stalled for more than \(Int(frameStallLimit)) seconds.")
            }
            if now >= nextContext, contexts.count < Int(duration / contextInterval) + 4 {
                try await visit(contexts.count.isMultiple(of: 2) ? "home" : "settings")
                nextContext += contextInterval
            }
            if now >= nextProgress {
                onProgress([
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
                ])
                repeat { nextProgress += 30 } while nextProgress <= now
            }
            try await Task.sleep(for: .milliseconds(250))
        }

        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard elapsed >= duration - 1 else {
            throw LifecycleError.message("The native workload ended early after \(String(format: "%.2f", elapsed)) seconds.")
        }
        guard recorder.publishedFrameCount > 0, bridge.frameSequence > frameSequenceStart else {
            throw LifecycleError.message("The display frame sequence did not progress during the workload.")
        }
        guard contexts.contains(where: { $0["name"] as? String == "home" }),
              contexts.contains(where: { $0["name"] as? String == "settings" }) else {
            throw LifecycleError.message("The Home/Settings context workload did not visit both surfaces.")
        }

        return [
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
            "transport": "native DisplayBridge MMAP",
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
