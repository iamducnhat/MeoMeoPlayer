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
        guard let healthSeconds = Int(environment["MEOMEO_AOSP_SMOKE_HEALTH_SECONDS"] ?? "60"),
              (60...900).contains(healthSeconds), healthSeconds.isMultiple(of: 5) else {
            throw SmokeFailure("Health duration must be 60–900 seconds in five-second intervals.")
        }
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
        // Keep each UI-action frame paired with its CGImage during visual QA.
        // The token is released before the sustained GPU/health measurement.
        let imageDemand = bridge.frameStore.retainFullRateImageDemand()
        defer { imageDemand.release() }
        var ownedSession: RuntimeSession?
        var failure: Error?
        var clientForCleanup: ADBClient?
        var originalRotation: (accelerometer: Int, user: Int)?
        var originalDisplayRotation: (value: Int, source: String)?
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

        func waitForFreshFrame(
            after sequence: UInt64,
            timeout: TimeInterval = 30,
            expectedSize: (width: Int, height: Int)? = nil
        ) async throws -> UInt64 {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                guard let runningSession = ownedSession,
                      runtime.isRunning(session: runningSession),
                      bridge.usesSharedMemory,
                      bridge.frameSequence > sequence,
                      let image = bridge.image,
                      image.width > 0,
                      image.height > 0,
                      expectedSize.map({ image.width == $0.width && image.height == $0.height }) ?? true else {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                return bridge.frameSequence
            }
            throw SmokeFailure("No fresh shared-memory guest frame arrived after sequence \(sequence).")
        }

        func capture(
            _ name: String,
            after sequence: UInt64,
            expectedSize: (width: Int, height: Int)? = nil
        ) async throws -> UInt64 {
            // UI-phase full-rate demand pairs raw sequences with images.
            // Static scenes need not emit another frame after this function
            // begins, so fence against the pre-action sequence supplied by
            // the caller rather than demanding an unrelated later repaint.
            _ = try await waitForFreshFrame(after: sequence, expectedSize: expectedSize)
            // Let the observed activity/SystemUI transition finish before
            // saving its rendered state or sending the next navigation key.
            try await Task.sleep(for: .seconds(3))
            guard let image = bridge.image, bridge.usesSharedMemory else {
                throw SmokeFailure("The shared-memory display was lost before the \(name) screenshot.")
            }
            if let expectedSize {
                guard image.width == expectedSize.width, image.height == expectedSize.height else {
                    throw SmokeFailure(
                        "Unexpected guest frame geometry for \(name): \(image.width)x\(image.height); "
                        + "expected \(expectedSize.width)x\(expectedSize.height)."
                    )
                }
            } else {
                let expectedSizes = [
                    (configuration.displayWidth, configuration.displayHeight),
                    (configuration.displayHeight, configuration.displayWidth),
                ]
                guard expectedSizes.contains(where: { image.width == $0.0 && image.height == $0.1 }) else {
                    throw SmokeFailure("Unexpected guest frame geometry for \(name): \(image.width)x\(image.height).")
                }
            }
            let capturedSequence = bridge.frameSequence
            guard capturedSequence > sequence else {
                throw SmokeFailure("The \(name) screenshot became stale before it was saved.")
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
                "frame_sequence": Int(capturedSequence),
                "width": image.width,
                "height": image.height,
            ])
            report["captures"] = captures
            try writeReport()
            return capturedSequence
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

        func regexCapture(_ pattern: String, in text: String) -> String? {
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            let range = NSRange(location: 0, length: text.utf16.count)
            guard let match = expression.firstMatch(in: text, options: [], range: range),
                  match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[captureRange])
        }

        func normalizedRotation(_ token: String) -> Int? {
            guard let value = Int(token) else { return nil }
            switch value {
            case 0, 1, 2, 3: return value
            case 90: return 1
            case 180: return 2
            case 270: return 3
            default: return nil
            }
        }

        /// Parse the rotation reported by Android's display/WMS dumps. The
        /// exact spelling differs between AOSP releases: current builds use
        /// both `mRotation=ROTATION_90` and `DisplayInfo ... rotation 1`.
        /// Settings `user_rotation` is deliberately not accepted here; it is
        /// only a requested value and is not evidence that WMS applied it.
        func displayRotation(_ output: String) -> (value: Int, source: String)? {
            let explicitPatterns: [(pattern: String, source: String)] = [
                (#"\bmRotation\s*=\s*ROTATION_(0|90|180|270)\b"#, "mRotation"),
                (#"\bmCurrentRotation\s*=\s*ROTATION_(0|90|180|270)\b"#, "mCurrentRotation"),
                (#"\brotation\s*=\s*ROTATION_(0|90|180|270)\b"#, "rotation-symbol"),
                (#"\bmRotation\s*=\s*(0|1|2|3)\b"#, "mRotation"),
                (#"\bmCurrentRotation\s*=\s*(0|1|2|3)\b"#, "mCurrentRotation"),
                (#"\brotation\s*=\s*(0|1|2|3)\b"#, "rotation"),
            ]
            for entry in explicitPatterns {
                if let token = regexCapture(entry.pattern, in: output),
                   let value = normalizedRotation(token) {
                    return (value, entry.source)
                }
            }

            // DisplayInfo is the stable AOSP representation when the service
            // prints the enum as `rotation 1` without an equals sign. Keep
            // this fallback line-scoped so unrelated text cannot masquerade
            // as the active display orientation.
            for line in output.split(separator: "\n") {
                let lower = line.lowercased()
                guard lower.contains("displayinfo") || lower.contains("display content") else { continue }
                if let token = regexCapture(#"\brotation\s+([0-3])\b"#, in: String(line)),
                   let value = normalizedRotation(token) {
                    return (value, "DisplayInfo.rotation")
                }
            }
            return nil
        }

        func readDisplayRotation(client: ADBClient) async throws -> (value: Int, source: String)? {
            if let windowOutput = try? await client.shell(["dumpsys", "window", "displays"], maxOutputBytes: 1_048_576),
               let observed = displayRotation(windowOutput) {
                return (observed.value, "window.\(observed.source)")
            }
            let displayOutput = try await client.shell(["dumpsys", "display"], maxOutputBytes: 1_048_576)
            guard let observed = displayRotation(displayOutput) else { return nil }
            return (observed.value, "display.\(observed.source)")
        }

        func waitForInitialDisplayRotation(client: ADBClient, timeout: TimeInterval = 20) async throws -> (value: Int, source: String) {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                if let observed = try await readDisplayRotation(client: client) {
                    return observed
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw SmokeFailure("Android did not expose an actual WMS/display rotation.")
        }

        func waitForDisplayRotation(
            _ expected: Int,
            client: ADBClient,
            timeout: TimeInterval = 20
        ) async throws -> (value: Int, source: String) {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var lastObserved: (value: Int, source: String)?
            while ProcessInfo.processInfo.systemUptime < deadline {
                if let observed = try await readDisplayRotation(client: client) {
                    lastObserved = observed
                    if observed.value == expected { return observed }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            let last = lastObserved.map { "\($0.value) via \($0.source)" } ?? "unavailable"
            throw SmokeFailure("WMS/display rotation did not become \(expected); last observation: \(last).")
        }

        func applyRotation(
            _ rotation: Int,
            client: ADBClient
        ) async throws -> (baseline: UInt64, settings: Int, display: Int, displaySource: String) {
            guard (0...3).contains(rotation) else { throw SmokeFailure("Invalid test rotation \(rotation).") }

            // Establish the freshness fence before either setting is mutated.
            // The caller consumes this fence exactly once with capture(...).
            let baseline = bridge.frameSequence
            var observedSetting: Int?
            var observedDisplay: (value: Int, source: String)?
            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var attempt = 0
            while ProcessInfo.processInfo.systemUptime < deadline {
                // Re-issue the bounded request if WMS has not committed it
                // after a few polls; a settings readback alone is not enough.
                if attempt == 0 || attempt.isMultiple(of: 10) {
                    _ = try await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", "0"])
                    _ = try await client.shell(["settings", "--user", "0", "put", "system", "user_rotation", String(rotation)])
                }
                observedSetting = Int(try await setting("user_rotation", client: client))
                observedDisplay = try await readDisplayRotation(client: client)
                if observedSetting == rotation, observedDisplay?.value == rotation {
                    return (
                        baseline: baseline,
                        settings: rotation,
                        display: rotation,
                        displaySource: observedDisplay?.source ?? "unknown"
                    )
                }
                attempt += 1
                try await Task.sleep(for: .milliseconds(200))
            }
            let display = observedDisplay.map { "\($0.value) via \($0.source)" } ?? "unavailable"
            throw SmokeFailure(
                "Android did not apply rotation \(rotation): user_rotation=\(observedSetting.map(String.init) ?? "unavailable"), "
                + "actual WMS/display=\(display)."
            )
        }

        func applyDensity(
            _ requested: Int?,
            expected: (effective: Int, override: Int?),
            label: String,
            client: ADBClient
        ) async throws -> (
            baseline: UInt64,
            observed: (effective: Int, override: Int?),
            changed: Bool
        ) {
            let baseline = bridge.frameSequence
            let before = densityState(
                try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
            )
            guard let before else {
                throw SmokeFailure("Could not read guest density before the \(label) density change.")
            }
            if before.effective == expected.effective, before.override == expected.override {
                return (baseline: baseline, observed: before, changed: false)
            }

            if let requested {
                guard requested == expected.effective, expected.override == requested else {
                    throw SmokeFailure("The \(label) density expectation is inconsistent with its requested override.")
                }
                _ = try await client.shell(["wm", "density", String(requested)])
            } else if expected.override != nil {
                _ = try await client.shell(["wm", "density", String(expected.effective)])
            } else {
                _ = try await client.shell(["wm", "density", "reset"])
            }

            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var observed: (effective: Int, override: Int?)?
            while ProcessInfo.processInfo.systemUptime < deadline {
                observed = densityState(
                    try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
                )
                if let observed,
                   observed.effective == expected.effective,
                   observed.override == expected.override {
                    return (baseline: baseline, observed: observed, changed: true)
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            let observedText = observed.map { "\($0.effective)/\($0.override.map(String.init) ?? "none")" } ?? "unavailable"
            let expectedText = "\(expected.effective)/\(expected.override.map(String.init) ?? "none")"
            throw SmokeFailure(
                "Guest density did not read back \(label) as \(expectedText); observed \(observedText)."
            )
        }

        func applyFontScaleAndWait(
            _ requested: Double,
            label: String,
            client: ADBClient
        ) async throws -> (baseline: UInt64, observed: Double, changed: Bool) {
            let baseline = bridge.frameSequence
            let beforeText = try await setting("font_scale", client: client)
            guard let before = Double(beforeText), before.isFinite else {
                throw SmokeFailure("Could not read guest font scale before the \(label) font change.")
            }
            if abs(before - requested) <= 0.001 {
                return (baseline: baseline, observed: before, changed: false)
            }
            let observed = try await client.applySystemFontScale(requested)
            _ = try await waitForFreshFrame(after: baseline)
            guard abs(observed - requested) <= 0.001 else {
                throw SmokeFailure("Guest font scale readback differed for \(label).")
            }
            return (baseline: baseline, observed: observed, changed: true)
        }

        func waitForRecentsSurface(
            client: ADBClient,
            timeout: TimeInterval = 15
        ) async throws -> [String: Any] {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var lastActivities = ""
            var lastWindows = ""
            let markers = ["recentsactivity", "recentsview", "recentsanimation", "overviewpanel", "quickstep"]
            let hiddenMarkers = ["mviewvisibility=8", "visibility=gone", "shown=false", "hidden=true"]
            while ProcessInfo.processInfo.systemUptime < deadline {
                lastActivities = try await client.shell(["dumpsys", "activity", "activities"], maxOutputBytes: 262_144)
                lastWindows = try await client.shell(["dumpsys", "window", "windows"], maxOutputBytes: 262_144)
                let markerLine = lastWindows.split(separator: "\n").map(String.init).first { line in
                    let lower = line.lowercased()
                    return markers.contains(where: lower.contains)
                        && !hiddenMarkers.contains(where: lower.contains)
                }
                // A hidden Recents window remains in dumpsys after dismissal.
                // Its name alone does not establish a foreground overview.
                if let markerLine,
                   let resumed = resumedActivity(lastActivities),
                   resumed.lowercased().contains("recentsactivity") {
                    return [
                        "marker": markerLine,
                        "resumed_activity": resumed,
                    ]
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw SmokeFailure(
                "Android did not expose a visible Recents/Overview surface. Last activity: \(String(lastActivities.prefix(512))); "
                + "windows: \(String(lastWindows.prefix(512)))"
            )
        }

        func captureAdaptiveSurfaceSet(
            _ label: String,
            client: ADBClient
        ) async throws -> (lastFrame: UInt64, observation: [String: Any]) {
            // Establish a real activity transition before sending Home. This
            // keeps Home a RuntimeBridge input acceptance check rather than a
            // screenshot of an already-static launcher.
            _ = try await client.shell(["am", "start", "-W", "-a", "android.settings.SETTINGS"])
            _ = try await waitForResumedPackage("com.android.settings", client: client)
            let homeBaseline = bridge.frameSequence
            guard bridge.systemKey("GoHome") else {
                throw SmokeFailure("RuntimeBridge rejected the Home control event for \(label).")
            }
            let homeResumed = try await waitForResumedPackage("dev.meomeoplayer.home", client: client)
            var lastFrame = try await capture("\(label)-home", after: homeBaseline)

            let quickBaseline = bridge.frameSequence
            _ = try await client.shell(["cmd", "statusbar", "expand-settings"])
            try await Task.sleep(for: .seconds(2))
            let quickState = try await waitForSystemSurface("quick-settings", client: client)
            lastFrame = try await capture("\(label)-quick-settings", after: quickBaseline)

            _ = try await client.shell(["cmd", "statusbar", "collapse"])
            try await Task.sleep(for: .milliseconds(300))
            let browserPackage = "dev.meomeoplayer.browser"
            let browserBaseline = bridge.frameSequence
            _ = try await client.shell([
                "am", "start", "-W", "-a", "android.intent.action.VIEW", "-n", "\(browserPackage)/.MainActivity",
                "-d", "https://example.com",
            ])
            _ = try await waitForResumedPackage(browserPackage, client: client)
            _ = try await waitForFreshFrame(after: browserBaseline)
            let recentsBaseline = bridge.frameSequence
            guard bridge.systemKey("AppSwitch") else {
                throw SmokeFailure("RuntimeBridge rejected the Recents control event for \(label).")
            }
            let recentsState = try await waitForRecentsSurface(client: client)
            lastFrame = try await capture("\(label)-recents", after: recentsBaseline)
            guard bridge.systemKey("GoHome") else {
                throw SmokeFailure("RuntimeBridge rejected the Recents Home dismissal event for \(label).")
            }
            _ = try await waitForResumedPackage("dev.meomeoplayer.home", client: client)

            return (
                lastFrame: lastFrame,
                observation: [
                    "home_resumed_activity": homeResumed,
                    "quick_settings": quickState,
                    "recents": recentsState,
                ]
            )
        }

        try writeReport()
        do {
            let engine = AndroidRuntimeEngineIdentity(enginePath: system.engineURL, engineSHA256: system.engineSHA256)
            try await runtime.prepare(instance: instance, sdk: system.sdk, image: system.image, engineIdentity: engine, distribution: system.runtimeDistributionIdentity)
            let session = try await runtime.start(instance: instance, sdk: system.sdk, image: system.image, engineIdentity: engine, distribution: system.runtimeDistributionIdentity)
            ownedSession = session
            report["session"] = ["epoch": session.epoch.uuidString, "pid": session.processID, "adb_server_port": session.adbServerPort, "serial": session.adbSerial]
            report["session_metadata"] = runtimeBase
                .appendingPathComponent("instances/\(instance.id.uuidString)/runtime/session.json").path
            try writeReport()
            let client = ADBClient(adb: system.adbURL, serial: session.adbSerial, serverPort: session.adbServerPort)
            clientForCleanup = client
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
            // Start from a different real activity. Sending Home while the
            // launcher is already static need not produce a new frame.
            _ = try await client.shell(["am", "start", "-W", "-a", "android.settings.SETTINGS"])
            _ = try await waitForResumedPackage("com.android.settings", client: client)
            var lastFrameSequence = bridge.frameSequence

            // Exercise Home and system surfaces through the same authenticated
            // RuntimeBridge control path used by the macOS player. ADB remains
            // the observation/fencing channel; it is not used as a shortcut
            // for the navigation input acceptance gate.
            guard bridge.systemKey("GoHome") else { throw SmokeFailure("RuntimeBridge rejected the Home control event.") }
            report["home_resumed_activity"] = try await waitForResumedPackage("dev.meomeoplayer.home", client: client)
            lastFrameSequence = try await capture("home", after: lastFrameSequence)
            let quickBaseline = bridge.frameSequence
            _ = try await client.shell(["cmd", "statusbar", "expand-settings"])
            try await Task.sleep(for: .seconds(2))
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
                "am", "start", "-W", "-a", "android.intent.action.VIEW", "-n", "\(browserPackage)/.MainActivity",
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
                "am", "start", "-W", "-a", "android.intent.action.VIEW", "-n", "\(browserPackage)/.MainActivity",
                "-d", "https://example.com",
            ])
            _ = try await waitForResumedPackage(browserPackage, client: client)
            lastFrameSequence = try await capture("browser-reopened", after: reopenBaseline)
            let recentsBaseline = bridge.frameSequence
            guard bridge.systemKey("AppSwitch") else { throw SmokeFailure("RuntimeBridge rejected the Recents control event.") }
            report["recents_surface"] = try await waitForRecentsSurface(client: client)
            lastFrameSequence = try await capture("recents", after: recentsBaseline)
            report["navigation_control_bridge"] = ["home": true, "browser_back": true, "app_switch": true]
            guard bridge.systemKey("GoBack") else { throw SmokeFailure("RuntimeBridge rejected the Recents dismissal event.") }
            _ = try await waitForResumedPackage(browserPackage, client: client)
            lastFrameSequence = try await capture("browser-after-recents", after: lastFrameSequence)

            // Rotate the guest and restore the exact settings that were
            // present at boot. The screenshot gate waits for a post-command
            // frame rather than trusting the settings write alone. The
            // display/WMS dump is the semantic rotation oracle; a settings
            // readback by itself is only a request acknowledgement.
            let originalAccelerometer = Int(try await setting("accelerometer_rotation", client: client)) ?? 1
            let originalUserRotation = Int(try await setting("user_rotation", client: client)) ?? 0
            let originalDisplay = try await waitForInitialDisplayRotation(client: client)
            originalDisplayRotation = originalDisplay
            guard let originalImage = bridge.image,
                  originalImage.width > 0,
                  originalImage.height > 0 else {
                throw SmokeFailure("No current guest frame was available before the rotation probe.")
            }
            let originalFrameSize = (width: originalImage.width, height: originalImage.height)
            originalRotation = (originalAccelerometer, originalUserRotation)
            let rotatedTo = (originalDisplay.value + 1) % 4
            let rotated = try await applyRotation(rotatedTo, client: client)
            var rotationReport: [String: Any] = [
                "original_display_rotation": originalDisplay.value,
                "original_display_rotation_source": originalDisplay.source,
                "original_user_rotation": originalUserRotation,
                "changed_user_rotation": rotated.settings,
                "changed_display_rotation": rotated.display,
                "changed_display_rotation_source": rotated.displaySource,
            ]
            // Managed MMAP carries the physical, natural-orientation buffer.
            // The player applies its separately validated WMS presentation
            // transform; rotating Android does not swap this raw buffer's
            // dimensions. Require the actual WMS quarter-turn and a fresh
            // physical buffer, without mislabelling it a host-window capture.
            let changedFrameSize = originalFrameSize
            rotationReport["capture_space"] = "physical-natural-orientation-mmap"
            rotationReport["raw_width"] = originalFrameSize.width
            rotationReport["raw_height"] = originalFrameSize.height
            let changedFrameSequence = try await capture(
                "rotate-\(rotatedTo)",
                after: rotated.baseline,
                expectedSize: changedFrameSize
            )
            rotationReport["changed_frame_sequence"] = Int(changedFrameSequence)

            let restored = try await applyRotation(originalUserRotation, client: client)
            _ = try await client.shell(["settings", "--user", "0", "put", "system", "accelerometer_rotation", String(originalAccelerometer)])
            let restoredSetting = Int(try await setting("user_rotation", client: client)) ?? -1
            let restoredAccelerometer = Int(try await setting("accelerometer_rotation", client: client)) ?? -1
            guard restoredSetting == originalUserRotation,
                  restoredAccelerometer == originalAccelerometer else {
                throw SmokeFailure("Guest rotation did not restore the original WMS rotation settings.")
            }
            let restoredDisplay = try await waitForDisplayRotation(originalDisplay.value, client: client)
            rotationReport["restored_user_rotation"] = restoredSetting
            rotationReport["restored_accelerometer_rotation"] = restoredAccelerometer
            rotationReport["restored_display_rotation"] = restoredDisplay.value
            rotationReport["restored_display_rotation_source"] = restoredDisplay.source
            report["rotation"] = rotationReport
            let restoredFrameSequence = try await capture(
                "rotation-restored",
                after: restored.baseline,
                expectedSize: originalFrameSize
            )
            rotationReport["restored_frame_sequence"] = Int(restoredFrameSequence)
            report["rotation"] = rotationReport
            lastFrameSequence = restoredFrameSequence
            originalRotation = nil
            originalDisplayRotation = nil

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
            lastFrameSequence = try await capture("density-\(targetDensity)", after: densityBaseline)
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
            lastFrameSequence = try await capture("density-restored", after: densityRestoreBaseline)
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
            let fontRestoreBaseline = bridge.frameSequence
            let restoredFontScale = try await client.applySystemFontScale(fontScale)
            guard abs(restoredFontScale - fontScale) <= 0.001 else { throw SmokeFailure("Guest font scale did not restore.") }
            lastFrameSequence = try await capture("font-scale-restored", after: fontRestoreBaseline)
            report["font_scale"] = [
                "original": fontScale,
                "changed": appliedFontScale,
                "restored": restoredFontScale,
            ]
            originalFontScale = nil

            // Exercise the accessibility boundary that exposed the original
            // high-DPI layout failures. Each case changes only the requested
            // density/font value, waits for readback and a fresh shared-memory
            // frame, then exercises Home, Quick Settings, and Recents through
            // the real control path before restoring the exact boot state.
            // This is intentionally a bounded matrix, not a claim about every
            // device size or every possible Android scale combination.
            let adaptiveDensityOutput = try await client.shell(["wm", "density"], maxOutputBytes: 64 * 1024)
            guard let adaptiveDensity = densityState(adaptiveDensityOutput) else {
                throw SmokeFailure("Could not read the guest density before adaptive accessibility QA.")
            }
            originalDensity = adaptiveDensity
            let adaptiveFontText = try await setting("font_scale", client: client)
            guard let adaptiveFont = Double(adaptiveFontText),
                  adaptiveFont.isFinite,
                  DeviceConfiguration.fontScaleRange.contains(adaptiveFont) else {
                throw SmokeFailure("Could not read a supported guest font scale before adaptive accessibility QA.")
            }
            originalFontScale = adaptiveFont

            func runAccessibilityCase(
                _ label: String,
                densityTarget: Int?,
                fontTarget: Double?
            ) async throws -> [String: Any] {
                var densityMutationStarted = false
                var fontMutationStarted = false
                var appliedDensity: (effective: Int, override: Int?)?
                var appliedFont: Double?
                var restoredDensity: (effective: Int, override: Int?)?
                var restoredFont: Double?
                var surfaceObservation: [String: Any]?
                var primaryError: Error?
                if densityTarget == nil {
                    restoredDensity = adaptiveDensity
                }
                if fontTarget == nil {
                    restoredFont = adaptiveFont
                }

                do {
                    if let densityTarget {
                        densityMutationStarted = true
                        let applied = try await applyDensity(
                            densityTarget,
                            expected: (effective: densityTarget, override: densityTarget),
                            label: label,
                            client: client
                        )
                        appliedDensity = applied.observed
                        if applied.changed {
                            _ = try await waitForFreshFrame(after: applied.baseline)
                        }
                    }
                    if let fontTarget {
                        fontMutationStarted = true
                        let applied = try await applyFontScaleAndWait(
                            fontTarget,
                            label: label,
                            client: client
                        )
                        appliedFont = applied.observed
                    }
                    let surfaces = try await captureAdaptiveSurfaceSet(label, client: client)
                    lastFrameSequence = surfaces.lastFrame
                    surfaceObservation = surfaces.observation
                } catch {
                    primaryError = error
                }

                var restorationErrors = [String]()
                if fontMutationStarted {
                    do {
                        guard let adaptiveFont = originalFontScale else {
                            throw SmokeFailure("Missing original font scale while restoring \(label).")
                        }
                        let restored = try await applyFontScaleAndWait(
                            adaptiveFont,
                            label: "\(label)-font-restore",
                            client: client
                        )
                        restoredFont = restored.observed
                    } catch {
                        restorationErrors.append("font: \(error.localizedDescription)")
                    }
                }
                if densityMutationStarted {
                    do {
                        guard let adaptiveDensity = originalDensity else {
                            throw SmokeFailure("Missing original density while restoring \(label).")
                        }
                        let restored = try await applyDensity(
                            nil,
                            expected: adaptiveDensity,
                            label: "\(label)-density-restore",
                            client: client
                        )
                        restoredDensity = restored.observed
                        if restored.changed {
                            _ = try await waitForFreshFrame(after: restored.baseline)
                        }
                    } catch {
                        restorationErrors.append("density: \(error.localizedDescription)")
                    }
                }

                if let primaryError {
                    let restoreDescription = restorationErrors.isEmpty
                        ? ""
                        : " Restoration also failed: \(restorationErrors.joined(separator: "; "))"
                    throw SmokeFailure(
                        "Adaptive accessibility case \(label) failed: \(primaryError.localizedDescription).\(restoreDescription)"
                    )
                }
                guard restorationErrors.isEmpty else {
                    throw SmokeFailure(
                        "Adaptive accessibility case \(label) did not restore exactly: \(restorationErrors.joined(separator: "; "))"
                    )
                }
                guard let surfaceObservation else {
                    throw SmokeFailure("Adaptive accessibility case \(label) produced no surface observation.")
                }
                guard let restoredDensity,
                      restoredDensity.effective == adaptiveDensity.effective,
                      restoredDensity.override == adaptiveDensity.override,
                      let restoredFont,
                      abs(restoredFont - adaptiveFont) <= 0.001 else {
                    throw SmokeFailure("Adaptive accessibility case \(label) did not record an exact density/font restoration.")
                }
                var record: [String: Any] = [
                    "label": label,
                    "target_density": densityTarget.map { $0 as Any } ?? NSNull(),
                    "target_font_scale": fontTarget.map { $0 as Any } ?? NSNull(),
                    "original_density": adaptiveDensity.effective,
                    "original_font_scale": adaptiveFont,
                    "restored_density": [
                        "effective": restoredDensity.effective,
                        "override": restoredDensity.override.map { $0 as Any } ?? NSNull(),
                    ],
                    "restored_font_scale": restoredFont,
                    "surface_observation": surfaceObservation,
                ]
                if let appliedDensity {
                    record["applied_density"] = [
                        "effective": appliedDensity.effective,
                        "override": appliedDensity.override.map { $0 as Any } ?? NSNull(),
                    ]
                }
                if let appliedFont {
                    record["applied_font_scale"] = appliedFont
                }
                return record
            }

            let adaptiveCases: [(label: String, density: Int?, font: Double?)] = [
                ("dpi-120", 120, nil),
                ("dpi-640", 640, nil),
                ("font-200-base-density", nil, 2.0),
                ("dpi-640-font-200", 640, 2.0),
            ]
            var adaptiveRecords = [[String: Any]]()
            for testCase in adaptiveCases {
                let record = try await runAccessibilityCase(
                    testCase.label,
                    densityTarget: testCase.density,
                    fontTarget: testCase.font
                )
                adaptiveRecords.append(record)
                report["adaptive_accessibility"] = adaptiveRecords
                try writeReport()
            }
            report["adaptive_accessibility"] = adaptiveRecords
            report["adaptive_accessibility_original_density"] = [
                "effective": adaptiveDensity.effective,
                "override": adaptiveDensity.override.map { $0 as Any } ?? NSNull(),
            ]
            report["adaptive_accessibility_original_font_scale"] = adaptiveFont
            originalDensity = nil
            originalFontScale = nil

            imageDemand.release()
            report["phase"] = "health"
            report["health_seconds_requested"] = healthSeconds
            try writeReport()
            var samples = 0
            for _ in 0..<(healthSeconds / 5) {
                try await assertSession()
                _ = try await client.shell(["dumpsys", "SurfaceFlinger", "--latency"], maxOutputBytes: 16384)
                samples += 1
                try await Task.sleep(for: .seconds(5))
            }
            report["last_frame_sequence"] = Int(lastFrameSequence)
            report["health_samples"] = samples
            report["boot_id"] = bootID
            report["status"] = "passed"
            report["phase"] = "complete"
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
                    if let originalDisplayRotation {
                        _ = try? await waitForDisplayRotation(originalDisplayRotation.value, client: client)
                    }
                }
                // Restore font before density: Android may relayout both
                // values through the same configuration transaction. The
                // helpers verify provider/readback state and wait for a fresh
                // shared-memory frame instead of treating a successful shell
                // exit as sufficient cleanup evidence.
                if let fontScale = originalFontScale {
                    _ = try? await applyFontScaleAndWait(
                        fontScale,
                        label: "failure-font-restore",
                        client: client
                    )
                }
                if let density = originalDensity {
                    if let restored = try? await applyDensity(
                        nil,
                        expected: density,
                        label: "failure-density-restore",
                        client: client
                    ), restored.changed {
                        _ = try? await waitForFreshFrame(after: restored.baseline)
                    }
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
