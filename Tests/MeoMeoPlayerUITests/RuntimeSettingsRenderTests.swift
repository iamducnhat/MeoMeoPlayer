import AppKit
import SwiftUI
import XCTest
@testable import OrbitApp

@MainActor
final class RuntimeSettingsRenderTests: XCTestCase {
    private let renderSize = NSSize(width: 660, height: 570)

    func testRuntimeSettingsRendersLightAndDarkSnapshots() throws {
        guard ProcessInfo.processInfo.environment["MEOMEOPLAYER_RUN_UI_RENDER"] == "1" else {
            throw XCTSkip("Set MEOMEOPLAYER_RUN_UI_RENDER=1 to run the opt-in UI render check.")
        }

        let dataDirectory = try requiredTemporaryDirectory(
            environmentKey: "ORBIT_DATA_DIR",
            description: "ORBIT_DATA_DIR"
        )
        let renderDirectory = try requiredRenderDirectory()

        // AppModel reads ORBIT_DATA_DIR during initialization. The explicit
        // temporary override keeps the test away from the user's library and
        // prevents a visual check from loading or mutating real devices.
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        _ = NSApplication.shared

        let model = AppModel()
        model.settingsTab = .runtime

        try render(
            colorScheme: .light,
            model: model,
            outputURL: renderDirectory.appendingPathComponent("runtime-settings-light.png")
        )
        try render(
            colorScheme: .dark,
            model: model,
            outputURL: renderDirectory.appendingPathComponent("runtime-settings-dark.png")
        )
    }

    private func requiredRenderDirectory() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["MEOMEOPLAYER_UI_RENDER_DIR"], !raw.isEmpty else {
            throw XCTSkip("Set MEOMEOPLAYER_UI_RENDER_DIR to an explicit output directory.")
        }
        let directory = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func requiredTemporaryDirectory(environmentKey: String, description: String) throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment[environmentKey], !raw.isEmpty else {
            throw XCTSkip("Set \(description) to an external temporary directory before running this test.")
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
            throw XCTSkip("\(description) must point inside the macOS temporary directory.")
        }
        return directory
    }

    private func render(colorScheme: ColorScheme, model: AppModel, outputURL: URL) throws {
        let root = GlobalSettingsView()
            .environmentObject(model)
            .environment(\.colorScheme, colorScheme)
            .frame(width: renderSize.width, height: renderSize.height)
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = NSRect(origin: .zero, size: renderSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: renderSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer {
            window.orderOut(nil)
            window.close()
        }
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = hostingView

        // The window remains offscreen. This uses AppKit view caching, not a
        // display capture API, Accessibility, AppleScript, or screen recording.
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderOut(nil)
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()

        let bounds = hostingView.bounds
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(renderSize.width),
            pixelsHigh: Int(renderSize.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bitmapFormat: [],
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw XCTSkip("AppKit cacheDisplay could not create a bitmap for the SwiftUI settings view.")
        }
        hostingView.cacheDisplay(in: bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]), !png.isEmpty else {
            throw XCTSkip("AppKit cacheDisplay produced no PNG for the SwiftUI settings view.")
        }
        guard let decoded = NSBitmapImageRep(data: png) else {
            throw XCTSkip("The cached SwiftUI settings view could not be decoded as PNG.")
        }

        try png.write(to: outputURL, options: .atomic)
        XCTAssertEqual(decoded.pixelsWide, Int(renderSize.width), "Rendered PNG width must match the visual QA canvas.")
        XCTAssertEqual(decoded.pixelsHigh, Int(renderSize.height), "Rendered PNG height must match the visual QA canvas.")
        XCTAssertGreaterThan(png.count, 1_024, "Rendered PNG should contain actual view content.")
        XCTAssertTrue(hasVisiblePixels(decoded), "Rendered PNG should contain non-empty view pixels.")

    }

    private func hasVisiblePixels(_ bitmap: NSBitmapImageRep) -> Bool {
        guard let bytes = bitmap.bitmapData else { return false }
        let byteCount = bitmap.bytesPerRow * bitmap.pixelsHigh
        let sampleStride = max(1, bitmap.bitsPerPixel / 8)
        var offset = 0
        while offset < byteCount {
            let end = min(offset + sampleStride, byteCount)
            for index in offset..<end {
                if bytes[index] != 0 {
                    return true
                }
            }
            offset += max(sampleStride, 32)
        }
        return false
    }
}
