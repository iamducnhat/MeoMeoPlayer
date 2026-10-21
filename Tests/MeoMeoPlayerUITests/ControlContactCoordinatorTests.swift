import XCTest
@testable import OrbitApp
import EmulatorCore
import EmulatorPlatform

@MainActor
final class ControlContactCoordinatorTests: XCTestCase {
    func testProfileMappingsAndMacrosUseDisjointPhysicalSlots() {
        let bindings = Array("abcdefghij").map { key in
            HostControlBinding(
                label: "Hold \(key)",
                trigger: .keyboard,
                triggerValue: String(key),
                action: .hold
            )
        }
        let profile = HostControlProfile(name: "Full mapping", bindings: bindings)
        let coordinator = ControlContactCoordinator()
        coordinator.sync(profile: profile.coreProfile)

        let mappingIDs = coordinator.allocations.compactMap { owner, physicalID -> Int? in
            guard case .mapping = owner else { return nil }
            return physicalID
        }
        XCTAssertEqual(Set(mappingIDs), Set(ControlContactID.mappingRange))
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), ControlContactID.macroRange.lowerBound)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 1), ControlContactID.macroRange.upperBound)
        XCTAssertNil(coordinator.acquireMacro(logicalID: 2), "the third macro must fail instead of reusing a mapping slot")
    }

    func testReleasingOneOwnerDoesNotReleaseAnotherOwner() {
        let coordinator = ControlContactCoordinator()
        let mappingID = UUID()
        XCTAssertEqual(coordinator.acquireMapping(mappingID), ControlContactID.mappingRange.lowerBound)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), ControlContactID.macroRange.lowerBound)

        coordinator.releaseMapping(mappingID)

        XCTAssertNil(coordinator.allocations[.mapping(mappingID)])
        XCTAssertEqual(coordinator.allocations[.macro(0)], ControlContactID.macroRange.lowerBound)
    }

    func testWideMacroLogicalIDsMapToPhysicalSlotsAndRespectActiveLimit() {
        let coordinator = ControlContactCoordinator()

        XCTAssertEqual(coordinator.acquireMacro(logicalID: 1_024), ControlContactID.macroRange.lowerBound)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), ControlContactID.macroRange.upperBound)
        XCTAssertNil(coordinator.acquireMacro(logicalID: 1_025))
        XCTAssertEqual(coordinator.activeContactCount, 2)

        for logicalID in 1...8 {
            XCTAssertNotNil(coordinator.acquireMacro(logicalID: logicalID))
        }
        XCTAssertEqual(coordinator.activeContactCount, ControlContactAllocator.defaultMaximumActiveContacts)
        XCTAssertNil(coordinator.acquireMacro(logicalID: 9), "the eleventh active contact must be rejected")

        coordinator.releaseMacro(logicalID: 1_024)
        XCTAssertEqual(coordinator.activeContactCount, ControlContactAllocator.defaultMaximumActiveContacts - 1)
        XCTAssertNotNil(coordinator.acquireMacro(logicalID: 9))
    }

    func testPlannerAndManualContactsConsumeMacroBudgetAndAvoidLivePlannerIDs() {
        let coordinator = ControlContactCoordinator()
        coordinator.updatePlannerActiveContacts([14, 15])
        XCTAssertEqual(coordinator.activeContactCount, 2)

        let macroID = coordinator.acquireMacro(logicalID: 77)
        XCTAssertNotNil(macroID)
        XCTAssertFalse([14, 15].contains(macroID ?? -1))

        XCTAssertTrue(coordinator.setManualContact(ControlContactID.manualPrimary, active: true))
        XCTAssertEqual(coordinator.activeContactCount, 4)
        XCTAssertTrue(coordinator.setManualContact(ControlContactID.manualPrimary, active: false))
        XCTAssertEqual(coordinator.activeContactCount, 3)
    }

    func testTenActiveMappingsRejectAnotherManualContact() {
        let coordinator = ControlContactCoordinator()
        for _ in 0..<10 {
            XCTAssertNotNil(coordinator.acquireMapping(UUID()))
        }

        XCTAssertEqual(coordinator.activeContactCount, 10)
        XCTAssertFalse(coordinator.setManualContact(ControlContactID.manualPrimary, active: true))
        XCTAssertFalse(coordinator.setManualContact(ControlContactID.manualPrimary, active: true))
        XCTAssertEqual(coordinator.activeContactCount, 10)
    }

    func testNineActiveMappingsRejectPinchAtomicallyAndReleaseTogether() {
        let coordinator = ControlContactCoordinator()
        var mappingIDs: [UUID] = []
        for _ in 0..<9 {
            let id = UUID()
            mappingIDs.append(id)
            XCTAssertNotNil(coordinator.acquireMapping(id))
        }

        XCTAssertEqual(coordinator.activeContactCount, 9)
        XCTAssertFalse(coordinator.setManualContacts(
            [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
            active: true
        ))
        XCTAssertEqual(coordinator.activeContactCount, 9)

        coordinator.releaseMapping(mappingIDs[0])
        XCTAssertEqual(coordinator.activeContactCount, 8)
        XCTAssertTrue(coordinator.setManualContacts(
            [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
            active: true
        ))
        XCTAssertEqual(coordinator.activeContactCount, 10)
        XCTAssertTrue(coordinator.setManualContacts(
            [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
            active: false
        ))
        XCTAssertEqual(coordinator.activeContactCount, 8)
    }

    func testPlannerAdmissionRejectsOverCapacityWithoutEmittingOrChangingCandidate() {
        let manual = [TouchPoint(identifier: 0, x: 100, y: 200, pressure: 1)]
        let ninePlanner = (1...9).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        let accepted = AndroidTouchFrameAdmission.batches(
            manual: manual,
            planner: ninePlanner,
            released: []
        )
        XCTAssertEqual(accepted?.count, 1)
        XCTAssertEqual(accepted?.first?.count, 10)

        // Adding the tenth planner contact would require eleven active
        // points. Admission is pure, so the caller can leave its committed
        // planner table and coordinator untouched and retry on a later key
        // event instead of stranding the new contact.
        let tenPlanner = (1...10).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        XCTAssertNil(AndroidTouchFrameAdmission.batches(
            manual: manual,
            planner: tenPlanner,
            released: []
        ))

        // The rejected candidate must not replace the committed nine-contact
        // planner table. A subsequent mouse-up can therefore still release
        // its physical ID alongside the old planner state.
        let mouseUp = try! XCTUnwrap(AndroidTouchFrameAdmission.batches(
            manual: [],
            planner: ninePlanner,
            released: [TouchPoint(identifier: 0, x: 100, y: 200, pressure: 0)]
        ))
        XCTAssertTrue(mouseUp.flatMap { $0 }.contains {
            $0.identifier == 0 && $0.pressure == 0
        })
    }

    func testPlannerAdmissionSendsReleasesInSeparateBoundedFrames() {
        let previousIDs = Set(0...11)
        let manual = [TouchPoint(identifier: 0, x: 10, y: 10, pressure: 1)]
        let activePlanner = (1...9).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        let released = [
            TouchPoint(identifier: 10, x: 100, y: 100, pressure: 0),
            TouchPoint(identifier: 11, x: 110, y: 110, pressure: 0)
        ]
        let frames = try! XCTUnwrap(AndroidTouchFrameAdmission.batches(
            manual: manual,
            planner: activePlanner,
            released: released
        ))

        XCTAssertTrue(frames.allSatisfy { $0.count <= ControlContactAllocator.defaultMaximumActiveContacts })
        XCTAssertEqual(
            Set(frames.first!.filter { $0.pressure == 0 }.map(\.identifier)),
            Set([10, 11])
        )

        var guestIDs = previousIDs
        for frame in frames {
            for point in frame {
                if point.pressure > 0 { guestIDs.insert(point.identifier) }
                else { guestIDs.remove(point.identifier) }
            }
        }
        XCTAssertEqual(guestIDs, Set(0...9))
    }

    func testRejectedPlannerAdmissionDoesNotStrandPinchRelease() {
        let pinch = [
            TouchPoint(identifier: ControlContactID.pinchFirst, x: 20, y: 20, pressure: 1),
            TouchPoint(identifier: ControlContactID.pinchSecond, x: 40, y: 20, pressure: 1)
        ]
        let eightPlanner = (4...11).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        let ninePlanner = (4...12).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        XCTAssertNotNil(AndroidTouchFrameAdmission.batches(
            manual: pinch,
            planner: eightPlanner,
            released: []
        ))
        XCTAssertNil(AndroidTouchFrameAdmission.batches(
            manual: pinch,
            planner: ninePlanner,
            released: []
        ))

        let pinchEnd = try! XCTUnwrap(AndroidTouchFrameAdmission.batches(
            manual: [],
            planner: eightPlanner,
            released: pinch.map {
                TouchPoint(identifier: $0.identifier, x: $0.x, y: $0.y, pressure: 0)
            }
        ))
        let releasedIDs = Set(pinchEnd.flatMap { $0 }.filter { $0.pressure == 0 }.map(\.identifier))
        XCTAssertEqual(
            releasedIDs,
            Set([ControlContactID.pinchFirst, ControlContactID.pinchSecond])
        )
        XCTAssertTrue(pinchEnd.allSatisfy { $0.count <= ControlContactAllocator.defaultMaximumActiveContacts })
    }
}
