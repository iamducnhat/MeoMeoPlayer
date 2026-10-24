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
}
