import XCTest
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import EmulatorCore
@testable import EmulatorPlatform

/// Opt-in acceptance of a Google-free distribution in fresh, disposable storage.
/// Never installs a system or attaches to an existing device/ADB server.
final class AOSPDistributionSmokeTests: XCTestCase {
    @MainActor
    func testAOSPDistributionBootRootDisplayAndSystemSurfaces() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let packagePath = environment["MEOMEO_AOSP_SMOKE_PACKAGE"], !packagePath.isEmpty else {
            throw XCTSkip("Set MEOMEO_AOSP_SMOKE_PACKAGE to the Google-free release package.")
        }
        guard packagePath.hasPrefix("/"),
              let reportPath = environment["MEOMEO_AOSP_SMOKE_REPORT"], reportPath.hasPrefix("/") else {
            throw SmokeFailure("Package and report paths must be absolute.")
        }
        let reportURL = URL(fileURLWithPath: reportPath)
        guard !FileManager.default.fileExists(atPath: reportPath) else {
            throw SmokeFailure("Refusing to overwrite an existing acceptance report.")
        }
        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let system = try ManagedAndroidSystem.load(from: URL(fileURLWithPath: packagePath))
        let guestRecord = system.packageRoot.appendingPathComponent(system.manifest.guestSourceProvenance.path)
        let provenance = try JSONSerialization.jsonObject(with: Data(contentsOf: guestRecord)) as? [String: Any]
        guard provenance?["google_bundle_status"] as? String == "EXCLUDED_FROM_BUILD" else {
            throw SmokeFailure("This smoke accepts only an explicitly Google-free distribution.")
        }
        var configuration = DeviceConfiguration()
        configuration.cpuCount = 4
        configuration.memoryMB = 4096
        configuration.imagePackage = ManagedAndroidSystem.packageID
        configuration.graphics = "host"
        configuration.quickBoot = false
        configuration.audioEnabled = false
        configuration.rootEnabled = true
        let instance = DeviceInstance(id: UUID(), name: "MeoMeo AOSP Release QA", configuration: configuration, identity: .generated(preset: .pixel5))
        let runtimeBase = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-aosp-release-\(instance.id.uuidString)")
        guard !FileManager.default.fileExists(atPath: runtimeBase.path) else {
            throw SmokeFailure("Disposable runtime already exists.")
        }
        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let bridge = DisplayBridge()
        var ownedSession: RuntimeSession?
        var failure: Error?
        var report: [String: Any] = [
            "schema": "meomeoplayer.aosp-distribution-smoke.v1",
            "status": "starting", "release_id": system.releaseID,
            "manifest_sha256": system.manifestSHA256,
            "instance_id": instance.id.uuidString, "runtime_base": runtimeBase.path,
            "graphics_requested": "host", "software_fallback_allowed": false,
            "existing_install_modified": false,
        ]
        func writeReport() throws {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: reportURL, options: .atomic)
        }
        try writeReport()
        do {
            let engine = AndroidRuntimeEngineIdentity(enginePath: system.engineURL, engineSHA256: system.engineSHA256)
            try await runtime.prepare(instance: instance, sdk: system.sdk, image: system.image, engineIdentity: engine, distribution: system.runtimeDistributionIdentity)
            let session = try await runtime.start(instance: instance, sdk: system.sdk, image: system.image, engineIdentity: engine, distribution: system.runtimeDistributionIdentity)
            ownedSession = session
            report["session"] = ["epoch": session.epoch.uuidString, "pid": session.processID, "adb_server_port": session.adbServerPort, "serial": session.adbSerial]
            try writeReport()
            let client = ADBClient(adb: system.adbURL, serial: session.adbSerial, serverPort: session.adbServerPort)
            try await bridge.start(grpcPort: session.grpcPort, tokenFile: nil, discoveryDirectory: runtime.discoveryDirectory(session: session), preferMMap: true)
            let deadline = ProcessInfo.processInfo.systemUptime + 600
            while (try? await client.isBooted()) != true {
                guard runtime.isRunning(session: session), ProcessInfo.processInfo.systemUptime < deadline else {
                    throw SmokeFailure("Fresh AOSP boot failed or timed out.")
                }
                try await Task.sleep(for: .seconds(1))
            }
            let bootID = try await client.bootID()
            await client.setSessionFence(.init(instanceID: instance.id, sessionEpoch: session.epoch, bootID: bootID, configRevision: 1))
            func assertSession() async throws {
                guard runtime.activeSessions[instance.id]?.epoch == session.epoch,
                      runtime.isRunning(session: session), try await client.bootID() == bootID else {
                    throw SmokeFailure("Release acceptance lost its owned session/boot fence.")
                }
            }
            try await assertSession()
            _ = try await client.root()
            _ = try await client.waitForManagedRootReady(timeout: 30)
            let broker = try await client.configureManagedRoot(enabled: true)
            _ = try broker.validated()
            let suUID = try await client.shell(["/system/bin/su", "-c", "id -u"], maxOutputBytes: 4096).trimmingCharacters(in: .whitespacesAndNewlines)
            guard broker.enabled, suUID == "0" else { throw SmokeFailure("Root broker did not execute as UID 0.") }
            report["root_uid"] = suUID
            let packages = try await client.shell(["pm", "list", "packages"], maxOutputBytes: 262144)
            let installed = Set(packages.split(separator: "\n").map(String.init))
            for googlePackage in ["com.android.vending", "com.google.android.gms", "com.google.android.gsf"] {
                guard !installed.contains("package:\(googlePackage)") else { throw SmokeFailure("Google package present in Google-free release: \(googlePackage)") }
            }
            report["google_core_packages_absent"] = true
            let surface = try await client.shell(["dumpsys", "SurfaceFlinger"], maxOutputBytes: 1048576)
            let gles = surface.split(separator: "\n").first { $0.contains("GLES:") }.map(String.init) ?? ""
            guard gles.contains("Metal"), !gles.lowercased().contains("swiftshader"), !gles.lowercased().contains("llvmpipe") else {
                throw SmokeFailure("Host Metal renderer was not observed: \(gles)")
            }
            report["gles_renderer"] = gles
            let frameDeadline = ProcessInfo.processInfo.systemUptime + 120
            while bridge.image == nil || !bridge.usesSharedMemory {
                guard runtime.isRunning(session: session), ProcessInfo.processInfo.systemUptime < frameDeadline else { throw SmokeFailure("No live MMAP guest frame.") }
                try await Task.sleep(for: .milliseconds(200))
            }
            func capture(_ name: String) throws {
                guard let image = bridge.image, bridge.usesSharedMemory,
                      image.width == configuration.displayWidth, image.height == configuration.displayHeight else { throw SmokeFailure("Unexpected guest frame geometry/transport.") }
                let url = reportURL.deletingLastPathComponent().appendingPathComponent("aosp-\(name).png")
                guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw SmokeFailure("Cannot create guest screenshot.") }
                CGImageDestinationAddImage(destination, image, nil)
                guard CGImageDestinationFinalize(destination) else { throw SmokeFailure("Cannot save guest screenshot.") }
            }
            _ = try await client.shell(["input", "keyevent", "KEYCODE_HOME"])
            try await Task.sleep(for: .seconds(2))
            try capture("home")
            _ = try await client.shell(["cmd", "statusbar", "expand-settings"])
            try await Task.sleep(for: .seconds(2))
            try capture("quick-settings")
            _ = try await client.shell(["cmd", "statusbar", "collapse"])
            _ = try await client.shell(["am", "start", "-W", "-n", "dev.meomeoplayer.browser/.MainActivity"])
            try await Task.sleep(for: .seconds(2))
            let activities = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262144)
            guard activities.split(separator: "\n").contains(where: { $0.contains("ResumedActivity") && $0.contains("dev.meomeoplayer.browser") }) else { throw SmokeFailure("Browser did not resume.") }
            try capture("browser")
            _ = try await client.shell(["input", "keyevent", "KEYCODE_APP_SWITCH"])
            try await Task.sleep(for: .seconds(2))
            try capture("recents")
            var samples = 0
            for _ in 0..<12 {
                try await assertSession()
                _ = try await client.shell(["dumpsys", "SurfaceFlinger", "--latency"], maxOutputBytes: 16384)
                samples += 1
                try await Task.sleep(for: .seconds(5))
            }
            report["health_samples"] = samples
            report["boot_id"] = bootID
            report["status"] = "passed"
        } catch {
            failure = error
            report["status"] = "failed"
            report["error"] = error.localizedDescription
        }
        await bridge.stopAndDrain()
        if let session = ownedSession {
            do {
                try await runtime.stop(session: session, sdk: system.sdk)
                report["exit_status"] = runtime.lastProcessExitStatuses[instance.id].map(Int.init) ?? -1
                guard runtime.lastProcessExitStatuses[instance.id] == 0 else { throw SmokeFailure("Owned release guest exited abnormally.") }
                try runtime.reset(instance: instance)
                try FileManager.default.removeItem(at: runtimeBase)
                report["owned_runtime_removed"] = true
            } catch {
                report["cleanup_error"] = error.localizedDescription
                report["status"] = "failed"
                if failure == nil { failure = error }
            }
        } else if !runtime.discoverLingeringSessions().contains(where: { $0.deviceID == instance.id }) {
            do {
                try runtime.reset(instance: instance)
                if FileManager.default.fileExists(atPath: runtimeBase.path) {
                    try FileManager.default.removeItem(at: runtimeBase)
                }
                report["owned_runtime_removed"] = true
            } catch {
                report["cleanup_error"] = error.localizedDescription
                report["status"] = "failed"
                if failure == nil { failure = error }
            }
        }
        try writeReport()
        if let failure { XCTFail("AOSP release smoke failed: \(failure.localizedDescription). Report: \(reportURL.path)") }
    }

    private struct SmokeFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
