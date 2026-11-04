import XCTest
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Opt-in integration test. Owns its AVD, ADB server, APK and temporary data.
/// No existing Android device, MuMu instance or game account is consulted.
final class RuntimeSmokeTests: XCTestCase {
    @MainActor
    func testRealARM64GuestRootDisplayInputMemoryAndSnapshot() async throws {
        guard ProcessInfo.processInfo.environment["ORBIT_RUN_RUNTIME_TESTS"] == "1" else {
            throw XCTSkip("Set ORBIT_RUN_RUNTIME_TESTS=1 to boot an isolated Android guest.")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let output = root.appendingPathComponent("output/runtime-smoke", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard let sdk = SDKDiscovery.discover(), let image = SDKDiscovery.images(in: sdk).first(where: { $0.supportsRoot && $0.abi == "arm64-v8a" }) else { throw OrbitError.message("A rootable ARM64 system image is required.") }
        let environment = ProcessInfo.processInfo.environment
        let directory: URL
        let instanceID: UUID
        if let path = environment["ORBIT_SMOKE_REUSE_DATA"], let id = environment["ORBIT_SMOKE_REUSE_ID"].flatMap(UUID.init(uuidString:)) {
            directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard directory.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path), directory.lastPathComponent.hasPrefix("orbit-smoke-") else { throw OrbitError.message("Reuse is limited to this test's temporary AVDs.") }
            instanceID = id
        } else {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-smoke-\(UUID().uuidString)", isDirectory: true)
            instanceID = UUID()
        }
        var config = DeviceConfiguration()
        config.imagePackage = image.package; config.memoryMB = 3072; config.cpuCount = 4
        config.displayWidth = 1280; config.displayHeight = 720; config.displayDPI = 200
        config.audioEnabled = false; config.quickBoot = true
        let instance = DeviceInstance(id: instanceID, name: "Orbit Runtime Verification", configuration: config, identity: .generated(preset: .pixel5))
        let runtime = AndroidRuntime(baseDirectory: directory)
        let bridge = DisplayBridge()
        var session: RuntimeSession?
        var report: [String: Any] = ["date": ISO8601DateFormatter().string(from: Date()), "instance_id": instance.id.uuidString, "image": image.package, "isolated_data": directory.path, "status": "running"]
        try writeReport(report, to: output.appendingPathComponent("report.json"))
        do {
            let started: RuntimeSession
            let lingering = try await runtime.discoverLingeringSessionsAsync()
            if let existing = lingering.first(where: { $0.deviceID == instance.id }) {
                started = try await runtime.adoptLingeringSession(session: existing)
                report["recovered_existing_guest"] = true
            } else {
                try await runtime.prepare(instance: instance, sdk: sdk, image: image)
                started = try await runtime.start(instance: instance, sdk: sdk, image: image)
            }
            session = started
            report["stage"] = "booting"
            report["console_port"] = started.consolePort; report["adb_server_port"] = started.adbServerPort
            try writeReport(report, to: output.appendingPathComponent("report.json"))
            let client = ADBClient(adb: sdk.adb, serial: started.adbSerial, serverPort: started.adbServerPort)
            try await bridge.start(grpcPort: started.grpcPort, tokenFile: nil, discoveryDirectory: runtime.discoveryDirectory(session: started))
            let bootDeadline = Date().addingTimeInterval(180)
            while (try? await client.isBooted()) != true {
                guard Date() < bootDeadline, runtime.isRunning(session: started) else { throw OrbitError.message("Guest boot failed or timed out. Runtime data: \(directory.path)") }
                try await Task.sleep(for: .seconds(1))
            }
            let rootStatus = try await client.root()
            guard rootStatus.isRoot else { throw OrbitError.message("Actual Android UID is not 0.") }
            let observation = try await client.observation()
            report["android"] = observation.androidVersion; report["root_uid"] = observation.rootUID
            report["reported_model"] = observation.model; report["boot_id"] = observation.bootID
            let fence = MemorySessionFence(instanceID: instance.id, sessionEpoch: started.epoch, bootID: observation.bootID, configRevision: 1)
            await client.setSessionFence(fence)
            let apk = root.appendingPathComponent(".build/MemoryProbe/OrbitProbe.apk")
            guard FileManager.default.fileExists(atPath: apk.path) else { throw OrbitError.message("Build the self-owned probe with Scripts/build-probe.sh first.") }
            report["stage"] = "installing_probe"
            try writeReport(report, to: output.appendingPathComponent("report.json"))
            _ = try? await client.uninstall("dev.orbit.memoryprobe")
            _ = try await client.install(apk)
            let probeNonce = UUID().uuidString
            _ = try await client.shell(["am", "start", "-W", "-n", "dev.orbit.memoryprobe/dev.orbit.memoryprobe.MainActivity", "--es", "orbit_test_nonce", probeNonce])
            try await Task.sleep(for: .seconds(2))
            var probeLogs = ""
            let readyDeadline = Date().addingTimeInterval(60)
            while !probeLogs.contains("probe_ready") {
                guard Date() < readyDeadline else { throw OrbitError.message("Probe UI did not become ready.") }
                probeLogs = try await client.shell(["logcat", "-d", "-s", "OrbitProbe:I", "*:S"], maxOutputBytes: 2 * 1_048_576).split(separator: "\n").filter { $0.contains(probeNonce) }.joined(separator: "\n")
                try await Task.sleep(for: .milliseconds(400))
            }
            let frameDeadline = Date().addingTimeInterval(30)
            while bridge.image == nil {
                guard Date() < frameDeadline else { throw OrbitError.message("No native display frame: \(bridge.status), \(bridge.lastError ?? "no details")") }
                try await Task.sleep(for: .milliseconds(100))
            }
            if let frame = bridge.image {
                report["frame_width"] = frame.width; report["frame_height"] = frame.height
                let png = output.appendingPathComponent("grpc-frame.png")
                let destination = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
                CGImageDestinationAddImage(destination, frame, nil)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
            }
            try await client.screenshot().write(to: output.appendingPathComponent("adb-frame.png"))
            report["display_transport"] = "EmulatorController.streamScreenshot"
            report["stage"] = "reading_probe_memory"
            try writeReport(report, to: output.appendingPathComponent("report.json"))
            let listing = try await client.processes(session: fence)
            report["process_count"] = listing.count
            let pidText = try await client.shell(["pidof", "dev.orbit.memoryprobe"])
            guard let token = pidText.split(whereSeparator: \.isWhitespace).first, let pid = Int32(token) else { throw OrbitError.message("Probe process is missing.") }
            let process = try await client.process(pid: pid, session: fence)
            var result: MemoryRead?
            for attempt in 0..<3 {
                do {
                    let mapped = try await client.refreshMaps(for: process)
                    guard let region = mapped.regions.first(where: { $0.isReadable && $0.fileOffset == 0 && ($0.pathname?.contains("libc.so") == true) }) else { throw OrbitError.message("No readable ELF mapping for probe.") }
                    result = try await client.readMemory(process: mapped.process, address: region.startAddress, length: 32)
                    break
                } catch ADBClientError.mappingChanged where attempt < 2 { try await Task.sleep(for: .milliseconds(400)) }
            }
            guard let result else { throw OrbitError.message("No bounded memory read was returned.") }
            guard Array(result.data.prefix(4)) == [0x7f, 0x45, 0x4c, 0x46] else { throw OrbitError.message("Memory bytes do not match the probe ELF header.") }
            report["memory_target"] = "self-owned dev.orbit.memoryprobe"
            report["memory_bytes"] = result.returnedBytes
            report["memory_prefix"] = result.data.prefix(4).map { String(format: "%02x", $0) }.joined()

            try writeReport(report, to: output.appendingPathComponent("report.json"))
            report["stage"] = "checking_input"
            try writeReport(report, to: output.appendingPathComponent("report.json"))

            // Query bounds from our own native Android button, then exercise
            // the same gRPC touch path used by the macOS player.
            try await Task.sleep(for: .seconds(1))
            if let frame = bridge.image {
                let target = output.appendingPathComponent("grpc-probe.png")
                let destination = CGImageDestinationCreateWithURL(target as CFURL, UTType.png.identifier as CFString, 1, nil)!
                CGImageDestinationAddImage(destination, frame, nil)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
            }
            try await client.screenshot().write(to: output.appendingPathComponent("adb-probe.png"))
            let regex = try NSRegularExpression(pattern: "button_bounds=(\\d+),(\\d+),(\\d+),(\\d+)")
            guard let match = regex.matches(in: probeLogs, range: NSRange(probeLogs.startIndex..., in: probeLogs)).last else { throw OrbitError.message("Probe button bounds not found.") }
            let coords = (1...4).compactMap { Range(match.range(at: $0), in: probeLogs).flatMap { Int(probeLogs[$0]) } }
            guard coords.count == 4 else { throw OrbitError.message("Malformed probe button bounds.") }
            let before = try await client.shell(["logcat", "-d", "-s", "OrbitProbe:I", "*:S"], maxOutputBytes: 2 * 1_048_576).split(separator: "\n").filter { $0.contains(probeNonce) && $0.contains("marker_len=4096") }.count
            report["touch_x"] = (coords[0] + coords[2]) / 2; report["touch_y"] = (coords[1] + coords[3]) / 2
            bridge.touch([TouchPoint(identifier: 0, x: (coords[0] + coords[2]) / 2, y: (coords[1] + coords[3]) / 2, pressure: 1)])
            try await Task.sleep(for: .milliseconds(80))
            bridge.touch([TouchPoint(identifier: 0, x: (coords[0] + coords[2]) / 2, y: (coords[1] + coords[3]) / 2, pressure: 0)])
            var after = before
            let touchDeadline = Date().addingTimeInterval(5)
            while after <= before && Date() < touchDeadline {
                try await Task.sleep(for: .milliseconds(200))
                after = try await client.shell(["logcat", "-d", "-s", "OrbitProbe:I", "*:S"], maxOutputBytes: 2 * 1_048_576).split(separator: "\n").filter { $0.contains(probeNonce) && $0.contains("marker_len=4096") }.count
            }
            guard after > before else { throw OrbitError.message("The native player touch did not reach the guest button. Bridge: \(bridge.lastError ?? bridge.status)") }
            report["grpc_touch"] = after > before

            let inputRegex = try NSRegularExpression(pattern: "input_bounds=(\\d+),(\\d+),(\\d+),(\\d+)")
            guard let inputMatch = inputRegex.matches(in: probeLogs, range: NSRange(probeLogs.startIndex..., in: probeLogs)).last else { throw OrbitError.message("Probe text input bounds not found.") }
            let inputCoords = (1...4).compactMap { Range(inputMatch.range(at: $0), in: probeLogs).flatMap { Int(probeLogs[$0]) } }
            guard inputCoords.count == 4 else { throw OrbitError.message("Malformed text input bounds.") }
            let inputX = (inputCoords[0] + inputCoords[2]) / 2, inputY = (inputCoords[1] + inputCoords[3]) / 2
            bridge.touch([.init(identifier: 0, x: inputX, y: inputY, pressure: 1)])
            try await Task.sleep(for: .milliseconds(80))
            bridge.touch([.init(identifier: 0, x: inputX, y: inputY, pressure: 0)])
            try await Task.sleep(for: .milliseconds(500))
            bridge.text("Chào MeoMeoPlayer")
            try await Task.sleep(for: .milliseconds(800))
            let inputLogs = try await client.shell(["logcat", "-d", "-s", "OrbitProbe:I", "*:S"], maxOutputBytes: 2 * 1_048_576)
            guard inputLogs.split(separator: "\n").contains(where: { $0.contains(probeNonce) && $0.contains("input_text=Chào MeoMeoPlayer") }) else { throw OrbitError.message("Unicode keyboard input did not reach the Android field.") }
            report["unicode_input"] = true
            bridge.requestClipboard()
            try await Task.sleep(for: .milliseconds(400))
            guard bridge.guestClipboard == "Chào MeoMeoPlayer" else { throw OrbitError.message("Guest clipboard round trip failed.") }
            report["clipboard_round_trip"] = true
            bridge.systemKey("GoBack")
            try await Task.sleep(for: .milliseconds(300))

            report["stage"] = "checking_snapshots"
            try writeReport(report, to: output.appendingPathComponent("report.json"))
            try await runtime.pause(session: started, sdk: sdk)
            try await runtime.resume(session: started, sdk: sdk)
            report["pause_resume"] = true
            _ = try await client.shell(["sh", "-c", "echo before > /data/local/tmp/orbit-snapshot-marker"])
            try await runtime.saveSnapshot(session: started, name: "verification", sdk: sdk)
            let savedNames = try await runtime.snapshots(session: started, sdk: sdk)
            guard savedNames.contains("verification") else { throw OrbitError.message("Saved snapshot was not listed by the engine.") }
            _ = try await client.shell(["sh", "-c", "echo after > /data/local/tmp/orbit-snapshot-marker"])
            let restored = try await runtime.loadSnapshot(session: started, name: "verification", sdk: sdk)
            session = restored
            try await client.waitUntilBooted()
            let restoredMarker = try await client.shell(["cat", "/data/local/tmp/orbit-snapshot-marker"])
            guard restoredMarker.trimmingCharacters(in: .whitespacesAndNewlines) == "before" else { throw OrbitError.message("Snapshot restore did not restore Android state.") }
            guard restored.epoch != started.epoch else { throw OrbitError.message("Restore did not create a new epoch.") }
            let newFence = MemorySessionFence(instanceID: instance.id, sessionEpoch: restored.epoch, bootID: observation.bootID, configRevision: 1)
            await client.setSessionFence(newFence)
            do {
                _ = try await client.processes(session: fence)
                throw OrbitError.message("A pre-restore handle was accepted.")
            } catch ADBClientError.sessionChanged { report["stale_epoch_rejected"] = true }
            try await runtime.deleteSnapshot(session: restored, name: "verification", sdk: sdk)
            _ = try await client.uninstall("dev.orbit.memoryprobe")
            report["snapshot_restore"] = true
            bridge.stop(); try await runtime.stop(session: restored, sdk: sdk)
            report["status"] = "passed"
            report["runtime_log"] = runtime.dataDirectory(for: instance).appendingPathComponent("runtime/emulator.log").path
            try writeReport(report, to: output.appendingPathComponent("report.json"))
        } catch {
            bridge.stop()
            if let session, environment["ORBIT_KEEP_SMOKE_GUEST"] != "1" { try? await runtime.stop(session: session, sdk: sdk) }
            else { report["guest_retained_for_diagnosis"] = true }
            report["status"] = "failed"; report["error"] = error.localizedDescription
            report["runtime_log"] = runtime.dataDirectory(for: instance).appendingPathComponent("runtime/emulator.log").path
            try? writeReport(report, to: output.appendingPathComponent("report.json"))
            throw error
        }
    }
    private func writeReport(_ report: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }
}
