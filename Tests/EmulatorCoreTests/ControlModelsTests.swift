import XCTest
@testable import EmulatorCore

final class ControlModelsTests: XCTestCase {
    func testControlPlanFailuresProvideStableUserMessages() {
        XCTAssertTrue(
            ControlPlanFailure.contactCapacityExceeded(requested: 11, maximum: 10)
                .userMessage
                .contains("11 simultaneous contacts")
        )
        XCTAssertTrue(
            ControlPlanFailure.contactSlotUnavailable(.macro(1_024))
                .userMessage
                .contains("macro 1024")
        )
        XCTAssertTrue(ControlPlanFailure.inputDeliveryFailed.userMessage.contains("did not accept"))
    }

    func testGuestKeyReleasesOnKeyUpAndCancel() throws {
        let guestKey = try profile([
            binding(
                id: "10000000-0000-0000-0000-000000000003",
                label: "Guest Space",
                trigger: .key("space"),
                action: .guestKey("space")
            )
        ])
        var planner = try ControlPlanner(profile: guestKey)

        let down = planner.step(.keyDown("space"), at: 0)
        XCTAssertEqual(down.commands, [.keyDown("space")])
        XCTAssertEqual(planner.activeGuestKeys, ["space"])

        let repeatDown = planner.step(.keyDown("space"), at: 0.1)
        XCTAssertTrue(repeatDown.commands.isEmpty)
        XCTAssertEqual(planner.activeGuestKeys, ["space"])

        let up = planner.step(.keyUp("space"), at: 0.2)
        XCTAssertEqual(up.commands, [.keyUp("space")])
        XCTAssertTrue(planner.isIdle)

        _ = planner.step(.keyDown("space"), at: 0.3)
        let cancelled = planner.step(.cancel, at: 0.4)
        XCTAssertEqual(cancelled.commands, [.keyUp("space")])
        XCTAssertTrue(planner.isIdle)
    }

    func testSystemKeyUsesOneNamedCommandAndDoesNotEmitReleaseOrCancelEvents() throws {
        let systemProfile = try profile([
            binding(
                id: "10000000-0000-0000-0000-000000000004",
                label: "Go back",
                trigger: .key("escape"),
                action: .systemKey(.goBack)
            )
        ])
        var planner = try ControlPlanner(profile: systemProfile)

        let down = planner.step(.keyDown("escape"), at: 0)
        XCTAssertEqual(down.commands, [.systemKey(.goBack)])
        XCTAssertTrue(planner.activeGuestKeys.isEmpty)

        let repeatDown = planner.step(.keyDown("escape"), at: 0.1)
        XCTAssertTrue(repeatDown.commands.isEmpty)

        let up = planner.step(.keyUp("escape"), at: 0.2)
        XCTAssertTrue(up.commands.isEmpty)
        XCTAssertTrue(planner.isIdle)

        _ = planner.step(.keyDown("escape"), at: 0.3)
        let cancelled = planner.step(.cancel, at: 0.4)
        XCTAssertTrue(cancelled.commands.isEmpty)
        XCTAssertTrue(planner.isIdle)
    }

    func testNativeTriggersCodableRequireMatchingActionsAndRejectDuplicates() throws {
        let scrollTrigger = try XCTUnwrap(try? JSONEncoder().encode(ControlTrigger.scroll))
        XCTAssertEqual(try JSONDecoder().decode(ControlTrigger.self, from: scrollTrigger), .scroll)
        let pinchTrigger = try XCTUnwrap(try? JSONEncoder().encode(ControlTrigger.pinch))
        XCTAssertEqual(try JSONDecoder().decode(ControlTrigger.self, from: pinchTrigger), .pinch)

        let scroll = binding(
            id: "10000000-0000-0000-0000-000000000005",
            label: "Native scroll",
            trigger: .scroll,
            action: .scroll(at: point(0.2, 0.3), deltaX: 0, deltaY: 120)
        )
        let pinch = binding(
            id: "10000000-0000-0000-0000-000000000006",
            label: "Native pinch",
            trigger: .pinch,
            action: .pinch(center: point(0.7, 0.4), radius: 0.1, scale: 1.2)
        )
        XCTAssertNoThrow(try profile([scroll, pinch]))

        let duplicate = binding(
            id: "10000000-0000-0000-0000-000000000007",
            label: "Second native scroll",
            trigger: .scroll,
            action: .scroll(at: point(0.8, 0.7), deltaX: 0, deltaY: 60)
        )
        XCTAssertThrowsError(try profile([scroll, duplicate])) { error in
            XCTAssertEqual(error as? ControlValidationError, .duplicateTrigger(.scroll))
        }

        let mismatched = binding(
            id: "10000000-0000-0000-0000-000000000008",
            label: "Mismatched native trigger",
            trigger: .scroll,
            action: .pinch(center: .center, radius: 0.1, scale: 1)
        )
        XCTAssertThrowsError(try profile([mismatched])) { error in
            guard case .invalidAction(let message) = error as? ControlValidationError else {
                return XCTFail("unexpected mismatch error: \(error)")
            }
            XCTAssertTrue(message.contains("native scroll"))
        }
    }

    func testNativeScrollUsesConfiguredMarkerAndPhysicalDelta() throws {
        let native = try profile([
            binding(
                id: "11000000-0000-0000-0000-000000000001",
                label: "Native scroll",
                trigger: .scroll,
                action: .scroll(at: point(0.2, 0.3), deltaX: 999, deltaY: -999)
            )
        ])
        var planner = try ControlPlanner(profile: native)
        let plan = planner.step(
            .scroll(at: point(0.9, 0.8), deltaX: 4.25, deltaY: -3.5),
            at: 0
        )
        XCTAssertTrue(plan.consumed)
        XCTAssertEqual(
            plan.commands,
            [.scroll(at: point(0.2, 0.3), deltaX: 4.25, deltaY: -3.5)]
        )

        var unbound = try ControlPlanner(profile: .empty())
        let fallback = unbound.step(
            .scroll(at: point(0.9, 0.8), deltaX: 4.25, deltaY: -3.5),
            at: 0
        )
        XCTAssertFalse(fallback.consumed)
        XCTAssertEqual(
            fallback.commands,
            [.scroll(at: point(0.9, 0.8), deltaX: 4.25, deltaY: -3.5)]
        )
    }

    func testNativePinchAccumulatesSignedMagnificationAtConfiguredMarkerAndReleasesExactly() throws {
        let native = try profile([
            binding(
                id: "12000000-0000-0000-0000-000000000001",
                label: "Native pinch",
                trigger: .pinch,
                action: .pinch(center: point(0.25, 0.4), radius: 0.1, scale: 1.2)
            )
        ])
        var planner = try ControlPlanner(profile: native)
        let began = planner.step(
            .nativePinch(center: point(0.8, 0.7), magnification: 0, phase: .began),
            at: 0
        )
        XCTAssertTrue(began.consumed)
        XCTAssertEqual(touchFrame(began)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(point(0.25, 0.4), try XCTUnwrap(touchFrame(began)?.active.first(where: { $0.identifier == 2 })?.point), metrics: .normalized),
            0.1,
            accuracy: 0.000_001
        )

        let grew = planner.step(
            .nativePinch(center: .center, magnification: 0.5, phase: .changed),
            at: 0.1
        )
        XCTAssertTrue(grew.consumed)
        XCTAssertEqual(touchFrame(grew)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(point(0.25, 0.4), try XCTUnwrap(touchFrame(grew)?.active.first(where: { $0.identifier == 2 })?.point), metrics: .normalized),
            0.15,
            accuracy: 0.000_001
        )

        let shrank = planner.step(
            .nativePinch(center: .center, magnification: -0.2, phase: .changed),
            at: 0.2
        )
        XCTAssertEqual(
            physicalDistance(point(0.25, 0.4), try XCTUnwrap(touchFrame(shrank)?.active.first(where: { $0.identifier == 2 })?.point), metrics: .normalized),
            0.12,
            accuracy: 0.000_001
        )

        let ended = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .ended),
            at: 0.3
        )
        XCTAssertTrue(ended.consumed)
        XCTAssertEqual(touchFrame(ended)?.active, [])
        XCTAssertEqual(touchFrame(ended)?.released.map(\.identifier), [2, 3])
        XCTAssertTrue(planner.isIdle)

        _ = planner.step(.nativePinch(center: .center, magnification: 0, phase: .began), at: 0.4)
        let cancelled = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .cancelled),
            at: 0.5
        )
        XCTAssertEqual(touchFrame(cancelled)?.released.map(\.identifier), [2, 3])
        XCTAssertTrue(planner.isIdle)
    }

    func testNativePinchCapacityFailureIsConsumedAndAtomic() throws {
        let holds = (0..<9).map { index in
            binding(
                id: String(format: "13000000-0000-0000-0000-%012d", index + 1),
                label: "Hold \(index)",
                trigger: .key("H\(index)"),
                action: .hold(at: point(0.1 + Double(index) * 0.08, 0.8))
            )
        }
        let pinch = binding(
            id: "13000000-0000-0000-0000-000000000010",
            label: "Native pinch",
            trigger: .pinch,
            action: .pinch(center: .center, radius: 0.08, scale: 1)
        )
        var planner = try ControlPlanner(profile: try profile(holds + [pinch]))
        for index in 0..<9 {
            XCTAssertNil(planner.step(.keyDown("h\(index)"), at: Double(index) * 0.01).failure)
        }
        let rejected = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .began),
            at: 0.2
        )
        XCTAssertTrue(rejected.consumed)
        XCTAssertEqual(rejected.failure, .contactCapacityExceeded(requested: 11, maximum: 10))
        XCTAssertTrue(rejected.commands.isEmpty)
        XCTAssertEqual(planner.activeContactIDs.count, 9)
    }

    private func point(_ x: Double, _ y: Double) -> ControlPoint {
        try! ControlPoint(x: x, y: y)
    }

    private func vector(_ x: Double, _ y: Double) -> ControlVector {
        try! ControlVector(x: x, y: y)
    }

    private func binding(
        id: String,
        label: String,
        trigger: ControlTrigger,
        action: ControlAction,
        contactID: Int? = nil
    ) -> ControlBinding {
        ControlBinding(
            id: UUID(uuidString: id)!,
            label: label,
            trigger: trigger,
            action: action,
            contactID: contactID
        )
    }

    private func profile(_ bindings: [ControlBinding]) throws -> ControlProfile {
        try ControlProfile(
            id: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
            name: "Liên Quân Mobile",
            packageID: "com.garena.game.kgvn",
            bindings: bindings,
            updatedAt: Date(timeIntervalSince1970: 1)
        ).validated()
    }

    private func touchFrame(
        _ plan: ControlPlan
    ) -> (active: [ControlContact], released: [ControlContact])? {
        guard let command = plan.commands.compactMap({ command -> (active: [ControlContact], released: [ControlContact])? in
            guard case .touchFrame(let active, let released) = command else { return nil }
            return (active, released)
        }).last else { return nil }
        return command
    }

    private func physicalDistance(
        _ lhs: ControlPoint,
        _ rhs: ControlPoint,
        metrics: ControlDisplayMetrics
    ) -> Double {
        hypot(
            (rhs.x - lhs.x) * metrics.width,
            (rhs.y - lhs.y) * metrics.height
        )
    }

    func testNormalizedValuesAndProfileValidation() throws {
        XCTAssertThrowsError(try ControlPoint(x: -0.01, y: 0.5))
        XCTAssertThrowsError(try ControlVector(x: 1.1, y: 0))
        XCTAssertThrowsError(try ControlDisplayMetrics(width: 0, height: 900)) { error in
            XCTAssertEqual(
                error as? ControlValidationError,
                .invalidDisplaySize(width: 0, height: 900)
            )
        }

        let duplicate = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
        let bindings = [
            ControlBinding(
                id: duplicate,
                label: "Skill",
                trigger: .key("Q"),
                action: .tap(at: point(0.8, 0.8))
            ),
            ControlBinding(
                label: "Another skill",
                trigger: .key("Q"),
                action: .tap(at: point(0.7, 0.7))
            )
        ]
        XCTAssertThrowsError(try ControlProfile(name: "Invalid", bindings: bindings).validated()) { error in
            guard case ControlValidationError.duplicateTrigger(.key("Q")) = error else {
                return XCTFail("unexpected validation error: \(error)")
            }
        }

        let commandShortcut = ControlBinding(
            label: "Host command",
            trigger: .key("⌘K"),
            action: .tap(at: point(0.5, 0.5))
        )
        XCTAssertThrowsError(try ControlProfile(name: "Invalid", bindings: [commandShortcut]).validated()) { error in
            guard case ControlValidationError.commandShortcutNotAllowed = error else {
                return XCTFail("unexpected command shortcut error: \(error)")
            }
        }
    }

    func testLegacyMappingsMigratePixelAndNormalizedCoordinates() throws {
        let mappings = [
            KeyMapping(key: "Q", x: 400, y: 450, label: "Skill"),
            KeyMapping(key: "W", x: 0.25, y: 0.75)
        ]
        let migrated = try ControlProfile.migrating(
            legacy: mappings,
            displayWidth: 1_600,
            displayHeight: 900,
            name: "Legacy"
        )
        XCTAssertEqual(migrated.bindings.count, 2)
        XCTAssertEqual(migrated.bindings[0].label, "Skill")
        guard case .tap(let firstPoint) = migrated.bindings[0].action,
              case .tap(let secondPoint) = migrated.bindings[1].action else {
            return XCTFail("legacy mappings did not become tap actions")
        }
        XCTAssertEqual(firstPoint, point(0.25, 0.5))
        XCTAssertEqual(secondPoint, point(0.25, 0.75))
    }

    func testAllocatorKeepsOwnersSeparateAndMapsMacroIDsToPhysicalRange() {
        var allocator = ControlContactAllocator()
        let mappingID = UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
        let mappingOwner = ControlContactOwner.mapping(mappingID)
        let firstMacro = ControlContactOwner.macro(900)
        let secondMacro = ControlContactOwner.macro(901)

        XCTAssertEqual(allocator.id(for: .manualPrimary), ControlContactID.manualPrimary)
        XCTAssertEqual(allocator.acquire(owner: mappingOwner), 4)
        XCTAssertEqual(allocator.acquire(owner: firstMacro), 14)
        XCTAssertEqual(allocator.acquire(owner: secondMacro), 15)
        XCTAssertTrue(allocator.allocatedIDs.isSubset(of: ControlContactID.physicalRange))

        // Releasing a different logical owner cannot release the mapping or
        // the macro slot that is currently active.
        allocator.release(owner: .macro(9010))
        XCTAssertEqual(allocator.id(for: mappingOwner), 4)
        XCTAssertEqual(allocator.id(for: firstMacro), 14)

        allocator.release(owner: mappingOwner)
        XCTAssertNil(allocator.id(for: mappingOwner))
        XCTAssertEqual(allocator.id(for: firstMacro), 14)
        XCTAssertEqual(allocator.acquire(owner: .macro(902)), 4)

        XCTAssertEqual(allocator.maximumActiveContacts, 10)
        XCTAssertTrue(allocator.canRepresent(activeContactCount: 10))
        XCTAssertFalse(allocator.canRepresent(activeContactCount: 11))
        XCTAssertThrowsError(try allocator.validate(activeContactCount: 11)) { error in
            XCTAssertEqual(
                error as? ControlContactAllocationError,
                .capacityExceeded(requested: 11, maximum: 10)
            )
        }
        XCTAssertThrowsError(try ControlContactAllocator(validatingMaximumActiveContacts: 17)) { error in
            XCTAssertEqual(error as? ControlContactAllocationError, .invalidCapacity(17))
        }
    }

    func testPlannerKeepsJoystickAndSkillContactsSimultaneous() throws {
        let joystickID = "10000000-0000-0000-0000-000000000001"
        let skillID = "10000000-0000-0000-0000-000000000002"
        let gameProfile = try profile([
            binding(
                id: joystickID,
                label: "Move",
                trigger: .key("W"),
                action: .joystick(
                    center: point(0.2, 0.75),
                    radius: 0.08,
                    vector: vector(0, -1)
                )
            ),
            binding(
                id: skillID,
                label: "Skill",
                trigger: .key("Q"),
                action: .skill(at: point(0.84, 0.8))
            )
        ])
        var planner = try ControlPlanner(profile: gameProfile)
        let joystickUUID = UUID(uuidString: joystickID)!
        let skillUUID = UUID(uuidString: skillID)!
        // Mapping slots are allocated on activation, so idle profiles do not
        // consume the bridge's finite simultaneous-contact budget.
        XCTAssertNil(planner.physicalContactID(for: joystickUUID))
        XCTAssertNil(planner.physicalContactID(for: skillUUID))

        let move = planner.step(.keyDown("w"), at: 0)
        XCTAssertEqual(touchFrame(move)?.active.map(\.identifier), [4])
        XCTAssertEqual(planner.physicalContactID(for: joystickUUID), 4)

        let moveAndSkill = planner.step(.keyDown("q"), at: 0.01)
        XCTAssertEqual(touchFrame(moveAndSkill)?.active.map(\.identifier), [4, 5])
        XCTAssertEqual(planner.physicalContactID(for: skillUUID), 5)

        let skillRelease = planner.step(.keyUp("Q"), at: 0.02)
        XCTAssertEqual(touchFrame(skillRelease)?.active.map(\.identifier), [4])
        XCTAssertEqual(touchFrame(skillRelease)?.released.map(\.identifier), [5])

        let cancelled = planner.cancelAll()
        XCTAssertEqual(touchFrame(cancelled)?.active, [])
        XCTAssertEqual(touchFrame(cancelled)?.released.map(\.identifier), [4])
        XCTAssertTrue(planner.isIdle)
    }

    func testProfileAllowsManyInactiveBindingsAndBackendBoundsOnlySimultaneousContacts() throws {
        let sequentialBindings = (0..<40).map { index in
            binding(
                id: String(format: "71000000-0000-0000-0000-%012d", index + 1),
                label: "Tap \(index)",
                trigger: .key("F\(index)"),
                action: .tap(at: point(0.1 + Double(index % 10) * 0.08, 0.2 + Double(index / 10) * 0.18))
            )
        }
        let sequentialProfile = try profile(sequentialBindings)
        XCTAssertEqual(sequentialProfile.bindings.count, 40)

        var sequentialPlanner = try ControlPlanner(profile: sequentialProfile)
        for index in 0..<40 {
            let plan = sequentialPlanner.step(.keyDown("f\(index)"), at: Double(index) * 0.01)
            XCTAssertNil(plan.failure, "sequential binding \(index) unexpectedly failed")
            XCTAssertTrue(sequentialPlanner.isIdle)
        }

        let simultaneousBindings = (0..<11).map { index in
            binding(
                id: String(format: "72000000-0000-0000-0000-%012d", index + 1),
                label: "Hold \(index)",
                trigger: .key("H\(index)"),
                action: .hold(at: point(0.1 + Double(index) * 0.07, 0.8))
            )
        }
        let simultaneousProfile = try profile(simultaneousBindings)
        var simultaneousPlanner = try ControlPlanner(profile: simultaneousProfile)
        for index in 0..<10 {
            XCTAssertNil(
                simultaneousPlanner.step(.keyDown("h\(index)"), at: Double(index) * 0.01).failure
            )
        }
        let overCapacity = simultaneousPlanner.step(.keyDown("h10"), at: 0.2)
        XCTAssertEqual(
            overCapacity.failure,
            .contactCapacityExceeded(requested: 11, maximum: 10)
        )
        XCTAssertTrue(overCapacity.commands.isEmpty)
        XCTAssertEqual(simultaneousPlanner.activeContactIDs.count, 10)
    }

    func testDirectionalKeyGroupUsesOneContactForDiagonalAndOppositeKeys() throws {
        let bindingID = UUID(uuidString: "73000000-0000-0000-0000-000000000001")!
        let directional = try profile([
            binding(
                id: bindingID.uuidString,
                label: "Move",
                trigger: .directionalKeys(.wasd),
                // The fixed vector is retained for Codable/backwards
                // compatibility; the typed directional trigger overrides it.
                action: .joystick(
                    center: .center,
                    radius: 0.1,
                    vector: vector(0, -1)
                )
            )
        ])
        var planner = try ControlPlanner(profile: directional)

        let up = planner.step(.keyDown("w"), at: 0)
        XCTAssertEqual(touchFrame(up)?.active.map(\.identifier), [4])
        guard let upPoint = touchFrame(up)?.active.first?.point else {
            return XCTFail("W did not activate the directional contact")
        }
        XCTAssertEqual(upPoint.x, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(upPoint.y, 0.4, accuracy: 0.000_001)

        let diagonal = planner.step(.keyDown("a"), at: 0.01)
        XCTAssertEqual(touchFrame(diagonal)?.active.map(\.identifier), [4])
        guard let diagonalPoint = touchFrame(diagonal)?.active.first?.point else {
            return XCTFail("W+A did not update the existing contact")
        }
        XCTAssertEqual(diagonalPoint.x, 0.5 - 0.1 / sqrt(2), accuracy: 0.000_001)
        XCTAssertEqual(diagonalPoint.y, 0.5 - 0.1 / sqrt(2), accuracy: 0.000_001)
        XCTAssertEqual(touchFrame(diagonal)?.released, [])

        let backToUp = planner.step(.keyUp("a"), at: 0.02)
        XCTAssertEqual(touchFrame(backToUp)?.active.map(\.identifier), [4])
        XCTAssertEqual(touchFrame(backToUp)?.active.first?.point, upPoint)

        let opposite = planner.step(.keyDown("s"), at: 0.03)
        XCTAssertEqual(touchFrame(opposite)?.active.first?.point, .center)
        XCTAssertEqual(touchFrame(opposite)?.active.map(\.identifier), [4])

        let downOnly = planner.step(.keyUp("w"), at: 0.04)
        XCTAssertEqual(touchFrame(downOnly)?.active.map(\.identifier), [4])
        guard let downPoint = touchFrame(downOnly)?.active.first?.point else {
            return XCTFail("S did not keep the directional contact active")
        }
        XCTAssertEqual(downPoint.y, 0.6, accuracy: 0.000_001)

        let ended = planner.step(.keyUp("s"), at: 0.05)
        XCTAssertEqual(touchFrame(ended)?.active, [])
        XCTAssertEqual(touchFrame(ended)?.released.map(\.identifier), [4])
        XCTAssertTrue(planner.isIdle)
    }

    func testContinuousJoystickVectorUpdatesActiveContact() throws {
        let bindingID = UUID(uuidString: "74000000-0000-0000-0000-000000000001")!
        let profile = try profile([
            binding(
                id: bindingID.uuidString,
                label: "Move",
                trigger: .key("W"),
                action: .joystick(
                    center: .center,
                    radius: 0.1,
                    vector: vector(0, -1)
                )
            )
        ])
        var planner = try ControlPlanner(profile: profile)
        _ = planner.step(.keyDown("w"), at: 0)

        let analog = planner.step(
            .joystickVector(bindingID: bindingID, vector: vector(1, 0)),
            at: 0.01
        )
        XCTAssertEqual(touchFrame(analog)?.active.map(\.identifier), [4])
        XCTAssertEqual(touchFrame(analog)?.active.first?.point, point(0.6, 0.5))

        let diagonal = planner.step(
            .joystickVector(bindingID: bindingID, vector: vector(0.6, 0.8)),
            at: 0.02
        )
        guard let diagonalPoint = touchFrame(diagonal)?.active.first?.point else {
            return XCTFail("continuous joystick update did not emit a contact")
        }
        XCTAssertEqual(
            physicalDistance(.center, diagonalPoint, metrics: .normalized),
            0.1,
            accuracy: 0.000_001
        )
        XCTAssertEqual(planner.physicalContactID(for: bindingID), 4)
        XCTAssertNil(planner.step(.keyUp("w"), at: 0.03).failure)
        XCTAssertTrue(planner.isIdle)
    }

    func testAimedSkillKeyHoldMouseAimAndKeyUpPreserveJoystick() throws {
        let joystickID = UUID(uuidString: "75000000-0000-0000-0000-000000000001")!
        let skillID = UUID(uuidString: "75000000-0000-0000-0000-000000000002")!
        let profile = try profile([
            binding(
                id: joystickID.uuidString,
                label: "Move",
                trigger: .key("W"),
                action: .joystick(
                    center: point(0.2, 0.75),
                    radius: 0.08,
                    vector: vector(0, -1)
                )
            ),
            binding(
                id: skillID.uuidString,
                label: "Aimed skill",
                trigger: .key("Q"),
                action: .aimedSkill(at: point(0.8, 0.8), radius: 0.1, sensitivity: 1)
            )
        ])
        var planner = try ControlPlanner(profile: profile)
        let move = planner.step(.keyDown("w"), at: 0)
        XCTAssertEqual(touchFrame(move)?.active.map(\.identifier), [4])

        let skillDown = planner.step(.keyDown("q"), at: 0.01)
        XCTAssertEqual(touchFrame(skillDown)?.active.map(\.identifier), [4, 5])
        XCTAssertEqual(planner.physicalContactID(for: skillID), 5)

        let aimed = planner.step(.pointerMove(delta: vector(0.05, -0.05)), at: 0.02)
        XCTAssertEqual(touchFrame(aimed)?.active.map(\.identifier), [4, 5])
        guard let aimedPoint = touchFrame(aimed)?.active.first(where: { $0.identifier == 5 })?.point else {
            return XCTFail("aimed skill move did not preserve its contact")
        }
        XCTAssertEqual(aimedPoint.x, 0.85, accuracy: 0.000_001)
        XCTAssertEqual(aimedPoint.y, 0.75, accuracy: 0.000_001)
        XCTAssertEqual(
            touchFrame(aimed)?.active.first(where: { $0.identifier == 4 })?.point,
            touchFrame(skillDown)?.active.first(where: { $0.identifier == 4 })?.point
        )

        let cast = planner.step(.keyUp("q"), at: 0.03)
        XCTAssertEqual(touchFrame(cast)?.active.map(\.identifier), [4])
        XCTAssertEqual(touchFrame(cast)?.released.map(\.identifier), [5])
        XCTAssertEqual(planner.physicalContactID(for: joystickID), 4)

        let moveRelease = planner.step(.keyUp("w"), at: 0.04)
        XCTAssertEqual(touchFrame(moveRelease)?.released.map(\.identifier), [4])
        XCTAssertTrue(planner.isIdle)
    }

    func testDecodedProfilesRejectUnsupportedSchemaAndOutOfRangeNumbers() throws {
        let valid = try profile([
            binding(
                id: "60000000-0000-0000-0000-000000000001",
                label: "Tap",
                trigger: .key("A"),
                action: .tap(at: point(0.3, 0.4))
            )
        ])

        var unsupported = valid
        unsupported.schemaVersion = 99
        XCTAssertThrowsError(try unsupported.validated()) { error in
            XCTAssertEqual(error as? ControlValidationError, .unsupportedSchemaVersion(99))
        }

        // Synthesized Codable initializers intentionally do not throw. The
        // profile boundary must validate decoded values before planning them.
        let invalidPoint = try JSONDecoder().decode(
            ControlPoint.self,
            from: Data(#"{"x":1.25,"y":0.5}"#.utf8)
        )
        var malformed = valid
        malformed.bindings[0].action = .tap(at: invalidPoint)
        XCTAssertThrowsError(try malformed.validated()) { error in
            guard case ControlValidationError.invalidPoint = error else {
                return XCTFail("unexpected malformed-point error: \(error)")
            }
        }

        let invalidVector = try JSONDecoder().decode(
            ControlVector.self,
            from: Data(#"{"x":-1.5,"y":0}"#.utf8)
        )
        malformed.bindings[0].action = .joystick(
            center: point(0.2, 0.8),
            radius: 0.08,
            vector: invalidVector
        )
        XCTAssertThrowsError(try malformed.validated()) { error in
            guard case ControlValidationError.invalidVector = error else {
                return XCTFail("unexpected malformed-vector error: \(error)")
            }
        }
    }

    func testRepeatTapUsesInjectedDeadlinesWithoutAClockTask() throws {
        let repeated = try profile([
            binding(
                id: "20000000-0000-0000-0000-000000000001",
                label: "Attack",
                trigger: .key("E"),
                action: .repeatTap(at: point(0.65, 0.5), count: 3, interval: 0.1)
            )
        ])
        var planner = try ControlPlanner(profile: repeated)

        let first = planner.step(.keyDown("e"), at: 0)
        XCTAssertEqual(first.commands.count, 2)
        XCTAssertEqual(first.nextDeadline ?? -1, 0.1, accuracy: 0.000_001)

        let second = planner.advance(to: 0.1)
        XCTAssertEqual(second.commands.count, 2)
        XCTAssertEqual(second.nextDeadline ?? -1, 0.2, accuracy: 0.000_001)

        let third = planner.advance(to: 0.2)
        XCTAssertEqual(third.commands.count, 2)
        XCTAssertNil(third.nextDeadline)
        XCTAssertTrue(planner.isIdle == false) // key release still ends the binding state.

        let keyUp = planner.step(.keyUp("e"), at: 0.21)
        XCTAssertTrue(keyUp.commands.isEmpty)
        XCTAssertTrue(planner.isIdle)
    }

    func testAimIsotropicAndBoundedToItsNormalizedRadius() throws {
        let aim = try profile([
            binding(
                id: "30000000-0000-0000-0000-000000000001",
                label: "Aim",
                trigger: .mouseButton(.right),
                action: .aim(center: point(0.5, 0.5), radius: 0.1, sensitivity: 1)
            )
        ])
        var planner = try ControlPlanner(profile: aim)
        _ = planner.step(.pointerDown(button: .right, at: point(0.5, 0.5)), at: 0)
        let moved = planner.step(.pointerMove(delta: vector(0.2, 0)), at: 0.01)
        guard let active = touchFrame(moved)?.active.first else {
            return XCTFail("aim move did not produce an active contact")
        }
        XCTAssertEqual(active.identifier, 4)
        XCTAssertEqual(active.point.x, 0.6, accuracy: 0.000_001)
        XCTAssertEqual(active.point.y, 0.5, accuracy: 0.000_001)

        let released = planner.step(.pointerUp(button: .right, at: active.point), at: 0.02)
        XCTAssertEqual(touchFrame(released)?.released.map(\.identifier), [4])
    }

    func testRelativePointerDownStartsAimAtConfiguredCenterAndReleases() throws {
        let configuredCenter = point(0.31, 0.68)
        let aim = try profile([
            binding(
                id: "30500000-0000-0000-0000-000000000001",
                label: "Relative aim",
                trigger: .mouseButton(.right),
                action: .aim(center: configuredCenter, radius: 0.1, sensitivity: 1)
            )
        ])
        var planner = try ControlPlanner(profile: aim)

        let started = planner.step(.relativePointerDown(button: .right), at: 0)
        guard let initial = touchFrame(started)?.active.first else {
            return XCTFail("relative aim down did not produce a contact")
        }
        XCTAssertEqual(initial.point, configuredCenter)

        let moved = planner.step(
            .pointerMove(delta: vector(0.05, -0.03)),
            at: 0.01
        )
        XCTAssertEqual(touchFrame(moved)?.active.first?.point, point(0.36, 0.65))

        let released = planner.step(.pointerUp(button: .right, at: nil), at: 0.02)
        XCTAssertEqual(touchFrame(released)?.released.map(\.identifier), [4])
        XCTAssertTrue(planner.isIdle)
    }

    func testRelativePointerDownKeepsAimedSkillAtItsConfiguredCenter() throws {
        let configuredCenter = point(0.72, 0.24)
        let aimedSkill = try profile([
            binding(
                id: "30500000-0000-0000-0000-000000000002",
                label: "Relative aimed skill",
                trigger: .mouseButton(.left),
                action: .aimedSkill(at: configuredCenter, radius: 0.1, sensitivity: 1)
            )
        ])
        var planner = try ControlPlanner(profile: aimedSkill)

        let started = planner.step(.relativePointerDown(button: .left), at: 0)
        XCTAssertEqual(touchFrame(started)?.active.first?.point, configuredCenter)

        let released = planner.step(.pointerUp(button: .left, at: nil), at: 0.01)
        XCTAssertEqual(touchFrame(released)?.released.map(\.identifier), [4])
        XCTAssertTrue(planner.isIdle)
    }

    func testAbsolutePointerDownStillUsesTheHostPointForAim() throws {
        let configuredCenter = point(0.31, 0.68)
        let hostPoint = point(0.34, 0.65)
        let aim = try profile([
            binding(
                id: "30500000-0000-0000-0000-000000000003",
                label: "Absolute aim",
                trigger: .mouseButton(.right),
                action: .aim(center: configuredCenter, radius: 0.1, sensitivity: 1)
            )
        ])
        var planner = try ControlPlanner(profile: aim)

        let started = planner.step(
            .pointerDown(button: .right, at: hostPoint),
            at: 0
        )
        XCTAssertEqual(touchFrame(started)?.active.first?.point, hostPoint)
        XCTAssertNotEqual(touchFrame(started)?.active.first?.point, configuredCenter)

        let released = planner.step(.pointerUp(button: .right, at: hostPoint), at: 0.01)
        XCTAssertEqual(touchFrame(released)?.released.map(\.identifier), [4])
        XCTAssertTrue(planner.isIdle)
    }

    func testShortEdgeRadiusStaysCircularAcrossLandscapeAndPortrait() throws {
        let joystickProfile = try profile([
            binding(
                id: "31000000-0000-0000-0000-000000000001",
                label: "Move",
                trigger: .key("W"),
                action: .joystick(
                    center: point(0.5, 0.5),
                    radius: 0.1,
                    vector: vector(1, 0)
                )
            )
        ])

        for metrics in [
            try ControlDisplayMetrics(width: 1_600, height: 900),
            try ControlDisplayMetrics(width: 900, height: 1_600)
        ] {
            var planner = try ControlPlanner(
                profile: joystickProfile,
                guestDisplaySize: metrics
            )
            let started = planner.step(.keyDown("w"), at: 0)
            guard let active = touchFrame(started)?.active.first else {
                return XCTFail("joystick did not produce a touch")
            }
            XCTAssertEqual(
                physicalDistance(.center, active.point, metrics: metrics),
                metrics.shortEdge * 0.1,
                accuracy: 0.000_001
            )
        }

        let aimProfile = try profile([
            binding(
                id: "31000000-0000-0000-0000-000000000002",
                label: "Aim",
                trigger: .mouseButton(.right),
                action: .aim(
                    center: point(0.95, 0.95),
                    radius: 0.1,
                    sensitivity: 1
                )
            )
        ])
        for metrics in [
            try ControlDisplayMetrics(width: 1_600, height: 900),
            try ControlDisplayMetrics(width: 900, height: 1_600)
        ] {
            var planner = try ControlPlanner(
                profile: aimProfile,
                guestDisplaySize: metrics
            )
            let started = planner.step(
                .pointerDown(button: .right, at: point(1, 1)),
                at: 0
            )
            guard let active = touchFrame(started)?.active.first else {
                return XCTFail("aim did not produce a touch")
            }
            // The unbounded corner point would be outside the physical circle;
            // clamping therefore pulls it just inside both screen edges while
            // preserving the short-edge radius.
            XCTAssertLessThan(active.point.x, 1)
            XCTAssertLessThan(active.point.y, 1)
            XCTAssertEqual(
                physicalDistance(point(0.95, 0.95), active.point, metrics: metrics),
                metrics.shortEdge * 0.1,
                accuracy: 0.000_001
            )
        }
    }

    func testPointerDeltaUsesShortEdgeInLandscapeAndPortrait() throws {
        let aim = try profile([
            binding(
                id: "32000000-0000-0000-0000-000000000001",
                label: "Aim",
                trigger: .mouseButton(.right),
                action: .aim(center: .center, radius: 0.25, sensitivity: 1)
            )
        ])

        for metrics in [
            try ControlDisplayMetrics(width: 1_600, height: 900),
            try ControlDisplayMetrics(width: 900, height: 1_600)
        ] {
            var planner = try ControlPlanner(profile: aim, guestDisplaySize: metrics)
            _ = planner.step(.pointerDown(button: .right, at: .center), at: 0)
            let moved = planner.step(
                .pointerMove(delta: vector(0.1, 0.1)),
                at: 0.01
            )
            guard let active = touchFrame(moved)?.active.first else {
                return XCTFail("aim delta did not produce a touch")
            }
            XCTAssertEqual(
                physicalDistance(.center, active.point, metrics: metrics),
                hypot(metrics.shortEdge * 0.1, metrics.shortEdge * 0.1),
                accuracy: 0.000_001
            )
            XCTAssertEqual(
                (active.point.x - 0.5) * metrics.width,
                (active.point.y - 0.5) * metrics.height,
                accuracy: 0.000_001
            )
        }
    }

    func testPinchRadiusUsesTheGuestShortEdge() throws {
        for metrics in [
            try ControlDisplayMetrics(width: 1_600, height: 900),
            try ControlDisplayMetrics(width: 900, height: 1_600)
        ] {
            var planner = try ControlPlanner(
                profile: .empty(),
                guestDisplaySize: metrics
            )
            let began = planner.step(
                .pinch(center: .center, radius: 0.1, phase: .began),
                at: 0
            )
            guard let active = touchFrame(began)?.active else {
                return XCTFail("pinch did not produce contacts")
            }
            XCTAssertEqual(active.count, 2)
            for contact in active {
                XCTAssertEqual(
                    physicalDistance(.center, contact.point, metrics: metrics),
                    metrics.shortEdge * 0.1,
                    accuracy: 0.000_001
                )
            }
        }
    }

    func testPinchUsesReservedContactsAndReleasesOnlyItsContacts() throws {
        var planner = try ControlPlanner(profile: ControlProfile.empty())
        let began = planner.step(
            .pinch(center: point(0.5, 0.5), radius: 0.08, phase: .began),
            at: 0
        )
        XCTAssertEqual(touchFrame(began)?.active.map(\.identifier), [2, 3])

        let ended = planner.step(
            .pinch(center: point(0.5, 0.5), radius: 0.08, phase: .ended),
            at: 0.1
        )
        XCTAssertEqual(touchFrame(ended)?.active, [])
        XCTAssertEqual(touchFrame(ended)?.released.map(\.identifier), [2, 3])
        XCTAssertTrue(planner.isIdle)
    }

    func testPinchOwnersPreventNativeAndStaticKeyboardOrMouseOverlap() throws {
        let native = binding(
            id: "34000000-0000-0000-0000-000000000001",
            label: "Native pinch",
            trigger: .pinch,
            action: .pinch(center: .center, radius: 0.08, scale: 1)
        )
        let keyboard = binding(
            id: "34000000-0000-0000-0000-000000000002",
            label: "Keyboard pinch",
            trigger: .key("p"),
            action: .pinch(center: .center, radius: 0.08, scale: 1)
        )
        let mouse = binding(
            id: "34000000-0000-0000-0000-000000000003",
            label: "Mouse pinch",
            trigger: .mouseButton(.left),
            action: .pinch(center: .center, radius: 0.08, scale: 1)
        )

        var planner = try ControlPlanner(profile: try profile([native, keyboard, mouse]))
        let nativeBegan = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .began),
            at: 0
        )
        XCTAssertTrue(nativeBegan.consumed)
        XCTAssertEqual(touchFrame(nativeBegan)?.active.map(\.identifier), [2, 3])

        let keyboardOverlap = planner.step(.keyDown("p"), at: 0.1)
        XCTAssertEqual(keyboardOverlap.failure, .contactSlotUnavailable(.pinchFirst))
        XCTAssertTrue(keyboardOverlap.commands.isEmpty)
        XCTAssertEqual(planner.activeContactIDs, [2, 3])

        let mouseOverlap = planner.step(
            .pointerDown(button: .left, at: .center),
            at: 0.2
        )
        XCTAssertEqual(mouseOverlap.failure, .contactSlotUnavailable(.pinchFirst))
        XCTAssertTrue(mouseOverlap.consumed)
        XCTAssertTrue(mouseOverlap.commands.isEmpty)
        XCTAssertEqual(planner.activeContactIDs, [2, 3])

        let nativeEnded = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .ended),
            at: 0.3
        )
        XCTAssertEqual(touchFrame(nativeEnded)?.released.map(\.identifier), [2, 3])

        let staticBegan = planner.step(.keyDown("p"), at: 0.4)
        XCTAssertEqual(touchFrame(staticBegan)?.active.map(\.identifier), [2, 3])
        let nativeOverlap = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .began),
            at: 0.5
        )
        XCTAssertEqual(nativeOverlap.failure, .contactSlotUnavailable(.pinchFirst))
        XCTAssertEqual(planner.activeContactIDs, [2, 3])
        _ = planner.step(.keyUp("p"), at: 0.6)

        let mouseBegan = planner.step(
            .pointerDown(button: .left, at: .center),
            at: 0.7
        )
        XCTAssertEqual(touchFrame(mouseBegan)?.active.map(\.identifier), [2, 3])
        _ = planner.step(.pointerUp(button: .left, at: nil), at: 0.8)
        XCTAssertTrue(planner.isIdle)
    }

    func testKeyboardPinchProgressesFromInitialRadiusToTargetAndReleases() throws {
        let keyboard = binding(
            id: "35000000-0000-0000-0000-000000000001",
            label: "Keyboard pinch",
            trigger: .key("p"),
            action: .pinch(center: .center, radius: 0.08, scale: 2)
        )
        var planner = try ControlPlanner(profile: try profile([keyboard]))

        let began = planner.step(.keyDown("p"), at: 0)
        XCTAssertEqual(touchFrame(began)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(began.nextDeadline ?? -1, 0.03, accuracy: 0.000_001)
        XCTAssertEqual(
            physicalDistance(
                .center,
                try XCTUnwrap(touchFrame(began)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.08,
            accuracy: 0.000_001
        )

        let midpoint = planner.advance(to: 0.09)
        XCTAssertEqual(touchFrame(midpoint)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(
                .center,
                try XCTUnwrap(touchFrame(midpoint)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.12,
            accuracy: 0.000_001
        )
        XCTAssertEqual(midpoint.nextDeadline ?? -1, 0.12, accuracy: 0.000_001)

        let completed = planner.advance(to: 0.18)
        XCTAssertEqual(touchFrame(completed)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(
                .center,
                try XCTUnwrap(touchFrame(completed)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.16,
            accuracy: 0.000_001
        )
        XCTAssertNil(completed.nextDeadline)

        let ended = planner.step(.keyUp("p"), at: 0.2)
        XCTAssertEqual(touchFrame(ended)?.active, [])
        XCTAssertEqual(touchFrame(ended)?.released.map(\.identifier), [2, 3])
        XCTAssertTrue(planner.isIdle)
    }

    func testProfilePinchTerminalDeadlineRoundingAtNonzeroAndLargeUptime() throws {
        let keyboard = binding(
            id: "35000000-0000-0000-0000-000000000006",
            label: "Keyboard pinch",
            trigger: .key("p"),
            action: .pinch(center: .center, radius: 0.08, scale: 2)
        )
        let pinchProfile = try profile([keyboard])

        var nonzeroPlanner = try ControlPlanner(profile: pinchProfile)
        _ = nonzeroPlanner.step(.keyDown("p"), at: 1.0)
        let nonzeroTerminal = nonzeroPlanner.advance(to: 1.18)
        XCTAssertEqual(
            physicalDistance(
                .center,
                try XCTUnwrap(touchFrame(nonzeroTerminal)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.16,
            accuracy: 0.000_001
        )
        XCTAssertNil(nonzeroTerminal.nextDeadline)
        _ = nonzeroPlanner.step(.keyUp("p"), at: 1.19)
        XCTAssertTrue(nonzeroPlanner.isIdle)

        for start in [100_000.0, 1_000_000.0, 10_000_000.0] {
            var largeUptimePlanner = try ControlPlanner(profile: pinchProfile)
            var plan = largeUptimePlanner.step(.keyDown("p"), at: start)
            var now = start
            var ticks = 0
            while let deadline = plan.nextDeadline, ticks < 20 {
                XCTAssertGreaterThan(deadline, now)
                XCTAssertLessThanOrEqual(deadline, start + 0.18)
                now = deadline
                plan = largeUptimePlanner.advance(to: now)
                ticks += 1
            }
            XCTAssertEqual(ticks, 6, "start=\(start)")
            XCTAssertNil(plan.nextDeadline)
            _ = largeUptimePlanner.step(.keyUp("p"), at: now)
            XCTAssertTrue(largeUptimePlanner.isIdle)
        }
    }

    func testMousePinchProgressesAndEarlyPointerReleaseStopsAtCurrentRadius() throws {
        let mouse = binding(
            id: "35000000-0000-0000-0000-000000000002",
            label: "Mouse pinch",
            trigger: .mouseButton(.left),
            action: .pinch(center: point(0.35, 0.4), radius: 0.12, scale: 0.5)
        )
        var planner = try ControlPlanner(profile: try profile([mouse]))

        let began = planner.step(
            .pointerDown(button: .left, at: point(0.8, 0.2)),
            at: 0
        )
        XCTAssertEqual(touchFrame(began)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(
                point(0.35, 0.4),
                try XCTUnwrap(touchFrame(began)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.12,
            accuracy: 0.000_001
        )

        let middle = planner.advance(to: 0.09)
        guard let middleFrame = touchFrame(middle) else {
            return XCTFail("mouse pinch did not emit its scheduled move")
        }
        XCTAssertEqual(middleFrame.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(
                point(0.35, 0.4),
                try XCTUnwrap(middleFrame.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.09,
            accuracy: 0.000_001
        )

        let ended = planner.step(.pointerUp(button: .left, at: nil), at: 0.1)
        guard let endedFrame = touchFrame(ended) else {
            return XCTFail("early mouse pinch release did not emit a touch frame")
        }
        XCTAssertEqual(endedFrame.active, [])
        XCTAssertEqual(endedFrame.released.map(\.identifier), [2, 3])
        for identifier in [2, 3] {
            XCTAssertEqual(
                endedFrame.released.first(where: { $0.identifier == identifier })?.point,
                middleFrame.active.first(where: { $0.identifier == identifier })?.point
            )
        }
        XCTAssertNil(ended.nextDeadline)
        XCTAssertTrue(planner.advance(to: 0.5).commands.isEmpty)
        XCTAssertTrue(planner.isIdle)
    }

    func testProfilePinchCancelReleasesCurrentPairAndCanRestartFromInitialRadius() throws {
        let keyboard = binding(
            id: "35000000-0000-0000-0000-000000000003",
            label: "Keyboard pinch",
            trigger: .key("p"),
            action: .pinch(center: .center, radius: 0.08, scale: 2)
        )
        var planner = try ControlPlanner(profile: try profile([keyboard]))

        _ = planner.step(.keyDown("p"), at: 0)
        let progressed = planner.advance(to: 0.06)
        let progressedFrame = try XCTUnwrap(touchFrame(progressed))
        let cancelled = planner.step(.cancel, at: 0.07)
        let cancelledFrame = try XCTUnwrap(touchFrame(cancelled))
        XCTAssertEqual(cancelledFrame.active, [])
        XCTAssertEqual(cancelledFrame.released.map(\.identifier), [2, 3])
        for identifier in [2, 3] {
            XCTAssertEqual(
                cancelledFrame.released.first(where: { $0.identifier == identifier })?.point,
                progressedFrame.active.first(where: { $0.identifier == identifier })?.point
            )
        }
        XCTAssertNil(cancelled.nextDeadline)
        XCTAssertTrue(planner.isIdle)

        let restarted = planner.step(.keyDown("p"), at: 0.3)
        XCTAssertEqual(touchFrame(restarted)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(
                .center,
                try XCTUnwrap(touchFrame(restarted)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.08,
            accuracy: 0.000_001
        )
        XCTAssertEqual(restarted.nextDeadline ?? -1, 0.33, accuracy: 0.000_001)
        _ = planner.step(.keyUp("p"), at: 0.31)
        XCTAssertTrue(planner.isIdle)
    }

    func testPinchCollisionFailurePreservesProgressDeadlineAndPair() throws {
        let native = binding(
            id: "35000000-0000-0000-0000-000000000004",
            label: "Native pinch",
            trigger: .pinch,
            action: .pinch(center: .center, radius: 0.08, scale: 1)
        )
        let keyboard = binding(
            id: "35000000-0000-0000-0000-000000000005",
            label: "Keyboard pinch",
            trigger: .key("p"),
            action: .pinch(center: .center, radius: 0.08, scale: 2)
        )
        var planner = try ControlPlanner(profile: try profile([native, keyboard]))

        let began = planner.step(.keyDown("p"), at: 0)
        let rejected = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .began),
            at: 0.05
        )
        XCTAssertEqual(rejected.failure, .contactSlotUnavailable(.pinchFirst))
        XCTAssertTrue(rejected.consumed)
        XCTAssertTrue(rejected.commands.isEmpty)
        XCTAssertEqual(rejected.nextDeadline ?? -1, 0.03, accuracy: 0.000_001)
        XCTAssertEqual(planner.activeContactIDs, [2, 3])
        XCTAssertEqual(
            physicalDistance(
                .center,
                try XCTUnwrap(touchFrame(began)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.08,
            accuracy: 0.000_001
        )

        let completed = planner.advance(to: 0.18)
        XCTAssertEqual(touchFrame(completed)?.active.map(\.identifier), [2, 3])
        XCTAssertEqual(
            physicalDistance(
                .center,
                try XCTUnwrap(touchFrame(completed)?.active.first(where: { $0.identifier == 2 })?.point),
                metrics: .normalized
            ),
            0.16,
            accuracy: 0.000_001
        )
        XCTAssertNil(completed.nextDeadline)
        _ = planner.step(.keyUp("p"), at: 0.2)
        XCTAssertTrue(planner.isIdle)
    }

    func testSyntheticPinchRequiresBeganAndTerminalMissingPairClearsOwnership() throws {
        var planner = try ControlPlanner(profile: .empty())

        let changedBeforeBegan = planner.step(
            .pinch(center: .center, radius: 0.08, phase: .changed),
            at: 0
        )
        XCTAssertTrue(changedBeforeBegan.consumed)
        XCTAssertTrue(changedBeforeBegan.commands.isEmpty)
        XCTAssertTrue(planner.activeContactIDs.isEmpty)

        let began = planner.step(
            .pinch(center: .center, radius: 0.08, phase: .began),
            at: 0.1
        )
        XCTAssertEqual(touchFrame(began)?.active.map(\.identifier), [2, 3])

        // A cancellation may arrive after a partial local teardown. The
        // planner still clears its owner and releases whichever pair member
        // remains, so the next gesture can start cleanly.
        let cancelled = planner.step(
            .pinch(center: .center, radius: 0.08, phase: .cancelled),
            at: 0.2
        )
        XCTAssertEqual(touchFrame(cancelled)?.released.map(\.identifier), [2, 3])
        XCTAssertTrue(planner.isIdle)

        let nextBegan = planner.step(
            .nativePinch(center: .center, magnification: 0, phase: .began),
            at: 0.3
        )
        XCTAssertFalse(nextBegan.consumed)
        XCTAssertTrue(nextBegan.commands.isEmpty)
    }

    func testCapacityFailureIsAtomicAndCancelReleasesAllActiveContacts() throws {
        let bindings = (0..<9).map { index in
            binding(
                id: String(format: "50000000-0000-0000-0000-%012d", index + 1),
                label: "Skill \(index)",
                trigger: .key("F\(index)"),
                action: .hold(at: point(0.1 + Double(index) * 0.08, 0.8))
            )
        }
        var planner = try ControlPlanner(profile: try profile(bindings))
        for index in 0..<9 {
            let plan = planner.step(.keyDown("f\(index)"), at: Double(index) * 0.01)
            XCTAssertNil(plan.failure)
        }
        XCTAssertEqual(planner.activeContactIDs.count, 9)

        let overCapacity = planner.step(
            .pinch(center: point(0.5, 0.5), radius: 0.06, phase: .began),
            at: 0.2
        )
        XCTAssertEqual(
            overCapacity.failure,
            .contactCapacityExceeded(requested: 11, maximum: 10)
        )
        XCTAssertTrue(overCapacity.commands.isEmpty)
        XCTAssertEqual(planner.activeContactIDs.count, 9)

        let cancelled = planner.cancelAll()
        XCTAssertEqual(touchFrame(cancelled)?.active, [])
        XCTAssertEqual(touchFrame(cancelled)?.released.map(\.identifier), Array(4...12))
        XCTAssertTrue(planner.isIdle)
    }

    func testCapacityFailurePreservesTimedBindingDeadline() throws {
        let repeatBinding = binding(
            id: "73000000-0000-0000-0000-000000000001",
            label: "Repeat",
            trigger: .key("E"),
            action: .repeatTap(at: point(0.65, 0.5), count: 3, interval: 0.1)
        )
        let holds = (0...10).map { index in
            binding(
                id: String(format: "73000000-0000-0000-0000-%012d", index + 2),
                label: "Hold \(index)",
                trigger: .key("H\(index)"),
                action: .hold(at: point(0.1 + Double(index) * 0.06, 0.8))
            )
        }
        var planner = try ControlPlanner(profile: try profile([repeatBinding] + holds))

        let first = planner.step(.keyDown("e"), at: 0)
        XCTAssertEqual(first.nextDeadline ?? -1, 0.1, accuracy: 0.000_001)
        for index in 0..<10 {
            XCTAssertNil(planner.step(.keyDown("h\(index)"), at: 0.01 + Double(index) * 0.01).failure)
        }

        let rejected = planner.step(.keyDown("h10"), at: 0.11)
        XCTAssertEqual(
            rejected.failure,
            .contactCapacityExceeded(requested: 11, maximum: 10)
        )
        XCTAssertEqual(rejected.nextDeadline ?? -1, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(planner.activeContactIDs.count, 10)
    }

    func testProfileCodableRoundTripAndDuplicateCreatesNewIdentity() throws {
        let original = try profile([
            binding(
                id: "40000000-0000-0000-0000-000000000001",
                label: "Tap",
                trigger: .key("A"),
                action: .tap(at: point(0.3, 0.4))
            )
        ])
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ControlProfile.self, from: data)
        XCTAssertEqual(decoded, original)
        let copy = try original.duplicated()
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertTrue(copy.name.hasSuffix(" Copy"))
    }
}
