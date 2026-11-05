import XCTest
import CryptoKit
import Darwin
import Foundation
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Explicit, machine-local acceptance for cloning a real stopped Android guest.
/// This test is deliberately fenced to one named QA profile and writes only
/// below a fresh directory in that QA root. It never starts the user's normal
/// device catalog or changes the installed system package.
final class AndroidInstanceCloneRuntimeAcceptanceTests: XCTestCase {
    private static let qaRootPath = "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/instances-native-20261105"
    private static let sourceID = UUID(uuidString: "E00516BF-B857-480E-9863-F05B6CFE3E06")!
    private static let managedReleaseID = "alpha3-20261101-aosp-v27-retry3-native-gpu0046"
    private static let rootProbePackage = "dev.meomeoplayer.rootprobe"
    private static let rootProbeSHA256 = "50171090552c61fc11ae33760a4e39db44cfecf2799ea03224a5249a46698906"
    private static let bootDeadlineSeconds: TimeInterval = 600
    private static let bytesPerFilesystemBlock: UInt64 = 512

    private struct TreeUsage: Codable {
        let logicalBytes: UInt64
        let allocatedBytesReportedByFilesystem: UInt64
        let regularFileCount: Int

        var json: [String: Any] {
            [
                "logical_bytes": logicalBytes,
                "allocated_bytes_reported_by_filesystem": allocatedBytesReportedByFilesystem,
                "regular_file_count": regularFileCount,
                "allocation_note": "allocated_bytes_reported_by_filesystem is the sum of st_blocks * 512; it is not an APFS unique-extent or reclaimable-space measurement."
            ]
        }
    }

    private struct DiskFile: Codable, Equatable {
        let sha256: String
        let logicalBytes: UInt64
        let allocatedBytesReportedByFilesystem: UInt64
        let deviceNumber: String
        let inodeNumber: String

        var json: [String: Any] {
            [
                "sha256": sha256,
                "logical_bytes": logicalBytes,
                "allocated_bytes_reported_by_filesystem": allocatedBytesReportedByFilesystem,
                "device_number": deviceNumber,
                "inode_number": inodeNumber
            ]
        }
    }

    private struct Boot {
        let session: RuntimeSession
        let adb: ADBClient
        let bootID: String
        let rootUID: Int
    }

    @MainActor
    func testNamedAOSPQAInstanceClonesPersistentGuestDataAcrossIndependentBoots() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MEOMEO_RUN_INSTANCE_CLONE_RUNTIME_ACCEPTANCE"] == "1" else {
            throw XCTSkip("Set MEOMEO_RUN_INSTANCE_CLONE_RUNTIME_ACCEPTANCE=1 to run the fenced, three-boot local Android clone acceptance.")
        }
        guard environment["MEOMEO_INSTANCE_CLONE_QA_ROOT"] == Self.qaRootPath,
              environment["MEOMEO_INSTANCE_CLONE_SOURCE_ID"] == Self.sourceID.uuidString else {
            throw AcceptanceError.message("This opt-in test is hard-fenced to the named MeoMeo QA root and Android Device 1 UUID.")
        }

        let fileManager = FileManager.default
        let qaRoot = URL(fileURLWithPath: Self.qaRootPath, isDirectory: true).standardizedFileURL
        guard qaRoot.resolvingSymlinksInPath().path == qaRoot.path,
              try Self.isRealDirectory(qaRoot) else {
            throw AcceptanceError.message("The fenced QA root is missing, aliased, or not a real directory.")
        }
        let qaStoreURL = qaRoot.appendingPathComponent("store", isDirectory: true)
        let qaStore = DeviceStore(baseURL: qaStoreURL)
        let qaDevices = try qaStore.load()
        guard qaDevices.count == 1, let storedSource = qaDevices.first, storedSource.id == Self.sourceID else {
            throw AcceptanceError.message("The fenced QA catalog no longer contains only the expected source device.")
        }
        var qaSource = storedSource
        let originalCatalogQuickBoot = storedSource.configuration.quickBoot
        let quickBootSetting = (environment["MEOMEO_INSTANCE_CLONE_QUICK_BOOT"] ?? String(originalCatalogQuickBoot)).lowercased()
        guard quickBootSetting == "true" || quickBootSetting == "false" else {
            throw AcceptanceError.message("MEOMEO_INSTANCE_CLONE_QUICK_BOOT must be exactly true or false.")
        }
        qaSource.configuration.quickBoot = quickBootSetting == "true"
        let configuration = qaSource.configuration
        guard configuration.cpuCount == 2,
              configuration.memoryMB == 2_048,
              configuration.diskGB == 8,
              configuration.displayWidth == 1_280,
              configuration.displayHeight == 720,
              configuration.graphics == "host",
              configuration.rootEnabled else {
            throw AcceptanceError.message("The named QA profile must remain 2 CPU / 2 GiB / 8 GiB / 1280x720 / Host GPU / root-enabled.")
        }

        // The original QA runtime is read-only for this test. Running happens
        // in a private copy of its one catalog record under the unique run root.
        let originalRuntimeURL = qaStoreURL.appendingPathComponent("Runtime", isDirectory: true)
        if fileManager.fileExists(atPath: originalRuntimeURL.path) {
            guard try Self.isRealDirectory(originalRuntimeURL),
                  try fileManager.contentsOfDirectory(atPath: originalRuntimeURL.path).isEmpty else {
                throw AcceptanceError.message("The original QA Runtime folder is not empty; refusing to touch any existing runtime data.")
            }
        }

        let systemRoot = qaStoreURL.appendingPathComponent("Systems/MeoMeoAndroid.meomeosystem", isDirectory: true)
        guard systemRoot.resolvingSymlinksInPath().path == systemRoot.path else {
            throw AcceptanceError.message("The verified Android system package path is aliased.")
        }
        let probeAPK = URL(fileURLWithPath: "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/rootprobe-companion-20261025-v4/MeoMeoRootProbe-companion-canary.apk")
        guard probeAPK.resolvingSymlinksInPath().path == probeAPK.path,
              try Self.sha256(of: probeAPK) == Self.rootProbeSHA256 else {
            throw AcceptanceError.message("The repository-owned RootProbe canary APK is missing or its SHA-256 changed.")
        }

        guard let requestedRunID = environment["MEOMEO_INSTANCE_CLONE_RUN_ID"],
              let runUUID = UUID(uuidString: requestedRunID),
              runUUID.uuidString.lowercased() == requestedRunID.lowercased() else {
            throw AcceptanceError.message("Set MEOMEO_INSTANCE_CLONE_RUN_ID to a UUID so the isolated acceptance path can be audited before any guest boots.")
        }
        let runID = runUUID.uuidString.lowercased()
        let acceptanceParent = qaRoot.appendingPathComponent("runtime-clone-acceptance", isDirectory: true)
        try fileManager.createDirectory(at: acceptanceParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try Self.isRealDirectory(acceptanceParent) else {
            throw AcceptanceError.message("The acceptance artifact directory must be a real directory.")
        }
        let runRoot = acceptanceParent.appendingPathComponent("run-\(runID)", isDirectory: true)
        guard !fileManager.fileExists(atPath: runRoot.path) else {
            throw AcceptanceError.message("The unique acceptance run path already exists.")
        }
        try fileManager.createDirectory(at: runRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let evidenceURL = runRoot.appendingPathComponent("evidence", isDirectory: true)
        let storeURL = runRoot.appendingPathComponent("store", isDirectory: true)
        let runtimeBaseURL = storeURL.appendingPathComponent("Runtime", isDirectory: true)
        let receiptURL = runRoot.appendingPathComponent("receipt.json", isDirectory: false)
        try fileManager.createDirectory(at: evidenceURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        // /data/local/tmp is intentionally ephemeral on Android and can be
        // cleared at boot. Keep this per-run marker directly under /data/local
        // so the acceptance checks persistent userdata across reboot/clone.
        let guestMarkerPath = "/data/local/meomeoplayer-clone-acceptance-\(nonce).txt"
        let initialUptime = ProcessInfo.processInfo.systemUptime
        var report: [String: Any] = [
            "schema": "meomeoplayer.android-instance-clone-runtime-acceptance.v1",
            "status": "running",
            "stage": "initialized",
            "started_at": Self.timestamp(),
            "started_uptime": initialUptime,
            "run_id": runID,
            "qa_root": qaRoot.path,
            "source_id": qaSource.id.uuidString,
            "source_name": qaSource.name,
            "source_avd_name": qaSource.avdName,
            "configuration": [
                "cpu_count": configuration.cpuCount,
                "memory_mb": configuration.memoryMB,
                "disk_gb": configuration.diskGB,
                "display_width": configuration.displayWidth,
                "display_height": configuration.displayHeight,
                "graphics_requested": configuration.graphics,
                "root_enabled": configuration.rootEnabled,
                "quick_boot_enabled": configuration.quickBoot,
                "source_catalog_quick_boot_enabled": originalCatalogQuickBoot
            ],
            "managed_system": [
                "path": systemRoot.path,
                "release_id_expected": Self.managedReleaseID,
                "distribution_mode_expected": "AOSP_ONLY",
                "shared_package_usage": NSNull()
            ],
            "root_probe_apk": [
                "path": probeAPK.path,
                "package": Self.rootProbePackage,
                "sha256": Self.rootProbeSHA256
            ],
            "paths": [
                "run_root": runRoot.path,
                "isolated_store": storeURL.path,
                "isolated_runtime": runtimeBaseURL.path,
                "receipt": receiptURL.path,
                "evidence": evidenceURL.path,
                "original_qa_runtime_touched": false
            ],
            "guest_marker_path": guestMarkerPath,
            "boot_deadline_seconds": Self.bootDeadlineSeconds,
            "disk_usage_measurements": [:],
            "persistent_disk_hashes": [:],
            "boot_observations": [:],
            "runtime_guest_durability_stops": [:],
            "renderer_log_evidence": [:],
            "claims": [
                "catalog_source_is_named_qa_device": true,
                "managed_aosp_image_verified": false,
                "source_booted_and_root_verified": false,
                "source_gracefully_stopped": false,
                "clone_catalog_published": false,
                "fresh_host_uuid_and_avd_metadata": false,
                "managed_binding_receipt_copied": false,
                "persistent_disks_copied_with_independent_file_identity": false,
                "source_data_survives_cold_restart_before_clone": false,
                "source_disks_unchanged_by_clone_boot_and_writes": false,
                "clone_guest_marker_and_settings_readback": false,
                "clone_apk_installation_copied": false,
                "clone_guest_writes_independent": false,
                "source_marker_settings_and_apk_preserved": false,
                "visible_gpu_presentation_verified": false
            ],
            "disk_usage_scope": [
                "System package is measured separately and excluded from per-instance totals.",
                "Per-instance measurements include the AVD, user-home, runtime metadata and logs below the instance directory.",
                "st_blocks allocation is filesystem-reported and may not represent APFS unique or reclaimable extents."
            ],
            "gpu_scope": "The runtime is launched with graphics=host. This headless test records emulator log evidence but does not verify a presented GPU frame or visible UI."
        ]
        try Self.writeReceipt(report, to: receiptURL)

        let isolatedStore = DeviceStore(baseURL: storeURL)
        try isolatedStore.save([qaSource])
        guard try isolatedStore.load() == [qaSource] else {
            throw AcceptanceError.message("The isolated store did not round-trip the exact named QA source record.")
        }

        let runtime = AndroidRuntime(baseDirectory: runtimeBaseURL)
        var verifiedSystem: VerifiedManagedAndroidSystem?
        var activeInstance: DeviceInstance?
        var activeSession: RuntimeSession?
        var copiedLogs: [String: String] = [:]
        var durabilityStops: [String: Any] = [:]

        do {
            report["stage"] = "verifying_managed_aosp_package"
            try Self.writeReceipt(report, to: receiptURL)
            let system = try ManagedAndroidSystem.load(from: systemRoot)
            verifiedSystem = system
            guard system.distributionMode == .aospOnly,
                  system.releaseID == Self.managedReleaseID,
                  system.image.package == configuration.imagePackage,
                  system.image.abi == ManagedAndroidSystem.abi else {
                throw AcceptanceError.message("The managed package did not verify as the expected AOSP-only Android 16 ARM64 release.")
            }
            report["managed_system"] = [
                "path": system.root.path,
                "release_id": system.releaseID,
                "manifest_sha256": system.manifestSHA256,
                "engine_sha256": system.engineSHA256,
                "image_package": system.image.package,
                "abi": system.image.abi,
                "api_level": system.image.apiLevel,
                "distribution_mode": system.distributionMode.rawValue,
                "shared_package_usage": try Self.measureTree(system.root).json
            ]
            report["managed_package_install_path"] = system.root.path
            report["claims"] = Self.updatedClaims(report["claims"], ["managed_aosp_image_verified": true])
            try Self.writeReceipt(report, to: receiptURL)

            // Prepare materializes only this test-owned AVD. Record its
            // pre-first-boot footprint separately from the immutable package.
            try await runtime.prepare(
                instance: qaSource,
                sdk: system.sdk,
                image: system.image,
                engineIdentity: AndroidRuntimeEngineIdentity(enginePath: system.engineURL, engineSHA256: system.engineSHA256),
                distribution: system.runtimeDistributionIdentity
            )
            let preparedUsage = try Self.measureInstance(
                instance: qaSource,
                runtime: runtime,
                imageDirectory: system.image.directory
            )
            report["disk_usage_measurements"] = [
                "source_before_first_boot_after_prepare": preparedUsage
            ]
            try Self.writeReceipt(report, to: receiptURL)

            let sourceBoot = try await Self.boot(
                instance: qaSource,
                runtime: runtime,
                system: system,
                timeout: Self.bootDeadlineSeconds,
                onSession: { session in
                    activeInstance = qaSource
                    activeSession = session
                }
            )
            report["boot_observations"] = ["source_first_boot": Self.bootJSON(sourceBoot)]
            let initialSourceMarker = "source-\(nonce)"
            _ = try await Self.writeGuestMarker(initialSourceMarker, to: guestMarkerPath, using: sourceBoot.adb)
            try await Self.setBrightness(73, using: sourceBoot.adb)
            let installOutput = try await sourceBoot.adb.install(probeAPK)
            guard let sourceProbePath = try await sourceBoot.adb.packagePath(Self.rootProbePackage),
                  sourceProbePath.hasPrefix("package:/") else {
                throw AcceptanceError.message("The source guest did not retain the installed repository RootProbe package.")
            }
            let sourceDisksBeforeShutdown = try Self.persistentDiskManifest(for: qaSource, runtime: runtime)
            guard sourceDisksBeforeShutdown.keys.contains(where: { $0.localizedCaseInsensitiveContains("userdata") }) else {
                throw AcceptanceError.message("The first boot did not produce a persistent userdata disk image to clone.")
            }
            durabilityStops["source_first_stop"] = try await Self.stop(
                sourceBoot,
                instance: qaSource,
                runtime: runtime,
                system: system,
                onStopped: {
                    activeInstance = nil
                    activeSession = nil
                }
            )
            report["runtime_guest_durability_stops"] = durabilityStops
            let sourceLog = try Self.archiveRuntimeLog(instance: qaSource, runtime: runtime, name: "source-first-boot-emulator.log", evidence: evidenceURL)
            copiedLogs["source_first_boot"] = sourceLog.path
            let sourceAfterStopUsage = try Self.measureInstance(
                instance: qaSource,
                runtime: runtime,
                imageDirectory: system.image.directory
            )
            let sourceDisksAfterFirstStop = try Self.persistentDiskManifest(for: qaSource, runtime: runtime)
            guard sourceDisksAfterFirstStop.keys.contains(where: { $0.localizedCaseInsensitiveContains("userdata") }) else {
                throw AcceptanceError.message("The gracefully stopped source no longer has its persistent userdata disk image.")
            }
            report["disk_usage_measurements"] = [
                "source_before_first_boot_after_prepare": preparedUsage,
                "source_after_first_boot_and_graceful_stop": sourceAfterStopUsage
            ]
            report["source_first_boot_install"] = [
                "adb_install_output": installOutput.trimmingCharacters(in: .whitespacesAndNewlines),
                "root_probe_package_path": sourceProbePath,
                "guest_marker": initialSourceMarker,
                "brightness": 73
            ]
            report["persistent_disk_hashes"] = [
                "source_before_graceful_shutdown": sourceDisksBeforeShutdown.mapValues(\.json),
                "source_after_first_graceful_stop": sourceDisksAfterFirstStop.mapValues(\.json)
            ]
            report["claims"] = Self.updatedClaims(report["claims"], [
                "source_booted_and_root_verified": true,
                "source_gracefully_stopped": true
            ])
            try Self.writeReceipt(report, to: receiptURL)

            // Establish whether the source itself preserves its guest state
            // across a cold restart before testing the clone. This keeps a
            // source persistence failure distinct from a clone-copy failure.
            report["stage"] = "verifying_source_data_after_cold_restart_before_clone"
            try Self.writeReceipt(report, to: receiptURL)
            let sourceColdRestart = try await Self.boot(
                instance: qaSource,
                runtime: runtime,
                system: system,
                timeout: Self.bootDeadlineSeconds,
                onSession: { session in
                    activeInstance = qaSource
                    activeSession = session
                }
            )
            let sourceRestartMarker = try? await Self.readGuestMarker(at: guestMarkerPath, using: sourceColdRestart.adb)
            let sourceRestartBrightness = try? await Self.readBrightness(using: sourceColdRestart.adb)
            let sourceRestartProbePath = try? await sourceColdRestart.adb.packagePath(Self.rootProbePackage)
            let sourceCryptoMountState = try? await sourceColdRestart.adb.shell(
                ["sh", "-c", "getprop ro.crypto.state; getprop ro.crypto.type; getprop vold.decrypt; getprop ro.crypto.metadata.enabled; mount | grep ' /data '"],
                maxOutputBytes: 8 * 1024
            )
            let sourceStorageLog = try? await sourceColdRestart.adb.shell(
                ["sh", "-c", "logcat -b all -d -v brief | grep -iE 'vold|fscrypt|keystore|keymaster|gatekeeper|authsecret|user.?key|super.?key|credential.?encrypted|system_ce|userdata|user.?data|serial number|decrypt|mount.*data|data.*mount' | tail -n 180"],
                maxOutputBytes: 48 * 1024
            )
            let sourceCEStorage = try? await sourceColdRestart.adb.shell(
                ["sh", "-c", "ls -ld /data/system_ce/0 /data/system_de/0 /data/misc/vold/user_keys/ce/0/current 2>&1; stat -c '%i %s %n' /data/system_ce/0 /data/system_de/0 /data/misc/vold/user_keys/ce/0/current 2>&1"],
                maxOutputBytes: 8 * 1024
            )
            report["source_cold_restart_diagnostics"] = [
                "boot_id": sourceColdRestart.bootID,
                "guest_marker": sourceRestartMarker.map { $0 as Any } ?? NSNull(),
                "settings_screen_brightness": sourceRestartBrightness.map { $0 as Any } ?? NSNull(),
                "root_probe_package_path": sourceRestartProbePath.map { $0 as Any } ?? NSNull(),
                "crypto_and_data_mount_state": sourceCryptoMountState.map { $0 as Any } ?? NSNull(),
                "ce_storage_metadata": sourceCEStorage.map { $0 as Any } ?? NSNull(),
                "storage_boot_log": sourceStorageLog.map { $0 as Any } ?? NSNull()
            ]
            report["boot_observations"] = [
                "source_first_boot": Self.bootJSON(sourceBoot),
                "source_cold_restart_before_clone": Self.bootJSON(sourceColdRestart)
            ]
            try Self.writeReceipt(report, to: receiptURL)
            guard sourceColdRestart.bootID != sourceBoot.bootID,
                  sourceRestartMarker == initialSourceMarker,
                  sourceRestartBrightness == "73",
                  sourceRestartProbePath != nil else {
                throw AcceptanceError.message("The source guest itself lost its marker, Settings provider value, or installed RootProbe after a cold restart; inspect source_cold_restart_diagnostics.")
            }
            durabilityStops["source_cold_restart_stop"] = try await Self.stop(
                sourceColdRestart,
                instance: qaSource,
                runtime: runtime,
                system: system,
                onStopped: {
                    activeInstance = nil
                    activeSession = nil
                }
            )
            report["runtime_guest_durability_stops"] = durabilityStops
            let sourceColdRestartLog = try Self.archiveRuntimeLog(instance: qaSource, runtime: runtime, name: "source-cold-restart-before-clone-emulator.log", evidence: evidenceURL)
            copiedLogs["source_cold_restart_before_clone"] = sourceColdRestartLog.path
            let sourceColdRestartUsage = try Self.measureInstance(
                instance: qaSource,
                runtime: runtime,
                imageDirectory: system.image.directory
            )
            let sourceDisksStoppedBeforeClone = try Self.persistentDiskManifest(for: qaSource, runtime: runtime)
            guard sourceDisksStoppedBeforeClone.keys.contains(where: { $0.localizedCaseInsensitiveContains("userdata") }) else {
                throw AcceptanceError.message("The source cold restart lost its persistent userdata disk before cloning.")
            }
            report["disk_usage_measurements"] = [
                "source_before_first_boot_after_prepare": preparedUsage,
                "source_after_first_boot_and_graceful_stop": sourceAfterStopUsage,
                "source_after_cold_restart_and_graceful_stop_before_clone": sourceColdRestartUsage
            ]
            report["persistent_disk_hashes"] = [
                "source_before_graceful_shutdown": sourceDisksBeforeShutdown.mapValues(\.json),
                "source_after_first_graceful_stop": sourceDisksAfterFirstStop.mapValues(\.json),
                "source_stopped_before_clone": sourceDisksStoppedBeforeClone.mapValues(\.json)
            ]
            report["claims"] = Self.updatedClaims(report["claims"], [
                "source_data_survives_cold_restart_before_clone": true
            ])
            try Self.writeReceipt(report, to: receiptURL)

            report["stage"] = "cloning_stopped_source"
            try Self.writeReceipt(report, to: receiptURL)
            let sourceAVDURL = runtime.dataDirectory(for: qaSource)
                .appendingPathComponent("avd-home/\(qaSource.avdName).avd", isDirectory: true)
            let sourceVersionCacheURL = sourceAVDURL.appendingPathComponent("version_num.cache", isDirectory: false)
            var sourceVersionCacheInfo = stat()
            guard lstat(sourceVersionCacheURL.path, &sourceVersionCacheInfo) == 0,
                  (sourceVersionCacheInfo.st_mode & S_IFMT) == S_IFREG else {
                throw AcceptanceError.message("The stopped source AVD has no regular system-image version cache; refusing to test a clone without this engine state.")
            }
            let sourceVersionCache = try Data(contentsOf: sourceVersionCacheURL)
            let clone = try AndroidInstanceCloner.clone(
                sourceID: qaSource.id,
                name: "Android Device 1 Clone \(nonce.prefix(6))",
                storeBaseURL: storeURL,
                runtimeBaseDirectory: runtimeBaseURL
            )
            guard clone.id != qaSource.id,
                  clone.avdName != qaSource.avdName,
                  clone.configuration == qaSource.configuration,
                  clone.identity == qaSource.identity,
                  try isolatedStore.load().count == 2 else {
                throw AcceptanceError.message("The clone catalog entry does not preserve guest configuration/data identity while creating a fresh host identity.")
            }
            let cloneAVDURL = runtime.dataDirectory(for: clone)
                .appendingPathComponent("avd-home/\(clone.avdName).avd", isDirectory: true)
            let cloneVersionCacheURL = cloneAVDURL.appendingPathComponent("version_num.cache", isDirectory: false)
            guard try Data(contentsOf: cloneVersionCacheURL) == sourceVersionCache else {
                throw AcceptanceError.message("The clone did not retain the source system-image version cache required to prevent emulator QCOW overlays from being recreated.")
            }
            let cloneConfig = try String(contentsOf: cloneAVDURL.appendingPathComponent("config.ini"), encoding: .utf8)
            let cloneINI = try String(contentsOf: cloneAVDURL.deletingLastPathComponent().appendingPathComponent("\(clone.avdName).ini"), encoding: .utf8)
            guard cloneConfig.contains("AvdId=\(clone.avdName)"),
                  cloneINI.contains("path=\(cloneAVDURL.path)") else {
                throw AcceptanceError.message("The clone AVD metadata did not point to its new UUID-bound AVD directory.")
            }

            let sourceBindingReceiptURL = runtime.dataDirectory(for: qaSource)
                .appendingPathComponent("runtime/applied-config.json", isDirectory: false)
            let cloneBindingReceiptURL = runtime.dataDirectory(for: clone)
                .appendingPathComponent("runtime/applied-config.json", isDirectory: false)
            let sourceBindingReceipt = try Data(contentsOf: sourceBindingReceiptURL)
            let cloneBindingReceipt = try Data(contentsOf: cloneBindingReceiptURL)
            guard !sourceBindingReceipt.isEmpty,
                  sourceBindingReceipt == cloneBindingReceipt else {
                throw AcceptanceError.message("The clone did not preserve the exact validated managed-image binding receipt required to reopen its copied userdata.")
            }

            let sourceDiskAfterCopy = try Self.persistentDiskManifest(for: qaSource, runtime: runtime)
            let cloneDiskBeforeBoot = try Self.persistentDiskManifest(for: clone, runtime: runtime)
            guard sourceDiskAfterCopy.mapValues(\.sha256) == sourceDisksStoppedBeforeClone.mapValues(\.sha256),
                  cloneDiskBeforeBoot.mapValues(\.sha256) == sourceDisksStoppedBeforeClone.mapValues(\.sha256),
                  sourceDiskAfterCopy.keys == cloneDiskBeforeBoot.keys else {
                throw AcceptanceError.message("The clone's retained persistent disk set does not byte-match the stopped source, or the source changed during copy.")
            }
            guard zip(sourceDiskAfterCopy.sorted(by: { $0.key < $1.key }), cloneDiskBeforeBoot.sorted(by: { $0.key < $1.key })).allSatisfy({ source, copy in
                source.key == copy.key && (source.value.deviceNumber != copy.value.deviceNumber || source.value.inodeNumber != copy.value.inodeNumber)
            }) else {
                throw AcceptanceError.message("One or more source and clone disk files share the same filesystem device/inode identity.")
            }
            let cloneBeforeBootUsage = try Self.measureInstance(
                instance: clone,
                runtime: runtime,
                imageDirectory: system.image.directory
            )
            report["clone_identity"] = [
                "source_id": qaSource.id.uuidString,
                "clone_id": clone.id.uuidString,
                "source_avd_name": qaSource.avdName,
                "clone_avd_name": clone.avdName,
                "guest_identity_preserved": clone.identity == qaSource.identity,
                "guest_configuration_preserved": clone.configuration == qaSource.configuration,
                "avd_config_path": cloneAVDURL.appendingPathComponent("config.ini").path,
                "avd_index_path": cloneAVDURL.deletingLastPathComponent().appendingPathComponent("\(clone.avdName).ini").path
            ]
            report["version_cache_preservation"] = [
                "source_sha256": try Self.sha256(of: sourceVersionCacheURL),
                "clone_sha256": try Self.sha256(of: cloneVersionCacheURL),
                "source_and_clone_bytes_equal": true,
                "source_version_cache_bytes": sourceVersionCache.count
            ]
            report["disk_usage_measurements"] = [
                "source_before_first_boot_after_prepare": preparedUsage,
                "source_after_first_boot_and_graceful_stop": sourceAfterStopUsage,
                "clone_after_copy_before_first_boot": cloneBeforeBootUsage
            ]
            report["persistent_disk_hashes"] = [
                "source_before_graceful_shutdown": sourceDisksBeforeShutdown.mapValues(\.json),
                "source_stopped_before_clone": sourceDisksStoppedBeforeClone.mapValues(\.json),
                "source_after_clone_copy": sourceDiskAfterCopy.mapValues(\.json),
                "clone_before_first_boot": cloneDiskBeforeBoot.mapValues(\.json)
            ]
            report["claims"] = Self.updatedClaims(report["claims"], [
                "clone_catalog_published": true,
                "fresh_host_uuid_and_avd_metadata": true,
                "managed_binding_receipt_copied": true,
                "persistent_disks_copied_with_independent_file_identity": true
            ])
            try Self.writeReceipt(report, to: receiptURL)

            report["stage"] = "booting_clone_and_verifying_copied_guest_data"
            try Self.writeReceipt(report, to: receiptURL)
            let cloneBoot = try await Self.boot(
                instance: clone,
                runtime: runtime,
                system: system,
                timeout: Self.bootDeadlineSeconds,
                onSession: { session in
                    activeInstance = clone
                    activeSession = session
                }
            )
            guard cloneBoot.bootID != sourceBoot.bootID else {
                throw AcceptanceError.message("The cloned guest reused the source Linux boot ID instead of starting a new boot.")
            }
            let copiedMarker = try? await Self.readGuestMarker(at: guestMarkerPath, using: cloneBoot.adb)
            let copiedBrightness = try? await Self.readBrightness(using: cloneBoot.adb)
            let clonedProbePath = try? await cloneBoot.adb.packagePath(Self.rootProbePackage)
            let localDirectoryListing = try? await cloneBoot.adb.shell(["ls", "-la", "/data/local"], maxOutputBytes: 8 * 1024)
            let localTemporaryDirectoryListing = try? await cloneBoot.adb.shell(["ls", "-la", "/data/local/tmp"], maxOutputBytes: 8 * 1024)
            let cloneCryptoMountState = try? await cloneBoot.adb.shell(
                ["sh", "-c", "getprop ro.crypto.state; getprop ro.crypto.type; getprop vold.decrypt; getprop ro.crypto.metadata.enabled; mount | grep ' /data '"],
                maxOutputBytes: 8 * 1024
            )
            let cloneStorageLog = try? await cloneBoot.adb.shell(
                ["sh", "-c", "logcat -b all -d -v brief | grep -iE 'vold|fscrypt|keystore|keymaster|gatekeeper|authsecret|user.?key|super.?key|credential.?encrypted|system_ce|userdata|user.?data|serial number|decrypt|mount.*data|data.*mount' | tail -n 180"],
                maxOutputBytes: 48 * 1024
            )
            let cloneCEStorage = try? await cloneBoot.adb.shell(
                ["sh", "-c", "ls -ld /data/system_ce/0 /data/system_de/0 /data/misc/vold/user_keys/ce/0/current 2>&1; stat -c '%i %s %n' /data/system_ce/0 /data/system_de/0 /data/misc/vold/user_keys/ce/0/current 2>&1"],
                maxOutputBytes: 8 * 1024
            )
            report["clone_guest_diagnostics"] = [
                "marker_path": guestMarkerPath,
                "marker_readback": copiedMarker.map { $0 as Any } ?? NSNull(),
                "settings_screen_brightness": copiedBrightness.map { $0 as Any } ?? NSNull(),
                "root_probe_package_path": clonedProbePath.map { $0 as Any } ?? NSNull(),
                "data_local_listing": localDirectoryListing.map { $0 as Any } ?? NSNull(),
                "data_local_tmp_listing": localTemporaryDirectoryListing.map { $0 as Any } ?? NSNull(),
                "crypto_and_data_mount_state": cloneCryptoMountState.map { $0 as Any } ?? NSNull(),
                "ce_storage_metadata": cloneCEStorage.map { $0 as Any } ?? NSNull(),
                "storage_boot_log": cloneStorageLog.map { $0 as Any } ?? NSNull()
            ]
            try Self.writeReceipt(report, to: receiptURL)
            guard let copiedMarker,
                  copiedMarker == initialSourceMarker,
                  let copiedBrightness,
                  copiedBrightness == "73",
                  let clonedProbePath else {
                throw AcceptanceError.message("The cloned guest did not retain the source marker, Settings provider value, and installed RootProbe app; inspect clone_guest_diagnostics in the retained receipt.")
            }
            _ = try await Self.writeGuestMarker("clone-\(nonce)", to: guestMarkerPath, using: cloneBoot.adb)
            try await Self.setBrightness(21, using: cloneBoot.adb)
            _ = try await cloneBoot.adb.uninstall(Self.rootProbePackage)
            guard try await cloneBoot.adb.packagePath(Self.rootProbePackage) == nil,
                  try await Self.readGuestMarker(at: guestMarkerPath, using: cloneBoot.adb) == "clone-\(nonce)",
                  try await Self.readBrightness(using: cloneBoot.adb) == "21" else {
                throw AcceptanceError.message("The cloned guest did not accept its independent marker, settings, and app removal changes.")
            }
            durabilityStops["clone_stop"] = try await Self.stop(
                cloneBoot,
                instance: clone,
                runtime: runtime,
                system: system,
                onStopped: {
                    activeInstance = nil
                    activeSession = nil
                }
            )
            report["runtime_guest_durability_stops"] = durabilityStops
            let cloneLog = try Self.archiveRuntimeLog(instance: clone, runtime: runtime, name: "clone-first-boot-and-write-emulator.log", evidence: evidenceURL)
            copiedLogs["clone_first_boot_and_write"] = cloneLog.path

            let sourceDisksAfterCloneWrite = try Self.persistentDiskManifest(for: qaSource, runtime: runtime)
            guard sourceDisksAfterCloneWrite.mapValues(\.sha256) == sourceDisksStoppedBeforeClone.mapValues(\.sha256) else {
                throw AcceptanceError.message("Guest writes to the clone changed at least one source persistent disk image.")
            }
            report["boot_observations"] = [
                "source_first_boot": Self.bootJSON(sourceBoot),
                "clone_first_boot": Self.bootJSON(cloneBoot)
            ]
            report["clone_data_checks"] = [
                "source_marker_before_clone_write": copiedMarker,
                "source_settings_brightness_before_clone_write": copiedBrightness,
                "root_probe_path_copied_to_clone": clonedProbePath,
                "clone_marker_after_write": "clone-\(nonce)",
                "clone_settings_brightness_after_write": "21",
                "clone_root_probe_removed": true
            ]
            report["persistent_disk_hashes"] = [
                "source_before_graceful_shutdown": sourceDisksBeforeShutdown.mapValues(\.json),
                "source_stopped_before_clone": sourceDisksStoppedBeforeClone.mapValues(\.json),
                "source_after_clone_copy": sourceDiskAfterCopy.mapValues(\.json),
                "clone_before_first_boot": cloneDiskBeforeBoot.mapValues(\.json),
                "source_after_clone_boot_and_writes": sourceDisksAfterCloneWrite.mapValues(\.json)
            ]
            let cloneAfterStopUsage = try Self.measureInstance(
                instance: clone,
                runtime: runtime,
                imageDirectory: system.image.directory
            )
            report["disk_usage_measurements"] = [
                "source_before_first_boot_after_prepare": preparedUsage,
                "source_after_first_boot_and_graceful_stop": sourceAfterStopUsage,
                "clone_after_copy_before_first_boot": cloneBeforeBootUsage,
                "clone_after_first_boot_clone_writes_and_graceful_stop": cloneAfterStopUsage
            ]
            report["claims"] = Self.updatedClaims(report["claims"], [
                "clone_guest_marker_and_settings_readback": true,
                "clone_apk_installation_copied": true,
                "clone_guest_writes_independent": true,
                "source_disks_unchanged_by_clone_boot_and_writes": true
            ])
            try Self.writeReceipt(report, to: receiptURL)

            report["stage"] = "rebooting_source_to_verify_original_data_remains"
            try Self.writeReceipt(report, to: receiptURL)
            let sourceReboot = try await Self.boot(
                instance: qaSource,
                runtime: runtime,
                system: system,
                timeout: Self.bootDeadlineSeconds,
                onSession: { session in
                    activeInstance = qaSource
                    activeSession = session
                }
            )
            guard sourceReboot.bootID != cloneBoot.bootID,
                  try await Self.readGuestMarker(at: guestMarkerPath, using: sourceReboot.adb) == initialSourceMarker,
                  try await Self.readBrightness(using: sourceReboot.adb) == "73",
                  try await sourceReboot.adb.packagePath(Self.rootProbePackage) != nil else {
                throw AcceptanceError.message("The source reboot did not preserve its original marker, Settings provider value, and installed RootProbe app.")
            }
            durabilityStops["source_verification_stop"] = try await Self.stop(
                sourceReboot,
                instance: qaSource,
                runtime: runtime,
                system: system,
                onStopped: {
                    activeInstance = nil
                    activeSession = nil
                }
            )
            report["runtime_guest_durability_stops"] = durabilityStops
            let sourceRebootLog = try Self.archiveRuntimeLog(instance: qaSource, runtime: runtime, name: "source-verification-reboot-emulator.log", evidence: evidenceURL)
            copiedLogs["source_verification_reboot"] = sourceRebootLog.path
            let sourceFinalUsage = try Self.measureInstance(
                instance: qaSource,
                runtime: runtime,
                imageDirectory: system.image.directory
            )
            report["boot_observations"] = [
                "source_first_boot": Self.bootJSON(sourceBoot),
                "clone_first_boot": Self.bootJSON(cloneBoot),
                "source_verification_reboot": Self.bootJSON(sourceReboot)
            ]
            report["disk_usage_measurements"] = [
                "source_before_first_boot_after_prepare": preparedUsage,
                "source_after_first_boot_and_graceful_stop": sourceAfterStopUsage,
                "clone_after_copy_before_first_boot": cloneBeforeBootUsage,
                "clone_after_first_boot_clone_writes_and_graceful_stop": cloneAfterStopUsage,
                "source_after_verification_reboot_and_graceful_stop": sourceFinalUsage
            ]
            report["renderer_log_evidence"] = copiedLogs.mapValues { ["path": $0, "presentation_verified": false] }
            report["source_reboot_checks"] = [
                "source_marker": initialSourceMarker,
                "source_settings_brightness": "73",
                "source_root_probe_still_installed": true,
                "clone_and_source_boot_ids_differ": sourceReboot.bootID != cloneBoot.bootID
            ]
            report["claims"] = Self.updatedClaims(report["claims"], [
                "source_marker_settings_and_apk_preserved": true
            ])

            // Preserve only compact receipts and emulator logs on success.
            // The multi-gigabyte userdata trees belong to this unique test run
            // and are removed after their measurements and hash evidence land.
            try fileManager.removeItem(at: runtimeBaseURL)
            report["cleanup"] = [
                "isolated_runtime_userdata_removed": true,
                "isolated_catalog_retained": true,
                "logs_and_receipt_retained": true
            ]
            report["status"] = "passed"
            report["stage"] = "complete"
            report["completed_at"] = Self.timestamp()
            report["elapsed_seconds"] = ProcessInfo.processInfo.systemUptime - initialUptime
            try Self.writeReceipt(report, to: receiptURL)
        } catch {
            if let session = activeSession,
               let instance = activeInstance,
               let system = verifiedSystem {
                do {
                    try await runtime.stop(session: session, sdk: system.sdk)
                    report["failure_cleanup_stop"] = "stopped"
                    activeSession = nil
                    activeInstance = nil
                    if let log = try? Self.archiveRuntimeLog(
                        instance: instance,
                        runtime: runtime,
                        name: "failure-active-instance-emulator.log",
                        evidence: evidenceURL
                    ) {
                        report["failure_runtime_log"] = log.path
                    }
                } catch {
                    report["failure_cleanup_stop"] = "failed: \(error.localizedDescription)"
                }
            }
            report["status"] = "failed"
            report["stage"] = "failed"
            report["failure"] = error.localizedDescription
            report["completed_at"] = Self.timestamp()
            report["preservation"] = "The unique failed QA runtime, catalog, logs and receipt are retained for diagnosis. The original QA runtime and managed system package remain untouched."
            try? Self.writeReceipt(report, to: receiptURL)
            throw error
        }
    }

    @MainActor
    private static func boot(
        instance: DeviceInstance,
        runtime: AndroidRuntime,
        system: VerifiedManagedAndroidSystem,
        timeout: TimeInterval,
        onSession: (RuntimeSession) -> Void
    ) async throws -> Boot {
        let engine = AndroidRuntimeEngineIdentity(enginePath: system.engineURL, engineSHA256: system.engineSHA256)
        let session = try await runtime.start(
            instance: instance,
            sdk: system.sdk,
            image: system.image,
            engineIdentity: engine,
            distribution: system.runtimeDistributionIdentity
        )
        guard let pendingReceipt = runtime.guestDurabilityReceipts[instance.id],
              pendingReceipt.status == .pending,
              pendingReceipt.sessionEpoch == session.epoch,
              pendingReceipt.avdName == instance.avdName,
              pendingReceipt.runtimeDirectory?.standardizedFileURL.path == runtime.dataDirectory(for: instance)
                .appendingPathComponent("runtime", isDirectory: true).standardizedFileURL.path,
              pendingReceipt.configurationFingerprint == (try AndroidGuestDurabilityReceipt.configurationFingerprint(of: instance.configuration)) else {
            throw AcceptanceError.message("The new runtime boot did not first replace any older verified receipt with a current session/configuration-bound pending receipt.")
        }
        onSession(session)
        let client = ADBClient(adb: system.adbURL, serial: session.adbSerial, serverPort: session.adbServerPort)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if (try? await client.isBooted()) == true { break }
            guard runtime.activeSessions[session.deviceID]?.epoch == session.epoch,
                  runtime.isRunning(session: session) else {
                throw AcceptanceError.message("The Android runtime exited before sys.boot_completed.")
            }
            try await Task.sleep(for: .seconds(1))
        }
        guard try await client.isBooted() else {
            throw AcceptanceError.message("Android did not report sys.boot_completed within \(Int(timeout)) seconds.")
        }
        let bootID = try await client.bootID()
        let root = try await client.root()
        guard root.uid == 0, root.isRoot else {
            throw AcceptanceError.message("Android ADB did not report UID 0 after the root request.")
        }
        guard try await client.isBooted() else {
            throw AcceptanceError.message("Android did not remain booted after the ADB root transition.")
        }
        return Boot(session: session, adb: client, bootID: bootID, rootUID: root.uid ?? -1)
    }

    @MainActor
    private static func stop(
        _ boot: Boot,
        instance: DeviceInstance,
        runtime: AndroidRuntime,
        system: VerifiedManagedAndroidSystem,
        onStopped: () -> Void
    ) async throws -> [String: Any] {
        try await runtime.stop(session: boot.session, sdk: system.sdk)
        guard runtime.activeSessions[instance.id] == nil,
              runtime.lastProcessExitStatuses[instance.id] == 0 else {
            throw AcceptanceError.message("The emulator did not finish its graceful stop with process exit status 0.")
        }
        let receiptURL = runtime.dataDirectory(for: instance)
            .appendingPathComponent("runtime/\(AndroidGuestDurabilityReceipt.filename)", isDirectory: false)
        let onDiskReceipt = try JSONDecoder().decode(
            AndroidGuestDurabilityReceipt.self,
            from: Data(contentsOf: receiptURL)
        )
        guard let receipt = runtime.guestDurabilityReceipts[instance.id],
              onDiskReceipt == receipt,
              receipt.deviceID == instance.id,
              receipt.sessionEpoch == boot.session.epoch,
              receipt.status == .verified,
              receipt.guestBootID == boot.bootID,
              receipt.processTerminationMode == .graceful,
              receipt.processExitStatus == 0,
              receipt.avdName == instance.avdName,
              receipt.runtimeDirectory?.standardizedFileURL.path == runtime.dataDirectory(for: instance)
                .appendingPathComponent("runtime", isDirectory: true).standardizedFileURL.path,
              receipt.configurationFingerprint == (try AndroidGuestDurabilityReceipt.configurationFingerprint(of: instance.configuration)) else {
            throw AcceptanceError.message("AndroidRuntime.stop did not persist a verified guest-flush and graceful-exit receipt: \(runtime.guestDurabilityReceipts[instance.id]?.diagnostic ?? "receipt missing").")
        }
        onStopped()
        return [
            "boot_id": boot.bootID,
            "status": receipt.status.rawValue,
            "session_epoch": receipt.sessionEpoch?.uuidString as Any? ?? NSNull(),
            "guest_boot_id": receipt.guestBootID as Any? ?? NSNull(),
            "host_termination_mode": receipt.processTerminationMode?.rawValue as Any? ?? NSNull(),
            "runtime_process_exit_status": receipt.processExitStatus as Any? ?? NSNull(),
            "avd_name": receipt.avdName as Any? ?? NSNull(),
            "runtime_directory": receipt.runtimeDirectory?.path as Any? ?? NSNull(),
            "configuration_fingerprint": receipt.configurationFingerprint as Any? ?? NSNull(),
            "diagnostic": receipt.diagnostic as Any? ?? NSNull()
        ]
    }

    private static func setBrightness(_ value: Int, using adb: ADBClient) async throws {
        _ = try await adb.shell(["settings", "put", "system", "screen_brightness", String(value)])
        let readback = try await adb.shell(["settings", "get", "system", "screen_brightness"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard readback == String(value) else {
            throw AcceptanceError.message("Android Settings returned brightness \(readback) after writing \(value).")
        }
    }

    private static func readBrightness(using adb: ADBClient) async throws -> String {
        try await adb.shell(["settings", "get", "system", "screen_brightness"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func writeGuestMarker(_ value: String, to path: String, using adb: ADBClient) async throws -> String {
        guard value.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil,
              path.range(of: #"^/data/local/meomeoplayer-clone-acceptance-[a-f0-9]+\.txt$"#, options: .regularExpression) != nil else {
            throw AcceptanceError.message("The generated guest marker path or value failed its fixed-format safety check.")
        }
        _ = try await adb.shell(["sh", "-c", "printf '%s' '\(value)' > '\(path)' && chmod 600 '\(path)'"], maxOutputBytes: 16 * 1024)
        let readback = try await readGuestMarker(at: path, using: adb)
        guard readback == value else { throw AcceptanceError.message("Android did not read back the marker that was just written.") }
        return readback
    }

    private static func readGuestMarker(at path: String, using adb: ADBClient) async throws -> String {
        try await adb.shell(["cat", path], maxOutputBytes: 4 * 1024)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func bootJSON(_ boot: Boot) -> [String: Any] {
        [
            "device_id": boot.session.deviceID.uuidString,
            "session_epoch": boot.session.epoch.uuidString,
            "process_id": boot.session.processID,
            "adb_serial": boot.session.adbSerial,
            "adb_server_port": boot.session.adbServerPort,
            "boot_id": boot.bootID,
            "adb_root_uid": boot.rootUID,
            "graphics_requested": "host"
        ]
    }

    @MainActor
    private static func measureInstance(
        instance: DeviceInstance,
        runtime: AndroidRuntime,
        imageDirectory: URL
    ) throws -> [String: Any] {
        let root = runtime.dataDirectory(for: instance)
        let avd = root.appendingPathComponent("avd-home/\(instance.avdName).avd", isDirectory: true)
        return [
            "instance_id": instance.id.uuidString,
            "instance_path": root.path,
            "per_instance_total": try measureTree(root).json,
            "avd_and_userdata": try measureTree(avd).json,
            "runtime_metadata_and_logs": try measureTree(root.appendingPathComponent("runtime", isDirectory: true)).json,
            "user_home": try measureTree(root.appendingPathComponent("user-home", isDirectory: true)).json,
            "guest_system_image_shared_outside_instance": imageDirectory.path,
            "guest_system_image_counted_in_total": false,
            "host_volume_available_bytes": Self.availableVolumeBytes(at: root.deletingLastPathComponent()) as Any
        ]
    }

    private static func measureTree(_ root: URL) throws -> TreeUsage {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else {
            if errno == ENOENT { return TreeUsage(logicalBytes: 0, allocatedBytesReportedByFilesystem: 0, regularFileCount: 0) }
            throw AcceptanceError.message("Could not inspect disk-usage path \(root.path) (errno \(errno)).")
        }
        guard (rootInfo.st_mode & S_IFMT) != S_IFLNK else {
            throw AcceptanceError.message("Refusing to measure through a symbolic-link directory: \(root.path)")
        }
        var logical: UInt64 = 0
        var allocated: UInt64 = 0
        var count = 0
        if (rootInfo.st_mode & S_IFMT) == S_IFREG {
            Self.addUsage(rootInfo, logical: &logical, allocated: &allocated)
            count = 1
            return TreeUsage(logicalBytes: logical, allocatedBytesReportedByFilesystem: allocated, regularFileCount: count)
        }
        guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw AcceptanceError.message("Disk-usage root is not a regular file or directory: \(root.path)")
        }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: []) else {
            throw AcceptanceError.message("Could not enumerate disk-usage path \(root.path).")
        }
        for case let item as URL in enumerator {
            var info = stat()
            guard lstat(item.path, &info) == 0 else {
                throw AcceptanceError.message("Could not inspect disk-usage entry \(item.path) (errno \(errno)).")
            }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR { continue }
            if kind == S_IFLNK { continue }
            guard kind == S_IFREG else {
                throw AcceptanceError.message("Disk-usage tree contains a special file: \(item.path)")
            }
            Self.addUsage(info, logical: &logical, allocated: &allocated)
            count += 1
        }
        return TreeUsage(logicalBytes: logical, allocatedBytesReportedByFilesystem: allocated, regularFileCount: count)
    }

    private static func addUsage(_ info: stat, logical: inout UInt64, allocated: inout UInt64) {
        logical &+= UInt64(max(0, info.st_size))
        allocated &+= UInt64(max(0, info.st_blocks)) * bytesPerFilesystemBlock
    }

    @MainActor
    private static func persistentDiskManifest(
        for instance: DeviceInstance,
        runtime: AndroidRuntime
    ) throws -> [String: DiskFile] {
        let root = runtime.dataDirectory(for: instance)
            .appendingPathComponent("avd-home/\(instance.avdName).avd", isDirectory: true)
        guard try isRealDirectory(root) else {
            throw AcceptanceError.message("Expected AVD directory is absent: \(root.path)")
        }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: []) else {
            throw AcceptanceError.message("Could not enumerate persistent AVD disks at \(root.path).")
        }
        var result: [String: DiskFile] = [:]
        for case let file as URL in enumerator {
            let relative = String(file.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            let pieces = relative.split(separator: "/")
            guard !pieces.contains(where: { $0.lowercased() == "snapshots" }) else { continue }
            let name = file.lastPathComponent.lowercased()
            guard !name.hasPrefix("cache.img"),
                  name.hasSuffix(".img") || name.hasSuffix(".qcow2") else { continue }
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                throw AcceptanceError.message("Could not inspect persistent disk \(file.path) (errno \(errno)).")
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            result[relative] = DiskFile(
                sha256: try sha256(of: file),
                logicalBytes: UInt64(max(0, info.st_size)),
                allocatedBytesReportedByFilesystem: UInt64(max(0, info.st_blocks)) * bytesPerFilesystemBlock,
                deviceNumber: String(describing: info.st_dev),
                inodeNumber: String(describing: info.st_ino)
            )
        }
        return result
    }

    @MainActor
    private static func archiveRuntimeLog(
        instance: DeviceInstance,
        runtime: AndroidRuntime,
        name: String,
        evidence: URL
    ) throws -> URL {
        let source = runtime.dataDirectory(for: instance).appendingPathComponent("runtime/emulator.log", isDirectory: false)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw AcceptanceError.message("The emulator runtime log is missing after stopping device \(instance.name).")
        }
        let destination = evidence.appendingPathComponent(name, isDirectory: false)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private static func isRealDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw AcceptanceError.message("Could not inspect directory \(url.path) (errno \(errno)).")
        }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func sha256(of url: URL) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            throw AcceptanceError.message("Expected a regular, non-symlink file for SHA-256: \(url.path)")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 * 1_048_576), !data.isEmpty {
            hasher.update(data: data)
        }
        return Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    private static func availableVolumeBytes(at url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let value = attributes[.systemFreeSize] as? NSNumber else { return nil }
        return value.uint64Value
    }

    private static func updatedClaims(_ raw: Any?, _ changes: [String: Bool]) -> [String: Bool] {
        var result = raw as? [String: Bool] ?? [:]
        result.merge(changes, uniquingKeysWith: { _, new in new })
        return result
    }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func writeReceipt(_ value: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed])
        try data.write(to: url, options: [.atomic])
    }

    private enum AcceptanceError: Error, LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let message): return message
            }
        }
    }
}
