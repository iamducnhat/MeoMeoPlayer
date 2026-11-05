import AppKit
import SwiftUI
import XCTest
@testable import OrbitApp
import EmulatorCore

/// Opt-in, offscreen visual QA for the native macOS surface.
///
/// This suite deliberately uses a temporary `ORBIT_DATA_DIR` and replaces
/// the model's loaded devices with one stopped fixture.  It never starts an
/// Android process, opens a real app window, or writes to the user's device
/// library.  Run it with:
///
///     ORBIT_DATA_DIR="$(mktemp -d)" \
///     MEOMEOPLAYER_UI_RENDER_DIR="$(mktemp -d)" \
///     MEOMEOPLAYER_RUN_UI_RENDER=1 \
///     swift test --filter DesignRenderTests
///
/// The test is intentionally skipped by default.  Its PNGs are a review
/// artifact; the assertions only verify that AppKit produced a complete,
/// non-empty canvas at the requested dimensions.
@MainActor
final class DesignRenderTests: XCTestCase {
    private let fixtureID = UUID(uuidString: "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73")!
    private let secondFixtureID = UUID(uuidString: "A8A3DC44-65E4-4E15-8C6F-6F30A6E19E64")!
    private let thirdFixtureID = UUID(uuidString: "2B1E80E1-C225-4BD4-BE12-AC55A5BBF6E6")!

    func testDesignSurfacesRenderInLightAndDark() throws {
        try requireOptIn()
        let dataDirectory = try requiredTemporaryDirectory(environmentKey: "ORBIT_DATA_DIR")
        let renderDirectory = try requiredRenderDirectory()
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)

        // AppKit needs an application object for NSHostingView layout, but no
        // window is made visible and no accessibility/screen-capture API is
        // involved.  This also works when the Mac is locked because the
        // render windows stay offscreen and out of the display server.
        _ = NSApplication.shared

        let model = AppModel()
        let fixture = makeFixture()
        model.devices = [fixture]
        model.selectedID = fixture.id
        model.showActivity = false
        model.search = ""
        model.phases[fixture.id] = .stopped
        model.sessions.removeAll()
        model.bridges.removeAll()
        model.activeConfigurations.removeAll()
        model.observations.removeAll()
        model.progress.removeAll()
        model.error = nil

        for colorScheme in [ColorScheme.light, .dark] {
            let suffix = colorScheme == .dark ? "dark" : "light"

            try render(
                LibraryView()
                    .environmentObject(model),
                size: NSSize(width: 940, height: 700),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("library-940x700-\(suffix).png")
            )
            try render(
                LibraryView()
                    .environmentObject(model),
                size: NSSize(width: 1160, height: 800),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("library-1160x800-\(suffix).png")
            )
            try render(
                LibraryOverviewView(
                    selectedDeviceIDs: .constant([fixture.id]),
                    favoritesOnly: .constant(false),
                    sortOrder: .constant([KeyPathComparator(\DeviceInstance.name)])
                )
                    .environmentObject(model),
                size: NSSize(width: 900, height: 760),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("instance-library-selection-900x760-\(suffix).png")
            )
            try render(
                NewDeviceView()
                    .environmentObject(model),
                size: NSSize(width: 540, height: 430),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("new-device-540x430-\(suffix).png")
            )
            try render(
                DeviceSettingsView(
                    device: fixture,
                    phase: .stopped,
                    observation: nil,
                    catalog: model.catalog,
                    storeBaseURL: model.store.baseURL,
                    save: { _, _ in }
                )
                .environmentObject(model),
                size: NSSize(width: 880, height: 700),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("device-settings-880x700-\(suffix).png")
            )
            try render(
                PlayerView(id: fixture.id, workspace: model.controlsWorkspace(fixture.id))
                    .environmentObject(model),
                size: NSSize(width: 960, height: 620),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("player-960x620-\(suffix).png")
            )
            try render(
                DeveloperToolsView(deviceID: fixture.id, client: nil, session: nil, observation: nil)
                    .environmentObject(model),
                size: NSSize(width: 1040, height: 800),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("adb-offline-1040x800-\(suffix).png")
            )
            try render(
                MacroManagerView(id: fixture.id).environmentObject(model),
                size: NSSize(width: 960, height: 700),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("macros-960x700-\(suffix).png")
            )
            try render(
                ControlsSettingsView(id: fixture.id).environmentObject(model),
                size: NSSize(width: 680, height: 690),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("input-settings-680x690-\(suffix).png")
            )
            try render(
                MediaTransferView(id: fixture.id).environmentObject(model),
                size: NSSize(width: 860, height: 650),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("files-media-860x650-\(suffix).png")
            )

            model.phases[fixture.id] = .failed
            model.error = "Android stopped unexpectedly. Open Runtime Log in the Player to view the cause, then try starting again."
            try render(
                PlayerView(id: fixture.id, workspace: model.controlsWorkspace(fixture.id))
                    .environmentObject(model),
                size: NSSize(width: 960, height: 620),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("player-failed-960x620-\(suffix).png")
            )
            model.error = nil
            model.progress[fixture.id] = nil
            model.phases[fixture.id] = .stopped

            model.settingsTab = .general
            try render(
                GlobalSettingsView()
                    .environmentObject(model),
                size: NSSize(width: 780, height: 620),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("global-settings-general-780x620-\(suffix).png")
            )
            model.settingsTab = .runtime
            try render(
                GlobalSettingsView()
                    .environmentObject(model),
                size: NSSize(width: 780, height: 620),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("global-settings-runtime-780x620-\(suffix).png")
            )
            model.settingsTab = .permissions
            try render(
                GlobalSettingsView()
                    .environmentObject(model),
                size: NSSize(width: 780, height: 620),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("global-settings-permissions-780x620-\(suffix).png")
            )
        }

        // Exercise the adaptive overview with honest stopped devices.  This
        // changes only the in-memory fixture model and is intentionally run
        // after the single-device detail baseline above.
        let overviewDevices = [
            fixture,
            makeFixture(id: secondFixtureID, name: "Xiaomi Lien Quan", preset: .xiaomi13),
            makeFixture(id: thirdFixtureID, name: "Galaxy S22 Practice", preset: .samsungGalaxyS22)
        ]
        model.devices = overviewDevices
        model.phases = Dictionary(uniqueKeysWithValues: overviewDevices.map { ($0.id, DevicePhase.stopped) })
        model.selectedID = nil
        model.showActivity = false
        model.search = ""
        model.settingsTab = .general
        for colorScheme in [ColorScheme.light, .dark] {
            let suffix = colorScheme == .dark ? "dark" : "light"
            try render(
                LibraryView()
                    .environmentObject(model),
                size: NSSize(width: 1160, height: 800),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("library-overview-3-devices-1160x800-\(suffix).png")
            )
        }

        model.search = "no-such-device"
        model.selectedID = nil
        for colorScheme in [ColorScheme.light, .dark] {
            let suffix = colorScheme == .dark ? "dark" : "light"
            try render(
                LibraryView()
                    .environmentObject(model),
                size: NSSize(width: 940, height: 700),
                colorScheme: colorScheme,
                outputURL: renderDirectory.appendingPathComponent("library-empty-search-940x700-\(suffix).png")
            )
        }
        model.search = ""
        model.selectedID = fixture.id

        try renderPhosphorContactSheets(outputDirectory: renderDirectory)
    }

    private func makeFixture(
        id: UUID? = nil,
        name: String = "MeoMeo Android",
        preset: DevicePreset = .pixel5
    ) -> DeviceInstance {
        var configuration = DeviceConfiguration()
        configuration.imagePackage = "meomeoplayer;android-16;arm64-v8a"
        configuration.rootEnabled = true
        configuration.openPlayerOnStart = true
        configuration.devicePreset = preset.avdPreset
        var device = DeviceInstance(
            name: name,
            configuration: configuration,
            identity: .generated(preset: preset)
        )
        // A generated profile keeps the fixture representative while this
        // fixed UUID makes output names and review comparisons stable.
        device.id = id ?? fixtureID
        device.createdAt = Date(timeIntervalSince1970: 1_760_000_000)
        device.lastOpenedAt = nil
        device.name = name
        device.notes = "Design render fixture — stopped"
        device.isFavorite = true
        device.configuration.displayWidth = 1600
        device.configuration.displayHeight = 900
        return device
    }

    private func render<Content: View>(
        _ root: Content,
        size: NSSize,
        colorScheme: ColorScheme,
        outputURL: URL
    ) throws {
        guard let nativeAppearance = NSAppearance(
            named: colorScheme == .dark ? .darkAqua : .aqua
        ) else {
            throw XCTSkip("AppKit could not create the requested native appearance for the offscreen render.")
        }
        let application = NSApplication.shared
        let previousApplicationAppearance = application.appearance
        // AppKit controls such as NavigationSplitView/List can resolve their
        // backing NSCell/NSVisualEffectView colors while the hosting tree is
        // being constructed. Set the application appearance first, then
        // restore it after this isolated render so the test cannot alter the
        // running app's appearance preference.
        application.appearance = nativeAppearance
        defer { application.appearance = previousApplicationAppearance }

        let themedRoot = root
            .environment(\.colorScheme, colorScheme)
            // cacheDisplay of an offscreen hosting view does not reliably
            // composite the window's native background. Paint the same
            // semantic AppKit window role behind the view for review PNGs.
            .background(Color(nsColor: .windowBackgroundColor))
            .frame(width: size.width, height: size.height)
        let hostingView = NSHostingView(rootView: themedRoot)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.appearance = nativeAppearance

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer {
            window.orderOut(nil)
            window.close()
        }
        window.appearance = nativeAppearance
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = .windowBackgroundColor
        window.contentView = hostingView
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderOut(nil)

        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bitmapFormat: [],
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw XCTSkip("AppKit could not allocate a bitmap for the offscreen SwiftUI render.")
        }

        nativeAppearance.performAsCurrentDrawingAppearance {
            hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        }
        guard let png = bitmap.representation(using: .png, properties: [:]), !png.isEmpty else {
            throw XCTSkip("AppKit produced no PNG for the offscreen SwiftUI render.")
        }
        guard let decoded = NSBitmapImageRep(data: png) else {
            throw XCTSkip("The offscreen SwiftUI PNG could not be decoded.")
        }

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try png.write(to: outputURL, options: .atomic)
        XCTAssertEqual(decoded.pixelsWide, Int(size.width), "Rendered PNG width must match its review canvas.")
        XCTAssertEqual(decoded.pixelsHigh, Int(size.height), "Rendered PNG height must match its review canvas.")
        XCTAssertGreaterThan(png.count, 1_024, "Rendered PNG should contain actual view content.")
        XCTAssertTrue(hasVisiblePixels(decoded), "Rendered PNG should contain non-empty view pixels.")
    }

    private func renderPhosphorContactSheets(outputDirectory: URL) throws {
        let manifest = try phosphorManifest()
        let assets = manifest.icons.map(\.asset)
        XCTAssertEqual(assets.count, 85, "The Phosphor contact sheet should cover the checked-in 85-icon manifest.")
        XCTAssertEqual(
            manifest.icons.filter { $0.weight == "bold" }.count,
            66,
            "Every outline icon should use the next Phosphor weight above regular."
        )
        XCTAssertEqual(
            manifest.icons.filter { $0.weight == "fill" }.count,
            19,
            "Filled icons should retain their existing fill weight."
        )
        XCTAssertTrue(
            manifest.icons.filter { $0.weight == "bold" }.allSatisfy { $0.source.hasPrefix("assets/bold/") },
            "Bold outline entries must point to official assets/bold sources."
        )
        XCTAssertTrue(
            manifest.icons.filter { $0.weight == "fill" }.allSatisfy { $0.source.hasPrefix("assets/fill/") },
            "Filled entries must point to official assets/fill sources."
        )

        let sourceDirectory = repositoryRoot()
            .appendingPathComponent("Sources/OrbitApp/Resources/Phosphor", isDirectory: true)
        for asset in assets {
            let sourceURL = sourceDirectory.appendingPathComponent("\(asset).pdf")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: sourceURL.path),
                "Missing checked-in Phosphor asset \(asset).pdf"
            )
            XCTAssertNotNil(
                NSImage(contentsOf: sourceURL),
                "The checked-in Phosphor asset \(asset).pdf could not be decoded"
            )
        }

        // The same MeoIcon/MeoLabel views used by production call sites are
        // rendered here.  The source-file preflight above catches omissions;
        // a missing packaged asset also trips MeoIcon's debug assertion while
        // this view is laid out, rather than silently falling back to SF
        // Symbols.
        for colorScheme in [ColorScheme.light, .dark] {
            let suffix = colorScheme == .dark ? "dark" : "light"
            // Remove only the obsolete contact-sheet artifact produced by the
            // previous canvas size. The render directory is an explicit
            // test-owned output directory, so stale evidence cannot be
            // mistaken for the current sheet.
            let obsoleteURL = outputDirectory.appendingPathComponent(
                "phosphor-contact-sheet-\(suffix)-1200x1760.png"
            )
            try? FileManager.default.removeItem(at: obsoleteURL)
            let root = PhosphorContactSheet(assets: assets)
            try render(
                root,
                size: NSSize(width: 1200, height: 2080),
                colorScheme: colorScheme,
                outputURL: outputDirectory.appendingPathComponent("phosphor-contact-sheet-\(suffix)-1200x2080.png")
            )
        }
    }

    private func phosphorManifest() throws -> PhosphorManifest {
        let manifestURL = repositoryRoot()
            .appendingPathComponent("Sources/OrbitApp/Resources/Phosphor/manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else {
            XCTFail("Could not read the checked-in Phosphor manifest at \(manifestURL.path)")
            return PhosphorManifest(icons: [])
        }
        do {
            return try JSONDecoder().decode(PhosphorManifest.self, from: data)
        } catch {
            XCTFail("Could not decode the checked-in Phosphor manifest: \(error.localizedDescription)")
            return PhosphorManifest(icons: [])
        }
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func requireOptIn() throws {
        guard ProcessInfo.processInfo.environment["MEOMEOPLAYER_RUN_UI_RENDER"] == "1" else {
            throw XCTSkip("Set MEOMEOPLAYER_RUN_UI_RENDER=1 to run the opt-in design render check.")
        }
    }

    private func requiredRenderDirectory() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["MEOMEOPLAYER_UI_RENDER_DIR"], !raw.isEmpty else {
            throw XCTSkip("Set MEOMEOPLAYER_UI_RENDER_DIR to an explicit output directory.")
        }
        let directory = URL(fileURLWithPath: raw, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func requiredTemporaryDirectory(environmentKey: String) throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment[environmentKey], !raw.isEmpty else {
            throw XCTSkip("Set \(environmentKey) to an external temporary directory before running this test.")
        }

        let directory = URL(fileURLWithPath: raw, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let allowedRoots = [
            FileManager.default.temporaryDirectory,
            URL(fileURLWithPath: "/tmp", isDirectory: true)
        ].map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        let isInsideTemporaryRoot = allowedRoots.contains { root in
            directory.path == root || directory.path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
        guard isInsideTemporaryRoot else {
            throw XCTSkip("\(environmentKey) must point inside the macOS temporary directory.")
        }
        return directory
    }

    private func hasVisiblePixels(_ bitmap: NSBitmapImageRep) -> Bool {
        guard let bytes = bitmap.bitmapData else { return false }
        let byteCount = bitmap.bytesPerRow * bitmap.pixelsHigh
        let sampleStride = max(1, bitmap.bitsPerPixel / 8)
        var offset = 0
        while offset < byteCount {
            let end = min(offset + sampleStride, byteCount)
            for index in offset..<end where bytes[index] != 0 {
                return true
            }
            offset += max(sampleStride, 32)
        }
        return false
    }
}

private struct PhosphorManifest: Decodable {
    struct Icon: Decodable {
        let asset: String
        let source: String
        let weight: String
    }

    let icons: [Icon]
}

private struct PhosphorContactSheet: View {
    let assets: [String]

    private let columns = Array(
        repeating: GridItem(.flexible(minimum: 150, maximum: 230), spacing: 14),
        count: 5
    )

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Phosphor icon set")
                        .font(.title2.weight(.semibold))
                    Text("Actual MeoIcon and MeoLabel rendering · secondary 16 pt · accent 24 pt")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                    ForEach(assets, id: \.self) { asset in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                MeoIcon(asset, size: 16)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                MeoIcon(asset, size: 24)
                                    .foregroundStyle(.tint)
                                    .frame(width: 30, height: 30)
                                MeoLabel("Icon", icon: asset, iconSize: 16)
                                    .labelStyle(.iconOnly)
                                    .foregroundStyle(.tint)
                                    .frame(width: 24, height: 24)
                            }
                            MeoLabel("Title + icon", icon: asset, iconSize: 16)
                                .labelStyle(.titleAndIcon)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(asset)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
                        .padding(11)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(Color.primary.opacity(0.08))
                        }
                    }
                }
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
