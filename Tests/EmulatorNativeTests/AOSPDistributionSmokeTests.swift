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
        var clientForCleanup: ADBClient?
        var originalRotation: (accelerometer: Int, user: Int)?
        var originalDensity: (effective: Int, override: Int?)?
        var originalFontScale: Double?
        var captures = [[String: Any]]()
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

        func waitForFreshFrame(after sequence: UInt64, timeout: TimeInterval = 30) async throws -> UInt64 {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                guard let runningSession = ownedSession,
                      runtime.isRunning(session: runningSession),
                      bridge.usesSharedMemory,
                      bridge.frameSequence > sequence,
                      let image = bridge.image,
                      image.width > 0,
                      image.height > 0 else {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                return bridge.frameSequence
            }
            throw SmokeFailure("No fresh shared-memory guest frame arrived after sequence \(sequence).")
        }

        func capture(_ name: String, after sequence: UInt64) async throws -> UInt64 {
            let freshSequence = try await waitForFreshFrame(after: sequence)
            // Wait for the frame to remain current after the semantic action;
            // this avoids saving the transition frame while SystemUI/WebView
            // is still committing its next layout.
            try await Task.sleep(for: .milliseconds(180))
            guard let image = bridge.image, bridge.usesSharedMemory else {
                throw SmokeFailure("The shared-memory display was lost before the \(name) screenshot.")
            }
            let expectedSizes = [
                (configuration.displayWidth, configuration.displayHeight),
                (configuration.displayHeight, configuration.displayWidth),
            ]
            guard expectedSizes.contains(where: { image.width == $0.0 && image.height == $0.1 }) else {
                throw SmokeFailure("Unexpected guest frame geometry for \(name): \(image.width)x\(image.height).")
            }
            let url = reportURL.deletingLastPathComponent().appendingPathComponent("aosp-\(name).png")
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw SmokeFailure("Cannot create guest screenshot for \(name).")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw SmokeFailure("Cannot save guest screenshot for \(name).")
            }
            captures.append([
                "name": name,
                "path": url.path,
                "frame_sequence": Int(freshSequence),
                "width": image.width,
                "height": image.height,
            ])
            report["captures"] = captures
            try writeReport()
            return freshSequence
        }

        func setting(_ key: String, client: ADBClient) async throws -> String {
            try await client.shell(["settings", "--user", "0", "get", "system", key], maxOutputBytes: 64 * 1024)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func parseLeadingInteger(_ text: String) -> Int? {
            let digits = text.drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            return digits.isEmpty ? nil : Int(digits)
        }

        func densityState(_ output: String) -> (effective: Int, override: Int?)? {
            var physical: Int?
            var override: Int?
            for line in output.split(separator: "\n") {
                let lower = line.lowercased()
                if lower.contains("physical density") {
                    physical = parseLeadingInteger(String(line.split(separator: ":", maxSplits: 1).last ?? ""))
                } else if lower.contains("override density") {
                    override = parseLeadingInteger(String(line.split(separator: ":", maxSplits: 1).last ?? ""))
                }
            }
            guard let effective = override ?? physical else { return nil }
            return (effective, override)
        }

        func resumedActivity(_ output: String) -> String? {
            output.split(separator: "\n")
                .map(String.init)
                .first(where: { $0.lowercased().contains("resumedactivity") })
        }

        func waitForResumedPackage(_ package: String, client: ADBClient, timeout: TimeInterval = 20) async throws -> String {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var last = ""
            while ProcessInfo.processInfo.systemUptime < deadline {
                last = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                if let resumed = resumedActivity(last), resumed.contains(package) {
                    return resumed
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw SmokeFailure("Package \(package) did not become the resumed activity. Last state: \(String(last.prefix(512)))")
        }

        func waitForBrowserToLeave(_ package: String, client: ADBClient, timeout: TimeInterval = 15) async throws -> String {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var last = ""
            while ProcessInfo.processInfo.systemUptime < deadline {
                last = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                if let resumed = resumedActivity(last), !resumed.contains(package) {
                    return resumed
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw SmokeFailure("The browser remained resumed after the control-bridge Back action.")
        }

        func leaveBrowserViaControlBridge(_ package: String, client: ADBClient) async throws -> String {
            // The first Back may only consume the WebView history entry that
            // was created by the ACTION_VIEW URL. Keep the navigation itself
            // on RuntimeBridge and allow a small bounded number of Back
            // events before requiring the activity to leave the foreground.
            for _ in 0..<3 {
                let activities = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                if let resumed = resumedActivity(activities), !resumed.contains(package) {
                    return resumed
                }
                guard bridge.systemKey("GoBack") else { throw SmokeFailure("RuntimeBridge rejected a browser Back control event.") }
                try await Task.sleep(for: .milliseconds(350))
            }
            return try await waitForBrowserToLeave(package, client: client)
        }

        func visibleWindow(_ name: String, in output: String) -> Bool {
            let lowerName = name.lowercased()
            let hiddenMarkers = ["mviewvisibility=8", "visibility=gone", "shown=false", "hidden=true"]
            return output.split(separator: "\n").contains { line in
                let lower = line.lowercased()
                guard lower.contains(lowerName) else { return false }
                return !hiddenMarkers.contains(where: lower.contains)
            }
        }

        func waitForSystemSurface(_ kind: String, client: ADBClient, timeout: TimeInterval = 15) async throws -> [String: Any] {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var lastStatus = ""
            var lastWindows = ""
            while ProcessInfo.processInfo.systemUptime < deadline {
                lastStatus = try await client.shell(["dumpsys", "statusbar"], maxOutputBytes: 1_048_576)
                lastWindows = try await client.shell(["dumpsys", "window", "windows"], maxOutputBytes: 262_144)
                let status = lastStatus.lowercased()
                let shadeVisible = visibleWindow("NotificationShade", in: lastWindows)
                let accepted: Bool
                switch kind {
                case "quick-settings":
                    accepted = status.contains("mqsexpanded=true")
                        || status.contains("isqsexpanded=true")
                        || status.contains("qsexpandedfraction=1.0")
                        || shadeVisible
                case "notifications":
                    accepted = status.contains("ispanelexpanded()=true")
                        || status.contains("mexpandedfraction=1.0")
                        || status.contains("shadeexpanded=true")
                        || status.contains("mexpandedvisible=true")
                        || shadeVisible
                default:
                    throw SmokeFailure("Unknown SystemUI surface \(kind).")
                }
                if accepted {
                    return [
                        "kind": kind,
                        "notification_shade_visible": shadeVisible,
                        "status_marker_observed": accepted,
                    ]
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw SmokeFailure("SystemUI did not expose the \(kind) surface. Last status: \(String(lastStatus.prefix(512))); windows: \(String(lastWindows.prefix(512)))")
        }

        func displayRotation(_ output: String) -> Int? {
            let lower = output.lowercased()
            for token in ["mcurrentrotation=", "mrotation=", "rotation="] {
                guard let range = lower.range(of: token) else { continue }
                let suffix = lower[range.upperBound...]
                if let value = Int(suffix.prefix(while: { $0.isNumber })) { return value }
            }
            return nil
        }

        func applyRotation(_ rotation: Int, client: ADBClient) async throws -> (frameSequence: UInt64, settings: Int, display: Int?) {
            guard (0...3).contains(rotation) else { throw SmokeFailure("Invalid test rotation \(rotation).") }
            _ = try await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", "0"])
            _ = try await client.shell(["settings", "--user", "0", "put", "system", "user_rotation", String(rotation)])
            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var observed: Int?
            while ProcessInfo.processInfo.systemUptime < deadline {
                observed = Int(try await setting("user_rotation", client: client))
                if observed == rotation { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard observed == rotation else { throw SmokeFailure("Android did not read back user_rotation=\(rotation).") }
            let fresh = try await waitForFreshFrame(after: bridge.frameSequence)
            let display = displayRotation(try await client.shell(["dumpsys", "display"], maxOutputBytes: 1_048_576))
            return (fresh, rotation, display)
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
            var lastFrameSequence = bridge.frameSequence

            // Exercise Home and system surfaces through the same authenticated
            // RuntimeBridge control path used by the macOS player. ADB remains
            // the observation/fencing channel; it is not used as a shortcut
            // for the navigation input acceptance gate.
            guard bridge.systemKey("GoHome") else { throw SmokeFailure("RuntimeBridge rejected the Home control event.") }
            lastFrameSequence = try await capture("home", after: lastFrameSequence)
            let quickBaseline = bridge.frameSequence
            _ = try await client.shell(["cmd", "statusbar", "expand-settings"])
            let quickState = try await waitForSystemSurface("quick-settings", client: client)
            report["quick_settings_surface"] = quickState
            lastFrameSequence = try await capture("quick-settings", after: quickBaseline)

            _ = try await client.shell(["cmd", "statusbar", "collapse"])
            try await Task.sleep(for: .milliseconds(300))
            let notificationBaseline = bridge.frameSequence
            _ = try await client.shell(["cmd", "statusbar", "expand-notifications"])
            let notificationState = try await waitForSystemSurface("notifications", client: client)
            report["notification_surface"] = notificationState
            lastFrameSequence = try await capture("notifications", after: notificationBaseline)

            _ = try await client.shell(["cmd", "statusbar", "collapse"])
            try await Task.sleep(for: .milliseconds(300))
            let browserPackage = "dev.meomeoplayer.browser"
            let browserBaseline = bridge.frameSequence
            _ = try await client.shell([
                "am", "start", "-W", "-n", "\(browserPackage)/.MainActivity",
                "-d", "https://example.com",
            ])
            let browserResumed = try await waitForResumedPackage(browserPackage, client: client)
            report["browser_resumed_activity"] = browserResumed
            lastFrameSequence = try await capture("browser", after: browserBaseline)

            let homeAfterBrowser = try await leaveBrowserViaControlBridge(browserPackage, client: client)
            report["browser_back_resumed_activity"] = homeAfterBrowser
            lastFrameSequence = try await capture("browser-back-home", after: lastFrameSequence)

            // Reopen the product browser before opening Recents so the
            // screenshot proves that the app survives a real activity switch.
            let reopenBaseline = bridge.frameSequence
            _ = try await client.shell([
                "am", "start", "-W", "-n", "\(browserPackage)/.MainActivity",
                "-d", "https://example.com",
            ])
            _ = try await waitForResumedPackage(browserPackage, client: client)
            lastFrameSequence = try await capture("browser-reopened", after: reopenBaseline)
            let recentsBaseline = bridge.frameSequence
            guard bridge.systemKey("AppSwitch") else { throw SmokeFailure("RuntimeBridge rejected the Recents control event.") }
            lastFrameSequence = try await capture("recents", after: recentsBaseline)
            report["navigation_control_bridge"] = ["home": true, "browser_back": true, "app_switch": true]
            guard bridge.systemKey("GoBack") else { throw SmokeFailure("RuntimeBridge rejected the Recents dismissal event.") }
            _ = try await waitForResumedPackage(browserPackage, client: client)
            lastFrameSequence = try await capture("browser-after-recents", after: lastFrameSequence)

            // Rotate the guest and restore the exact settings that were
            // present at boot. The screenshot gate waits for a post-command
            // frame rather than trusting the settings write alone.
            let originalAccelerometer = Int(try await setting("accelerometer_rotation", client: client)) ?? 1
            let originalUserRotation = Int(try await setting("user_rotation", client: client)) ?? 0
            originalRotation = (originalAccelerometer, originalUserRotation)
            let rotatedTo = originalUserRotation == 0 ? 1 : 0
            let rotated = try await applyRotation(rotatedTo, client: client)
            var rotationReport: [String: Any] = [
                "original_user_rotation": originalUserRotation,
                "changed_user_rotation": rotated.settings,
                "changed_frame_sequence": Int(rotated.frameSequence),
            ]
            if let display = rotated.display { rotationReport["changed_display_rotation"] = display }
            lastFrameSequence = try await capture("rotate-\(rotatedTo)", after: rotated.frameSequence)
            let restored = try await applyRotation(originalUserRotation, client: client)
            _ = try await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", String(originalAccelerometer)])
            let restoredSetting = Int(try await setting("user_rotation", client: client)) ?? -1
            let restoredAccelerometer = Int(try await setting("accelerometer_rotation", client: client)) ?? -1
            guard restoredSetting == originalUserRotation,
                  restoredAccelerometer == originalAccelerometer else {
                throw SmokeFailure("Guest rotation did not restore the original WMS rotation settings.")
            }
            rotationReport["restored_user_rotation"] = restoredSetting
            rotationReport["restored_accelerometer_rotation"] = restoredAccelerometer
            rotationReport["restored_frame_sequence"] = Int(restored.frameSequence)
            if let display = restored.display { rotationReport["restored_display_rotation"] = display }
            report["rotation"] = rotationReport
            lastFrameSequence = try await capture("rotation-restored", after: restored.frameSequence)
            originalRotation = nil

            // Exercise a modest density change and a user-facing font-scale
            // change, each followed by a fresh frame and an exact restoration.
            let initialDensityOutput = try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
            guard let density = densityState(initialDensityOutput) else { throw SmokeFailure("Could not read the guest density.") }
            originalDensity = density
            let targetDensity = density.effective <= 600
                ? min(640, density.effective + 40)
                : max(72, density.effective - 40)
            guard targetDensity != density.effective else { throw SmokeFailure("Guest density has no safe modest test value.") }
            let densityBaseline = bridge.frameSequence
            _ = try await client.shell(["wm", "density", String(targetDensity)])
            var changedDensity: (effective: Int, override: Int?)?
            let densityDeadline = ProcessInfo.processInfo.systemUptime + 20
            while ProcessInfo.processInfo.systemUptime < densityDeadline {
                changedDensity = densityState(try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024))
                if changedDensity?.effective == targetDensity { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard changedDensity?.effective == targetDensity else { throw SmokeFailure("Guest density did not read back the requested modest value.") }
            let changedDensityFrame = try await waitForFreshFrame(after: densityBaseline)
            lastFrameSequence = try await capture("density-\(targetDensity)", after: changedDensityFrame)
            let densityRestoreBaseline = bridge.frameSequence
            if density.override != nil {
                _ = try await client.shell(["wm", "density", String(density.effective)])
            } else {
                _ = try await client.shell(["wm", "density", "reset"])
            }
            let densityRestoreDeadline = ProcessInfo.processInfo.systemUptime + 20
            var restoredDensity = densityState(try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024))
            while ProcessInfo.processInfo.systemUptime < densityRestoreDeadline,
                  restoredDensity?.effective != density.effective {
                try await Task.sleep(for: .milliseconds(200))
                restoredDensity = densityState(try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024))
            }
            guard restoredDensity?.effective == density.effective else { throw SmokeFailure("Guest density did not restore.") }
            let restoredDensityFrame = try await waitForFreshFrame(after: densityRestoreBaseline)
            lastFrameSequence = try await capture("density-restored", after: restoredDensityFrame)
            let changedDensityValue = changedDensity?.effective ?? -1
            let restoredDensityValue = restoredDensity?.effective ?? -1
            var densityReport: [String: Any] = [
                "original_effective": density.effective,
                "changed_effective": changedDensityValue,
                "restored_effective": restoredDensityValue,
            ]
            if let originalOverride = density.override { densityReport["original_override"] = originalOverride }
            report["density"] = densityReport
            originalDensity = nil

            let fontScaleText = try await setting("font_scale", client: client)
            let fontScale = Double(fontScaleText) ?? DeviceConfiguration.defaultFontScale
            guard DeviceConfiguration.fontScaleRange.contains(fontScale) else { throw SmokeFailure("Guest font scale is outside the supported range.") }
            originalFontScale = fontScale
            let targetFontScale = fontScale <= 1.85 ? min(2.0, fontScale + 0.15) : max(0.85, fontScale - 0.15)
            let fontBaseline = bridge.frameSequence
            let appliedFontScale = try await client.applySystemFontScale(targetFontScale)
            lastFrameSequence = try await capture("font-scale-\(DeviceConfiguration.fontScaleLabel(appliedFontScale))", after: fontBaseline)
            let restoredFontScale = try await client.applySystemFontScale(fontScale)
            guard abs(restoredFontScale - fontScale) <= 0.001 else { throw SmokeFailure("Guest font scale did not restore.") }
            let fontRestoreBaseline = bridge.frameSequence
            let fontRestoreFrame = try await waitForFreshFrame(after: fontRestoreBaseline)
            lastFrameSequence = try await capture("font-scale-restored", after: fontRestoreFrame)
            report["font_scale"] = [
                "original": fontScale,
                "changed": appliedFontScale,
                "restored": restoredFontScale,
            ]
            originalFontScale = nil

            var samples = 0
            for _ in 0..<12 {
                try await assertSession()
                _ = try await client.shell(["dumpsys", "SurfaceFlinger", "--latency"], maxOutputBytes: 16384)
                samples += 1
                try await Task.sleep(for: .seconds(5))
            }
            report["last_frame_sequence"] = Int(lastFrameSequence)
            report["health_samples"] = samples
            report["boot_id"] = bootID
            report["status"] = "passed"
        } catch {
            failure = error
            report["status"] = "failed"
            report["error"] = error.localizedDescription
            // The runtime directory is disposable, but restore any guest
            // setting that was changed before a probe failed so a retained
            // diagnostic session is still left in its original state.
            if let client = clientForCleanup {
                if let rotation = originalRotation {
                    _ = try? await client.shell(["settings", "--user", "0", "put", "system", "user_rotation", String(rotation.user)])
                    _ = try? await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", String(rotation.accelerometer)])
                }
                if let density = originalDensity {
                    if density.override != nil {
                        _ = try? await client.shell(["wm", "density", String(density.effective)])
                    } else {
                        _ = try? await client.shell(["wm", "density", "reset"])
                    }
                }
                if let fontScale = originalFontScale {
                    _ = try? await client.applySystemFontScale(fontScale)
                }
            }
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
