import XCTest
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Opt-in integration smoke for the source-built AOSP Android Emulator host
/// engine. The engine is paired with an installed official ARM64 debug image;
/// this test never creates a guest image, patches Android, or claims game,
/// Play Store, or Play Integrity compatibility.
final class AndroidEngineSmokeTests: XCTestCase {
    @MainActor
    func testSourceBuiltAndroidEngineBootsRootDisplaysAndReadsOwnProbe() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MEOMEOPLAYER_RUN_ANDROID_ENGINE_SMOKE"] == "1" else {
            throw XCTSkip("Set MEOMEOPLAYER_RUN_ANDROID_ENGINE_SMOKE=1 to run the isolated Android engine smoke.")
        }

        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let outputDirectory = repositoryRoot.appendingPathComponent("output/native", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let reportURL = environment["MEOMEOPLAYER_ANDROID_ENGINE_SMOKE_REPORT_PATH"].map {
            URL(fileURLWithPath: $0).standardizedFileURL
        } ?? outputDirectory.appendingPathComponent("android-engine-smoke.json", isDirectory: false)

        let receiptPathText = environment["MEOMEOPLAYER_ANDROID_ENGINE_RECEIPT_PATH"]
            ?? environment["MEOMEOPLAYER_ANDROID_ENGINE_RECEIPT"]
        guard let receiptPathText, !receiptPathText.isEmpty else {
            throw XCTSkip("Set MEOMEOPLAYER_ANDROID_ENGINE_RECEIPT_PATH to a verified engine receipt.")
        }
        guard let discoveredSDK = SDKDiscovery.discover() else {
            throw XCTSkip("An installed Android SDK with emulator and adb is required for this opt-in smoke.")
        }
        guard let image = SDKDiscovery.images(in: discoveredSDK)
            .first(where: { $0.abi == "arm64-v8a" && $0.supportsRoot }) else {
            throw XCTSkip("An installed official rootable ARM64 debug system image is required.")
        }

        let receiptURL = URL(fileURLWithPath: receiptPathText).standardizedFileURL
        let verifiedEngine = try AndroidEngineReceiptVerifier.loadVerified(
            from: receiptURL,
            officialSDK: discoveredSDK
        )
        let receipt = verifiedEngine.receipt
        let engineURL = verifiedEngine.engineURL

        let instanceID = UUID()
        let runtimeBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-android-engine-smoke-\(instanceID.uuidString)", isDirectory: true)
        let privateSDKRoot = runtimeBase.appendingPathComponent("sdk", isDirectory: true)
        let smokeSDK = SDKInstallation(
            root: privateSDKRoot,
            emulator: engineURL,
            adb: discoveredSDK.adb,
            avdmanager: discoveredSDK.avdmanager,
            sdkmanager: discoveredSDK.sdkmanager
        )
        var configuration = DeviceConfiguration()
        configuration.cpuCount = 2
        configuration.memoryMB = 3_072
        configuration.imagePackage = image.package
        configuration.displayWidth = 1_280
        configuration.displayHeight = 720
        configuration.audioEnabled = false
        configuration.quickBoot = false
        configuration.rootEnabled = true
        var instance = DeviceInstance(
            id: instanceID,
            name: "MeoMeoPlayer Android Engine Smoke",
            configuration: configuration,
            identity: .generated(preset: .pixel5)
        )
        instance.notes = "Opt-in source-built engine verification; no game/store/integrity claim."

        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let bridge = DisplayBridge()
        var session: RuntimeSession?
        var passed = false
        var report: [String: Any] = [
            "schema": "meomeoplayer.android-engine-smoke.v1",
            "status": "starting",
            "receipt_path": receiptURL.path,
            "engine_path": engineURL.path,
            "engine_sha256": receipt.engineSHA256,
            "zip_sha256": receipt.zipSHA256,
            "source_provenance_sha256": receipt.sourceProvenanceSHA256,
            "pinned_manifest_sha256": receipt.pinnedManifestSHA256,
            "archive_root": receipt.archiveRoot,
            "official_sdk_root": discoveredSDK.root.path,
            "guest_source": "official_sdk_rootable_arm64_debug_image",
            "instance_id": instance.id.uuidString,
            "runtime_base": runtimeBase.path,
            "custom_guest_built": false,
            "game_compatibility": false,
            "play_store": false,
            "play_integrity": false,
            "claims": [
                "customGuestBuilt": false,
                "game": false,
                "store": false,
                "integrity": false,
            ],
            "configuration": [
                "cpu_count": configuration.cpuCount,
                "memory_mb": configuration.memoryMB,
                "display_width": configuration.displayWidth,
                "display_height": configuration.displayHeight,
                "audio_enabled": configuration.audioEnabled,
                "quick_boot": configuration.quickBoot,
            ],
        ]
        try Self.writeReport(report, to: reportURL)

        do {
            report["status"] = "preparing"
            try Self.writeReport(report, to: reportURL)
            let privateImage = try Self.cloneOfficialImage(
                image,
                officialSDK: discoveredSDK,
                privateSDKRoot: privateSDKRoot
            )
            report["debug_image_package"] = image.package
            report["official_debug_image"] = image.directory.path
            report["private_sdk_root"] = privateSDKRoot.path
            report["private_debug_image"] = privateImage.directory.path
            report["image_isolated"] = true
            try Self.writeReport(report, to: reportURL)
            try await runtime.prepare(instance: instance, sdk: smokeSDK, image: privateImage)

            report["status"] = "starting"
            try Self.writeReport(report, to: reportURL)
            let started = try await runtime.start(instance: instance, sdk: smokeSDK, image: privateImage)
            session = started
            let logURL = runtime.dataDirectory(for: instance)
                .appendingPathComponent("runtime/emulator.log", isDirectory: false)
            report["process_id"] = started.processID
            report["adb_serial"] = started.adbSerial
            report["adb_server_port"] = started.adbServerPort
            report["runtime_log"] = logURL.path
            report["status"] = "booting"
            try Self.writeReport(report, to: reportURL)

            let client = ADBClient(
                adb: smokeSDK.adb,
                serial: started.adbSerial,
                serverPort: started.adbServerPort
            )
            try await Self.waitForBoot(
                client: client,
                runtime: runtime,
                session: started,
                sdk: smokeSDK,
                logURL: logURL,
                timeout: 600
            )

            let rootStatus = try await client.root()
            guard rootStatus.uid == 0, rootStatus.isRoot else {
                throw SmokeError.message("adb root completed without an actual guest UID 0.")
            }
            report["root_uid"] = rootStatus.uid ?? -1
            report["adbd_is_root"] = rootStatus.adbdIsRoot ?? false
            report["boot_id"] = rootStatus.bootID ?? ""
            report["status"] = "root_verified"
            try Self.writeReport(report, to: reportURL)

            try await bridge.start(
                grpcPort: started.grpcPort,
                tokenFile: nil,
                discoveryDirectory: runtime.discoveryDirectory(session: started),
                preferMMap: true
            )
            report["status"] = "displaying"
            try Self.writeReport(report, to: reportURL)
            try await Self.waitForDisplay(
                bridge: bridge,
                runtime: runtime,
                session: started,
                sdk: smokeSDK,
                timeout: 120
            )
            guard bridge.usesSharedMemory else {
                throw SmokeError.message("The native display bridge did not produce an MMAP frame.")
            }
            guard let frame = bridge.image,
                  frame.width == configuration.displayWidth,
                  frame.height == configuration.displayHeight else {
                throw SmokeError.message("The native display frame did not match 1280x720.")
            }
            report["display_transport"] = "mmap"
            report["display_width"] = frame.width
            report["display_height"] = frame.height
            report["display_frame_verified"] = true
            let frameURL = outputDirectory.appendingPathComponent("android-engine-frame.png")
            if let destination = CGImageDestinationCreateWithURL(
                frameURL as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) {
                CGImageDestinationAddImage(destination, frame, nil)
                guard CGImageDestinationFinalize(destination) else {
                    throw SmokeError.message("Could not write the verified MMAP frame artifact.")
                }
                report["display_frame_path"] = frameURL.path
            }
            try Self.writeReport(report, to: reportURL)

            let observation = try await client.observation()
            report["android_version"] = observation.androidVersion
            report["reported_model"] = observation.model
            report["reported_screen_size"] = observation.screenSize
            let fence = MemorySessionFence(
                instanceID: instance.id,
                sessionEpoch: started.epoch,
                bootID: rootStatus.bootID,
                configRevision: 1
            )
            await client.setSessionFence(fence)

            let probeAPK = repositoryRoot.appendingPathComponent(".build/MemoryProbe/OrbitProbe.apk")
            guard FileManager.default.fileExists(atPath: probeAPK.path) else {
                throw SmokeError.message("The required own memory/touch probe APK is missing at \(probeAPK.path); the acceptance gate cannot be passed without both probes.")
            }
            report["status"] = "installing_memory_probe"
            report["memory_probe_apk"] = probeAPK.path
            try Self.writeReport(report, to: reportURL)
            _ = try? await client.uninstall("dev.orbit.memoryprobe")
            _ = try await client.install(probeAPK)
            let nonce = UUID().uuidString
            _ = try await client.shell([
                "am", "start", "-W", "-n",
                "dev.orbit.memoryprobe/dev.orbit.memoryprobe.MainActivity",
                "--es", "orbit_test_nonce", nonce,
            ])
            try await Task.sleep(for: .seconds(2))
            let pid = try await Self.waitForProbePID(client: client, timeout: 60)
            let process = try await client.process(pid: pid, session: fence)
            var memoryResult: (region: MemoryRegion, read: MemoryRead)?
            var mapsAttempts = 0
            // ART can add mappings immediately after activity launch. Take a
            // fresh snapshot after a mapping rejection; retain every normal
            // boot/PID/start-time and before/after mapping check in readMemory.
            while memoryResult == nil && mapsAttempts < 30 {
                mapsAttempts += 1
                do {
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
            guard let (libc, read) = memoryResult else { throw ADBClientError.mappingChanged }
            guard read.status == .complete,
                  read.returnedBytes == 32,
                  Array(read.data.prefix(4)) == [0x7f, 0x45, 0x4c, 0x46] else {
                throw SmokeError.message("The fenced libc memory read was not a complete 32-byte ELF header.")
            }
            report["memory_read"] = [
                "target": "own dev.orbit.memoryprobe process",
                "library": libc.pathname ?? "",
                "address": String(format: "0x%llx", libc.startAddress),
                "bytes": read.returnedBytes,
                "status": read.status.rawValue,
                "consistency": read.consistency.rawValue,
                "maps_refresh_attempts": mapsAttempts,
                "prefix": read.data.prefix(4).map { String(format: "%02x", $0) }.joined(),
            ]

            // Exercise the same native touch path as the player, only
            // against the button in our own freshly installed probe.
            let boundsPattern = try NSRegularExpression(pattern: "button_bounds=(\\d+),(\\d+),(\\d+),(\\d+)")
            let inputDeadline = ProcessInfo.processInfo.systemUptime + 30
            var ownLogs = ""
            var bounds: [Int] = []
            while bounds.count != 4 {
                ownLogs = try await client.shell(["logcat", "-d", "-s", "OrbitProbe:I", "*:S"], maxOutputBytes: 2 * 1_048_576)
                    .split(separator: "\n").filter { $0.contains(nonce) }.joined(separator: "\n")
                if let match = boundsPattern.matches(in: ownLogs, range: NSRange(ownLogs.startIndex..., in: ownLogs)).last {
                    bounds = (1...4).compactMap { Range(match.range(at: $0), in: ownLogs).flatMap { Int(ownLogs[$0]) } }
                }
                guard ProcessInfo.processInfo.systemUptime < inputDeadline else {
                    throw SmokeError.message("Own probe did not publish its button bounds.")
                }
                if bounds.count != 4 { try await Task.sleep(for: .milliseconds(200)) }
            }
            let previousMarkers = ownLogs.split(separator: "\n").filter { $0.contains("marker_len=4096") }.count
            let x = (bounds[0] + bounds[2]) / 2, y = (bounds[1] + bounds[3]) / 2
            bridge.touch([.init(identifier: 0, x: x, y: y, pressure: 1)])
            try await Task.sleep(for: .milliseconds(80))
            bridge.touch([.init(identifier: 0, x: x, y: y, pressure: 0)])
            let touchDeadline = ProcessInfo.processInfo.systemUptime + 5
            var touchReceived = false
            repeat {
                let logs = try await client.shell(["logcat", "-d", "-s", "OrbitProbe:I", "*:S"], maxOutputBytes: 2 * 1_048_576)
                touchReceived = logs.split(separator: "\n").filter { $0.contains(nonce) && $0.contains("marker_len=4096") }.count > previousMarkers
                if !touchReceived { try await Task.sleep(for: .milliseconds(200)) }
            } while !touchReceived && ProcessInfo.processInfo.systemUptime < touchDeadline
            guard touchReceived else { throw SmokeError.message("Native gRPC touch did not reach the own probe button.") }
            report["native_touch_verified"] = true
            guard report["memory_read"] != nil, report["native_touch_verified"] as? Bool == true else {
                throw SmokeError.message("The Android engine smoke omitted a required memory or native-touch probe.")
            }
            report["status"] = "passed"
            passed = true
            try Self.writeReport(report, to: reportURL)
        } catch {
            report["status"] = "failed"
            report["error"] = error.localizedDescription
            report["failure_runtime_base"] = runtimeBase.path
            report["failure_log"] = runtime.dataDirectory(for: instance)
                .appendingPathComponent("runtime/emulator.log", isDirectory: false).path
            try? Self.writeReport(report, to: reportURL)
        }

        // These handles were created by this test only. Stop them even when
        // an assertion above failed; do not scan or terminate another AVD.
        bridge.stop()
        if let session {
            try? await runtime.stop(session: session, sdk: smokeSDK)
        }

        if passed {
            do {
                try runtime.reset(instance: instance)
                try FileManager.default.removeItem(at: runtimeBase)
                report["runtime_cleaned"] = true
                report["avd_cleaned"] = true
                report["status"] = "passed"
                try Self.writeReport(report, to: reportURL)
            } catch {
                report["status"] = "failed"
                report["cleanup_error"] = error.localizedDescription
                report["failure_runtime_base"] = runtimeBase.path
                try? Self.writeReport(report, to: reportURL)
                throw error
            }
        }

        guard passed else {
            let message = (report["error"] as? String) ?? "Android engine smoke failed"
            XCTFail("\(message). Failure data was preserved at \(runtimeBase.path)")
            return
        }
    }
}

private extension AndroidEngineSmokeTests {
    enum SmokeError: Error, LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let value): return value
            }
        }
    }

    /// Make the selected official image private to this smoke session before
    /// the runtime sees it.  The host emulator process and adb may still come
    /// from their verified locations, but every image file used by the AVD is
    /// copied below the session's private SDK root.  This prevents a running
    /// emulator from opening the user's installed SDK image read/write.
    static func cloneOfficialImage(
        _ image: AndroidSystemImage,
        officialSDK: SDKInstallation,
        privateSDKRoot: URL
    ) throws -> AndroidSystemImage {
        let fileManager = FileManager.default
        let officialRoot = officialSDK.root.standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let source = image.directory.standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPrefix = officialRoot.path.hasSuffix("/") ? officialRoot.path : officialRoot.path + "/"
        guard source.path.hasPrefix(rootPrefix) else {
            throw SmokeError.message("The selected official image is outside the discovered SDK root.")
        }

        let relativePath = String(source.path.dropFirst(rootPrefix.count))
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard relativePath.hasPrefix("system-images/"),
              components.count >= 4,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw SmokeError.message("The selected official image does not have a safe system-images-relative path.")
        }

        let runtimeBase = privateSDKRoot.deletingLastPathComponent()
            .standardizedFileURL
        let temporaryRoot = fileManager.temporaryDirectory.standardizedFileURL
        let temporaryPrefix = temporaryRoot.path.hasSuffix("/") ? temporaryRoot.path : temporaryRoot.path + "/"
        guard runtimeBase.path.hasPrefix(temporaryPrefix),
              runtimeBase.lastPathComponent.hasPrefix("meomeoplayer-android-engine-smoke-") else {
            throw SmokeError.message("The smoke image clone destination is outside its private temporary runtime.")
        }
        guard !fileManager.fileExists(atPath: runtimeBase.path) else {
            throw SmokeError.message("The smoke runtime directory already exists; refusing to reuse image data.")
        }

        let privateRoot = privateSDKRoot.standardizedFileURL
        let destination = privateRoot.appendingPathComponent(relativePath, isDirectory: true)
            .standardizedFileURL
        let privatePrefix = privateRoot.path.hasSuffix("/") ? privateRoot.path : privateRoot.path + "/"
        guard destination.path.hasPrefix(privatePrefix) else {
            throw SmokeError.message("The private image destination escapes the smoke SDK root.")
        }

        try fileManager.createDirectory(
            at: runtimeBase,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            try fileManager.createDirectory(
                at: privateRoot,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            // The native engine validates SDK roots independently of Swift
            // and requires platform-tools. Keep that tree private as well;
            // lifecycle commands still use the original verified adb path.
            try fileManager.copyItem(
                at: officialRoot.appendingPathComponent("platform-tools", isDirectory: true),
                to: privateRoot.appendingPathComponent("platform-tools", isDirectory: true)
            )
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard !fileManager.fileExists(atPath: destination.path) else {
                throw SmokeError.message("The private image destination already exists.")
            }
            try fileManager.copyItem(at: source, to: destination)
            try verifyPrivateImageClone(source: source, destination: destination)
        } catch {
            // Keep the runtime directory for the smoke failure report; the
            // caller owns cleanup after a successful run.
            throw error
        }

        return AndroidSystemImage(
            package: image.package,
            apiLevel: image.apiLevel,
            variant: image.variant,
            abi: image.abi,
            directory: destination
        )
    }

    /// Verify that copyItem produced the same tree without symlinks or hard
    /// links back to the official SDK.  Comparing device/inode pairs catches
    /// an accidental hard-link clone while allowing APFS copy-on-write files,
    /// which have independent inodes and remain private to the session.
    static func verifyPrivateImageClone(source: URL, destination: URL) throws {
        let fileManager = FileManager.default
        let sourceEntries = try imageTreeEntries(root: source)
        let destinationEntries = try imageTreeEntries(root: destination)
        let sourcePaths = Set(sourceEntries.map(\.relativePath))
        let destinationPaths = Set(destinationEntries.map(\.relativePath))
        guard sourcePaths == destinationPaths else {
            throw SmokeError.message("The private Android image tree differs from the official image tree.")
        }

        let destinationByPath = Dictionary(uniqueKeysWithValues: destinationEntries.map { ($0.relativePath, $0.url) })
        for entry in sourceEntries {
            let attributes = try fileManager.attributesOfItem(atPath: entry.url.path)
            guard let sourceType = attributes[.type] as? FileAttributeType,
                  sourceType != .typeSymbolicLink else {
                throw SmokeError.message("The official Android image contains a symbolic link; refusing to use it in smoke.")
            }
            let destinationURL = destinationByPath[entry.relativePath]!
            let destinationAttributes = try fileManager.attributesOfItem(atPath: destinationURL.path)
            guard let destinationType = destinationAttributes[.type] as? FileAttributeType,
                  destinationType == sourceType,
                  destinationType != .typeSymbolicLink else {
                throw SmokeError.message("The private Android image contains a symbolic link or type mismatch.")
            }
            if sourceType == .typeRegular {
                guard let sourceSize = attributes[.size] as? NSNumber,
                      let destinationSize = destinationAttributes[.size] as? NSNumber,
                      sourceSize.uint64Value == destinationSize.uint64Value,
                      let sourceIdentity = fileIdentity(attributes),
                      let destinationIdentity = fileIdentity(destinationAttributes),
                      sourceIdentity != destinationIdentity else {
                    throw SmokeError.message("The private Android image has a shared inode with the official SDK.")
                }
            }
        }
    }

    private struct ImageTreeEntry {
        let relativePath: String
        let url: URL
    }

    private static func imageTreeEntries(root: URL) throws -> [ImageTreeEntry] {
        let fileManager = FileManager.default
        var entries = [ImageTreeEntry(relativePath: "", url: root)]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw SmokeError.message("Could not enumerate Android image tree \(root.path).")
        }
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        for case let url as URL in enumerator {
            let standardized = url.standardizedFileURL
            guard standardized.path.hasPrefix(prefix) else {
                throw SmokeError.message("Android image tree escaped its root while being copied.")
            }
            let relative = String(standardized.path.dropFirst(prefix.count))
            guard !relative.isEmpty else { continue }
            entries.append(ImageTreeEntry(relativePath: relative, url: standardized))
        }
        return entries
    }

    static func fileIdentity(_ attributes: [FileAttributeKey: Any]) -> (UInt64, UInt64)? {
        guard let system = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return (system.uint64Value, inode.uint64Value)
    }

    static func writeReport(_ report: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    @MainActor
    static func waitForBoot(
        client: ADBClient,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        sdk: SDKInstallation,
        logURL: URL,
        timeout: TimeInterval
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (try? await client.isBooted()) == true { return }
            guard await runtime.isRunning(session: session, sdk: sdk) else {
                throw SmokeError.message("Android engine exited while booting. Log: \(Self.tail(of: logURL))")
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw SmokeError.message("Android engine did not boot within \(Int(timeout)) seconds. Log: \(Self.tail(of: logURL))")
    }

    @MainActor
    static func waitForDisplay(
        bridge: DisplayBridge,
        runtime: AndroidRuntime,
        session: RuntimeSession,
        sdk: SDKInstallation,
        timeout: TimeInterval
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if bridge.image != nil { return }
            guard await runtime.isRunning(session: session, sdk: sdk) else {
                throw SmokeError.message("Android engine exited while waiting for a native display frame.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw SmokeError.message("Native display bridge produced no frame within \(Int(timeout)) seconds: \(bridge.lastError ?? bridge.status)")
    }

    static func waitForProbePID(client: ADBClient, timeout: TimeInterval) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let output = try? await client.shell(["pidof", "dev.orbit.memoryprobe"]),
               let first = output.split(whereSeparator: \.isWhitespace).first,
               let pid = Int32(first), pid > 0 {
                return pid
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw SmokeError.message("Own memory probe did not start within \(Int(timeout)) seconds.")
    }

    static func tail(of url: URL) -> String {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return "(no emulator log)" }
        return String(decoding: data.suffix(16 * 1024), as: UTF8.self)
    }
}
