import XCTest
@testable import OrbitApp

final class AndroidMetalPresentationVisibilityTests: XCTestCase {
    func testGeometryMetricsRejectsNonFiniteValuesAndDeduplicatesOrder() {
        var state = AndroidMetalGeometryMetricsState()
        state.beginGeneration(7)

        let drawable = CGSize(width: 1_600, height: 900)
        let bounds = CGRect(x: 0, y: 0, width: 1_600, height: 900)
        let frame = CGRect(x: 40, y: 50, width: 1_720, height: 1_020)
        let content = CGRect(x: 40, y: 86, width: 1_720, height: 984)

        XCTAssertTrue(
            state.record(
                drawableSize: drawable,
                viewBounds: bounds,
                windowFrame: frame,
                contentRect: content,
                inLiveResize: false,
                generation: 7
            )
        )
        XCTAssertTrue(
            state.record(
                drawableSize: drawable,
                viewBounds: bounds,
                windowFrame: frame,
                contentRect: content,
                inLiveResize: false,
                generation: 7
            )
        )
        XCTAssertFalse(
            state.record(
                drawableSize: CGSize(width: CGFloat.nan, height: 900),
                viewBounds: bounds,
                windowFrame: frame,
                contentRect: content,
                inLiveResize: false,
                generation: 7
            )
        )

        let snapshot = state.snapshot
        XCTAssertEqual(snapshot.generation, 7)
        XCTAssertEqual(snapshot.geometryChangeCount, 1)
        XCTAssertEqual(snapshot.drawableSize?.width, 1_600)
        XCTAssertEqual(snapshot.viewBounds?.height, 900)
        XCTAssertEqual(snapshot.windowFrame?.width, 1_720)
        XCTAssertEqual(snapshot.contentRect?.height, 984)
    }

    func testGeometryMetricsFenceGenerationsAndCountLiveResizeTransitionsInOrder() {
        var state = AndroidMetalGeometryMetricsState()
        state.beginGeneration(11)
        let drawable = CGSize(width: 1_600, height: 900)
        let bounds = CGRect(x: 0, y: 0, width: 1_600, height: 900)
        let frame = CGRect(x: 0, y: 0, width: 1_700, height: 1_000)
        let content = CGRect(x: 0, y: 36, width: 1_700, height: 964)

        XCTAssertTrue(
            state.record(
                drawableSize: drawable,
                viewBounds: bounds,
                windowFrame: frame,
                contentRect: content,
                inLiveResize: false,
                generation: 11
            )
        )
        XCTAssertTrue(
            state.record(
                drawableSize: CGSize(width: 1_620, height: 910),
                viewBounds: CGRect(x: 0, y: 0, width: 1_620, height: 910),
                windowFrame: frame,
                contentRect: content,
                inLiveResize: true,
                generation: 11
            )
        )
        XCTAssertTrue(
            state.record(
                drawableSize: CGSize(width: 1_630, height: 920),
                viewBounds: CGRect(x: 0, y: 0, width: 1_630, height: 920),
                windowFrame: frame,
                contentRect: content,
                inLiveResize: false,
                generation: 11
            )
        )
        XCTAssertFalse(
            state.record(
                drawableSize: drawable,
                viewBounds: bounds,
                windowFrame: frame,
                contentRect: content,
                inLiveResize: true,
                generation: 10
            )
        )

        let completed = state.snapshot
        XCTAssertEqual(completed.generation, 11)
        XCTAssertEqual(completed.liveResizeBeginCount, 1)
        XCTAssertEqual(completed.liveResizeEndCount, 1)
        XCTAssertEqual(completed.geometryChangeCount, 3)
        XCTAssertEqual(completed.drawableSize?.width, 1_630)

        state.beginGeneration(12)
        let next = state.snapshot
        XCTAssertEqual(next.generation, 12)
        XCTAssertEqual(next.liveResizeBeginCount, 0)
        XCTAssertEqual(next.liveResizeEndCount, 0)
        XCTAssertEqual(next.geometryChangeCount, 0)
        XCTAssertNil(next.drawableSize)
    }

    func testAttachedWindowThatIsVisibleAllowsPresentation() {
        let state = AndroidMetalPresentationVisibility.resolve(
            attached: true,
            applicationVisible: true,
            windowVisible: true,
            windowOcclusionVisible: true,
            windowMiniaturized: false,
            viewHidden: false
        )

        XCTAssertEqual(state, .visible)
        XCTAssertTrue(state.allowsPresentation)
    }

    func testFullyOccludedWindowStopsPresentationButKeepsSurfaceAttached() {
        let state = AndroidMetalPresentationVisibility.resolve(
            attached: true,
            applicationVisible: true,
            windowVisible: true,
            windowOcclusionVisible: false,
            windowMiniaturized: false,
            viewHidden: false
        )

        XCTAssertEqual(state, .occluded)
        XCTAssertFalse(state.allowsPresentation)
    }

    func testHiddenAndMinimizedStatesDoNotStartTheUploadWorker() {
        let hidden = AndroidMetalPresentationVisibility.resolve(
            attached: true,
            applicationVisible: false,
            windowVisible: true,
            windowOcclusionVisible: true,
            windowMiniaturized: false,
            viewHidden: false
        )
        let minimized = AndroidMetalPresentationVisibility.resolve(
            attached: true,
            applicationVisible: true,
            windowVisible: true,
            windowOcclusionVisible: true,
            windowMiniaturized: true,
            viewHidden: false
        )

        XCTAssertEqual(hidden, .hidden)
        XCTAssertEqual(minimized, .minimized)
        XCTAssertFalse(hidden.allowsPresentation)
        XCTAssertFalse(minimized.allowsPresentation)
    }

    func testDetachedSurfaceDoesNotTreatAStaleWindowObservationAsVisible() {
        let state = AndroidMetalPresentationVisibility.resolve(
            attached: false,
            applicationVisible: true,
            windowVisible: true,
            windowOcclusionVisible: true,
            windowMiniaturized: false,
            viewHidden: false
        )

        XCTAssertEqual(state, .detached)
        XCTAssertFalse(state.allowsPresentation)
    }
}
