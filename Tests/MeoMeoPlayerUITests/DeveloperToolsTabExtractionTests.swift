import AppKit
import SwiftUI
import XCTest
@testable import OrbitApp

/// Opt-in AppKit inspection for the native tab control used by DeveloperTools.
///
/// This deliberately records the labels exposed by NSTabView and
/// NSSegmentedControl instead of inferring them from a screenshot. It helps
/// separate a compositor/rendering artifact from a SwiftUI tab-item extraction
/// problem when a custom icon view is used in a tab item.
@MainActor
final class DeveloperToolsTabExtractionTests: XCTestCase {
    func testNativeDeveloperTabLabelsAfterLayout() throws {
        guard ProcessInfo.processInfo.environment["MEOMEOPLAYER_RUN_UI_RENDER"] == "1" else {
            throw XCTSkip("Set MEOMEOPLAYER_RUN_UI_RENDER=1 to inspect the native tab control.")
        }

        let dataDirectory = try requiredTemporaryDirectory()
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        _ = NSApplication.shared

        let model = AppModel()
        let root = DeveloperToolsView(
            deviceID: UUID(uuidString: "B4B2D9A8-13CB-4D83-A4C5-5D2FC99F8E10")!,
            client: nil,
            session: nil,
            observation: nil
        )
        .environmentObject(model)
        .environment(\.colorScheme, .light)
        .frame(width: 1_040, height: 800)

        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = NSRect(x: 0, y: 0, width: 1_040, height: 800)
        let window = NSWindow(
            contentRect: hostingView.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer {
            window.orderOut(nil)
            window.close()
        }
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderOut(nil)

        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()

        let controls = collectTabControls(in: hostingView)
        let labels = controls.flatMap(\.labels)
        let report = TabControlReport(
            controls: controls,
            labels: labels,
            hasExpectedLabels: Set(labels).isSuperset(of: ["ADB", "Processes", "Apps", "Logs", "Root"])
        )
        let data = try JSONEncoder.pretty.encode(report)
        if let renderDirectory = ProcessInfo.processInfo.environment["MEOMEOPLAYER_UI_RENDER_DIR"],
           !renderDirectory.isEmpty {
            let directory = URL(fileURLWithPath: renderDirectory, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent("developer-tools-tab-controls.json"), options: .atomic)
        }
        XCTContext.runActivity(named: "Native DeveloperTools tab labels") { activity in
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = "developer-tools-tab-controls.json"
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }

        if ProcessInfo.processInfo.environment["MEOMEOPLAYER_ASSERT_TAB_LABELS"] == "1" {
            XCTAssertTrue(
                report.hasExpectedLabels,
                "Native tab labels were not all extracted. Controls: \(controls)"
            )
        }
    }

    private func collectTabControls(in view: NSView) -> [TabControlSnapshot] {
        var result: [TabControlSnapshot] = []

        if let tabView = view as? NSTabView {
            result.append(
                TabControlSnapshot(
                    className: String(describing: type(of: tabView)),
                    labels: tabView.tabViewItems.map(\.label)
                )
            )
        }
        if let segmented = view as? NSSegmentedControl {
            result.append(
                TabControlSnapshot(
                    className: String(describing: type(of: segmented)),
                    labels: (0..<segmented.segmentCount).map { segmented.label(forSegment: $0) ?? "" }
                )
            )
        }

        for child in view.subviews {
            result.append(contentsOf: collectTabControls(in: child))
        }
        return result
    }

    private func requiredTemporaryDirectory() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["ORBIT_DATA_DIR"], !raw.isEmpty else {
            throw XCTSkip("Set ORBIT_DATA_DIR to an explicit temporary directory.")
        }
        let directory = URL(fileURLWithPath: raw, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let allowedRoots = [
            FileManager.default.temporaryDirectory,
            URL(fileURLWithPath: "/tmp", isDirectory: true)
        ].map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        guard allowedRoots.contains(where: { root in
            directory.path == root || directory.path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }) else {
            throw XCTSkip("ORBIT_DATA_DIR must point inside the macOS temporary directory.")
        }
        return directory
    }
}

private struct TabControlSnapshot: Codable, CustomStringConvertible {
    let className: String
    let labels: [String]

    var description: String {
        "\(className): \(labels)"
    }
}

private struct TabControlReport: Codable {
    let controls: [TabControlSnapshot]
    let labels: [String]
    let hasExpectedLabels: Bool
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
