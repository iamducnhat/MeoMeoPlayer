import XCTest
@testable import EmulatorCore

final class PlayerWindowGeometryTests: XCTestCase {
    private let guest = PlayerWindowSize(width: 1600, height: 900)
    private let chrome = PlayerWindowChrome(top: 84, bottom: 36)

    func testWindowFrameIncludesMeasuredChromeWithoutChangingGuestAspect() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)

        let frame = policy.windowFrameSize(forCanvasSize: guest)

        XCTAssertEqual(frame.width, 1600, accuracy: 0.0001)
        XCTAssertEqual(frame.height, 1020, accuracy: 0.0001)
        let canvas = policy.canvasSize(forWindowFrameSize: frame)
        XCTAssertEqual(canvas.width, 1600, accuracy: 0.0001)
        XCTAssertEqual(canvas.height, 900, accuracy: 0.0001)
        XCTAssertEqual(canvas.width / canvas.height, policy.guestAspectRatio, accuracy: 0.0001)
    }

    func testWidthDrivenResizePreservesCanvasAspectAndChrome() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let current = policy.windowFrameSize(forCanvasSize: guest)
        let resized = policy.resizedFrameSize(
            proposedFrameSize: PlayerWindowSize(width: 1200, height: current.height),
            currentFrameSize: current
        )

        XCTAssertEqual(resized.width, 1200, accuracy: 0.0001)
        XCTAssertEqual(resized.height, 795, accuracy: 0.0001)
        XCTAssertEqual(policy.canvasSize(forWindowFrameSize: resized).height, 675, accuracy: 0.0001)
    }

    func testHeightDrivenResizePreservesCanvasAspectAndChrome() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let current = policy.windowFrameSize(forCanvasSize: guest)
        let resized = policy.resizedFrameSize(
            proposedFrameSize: PlayerWindowSize(width: current.width, height: 720),
            currentFrameSize: current
        )

        XCTAssertEqual(resized.height, 720, accuracy: 0.0001)
        XCTAssertEqual(resized.width, 1066.6666667, accuracy: 0.0001)
        let canvas = policy.canvasSize(forWindowFrameSize: resized)
        XCTAssertEqual(canvas.width / canvas.height, policy.guestAspectRatio, accuracy: 0.0001)
    }

    func testChangingStatusChromeOnlyChangesWindowHeight() {
        let compact = PlayerWindowGeometryPolicy(
            guestSize: guest,
            chrome: PlayerWindowChrome(top: 84, bottom: 36)
        )
        let expanded = PlayerWindowGeometryPolicy(
            guestSize: guest,
            chrome: PlayerWindowChrome(top: 132, bottom: 36)
        )

        let compactFrame = compact.windowFrameSize(forCanvasSize: guest)
        let expandedFrame = expanded.frameSizePreservingCanvasWidth(compactFrame)

        XCTAssertEqual(expandedFrame.width, compactFrame.width, accuracy: 0.0001)
        XCTAssertEqual(expandedFrame.height - compactFrame.height, 48, accuracy: 0.0001)
        XCTAssertEqual(expanded.canvasSize(forWindowFrameSize: expandedFrame), guest)
    }

    func testMinimumCanvasIsNormalizedToPortraitGuestAspect() {
        let portraitGuest = PlayerWindowSize(width: 1080, height: 2400)
        let policy = PlayerWindowGeometryPolicy(
            guestSize: portraitGuest,
            chrome: chrome,
            minimumCanvasSize: PlayerWindowSize(width: 320, height: 180)
        )

        let frame = policy.resizedFrameSize(
            proposedFrameSize: PlayerWindowSize(width: 200, height: 200),
            currentFrameSize: PlayerWindowSize(width: 500, height: 600)
        )
        let canvas = policy.canvasSize(forWindowFrameSize: frame)

        XCTAssertGreaterThanOrEqual(canvas.width, 320)
        XCTAssertEqual(canvas.width / canvas.height, policy.guestAspectRatio, accuracy: 0.0001)
    }

    func testMaximumCanvasBoundsDoNotBreakAspect() {
        let policy = PlayerWindowGeometryPolicy(
            guestSize: guest,
            chrome: chrome,
            maximumCanvasSize: PlayerWindowSize(width: 1920, height: 1080)
        )

        let frame = policy.windowFrameSize(forCanvasSize: PlayerWindowSize(width: 4000, height: 2400))
        let canvas = policy.canvasSize(forWindowFrameSize: frame)

        XCTAssertEqual(canvas, PlayerWindowSize(width: 1920, height: 1080))
    }
}
