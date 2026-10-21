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
}
