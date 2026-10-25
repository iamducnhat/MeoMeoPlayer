import AppKit
import XCTest
@testable import OrbitApp
import EmulatorCore

@MainActor
final class PlayerWindowGeometryDiagnosticsTests: XCTestCase {
    func testWriterIsInertWithoutOptInEnvironment() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        PlayerWindowGeometryDiagnosticWriter(environment: [:]).write(payload())

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWriterReplacesOneFileAndDeduplicatesUnchangedGeometry() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = PlayerWindowGeometryDiagnosticWriter(
            environment: ["ORBIT_PLAYER_GEOMETRY_LOG_PATH": url.path]
        )

        let firstPayload = payload(frameOriginX: 10)
        writer.write(firstPayload)
        writer.waitForIdleForTesting()
        let firstData = try Data(contentsOf: url)

        writer.write(firstPayload)
        writer.waitForIdleForTesting()
        XCTAssertEqual(try Data(contentsOf: url), firstData)

        writer.write(payload(frameOriginX: 20))
        writer.waitForIdleForTesting()
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        let frame = try XCTUnwrap(object["actualFrameScreen"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(frame["x"] as? Double), 20)
    }

    func testCoordinatorRecordsMinimumAfterAssignmentAndFrameAfterResize() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let coordinator = PlayerWindowSizingView.Coordinator(
            environment: ["ORBIT_PLAYER_GEOMETRY_LOG_PATH": url.path]
        )
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1096, height: 705),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 104, height: 83)
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(top: 0, bottom: 37)
        )
        drainMainQueue()

        let initial = try readPayload(from: url)
        let initialMinimum = try size(in: initial, key: "minimumContentSize")
        let initialActualMinimum = try size(in: initial, key: "actualContentMinSize")
        XCTAssertGreaterThanOrEqual(initialActualMinimum.width, initialMinimum.width)
        XCTAssertGreaterThanOrEqual(initialActualMinimum.height, initialMinimum.height)

        let zoomedFrame = NSRect(x: 0, y: 0, width: 1800, height: 1200)
        window.setFrame(zoomedFrame, display: false)
        coordinator.windowDidResize(
            Notification(name: NSWindow.didResizeNotification, object: window)
        )
        drainMainQueue()
        coordinator.waitForGeometryDiagnosticsIdleForTesting()

        let zoomed = try readPayload(from: url)
        let actualFrame = try rect(in: zoomed, key: "actualFrameScreen")
        XCTAssertEqual(actualFrame.width, zoomedFrame.width, accuracy: 0.5)
        XCTAssertEqual(actualFrame.height, zoomedFrame.height, accuracy: 0.5)
    }

    func testWindowWillResizeDoesNotWriteGeometryDiagnosticInCriticalCallback() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let coordinator = PlayerWindowSizingView.Coordinator(
            environment: ["ORBIT_PLAYER_GEOMETRY_LOG_PATH": url.path]
        )
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1096, height: 705),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(top: 0, bottom: 37)
        )
        drainMainQueue()
        coordinator.waitForGeometryDiagnosticsIdleForTesting()
        try? FileManager.default.removeItem(at: url)

        _ = window.delegate?.windowWillResize?(
            window,
            to: NSSize(width: 1400, height: 900)
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWindowWillResizeDiagnosticsCaptureIncomingUpstreamAndAdjustedProposal() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let upstream = FixedResizeDelegate(
            response: NSSize(width: 1000, height: 1000)
        )
        let coordinator = PlayerWindowSizingView.Coordinator(
            environment: ["ORBIT_PLAYER_GEOMETRY_LOG_PATH": url.path]
        )
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1096, height: 705),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.delegate = upstream
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(bottom: 37)
        )
        drainMainQueue()
        coordinator.waitForGeometryDiagnosticsIdleForTesting()
        try? FileManager.default.removeItem(at: url)

        let incoming = NSSize(width: 1400, height: 900)
        let returned = try XCTUnwrap(window.delegate?.windowWillResize?(window, to: incoming))
        coordinator.waitForGeometryDiagnosticsIdleForTesting()

        let object = try readPayload(from: url)
        XCTAssertEqual(
            (object["windowWillResizeProposalCount"] as? NSNumber)?.uint64Value,
            1
        )
        XCTAssertEqual(
            (object["upstreamWindowWillResizeAdjustmentCount"] as? NSNumber)?.uint64Value,
            1
        )
        XCTAssertEqual(
            (object["policyWindowWillResizeAdjustmentCount"] as? NSNumber)?.uint64Value,
            1
        )

        let incomingPayload = try size(
            in: object,
            key: "lastWindowWillResizeIncomingFrameSize"
        )
        let upstreamPayload = try size(
            in: object,
            key: "lastWindowWillResizeUpstreamFrameSize"
        )
        let adjustedPayload = try size(
            in: object,
            key: "lastWindowWillResizeAdjustedFrameSize"
        )
        XCTAssertEqual(incomingPayload.width, incoming.width, accuracy: 0.5)
        XCTAssertEqual(incomingPayload.height, incoming.height, accuracy: 0.5)
        XCTAssertEqual(upstreamPayload.width, upstream.response.width, accuracy: 0.5)
        XCTAssertEqual(upstreamPayload.height, upstream.response.height, accuracy: 0.5)
        XCTAssertEqual(returned.width, adjustedPayload.width, accuracy: 0.5)
        XCTAssertEqual(returned.height, adjustedPayload.height, accuracy: 0.5)
        XCTAssertNotEqual(adjustedPayload.width, upstreamPayload.width)
        XCTAssertNotEqual(adjustedPayload.height, upstreamPayload.height)
    }

    func testPayloadContainsExplicitWindowGeometryAndLifecycleCounters() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let coordinator = PlayerWindowSizingView.Coordinator(
            environment: ["ORBIT_PLAYER_GEOMETRY_LOG_PATH": url.path]
        )
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1096, height: 705),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(bottom: 37)
        )
        drainMainQueue()
        coordinator.waitForGeometryDiagnosticsIdleForTesting()

        let begin = Notification(name: NSWindow.willStartLiveResizeNotification, object: window)
        coordinator.windowWillStartLiveResize(begin)
        window.setFrame(
            NSRect(x: 40, y: 40, width: 1260, height: 820),
            display: false
        )
        coordinator.windowDidResize(
            Notification(name: NSWindow.didResizeNotification, object: window)
        )
        coordinator.windowDidEndLiveResize(
            Notification(name: NSWindow.didEndLiveResizeNotification, object: window)
        )
        drainMainQueue()
        coordinator.waitForGeometryDiagnosticsIdleForTesting()

        let object = try readPayload(from: url)
        let windowFrame = try rect(in: object, key: "windowFrame")
        let contentRect = try rect(in: object, key: "contentRect")
        let viewBounds = try rect(in: object, key: "viewBounds")
        XCTAssertEqual(windowFrame.width, window.frame.width, accuracy: 0.5)
        XCTAssertEqual(contentRect.width, window.contentRect(forFrameRect: window.frame).width, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(viewBounds.width, 0)
        XCTAssertEqual((object["liveResizeBeginCount"] as? NSNumber)?.uint64Value, 1)
        XCTAssertEqual((object["liveResizeEndCount"] as? NSNumber)?.uint64Value, 1)
        XCTAssertGreaterThanOrEqual(
            (object["geometryChangeCount"] as? NSNumber)?.uint64Value ?? 0,
            2
        )
    }

    func testFullscreenExitRefreshReappliesMinimumAfterDeferredNativeReset() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let coordinator = PlayerWindowSizingView.Coordinator(
            environment: ["ORBIT_PLAYER_GEOMETRY_LOG_PATH": url.path]
        )
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1096, height: 705),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 104, height: 83)
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(top: 0, bottom: 37)
        )
        drainMainQueue()

        // Simulate the native/SwiftUI reset observed immediately after
        // fullscreen restoration. The second queued write models SwiftUI's
        // late layout transaction; the coordinator's second turn must win.
        window.contentMinSize = NSSize(width: 104, height: 83)
        coordinator.reconcileAfterFullScreenExit()
        DispatchQueue.main.async {
            window.contentMinSize = NSSize(width: 104, height: 83)
        }
        drainMainQueue()

        let payload = try readPayload(from: url)
        let minimum = try size(in: payload, key: "minimumContentSize")
        let actualMinimum = try size(in: payload, key: "actualContentMinSize")
        XCTAssertGreaterThanOrEqual(actualMinimum.width, minimum.width)
        XCTAssertGreaterThanOrEqual(actualMinimum.height, minimum.height)
        XCTAssertGreaterThan(window.contentMinSize.width, 104)
        XCTAssertGreaterThan(window.contentMinSize.height, 83)
    }

    func testLaunchRepairRunsOnceAndWinsOneLateMinimumRestore() {
        let coordinator = PlayerWindowSizingView.Coordinator(environment: [:])
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let window = TrackingWindow(
            contentRect: NSRect(x: 120, y: 700, width: 320, height: 309),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 104, height: 83)
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(bottom: 37)
        )
        // Model a SwiftUI scene transaction restoring the persisted minimum
        // after the first native repair, before the bounded verification turn.
        window.setFrame(
            NSRect(x: 120, y: 700, width: 320, height: 309),
            display: false
        )
        drainMainQueue()

        let repairedFrame = window.frame
        let firstPassCount = window.setFrameCallCount
        XCTAssertGreaterThan(repairedFrame.width, 320)
        XCTAssertGreaterThan(repairedFrame.height, 309)

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(bottom: 37)
        )
        drainMainQueue()

        XCTAssertEqual(window.frame, repairedFrame)
        XCTAssertEqual(window.setFrameCallCount, firstPassCount)
    }

    func testLaunchRepairFitsValidRestoredFrameToGuestAspectWithoutOscillation() {
        let coordinator = PlayerWindowSizingView.Coordinator(environment: [:])
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let restoredFrame = NSRect(x: 120, y: 700, width: 1083, height: 699)
        let window = TrackingWindow(
            contentRect: restoredFrame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 104, height: 83)
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(bottom: 37)
        )
        drainMainQueue()
        let firstPassCount = window.setFrameCallCount
        let fittedFrame = window.frame

        XCTAssertNotEqual(fittedFrame.size, restoredFrame.size)
        let contentRect = window.contentRect(forFrameRect: fittedFrame)
        let contentRectWindow = window.convertFromScreen(contentRect)
        let nativeChrome = PlayerWindowChrome.measured(
            contentRect: PlayerWindowRect(
                minX: contentRectWindow.minX,
                minY: contentRectWindow.minY,
                width: contentRectWindow.width,
                height: contentRectWindow.height
            ),
            layoutRect: PlayerWindowRect(
                minX: window.contentLayoutRect.minX,
                minY: window.contentLayoutRect.minY,
                width: window.contentLayoutRect.width,
                height: window.contentLayoutRect.height
            )
        )
        let policy = PlayerWindowGeometryPolicy(
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(bottom: 37).adding(nativeChrome)
        )
        let desiredContent = policy.frameSizeFittingCanvas(
            PlayerWindowSize(width: contentRect.width, height: contentRect.height)
        )
        let expectedFrameSize = window.frameRect(
            forContentRect: NSRect(
                origin: .zero,
                size: NSSize(width: desiredContent.width, height: desiredContent.height)
            )
        ).size
        // AppKit converts the content rect to a complete frame in points and
        // rounds the result at the native window boundary.
        XCTAssertEqual(fittedFrame.width, expectedFrameSize.width, accuracy: 1.0)
        XCTAssertEqual(fittedFrame.height, expectedFrameSize.height, accuracy: 1.0)

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(bottom: 37)
        )
        drainMainQueue()

        XCTAssertEqual(window.frame, fittedFrame)
        XCTAssertEqual(window.setFrameCallCount, firstPassCount)
    }

    func testCoordinatorSkipsUnchangedUpdatesAndDefersLiveResizeUntilOneEndTurn() {
        let coordinator = PlayerWindowSizingView.Coordinator(environment: [:])
        let anchor = PlayerWindowSizingView.AnchorView(coordinator: coordinator)
        let window = TrackingWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1096, height: 705),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 104, height: 83)
        window.contentView = anchor
        window.orderOut(nil)
        defer {
            coordinator.detach()
            window.contentView = nil
            window.close()
        }

        let initialChrome = PlayerWindowChrome(top: 0, bottom: 37)
        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: initialChrome
        )
        drainMainQueue()

        let initialFrame = window.frame
        let initialMinimum = window.contentMinSize
        let initialSetFrameCount = window.setFrameCallCount

        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: initialChrome
        )
        drainMainQueue()

        XCTAssertEqual(window.frame, initialFrame)
        XCTAssertEqual(window.contentMinSize, initialMinimum)
        XCTAssertEqual(window.setFrameCallCount, initialSetFrameCount)

        window.forcedLiveResize = true
        let resizeNotification = Notification(
            name: NSWindow.willStartLiveResizeNotification,
            object: window
        )
        coordinator.windowWillStartLiveResize(resizeNotification)
        coordinator.update(
            view: anchor,
            guestSize: PlayerWindowSize(width: 1600, height: 900),
            chrome: PlayerWindowChrome(top: 0, bottom: 120)
        )

        XCTAssertEqual(window.frame, initialFrame)
        XCTAssertEqual(window.contentMinSize, initialMinimum)
        XCTAssertEqual(window.setFrameCallCount, initialSetFrameCount)

        window.forcedLiveResize = false
        let endNotification = Notification(
            name: NSWindow.didEndLiveResizeNotification,
            object: window
        )
        coordinator.windowDidEndLiveResize(endNotification)
        coordinator.windowDidEndLiveResize(endNotification)
        drainMainQueue()

        XCTAssertLessThanOrEqual(window.setFrameCallCount, initialSetFrameCount + 1)
        XCTAssertGreaterThan(window.contentMinSize.height, initialMinimum.height)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("player-geometry-\(UUID().uuidString).json")
    }

    private func drainMainQueue() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }

    private func readPayload(from url: URL) throws -> [String: Any] {
        let deadline = Date(timeIntervalSinceNow: 2)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url),
               let object = try? JSONSerialization.jsonObject(with: data),
               let dictionary = object as? [String: Any] {
                return dictionary
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
    }

    private func rect(in object: [String: Any], key: String) throws -> PlayerWindowGeometryDiagnosticRect {
        let value = try XCTUnwrap(object[key] as? [String: Any])
        return PlayerWindowGeometryDiagnosticRect(
            NSRect(
                x: try XCTUnwrap(value["x"] as? Double),
                y: try XCTUnwrap(value["y"] as? Double),
                width: try XCTUnwrap(value["width"] as? Double),
                height: try XCTUnwrap(value["height"] as? Double)
            )
        )
    }

    private func size(in object: [String: Any], key: String) throws -> PlayerWindowGeometryDiagnosticSize {
        let value = try XCTUnwrap(object[key] as? [String: Any])
        return PlayerWindowGeometryDiagnosticSize(
            PlayerWindowSize(
                width: try XCTUnwrap(value["width"] as? Double),
                height: try XCTUnwrap(value["height"] as? Double)
            )
        )
    }

    private func payload(frameOriginX: Double = 10) -> PlayerWindowGeometryDiagnosticPayload {
        let rect = PlayerWindowGeometryDiagnosticRect(
            NSRect(x: frameOriginX, y: 20, width: 1600, height: 1124)
        )
        let contentRect = PlayerWindowGeometryDiagnosticRect(
            NSRect(x: 0, y: 0, width: 1600, height: 1124)
        )
        let layoutRect = PlayerWindowGeometryDiagnosticRect(
            NSRect(x: 0, y: 0, width: 1600, height: 1020)
        )
        let chrome = PlayerWindowGeometryDiagnosticChrome(PlayerWindowChrome(top: 104))
        let size = PlayerWindowGeometryDiagnosticSize(PlayerWindowSize(width: 1600, height: 900))

        return PlayerWindowGeometryDiagnosticPayload(
            schemaVersion: 1,
            actualFrameScreen: rect,
            contentRectScreen: contentRect,
            contentRectWindow: contentRect,
            contentLayoutRectWindow: layoutRect,
            nativeInsets: chrome,
            swiftUIChrome: chrome,
            combinedChrome: chrome,
            guestSize: size,
            actualContentSize: size,
            fittedCanvasSize: size,
            desiredContentSize: size,
            desiredFrameSize: size,
            minimumContentSize: size,
            actualContentMinSize: size,
            maximumCanvasSize: size
        )
    }
}

private final class TrackingWindow: NSWindow {
    var forcedLiveResize = false
    private(set) var setFrameCallCount = 0

    override var inLiveResize: Bool {
        forcedLiveResize || super.inLiveResize
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool, animate animateFlag: Bool) {
        setFrameCallCount += 1
        super.setFrame(frameRect, display: flag, animate: animateFlag)
    }
}

private final class FixedResizeDelegate: NSObject, NSWindowDelegate {
    let response: NSSize

    init(response: NSSize) {
        self.response = response
    }

    func windowWillResize(_ window: NSWindow, to frameSize: NSSize) -> NSSize {
        response
    }
}
