import XCTest
import Foundation
@testable import EmulatorPlatform

final class DisplayCaptureCadenceTests: XCTestCase {
    func testNativeRequestUsesThePlayerWindowScreenOnly() {
        let snapshot = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: 240,
            windowMaximumFPS: 120
        )

        XCTAssertEqual(snapshot.guestTargetFPS, 240)
        XCTAssertEqual(snapshot.windowMaximumFPS, 120)
        XCTAssertEqual(snapshot.nativeRequestFPS, 120)
        XCTAssertEqual(snapshot.compatCaptureFPS, 60)
    }

    func testUnrelatedConnectedScreenDoesNotEnterPerWindowPolicy() {
        let windowSnapshot = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: 240,
            windowMaximumFPS: 120
        )

        // The policy accepts one window-screen limit. A separate connected
        // 60 Hz display is intentionally not supplied and cannot reduce this
        // player's native request cadence.
        XCTAssertEqual(windowSnapshot.nativeRequestFPS, 120)
    }

    func testMissingOrInvalidWindowLimitUsesConservativeNativeFallback() {
        for invalidLimit in [Int?(nil), .some(0), .some(-1)] {
            let snapshot = DisplayFrameRatePolicy.snapshot(
                guestTargetFPS: 240,
                windowMaximumFPS: invalidLimit
            )
            XCTAssertNil(snapshot.windowMaximumFPS)
            XCTAssertEqual(snapshot.nativeRequestFPS, 60)
        }
    }

    func testGuestTargetIsIndependentFromNativeRequestAndCompatCapture() {
        let snapshot = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: 999,
            windowMaximumFPS: 60
        )

        XCTAssertEqual(snapshot.guestTargetFPS, 240)
        XCTAssertEqual(snapshot.nativeRequestFPS, 60)
        XCTAssertEqual(snapshot.compatCaptureFPS, 60)
    }

    func testHighScreenLimitIsBoundedWithoutClaimingPhysicalScanout() {
        let snapshot = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: 240,
            windowMaximumFPS: 480
        )

        XCTAssertEqual(snapshot.windowMaximumFPS, 240)
        XCTAssertEqual(snapshot.nativeRequestFPS, 240)
        XCTAssertEqual(snapshot.guestTargetFPS, 240)
    }

    func testHolderDeduplicatesEquivalentScreenUpdates() {
        let cadence = DisplayCaptureCadence(
            guestTargetFPS: 240,
            windowMaximumFPS: 120
        )

        XCTAssertFalse(cadence.update(windowMaximumFPS: 120))
        XCTAssertTrue(cadence.update(windowMaximumFPS: 60))
        XCTAssertEqual(cadence.snapshot().nativeRequestFPS, 60)
        XCTAssertFalse(cadence.update(windowMaximumFPS: 60))
    }

    func testHolderKeepsGuestTargetWhenWindowMovesBetweenScreens() {
        let cadence = DisplayCaptureCadence(
            guestTargetFPS: 240,
            windowMaximumFPS: 60
        )

        XCTAssertEqual(cadence.snapshot().guestTargetFPS, 240)
        XCTAssertTrue(cadence.update(windowMaximumFPS: 120))

        let moved = cadence.snapshot()
        XCTAssertEqual(moved.guestTargetFPS, 240)
        XCTAssertEqual(moved.windowMaximumFPS, 120)
        XCTAssertEqual(moved.nativeRequestFPS, 120)
    }

    func testHolderSnapshotIsConsistentUnderConcurrentUpdates() {
        let cadence = DisplayCaptureCadence(
            guestTargetFPS: 240,
            windowMaximumFPS: 60
        )
        let validSnapshots = Set([
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: 60),
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: 120),
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: 240),
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: nil)
        ])
        let lock = NSLock()
        var observed = [DisplayFrameRateSnapshot]()
        observed.reserveCapacity(1_000)

        DispatchQueue.concurrentPerform(iterations: 1_000) { index in
            if index.isMultiple(of: 3) {
                _ = cadence.update(windowMaximumFPS: [60, 120, 240, nil][index % 4])
            }
            let snapshot = cadence.snapshot()
            lock.lock()
            observed.append(snapshot)
            lock.unlock()
        }

        XCTAssertEqual(observed.count, 1_000)
        XCTAssertTrue(observed.allSatisfy(validSnapshots.contains))
    }
}
