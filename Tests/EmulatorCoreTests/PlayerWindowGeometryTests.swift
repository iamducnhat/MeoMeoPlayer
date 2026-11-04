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

    func testNativeToolbarChromeCanBeCombinedWithSwiftUIChrome() {
        let nativeChrome = PlayerWindowChrome(top: 104)
        let policy = PlayerWindowGeometryPolicy(
            guestSize: guest,
            chrome: chrome.adding(nativeChrome)
        )

        let frame = policy.windowFrameSize(forCanvasSize: guest)

        XCTAssertEqual(frame.width, 1600, accuracy: 0.0001)
        XCTAssertEqual(frame.height, 1124, accuracy: 0.0001)
        XCTAssertEqual(policy.canvasSize(forWindowFrameSize: frame), guest)
    }

    func testMeasuredChromeUsesRectanglesInTheSameCoordinateSpace() {
        let contentRect = PlayerWindowRect(minX: 0, minY: 0, width: 1600, height: 1124)
        let layoutRect = PlayerWindowRect(minX: 0, minY: 0, width: 1600, height: 1020)

        XCTAssertEqual(
            PlayerWindowChrome.measured(contentRect: contentRect, layoutRect: layoutRect),
            PlayerWindowChrome(top: 104)
        )
    }

    func testMeasuredChromeIsTranslationInvariantWhenRectanglesShareOrigin() {
        let contentRect = PlayerWindowRect(minX: 420, minY: 760, width: 1600, height: 1124)
        let layoutRect = PlayerWindowRect(minX: 420, minY: 760, width: 1600, height: 1020)

        XCTAssertEqual(
            PlayerWindowChrome.measured(contentRect: contentRect, layoutRect: layoutRect),
            PlayerWindowChrome(top: 104)
        )
    }

    func testLaunchFramePolicyRepairsOnlyInvalidOrNativeMinimumRestoration() {
        let policy = PlayerWindowLaunchFramePolicy(
            preferredFrameSize: PlayerWindowSize(width: 1160, height: 800),
            minimumFrameSize: PlayerWindowSize(width: 320, height: 309),
            nearMinimumTolerance: 4
        )

        XCTAssertEqual(
            policy.disposition(
                for: PlayerWindowRect(minX: 20, minY: 700, width: 0, height: 0)
            ),
            .repair
        )
        XCTAssertEqual(
            policy.disposition(
                for: PlayerWindowRect(minX: 20, minY: 700, width: 323, height: 312)
            ),
            .repair
        )
        XCTAssertEqual(
            policy.disposition(
                for: PlayerWindowRect(minX: 20, minY: 700, width: 1083, height: 699)
            ),
            .preserve
        )
        // AppKit may expand the other axis when it restores a minimum
        // content frame to a complete window frame. The minimum-width axis
        // must still trigger the bounded launch repair.
        XCTAssertEqual(
            policy.disposition(
                for: PlayerWindowRect(minX: 20, minY: 700, width: 323, height: 700)
            ),
            .repair
        )
    }

    func testLaunchFrameTargetUsesGuestAspectChromeAndScreenBound() {
        let geometry = PlayerWindowGeometryPolicy(
            guestSize: guest,
            chrome: chrome,
            maximumCanvasSize: PlayerWindowSize(width: 1000, height: 600)
        )
        let launch = PlayerWindowLaunchFramePolicy(
            preferredFrameSize: PlayerWindowSize(width: 1160, height: 800),
            minimumFrameSize: PlayerWindowSize(width: 320, height: 309)
        )

        let target = launch.targetFrameSize(using: geometry)
        let canvas = geometry.canvasSize(forWindowFrameSize: target)

        XCTAssertEqual(target.width, 1000, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(target.height, 720.0001)
        XCTAssertEqual(canvas.width / canvas.height, geometry.guestAspectRatio, accuracy: 0.0001)
        XCTAssertEqual(canvas, PlayerWindowSize(width: 1000, height: 562.5))
    }

    func testLaunchFrameRepairPreservesTopEdgeAndClampsOnlyWhenNeeded() throws {
        let policy = PlayerWindowLaunchFramePolicy(
            preferredFrameSize: PlayerWindowSize(width: 1160, height: 800),
            minimumFrameSize: PlayerWindowSize(width: 320, height: 309)
        )
        let restored = PlayerWindowRect(minX: 120, minY: 700, width: 320, height: 309)
        let target = PlayerWindowSize(width: 1160, height: 772.5)
        let visible = PlayerWindowRect(minX: 0, minY: 0, width: 2000, height: 1200)

        let repaired = try XCTUnwrap(
            policy.repairedFrame(
                from: restored,
                targetFrameSize: target,
                visibleFrame: visible
            )
        )

        XCTAssertEqual(repaired.minX, restored.minX, accuracy: 0.0001)
        XCTAssertEqual(repaired.maxY, restored.maxY, accuracy: 0.0001)
        XCTAssertEqual(repaired.width, target.width, accuracy: 0.0001)
        XCTAssertEqual(repaired.height, target.height, accuracy: 0.0001)

        XCTAssertNil(
            policy.repairedFrame(
                from: PlayerWindowRect(minX: 120, minY: 700, width: 1083, height: 699),
                targetFrameSize: target,
                visibleFrame: visible
            )
        )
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

    func testResizeAxisUsesTheInitialProposalReference() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let current = policy.windowFrameSize(forCanvasSize: guest)
        let widthFirst = PlayerWindowSize(width: current.width + 120, height: current.height + 20)
        let heightFirst = PlayerWindowSize(width: current.width + 20, height: current.height + 120)

        XCTAssertEqual(
            policy.resizeAxis(proposedFrameSize: widthFirst, currentFrameSize: current),
            .width
        )
        XCTAssertEqual(
            policy.resizeAxis(proposedFrameSize: heightFirst, currentFrameSize: current),
            .height
        )
    }

    func testResizeAxisWaitsForMeaningfulMovementAfterAnUnchangedProposal() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let current = policy.windowFrameSize(forCanvasSize: guest)

        XCTAssertNil(
            policy.resizeAxisIfMeaningful(
                proposedFrameSize: current,
                currentFrameSize: current
            )
        )
        XCTAssertNil(
            policy.resizeAxisIfMeaningful(
                proposedFrameSize: PlayerWindowSize(
                    width: current.width + 0.25,
                    height: current.height + 0.25
                ),
                currentFrameSize: current
            )
        )
        XCTAssertEqual(
            policy.resizeAxisIfMeaningful(
                proposedFrameSize: PlayerWindowSize(
                    width: current.width + 0.75,
                    height: current.height + 0.25
                ),
                currentFrameSize: current
            ),
            .width
        )
    }

    func testLockedResizeAxisDoesNotFlipWhenLaterDiagonalProposalCrossesRatio() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let current = policy.windowFrameSize(forCanvasSize: guest)
        let widthAxis = policy.resizeAxis(
            proposedFrameSize: PlayerWindowSize(width: current.width + 120, height: current.height + 20),
            currentFrameSize: current
        )
        let laterProposal = PlayerWindowSize(width: current.width + 24, height: current.height + 220)

        let locked = policy.resizedFrameSize(
            proposedFrameSize: laterProposal,
            currentFrameSize: current,
            drivenBy: widthAxis
        )
        let unlocked = policy.resizedFrameSize(
            proposedFrameSize: laterProposal,
            currentFrameSize: current
        )

        XCTAssertEqual(widthAxis, .width)
        XCTAssertEqual(locked.width, laterProposal.width, accuracy: 0.0001)
        XCTAssertNotEqual(locked.width, unlocked.width, accuracy: 0.0001)
        XCTAssertEqual(
            policy.canvasSize(forWindowFrameSize: locked).width
                / policy.canvasSize(forWindowFrameSize: locked).height,
            policy.guestAspectRatio,
            accuracy: 0.0001
        )
    }

    func testLockedAxesStayMonotonicAcrossEightDiagonalResizeDirections() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let current = policy.windowFrameSize(forCanvasSize: guest)
        let widthDrivenProposals = [
            PlayerWindowSize(width: current.width + 8, height: current.height + 160),
            PlayerWindowSize(width: current.width + 24, height: current.height + 40),
            PlayerWindowSize(width: current.width + 40, height: current.height + 180),
            PlayerWindowSize(width: current.width + 56, height: current.height + 60),
            PlayerWindowSize(width: current.width + 72, height: current.height + 200),
            PlayerWindowSize(width: current.width + 88, height: current.height + 80),
            PlayerWindowSize(width: current.width + 104, height: current.height + 220),
            PlayerWindowSize(width: current.width + 120, height: current.height + 100)
        ]
        let heightDrivenProposals = [
            PlayerWindowSize(width: current.width + 160, height: current.height + 8),
            PlayerWindowSize(width: current.width + 40, height: current.height + 24),
            PlayerWindowSize(width: current.width + 180, height: current.height + 40),
            PlayerWindowSize(width: current.width + 60, height: current.height + 56),
            PlayerWindowSize(width: current.width + 200, height: current.height + 72),
            PlayerWindowSize(width: current.width + 80, height: current.height + 88),
            PlayerWindowSize(width: current.width + 220, height: current.height + 104),
            PlayerWindowSize(width: current.width + 100, height: current.height + 120)
        ]

        let widthResults = widthDrivenProposals.map {
            policy.resizedFrameSize(
                proposedFrameSize: $0,
                currentFrameSize: current,
                drivenBy: .width
            ).width
        }
        let heightResults = heightDrivenProposals.map {
            policy.resizedFrameSize(
                proposedFrameSize: $0,
                currentFrameSize: current,
                drivenBy: .height
            ).height
        }

        zip(widthResults, widthResults.dropFirst()).forEach {
            XCTAssertLessThanOrEqual($0.0, $0.1)
        }
        zip(heightResults, heightResults.dropFirst()).forEach {
            XCTAssertLessThanOrEqual($0.0, $0.1)
        }
    }

    func testLockedAxisFollowsBacktrackingWithoutChangingIntent() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let current = policy.windowFrameSize(forCanvasSize: guest)
        let proposals = [
            PlayerWindowSize(width: current.width + 120, height: current.height + 30),
            PlayerWindowSize(width: current.width + 64, height: current.height + 180),
            PlayerWindowSize(width: current.width + 92, height: current.height + 12)
        ]

        let results = proposals.map {
            policy.resizedFrameSize(
                proposedFrameSize: $0,
                currentFrameSize: current,
                drivenBy: .width
            )
        }

        zip(proposals, results).forEach { proposal, result in
            XCTAssertEqual(result.width, proposal.width, accuracy: 0.0001)
            XCTAssertEqual(
                policy.canvasSize(forWindowFrameSize: result).width
                    / policy.canvasSize(forWindowFrameSize: result).height,
                policy.guestAspectRatio,
                accuracy: 0.0001
            )
        }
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

    func testFittingRestoredWideFrameRemovesHorizontalLetterboxSpace() {
        let policy = PlayerWindowGeometryPolicy(guestSize: guest, chrome: chrome)
        let oversizedContent = PlayerWindowSize(width: 2320, height: 1320)

        let fitted = policy.frameSizeFittingCanvas(oversizedContent)
        let canvas = policy.canvasSize(forWindowFrameSize: fitted)

        XCTAssertEqual(canvas.width, 2133.3333333, accuracy: 0.0001)
        XCTAssertEqual(canvas.height, 1200, accuracy: 0.0001)
        XCTAssertEqual(fitted.width, canvas.width, accuracy: 0.0001)
        XCTAssertEqual(fitted.height, 1320, accuracy: 0.0001)
        XCTAssertEqual(canvas.width / canvas.height, policy.guestAspectRatio, accuracy: 0.0001)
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

    func testPortraitMinimumContentSizeUsesGuestAspectAndMeasuredChrome() {
        let portraitGuest = PlayerWindowSize(width: 900, height: 1600)
        let portraitPolicy = PlayerWindowGeometryPolicy(
            guestSize: portraitGuest,
            chrome: chrome
        )

        XCTAssertEqual(portraitPolicy.minimumContentSize.width, 320, accuracy: 0.0001)
        XCTAssertEqual(portraitPolicy.minimumContentSize.height, 689, accuracy: 1)
        XCTAssertEqual(
            portraitPolicy.canvasSize(forWindowFrameSize: portraitPolicy.minimumContentSize).width
                / portraitPolicy.canvasSize(forWindowFrameSize: portraitPolicy.minimumContentSize).height,
            portraitPolicy.guestAspectRatio,
            accuracy: 0.0001
        )
    }

    func testScreenBoundCanCapMinimumWithoutBreakingPortraitAspect() {
        let portraitGuest = PlayerWindowSize(width: 900, height: 1600)
        let policy = PlayerWindowGeometryPolicy(
            guestSize: portraitGuest,
            chrome: chrome,
            maximumCanvasSize: PlayerWindowSize(width: 280, height: 500)
        )

        XCTAssertEqual(policy.minimumCanvasSize, policy.maximumCanvasSize)
        XCTAssertEqual(policy.minimumContentSize.width, 280, accuracy: 0.0001)
        XCTAssertEqual(policy.minimumContentSize.height, 617.7777778, accuracy: 0.0001)
        XCTAssertEqual(
            policy.minimumContentSize.width / (policy.minimumContentSize.height - chrome.vertical),
            policy.guestAspectRatio,
            accuracy: 0.0001
        )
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

    func testOrientationMemoryRoundTripAndLatestUserResizeWin() throws {
        var memory = PlayerWindowOrientationSizeMemory()
        let portrait = PlayerWindowSize(width: 900, height: 1600)
        let sameAspectLandscape = PlayerWindowSize(width: 1920, height: 1080)

        memory.remember(guestSize: guest, canvasWidth: 1440)
        memory.remember(guestSize: portrait, canvasWidth: 500)

        // Returning to landscape restores the width from before the rotation,
        // while a same-aspect density change resolves to the same entry.
        XCTAssertEqual(try XCTUnwrap(memory.rememberedCanvasWidth(for: guest)), 1440, accuracy: 0.0001)
        XCTAssertEqual(
            try XCTUnwrap(memory.rememberedCanvasWidth(for: sameAspectLandscape)),
            1440,
            accuracy: 0.0001
        )

        // A completed user resize replaces the previous width for that aspect.
        memory.remember(guestSize: sameAspectLandscape, canvasWidth: 1200)
        XCTAssertEqual(try XCTUnwrap(memory.rememberedCanvasWidth(for: guest)), 1200, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(memory.rememberedCanvasWidth(for: portrait)), 500, accuracy: 0.0001)
    }

    func testOrientationMemoryClampsToAChangedSmallerScreen() throws {
        var memory = PlayerWindowOrientationSizeMemory()
        memory.remember(guestSize: guest, canvasWidth: 1600)

        let smallerScreenPolicy = PlayerWindowGeometryPolicy(
            guestSize: guest,
            chrome: chrome,
            maximumCanvasSize: PlayerWindowSize(width: 1000, height: 600)
        )
        let restored = try XCTUnwrap(
            memory.rememberedCanvasSize(for: guest, constrainedBy: smallerScreenPolicy)
        )

        XCTAssertEqual(restored.width, 1000, accuracy: 0.0001)
        XCTAssertEqual(restored.height, 562.5, accuracy: 0.0001)
        XCTAssertEqual(restored.width / restored.height, guest.width / guest.height, accuracy: 0.0001)
    }

    func testOrientationMemoryIsBoundedAndResetOnDetach() {
        var memory = PlayerWindowOrientationSizeMemory(capacity: 2)
        let portrait = PlayerWindowSize(width: 900, height: 1600)
        let square = PlayerWindowSize(width: 1000, height: 1000)

        memory.remember(guestSize: guest, canvasWidth: 1440)
        memory.remember(guestSize: portrait, canvasWidth: 500)
        memory.remember(guestSize: square, canvasWidth: 700)

        XCTAssertNil(memory.rememberedCanvasWidth(for: guest))
        XCTAssertEqual(memory.rememberedCanvasWidth(for: portrait) ?? -1, 500, accuracy: 0.0001)
        XCTAssertEqual(memory.rememberedCanvasWidth(for: square) ?? -1, 700, accuracy: 0.0001)

        // Detaching a player clears its instance-owned orientation state.
        memory.reset()
        XCTAssertNil(memory.rememberedCanvasWidth(for: portrait))
        XCTAssertNil(memory.rememberedCanvasWidth(for: square))
    }
}
