import XCTest
@testable import OrbitApp
import EmulatorCore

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
}
