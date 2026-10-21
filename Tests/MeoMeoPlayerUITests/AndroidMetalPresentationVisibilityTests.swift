import XCTest
@testable import OrbitApp

final class AndroidMetalPresentationVisibilityTests: XCTestCase {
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
