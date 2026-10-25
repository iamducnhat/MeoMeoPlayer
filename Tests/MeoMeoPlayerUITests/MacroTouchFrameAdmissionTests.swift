import XCTest
@testable import OrbitApp
import EmulatorCore
import EmulatorPlatform

final class MacroTouchFrameAdmissionTests: XCTestCase {
    func testTwoFingerDownMoveAndReleasePreservesTheOtherContact() throws {
        let first = TouchPoint(identifier: 2, x: 100, y: 200)
        let second = TouchPoint(identifier: 7, x: 800, y: 900)

        XCTAssertEqual(
            try XCTUnwrap(MacroTouchFrameAdmission.batches(active: [first])),
            [[first]]
        )

        var active = [first.identifier: first, second.identifier: second]
        let twoFingerDown = try XCTUnwrap(
            MacroTouchFrameAdmission.batches(active: Array(active.values))
        )
        XCTAssertEqual(twoFingerDown.count, 1)
        XCTAssertEqual(Set(twoFingerDown[0].map(\.identifier)), Set([2, 7]))

        let movedFirst = TouchPoint(identifier: first.identifier, x: 130, y: 240)
        active[first.identifier] = movedFirst
        let twoFingerMove = try XCTUnwrap(
            MacroTouchFrameAdmission.batches(active: Array(active.values))
        )
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: twoFingerMove[0].map { ($0.identifier, $0) }),
            active
        )

        active.removeValue(forKey: first.identifier)
        let releaseFirst = TouchPoint(
            identifier: first.identifier,
            x: movedFirst.x,
            y: movedFirst.y,
            pressure: 0
        )
        let afterFirstRelease = try XCTUnwrap(
            MacroTouchFrameAdmission.batches(
                active: Array(active.values),
                released: [releaseFirst]
            )
        )
        XCTAssertEqual(afterFirstRelease.count, 2)
        XCTAssertEqual(afterFirstRelease[0], [releaseFirst])
        XCTAssertEqual(afterFirstRelease[1], [second])

        active.removeValue(forKey: second.identifier)
        let releaseSecond = TouchPoint(
            identifier: second.identifier,
            x: second.x,
            y: second.y,
            pressure: 0
        )
        let afterSecondRelease = try XCTUnwrap(
            MacroTouchFrameAdmission.batches(
                active: Array(active.values),
                released: [releaseSecond]
            )
        )
        XCTAssertEqual(afterSecondRelease, [[releaseSecond]])
    }

    func testCleanupReleasesEveryActiveContactInOneBoundedFrame() throws {
        let active = (0..<ControlContactAllocator.defaultMaximumActiveContacts).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 20)
        }
        let releases = active.map {
            TouchPoint(identifier: $0.identifier, x: $0.x, y: $0.y, pressure: 0)
        }

        let frames = try XCTUnwrap(
            MacroTouchFrameAdmission.batches(active: [], released: releases)
        )
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0], releases)
        XCTAssertTrue(frames.allSatisfy { $0.count <= ControlContactAllocator.defaultMaximumActiveContacts })
        XCTAssertTrue(frames.flatMap { $0 }.allSatisfy { $0.pressure == 0 })
    }

    func testCancellationReleasesAllHeldFingersTogether() throws {
        let held = [
            TouchPoint(identifier: 3, x: 320, y: 640),
            TouchPoint(identifier: 9, x: 960, y: 640)
        ]
        let releases = held.map {
            TouchPoint(identifier: $0.identifier, x: $0.x, y: $0.y, pressure: 0)
        }

        let frames = try XCTUnwrap(
            MacroTouchFrameAdmission.batches(active: [], released: releases)
        )
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(Set(frames[0].map(\.identifier)), Set([3, 9]))
        XCTAssertTrue(frames[0].allSatisfy { $0.pressure == 0 })
    }

    func testAdmissionRejectsEleventhMacroContactAndInvalidTransitions() {
        let tenContacts = (0..<ControlContactAllocator.defaultMaximumActiveContacts).map {
            TouchPoint(identifier: $0, x: $0, y: $0)
        }
        let elevenContacts = tenContacts + [TouchPoint(identifier: 10, x: 10, y: 10)]

        XCTAssertNil(MacroTouchFrameAdmission.batches(active: elevenContacts))
        XCTAssertNil(
            MacroTouchFrameAdmission.batches(
                active: [TouchPoint(identifier: 1, x: 1, y: 1, pressure: 0)]
            )
        )
        XCTAssertNil(
            MacroTouchFrameAdmission.batches(
                active: [],
                released: [TouchPoint(identifier: 1, x: 1, y: 1)]
            )
        )
    }

    func testSecondFrameFailureRetainsCommittedAndCandidateContactsForCleanup() throws {
        let committedPoint = try MacroPoint(x: 0.2, y: 0.3)
        let candidatePoint = try MacroPoint(x: 0.8, y: 0.7)
        let committed: [Int: MacroTouchFrameDelivery.ActiveTouch] = [
            11: (physicalID: 2, point: committedPoint)
        ]
        let candidate: [Int: MacroTouchFrameDelivery.ActiveTouch] = [
            22: (physicalID: 7, point: candidatePoint)
        ]
        let release = TouchPoint(identifier: 2, x: 200, y: 300, pressure: 0)
        var delivery = MacroTouchFrameDelivery()
        var attemptedFrames: [[TouchPoint]] = []
        var acceptedFrames: [[TouchPoint]] = []

        let delivered = delivery.send(
            active: candidate,
            committed: committed,
            released: [release],
            pixelPoint: { point in
                (x: Int((point.x * 1_000).rounded()), y: Int((point.y * 1_000).rounded()))
            },
            sendFrame: { frame in
                attemptedFrames.append(frame)
                guard attemptedFrames.count == 1 else { return false }
                acceptedFrames.append(frame)
                return true
            }
        )

        XCTAssertFalse(delivered)
        XCTAssertEqual(attemptedFrames, [
            [release],
            [TouchPoint(identifier: 7, x: 800, y: 700)]
        ])
        XCTAssertEqual(acceptedFrames, [[release]])
        XCTAssertEqual(delivery.recoveryTouches[11]?.physicalID, 2)
        XCTAssertEqual(delivery.recoveryTouches[22]?.physicalID, 7)
        XCTAssertTrue(delivery.recoveryTouchPoints.isEmpty)
    }

    func testDigitalGesturePressureDoesNotRewriteManualMacroPressure() throws {
        let manualPoint = try MacroPoint(x: 0.2, y: 0.3)
        let gesturePoint = try MacroPoint(x: 0.8, y: 0.7)
        var delivery = MacroTouchFrameDelivery()
        var sent: [[TouchPoint]] = []

        XCTAssertTrue(delivery.send(
            active: [
                11: (physicalID: 2, point: manualPoint),
                22: (physicalID: 7, point: gesturePoint)
            ],
            committed: [:],
            released: [],
            pixelPoint: { point in
                (x: Int((point.x * 1_000).rounded()), y: Int((point.y * 1_000).rounded()))
            },
            sendFrame: { frame in
                sent.append(frame)
                return true
            },
            digitalActiveLogicalIDs: [22]
        ))

        let points = try XCTUnwrap(sent.first)
        XCTAssertEqual(points.first(where: { $0.identifier == 2 })?.pressure, 1)
        XCTAssertEqual(
            points.first(where: { $0.identifier == 7 })?.pressure,
            TouchPoint.digitalActivePressure
        )
    }
}
