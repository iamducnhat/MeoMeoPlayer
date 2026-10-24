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

        XCTAssertEqual(snapshot.windowMaximumFPS, 480)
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

    func testHolderUpdatesGuestTargetWithoutChangingWindowLimit() {
        let cadence = DisplayCaptureCadence(
            guestTargetFPS: 240,
            windowMaximumFPS: 120
        )

        XCTAssertTrue(cadence.update(guestTargetFPS: 60))
        let updated = cadence.snapshot()
        XCTAssertEqual(updated.guestTargetFPS, 60)
        XCTAssertEqual(updated.windowMaximumFPS, 120)
        XCTAssertEqual(updated.nativeRequestFPS, 60)
        XCTAssertEqual(updated.compatCaptureFPS, 60)
    }

    func testHolderSnapshotIsConsistentUnderConcurrentUpdates() {
        let cadence = DisplayCaptureCadence(
            guestTargetFPS: 240,
            windowMaximumFPS: 60
        )
        let validSnapshots = [
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: 60),
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: 120),
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: 240),
            DisplayFrameRatePolicy.snapshot(guestTargetFPS: 240, windowMaximumFPS: nil)
        ]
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
        XCTAssertTrue(observed.allSatisfy { snapshot in
            validSnapshots.contains(snapshot)
        })
    }

    func testNativeRequestTelemetryUsesActualRequestStartSpan() {
        let cadence = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: 240,
            windowMaximumFPS: 120
        )
        let telemetry = IOSurfaceRequestTelemetry(
            metricsGeneration: "test-generation",
            initialCadence: cadence
        )

        telemetry.recordRequestStart(at: 10.0, cadence: cadence)
        telemetry.recordEmptyResponse()
        telemetry.recordRequestStart(at: 10.01, cadence: cadence)
        telemetry.recordFrameResponse()
        telemetry.recordRequestStart(at: 10.02, cadence: cadence)
        telemetry.recordFrameResponse()

        let snapshot = telemetry.snapshot()
        XCTAssertEqual(snapshot.metricsGeneration, "test-generation")
        XCTAssertEqual(snapshot.guestTargetFPS, 240)
        XCTAssertEqual(snapshot.windowMaximumFPS, 120)
        XCTAssertEqual(snapshot.nativeRequestTargetFPS, 120)
        XCTAssertEqual(snapshot.compatCaptureFPS, 60)
        XCTAssertEqual(snapshot.nativeRequestCount, 3)
        XCTAssertEqual(snapshot.nativeEmptyResponseCount, 1)
        XCTAssertEqual(snapshot.nativeFrameResponseCount, 2)
        XCTAssertEqual(snapshot.firstNativeRequestStartUptimeSeconds, 10.0)
        XCTAssertEqual(snapshot.latestNativeRequestStartUptimeSeconds, 10.02)
        XCTAssertEqual(snapshot.nativeRequestStartSpanSeconds ?? -1, 0.02, accuracy: 0.000_000_1)
        XCTAssertEqual(snapshot.nativeRequestStartSpanCount, 2)
        XCTAssertEqual(snapshot.nativeRequestHz ?? -1, 100, accuracy: 0.000_001)
    }

    func testNativeRequestTelemetryKeepsWindowCapabilityMetadataAboveGuestCeiling() {
        let cadence = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: 240,
            windowMaximumFPS: 480
        )
        let telemetry = IOSurfaceRequestTelemetry(initialCadence: cadence)

        telemetry.recordRequestStart(at: 42.0, cadence: cadence)

        let snapshot = telemetry.snapshot()
        XCTAssertEqual(snapshot.windowMaximumFPS, 480)
        XCTAssertEqual(snapshot.nativeRequestTargetFPS, 240)
    }
}
