import XCTest
@testable import EmulatorCore

final class GamepadInputPlannerTests: XCTestCase {
    private let deviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private func point(_ x: Double, _ y: Double) -> ControlPoint {
        try! ControlPoint(x: x, y: y)
    }

    private func vector(_ x: Double, _ y: Double) -> ControlVector {
        try! ControlVector(x: x, y: y)
    }

    private func binding(
        _ id: String,
        label: String,
        action: ControlAction,
        trigger: ControlTrigger = .key("unused")
    ) -> ControlBinding {
        ControlBinding(
            id: UUID(uuidString: id)!,
            label: label,
            trigger: trigger,
            action: action
        )
    }

    private func profile(_ bindings: [ControlBinding]) throws -> ControlProfile {
        try ControlProfile(
            name: "Gamepad test controls",
            packageID: "com.example.game",
            bindings: bindings
        ).validated()
    }

    private func activeContact(_ plan: ControlPlan, id: Int? = nil) -> ControlContact? {
        for command in plan.commands.reversed() {
            guard case .touchFrame(let active, _) = command else { continue }
            if let id {
                return active.first(where: { $0.identifier == id })
            }
            return active.first
        }
        return nil
    }

    func testRadialDeadzoneClampAndYInversionAreAppliedOnce() {
        XCTAssertEqual(
            GamepadAxisMath.normalized(x: 0.1, y: 0, deadzone: 0.2, invertY: false),
            .zero
        )

        let diagonal = GamepadAxisMath.normalized(
            x: 2,
            y: -2,
            deadzone: 0,
            invertY: false
        )
        XCTAssertEqual(hypot(diagonal.x, diagonal.y), 1, accuracy: 0.000_001)

        let inverted = GamepadAxisMath.normalized(
            x: 0,
            y: 0.6,
            deadzone: 0,
            invertY: true
        )
        XCTAssertEqual(inverted.x, 0, accuracy: 0.000_001)
        XCTAssertEqual(inverted.y, -0.6, accuracy: 0.000_001)
    }

    func testButtonPressRepeatAndReleaseTargetExistingBinding() throws {
        let holdID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let controls = try profile([
            binding(
                holdID.uuidString,
                label: "Skill",
                action: .hold(at: point(0.8, 0.8))
            )
        ])
        let gamepad = try GamepadControlProfile(
            packageID: controls.packageID,
            buttons: [GamepadButtonMapping(button: .a, bindingID: holdID)]
        ).validated(against: controls)
        var gamepadPlanner = try GamepadInputPlanner(controlProfile: controls, gamepadProfile: gamepad)
        var controlPlanner = try ControlPlanner(profile: controls)

        _ = gamepadPlanner.step(.focusGained(deviceID: nil))
        _ = gamepadPlanner.step(.connected(GamepadDevice(id: deviceID)))
        let down = gamepadPlanner.step(
            .buttonChanged(deviceID: deviceID, button: .a, pressed: true)
        )
        XCTAssertEqual(down.events, [.bindingDown(bindingID: holdID, direction: nil)])
        let downPlan = controlPlanner.step(down.events[0], at: 0)
        XCTAssertEqual(activeContact(downPlan)?.identifier, 4)

        let repeatDown = gamepadPlanner.step(
            .buttonChanged(deviceID: deviceID, button: .a, pressed: true)
        )
        XCTAssertTrue(repeatDown.events.isEmpty)

        let up = gamepadPlanner.step(
            .buttonChanged(deviceID: deviceID, button: .a, pressed: false)
        )
        XCTAssertEqual(up.events, [.bindingUp(bindingID: holdID)])
        let upPlan = controlPlanner.step(up.events[0], at: 0.1)
        XCTAssertEqual(activeContact(upPlan), nil)
        XCTAssertTrue(controlPlanner.isIdle)
    }

    func testAxisFrameCoalescesTwoStickSamplesIntoOneMappedTouchUpdate() throws {
        let stickID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let controls = try profile([
            binding(
                stickID.uuidString,
                label: "Move",
                action: .joystick(
                    center: .center,
                    radius: 0.1,
                    vector: vector(0, -1)
                )
            )
        ])
        let gamepad = try GamepadControlProfile(
            packageID: controls.packageID,
            leftStick: GamepadStickMapping(bindingID: stickID, invertY: true),
            deadzone: 0
        ).validated(against: controls)
        var gamepadPlanner = try GamepadInputPlanner(controlProfile: controls, gamepadProfile: gamepad)
        var controlPlanner = try ControlPlanner(profile: controls)
        _ = gamepadPlanner.step(.focusGained(deviceID: nil))
        _ = gamepadPlanner.step(.connected(GamepadDevice(id: deviceID)))

        let frame = gamepadPlanner.step(.axisFrame(GamepadAxisFrame(
            deviceID: deviceID,
            values: [.leftX: 0.6, .leftY: -0.8]
        )))
        XCTAssertEqual(frame.events.count, 2)
        guard case .bindingDown(let downID, let direction) = frame.events[0] else {
            return XCTFail("first axis frame event should activate the mapped binding")
        }
        XCTAssertEqual(downID, stickID)
        XCTAssertEqual(direction, vector(0.6, 0.8))
        guard case .joystickVector(let vectorID, let mappedVector) = frame.events[1] else {
            return XCTFail("second axis frame event should update the mapped joystick")
        }
        XCTAssertEqual(vectorID, stickID)
        XCTAssertEqual(mappedVector, vector(0.6, 0.8))

        for (index, event) in frame.events.enumerated() {
            let plan = controlPlanner.step(event, at: Double(index) * 0.01)
            XCTAssertNil(plan.failure)
        }
        guard let contact = activeContact(controlPlanner.step(.joystickVector(bindingID: stickID, vector: vector(0.6, 0.8)), at: 0.03)) else {
            return XCTFail("joystick frame did not keep the existing touch contact")
        }
        XCTAssertEqual(
            hypot(contact.point.x - 0.5, contact.point.y - 0.5),
            0.1,
            accuracy: 0.000_001
        )
    }

    func testStickSensitivityPreservesDiagonalDirectionWhenRadiallyClamped() throws {
        let stickID = UUID(uuidString: "31313131-3131-3131-3131-313131313131")!
        let controls = try profile([
            binding(
                stickID.uuidString,
                label: "Aim",
                action: .joystick(
                    center: .center,
                    radius: 0.1,
                    vector: vector(0, -1)
                )
            )
        ])
        let gamepad = try GamepadControlProfile(
            packageID: controls.packageID,
            leftStick: GamepadStickMapping(bindingID: stickID, sensitivity: 2),
            deadzone: 0
        ).validated(against: controls)
        var planner = try GamepadInputPlanner(
            controlProfile: controls,
            gamepadProfile: gamepad
        )
        _ = planner.step(.focusGained(deviceID: nil))
        _ = planner.step(.connected(GamepadDevice(id: deviceID)))

        let plan = planner.step(.axisFrame(GamepadAxisFrame(
            deviceID: deviceID,
            values: [.leftX: 0.8, .leftY: 0.2]
        )))
        guard let last = plan.events.last,
              case .joystickVector(_, let mapped) = last else {
            return XCTFail("diagonal stick input did not produce a joystick update")
        }

        // The doubled vector reaches the unit radial clamp. Its direction
        // must remain (.8, .2), rather than being bent by per-axis clamps.
        XCTAssertEqual(hypot(mapped.x, mapped.y), 1, accuracy: 0.000_001)
        XCTAssertEqual(mapped.y / mapped.x, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(mapped.x, 0.9701425001, accuracy: 0.000_001)
        XCTAssertEqual(mapped.y, 0.2425356250, accuracy: 0.000_001)
    }

    func testAxisCoalescerKeepsLatestValuePerAxis() throws {
        var coalescer = GamepadAxisFrameCoalescer()
        coalescer.append(deviceID: deviceID, axis: .leftX, value: 0.1)
        coalescer.append(deviceID: deviceID, axis: .leftX, value: 0.7)
        coalescer.append(deviceID: deviceID, axis: .leftY, value: -0.4)

        guard case .axisFrame(let frame) = coalescer.flush(deviceID: deviceID) else {
            return XCTFail("flush should produce one axis frame")
        }
        XCTAssertEqual(frame.values[.leftX], 0.7)
        XCTAssertEqual(frame.values[.leftY], -0.4)
        XCTAssertNil(coalescer.flush(deviceID: deviceID))
    }

    func testDisconnectReleasesHeldButtonAndStickBindings() throws {
        let buttonID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
        let stickID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        let controls = try profile([
            binding(
                buttonID.uuidString,
                label: "Skill",
                action: .hold(at: point(0.8, 0.8)),
                trigger: .key("button")
            ),
            binding(
                stickID.uuidString,
                label: "Move",
                action: .joystick(center: .center, radius: 0.1, vector: vector(0, -1)),
                trigger: .key("stick")
            )
        ])
        let gamepad = try GamepadControlProfile(
            packageID: controls.packageID,
            buttons: [GamepadButtonMapping(button: .a, bindingID: buttonID)],
            leftStick: GamepadStickMapping(bindingID: stickID),
            deadzone: 0
        ).validated(against: controls)
        var planner = try GamepadInputPlanner(controlProfile: controls, gamepadProfile: gamepad)
        _ = planner.step(.focusGained(deviceID: nil))
        _ = planner.step(.connected(GamepadDevice(id: deviceID)))
        _ = planner.step(.buttonChanged(deviceID: deviceID, button: .a, pressed: true))
        _ = planner.step(.axisFrame(GamepadAxisFrame(deviceID: deviceID, values: [.leftX: 1, .leftY: 0])))

        let cleanup = planner.step(.disconnected(deviceID: deviceID))
        XCTAssertEqual(
            cleanup.events,
            [
                .bindingUp(bindingID: buttonID),
                .joystickVector(bindingID: stickID, vector: .zero),
                .bindingUp(bindingID: stickID)
            ]
        )
        XCTAssertNil(planner.connectedDeviceID)
        XCTAssertTrue(planner.heldButtons.isEmpty)
        XCTAssertTrue(planner.activeSticks.isEmpty)
    }

    func testFocusStopAndProfileReplacementReleaseHeldButtonExactlyOnce() throws {
        let holdID = UUID(uuidString: "12121212-1212-1212-1212-121212121212")!
        let controls = try profile([
            binding(
                holdID.uuidString,
                label: "Hold",
                action: .hold(at: point(0.25, 0.75))
            )
        ])
        let gamepad = try GamepadControlProfile(
            packageID: controls.packageID,
            buttons: [GamepadButtonMapping(button: .a, bindingID: holdID)]
        ).validated(against: controls)

        for terminal in [
            GamepadInputEvent.focusLost(deviceID: nil),
            .stopped,
            .profileChanged
        ] {
            var planner = try GamepadInputPlanner(controlProfile: controls, gamepadProfile: gamepad)
            _ = planner.step(.focusGained(deviceID: nil))
            _ = planner.step(.connected(GamepadDevice(id: deviceID)))
            _ = planner.step(.buttonChanged(deviceID: deviceID, button: .a, pressed: true))

            XCTAssertEqual(
                planner.step(terminal).events,
                [.bindingUp(bindingID: holdID)]
            )
            XCTAssertTrue(planner.step(terminal).events.isEmpty)
            XCTAssertNil(planner.connectedDeviceID)
        }
    }

    func testFocusLossBlocksPhysicalSamplesUntilExplicitFocusGain() throws {
        let holdID = UUID(uuidString: "34343434-3434-3434-3434-343434343434")!
        let controls = try profile([
            binding(
                holdID.uuidString,
                label: "Focus guarded hold",
                action: .hold(at: point(0.25, 0.75))
            )
        ])
        let gamepad = try GamepadControlProfile(
            packageID: controls.packageID,
            buttons: [GamepadButtonMapping(button: .a, bindingID: holdID)]
        ).validated(against: controls)
        var planner = try GamepadInputPlanner(controlProfile: controls, gamepadProfile: gamepad)

        XCTAssertFalse(planner.isInputEnabled)
        XCTAssertTrue(planner.step(.connected(GamepadDevice(id: deviceID))).events.isEmpty)
        XCTAssertNil(planner.connectedDeviceID)
        _ = planner.step(.focusGained(deviceID: nil))
        _ = planner.step(.connected(GamepadDevice(id: deviceID)))
        XCTAssertTrue(planner.isInputEnabled)
        XCTAssertEqual(
            planner.step(.buttonChanged(deviceID: deviceID, button: .a, pressed: true)).events,
            [.bindingDown(bindingID: holdID, direction: nil)]
        )

        XCTAssertEqual(
            planner.step(.focusLost(deviceID: nil)).events,
            [.bindingUp(bindingID: holdID)]
        )
        XCTAssertFalse(planner.isInputEnabled)
        XCTAssertNil(planner.connectedDeviceID)

        // A delayed callback from GameController must not reactivate a
        // mapping during the unfocused generation.
        XCTAssertTrue(
            planner.step(.buttonChanged(deviceID: deviceID, button: .a, pressed: true)).events.isEmpty
        )
        XCTAssertTrue(
            planner.step(.axisFrame(GamepadAxisFrame(
                deviceID: deviceID,
                values: [.leftX: 1, .leftY: 1]
            ))).events.isEmpty
        )

        _ = planner.step(.focusGained(deviceID: nil))
        _ = planner.step(.connected(GamepadDevice(id: deviceID)))
        XCTAssertEqual(
            planner.step(.buttonChanged(deviceID: deviceID, button: .a, pressed: true)).events,
            [.bindingDown(bindingID: holdID, direction: nil)]
        )
    }

    func testProfileCompatibilityRejectsMissingBindingAndPackageMismatch() throws {
        let controls = try profile([
            binding(
                "66666666-6666-6666-6666-666666666666",
                label: "Skill",
                action: .tap(at: point(0.8, 0.8))
            )
        ])
        let missingID = UUID(uuidString: "77777777-7777-7777-7777-777777777777")!
        XCTAssertThrowsError(
            try GamepadControlProfile(
                packageID: controls.packageID,
                buttons: [GamepadButtonMapping(button: .a, bindingID: missingID)]
            ).validated(against: controls)
        ) { error in
            XCTAssertEqual(error as? GamepadProfileValidationError, .missingBinding(missingID))
        }

        XCTAssertThrowsError(
            try GamepadControlProfile(
                packageID: "com.other.game",
                buttons: []
            ).validated(against: controls)
        ) { error in
            XCTAssertEqual(
                error as? GamepadProfileValidationError,
                .packageMismatch(expected: "com.other.game", actual: "com.example.game")
            )
        }
    }

    func testDerivedGamepadProfileReferencesExistingTypedBindingSources() throws {
        let buttonID = UUID(uuidString: "88888888-8888-8888-8888-888888888888")!
        let stickID = UUID(uuidString: "99999999-9999-9999-9999-999999999999")!
        let controls = try ControlProfile(
            name: "Opt-in gamepad controls",
            packageID: "com.example.game",
            bindings: [
                ControlBinding(
                    id: buttonID,
                    label: "Attack",
                    trigger: .key("gamepad_button_a"),
                    inputSource: .gamepadButton(.a),
                    action: .tap(at: point(0.8, 0.8))
                ),
                ControlBinding(
                    id: stickID,
                    label: "Move",
                    trigger: .key("gamepad_stick_left"),
                    inputSource: .gamepadStick(.left),
                    action: .joystick(center: .center, radius: 0.1, vector: vector(0, -1))
                )
            ]
        ).validated()

        let derived = try GamepadControlProfile.derived(from: controls).validated(against: controls)
        XCTAssertEqual(derived.buttons, [GamepadButtonMapping(button: .a, bindingID: buttonID)])
        XCTAssertEqual(derived.leftStick?.bindingID, stickID)
        XCTAssertTrue(derived.leftStick?.invertY == true)
        XCTAssertNil(derived.rightStick)
    }

    func testProfileRejectsDuplicateTypedGamepadSource() throws {
        let firstID = UUID(uuidString: "abababab-abab-abab-abab-abababababab")!
        let secondID = UUID(uuidString: "bcbcbcbc-bcbc-bcbc-bcbc-bcbcbcbcbcbc")!
        XCTAssertThrowsError(
            try ControlProfile(
                name: "Duplicate gamepad source",
                bindings: [
                    ControlBinding(
                        id: firstID,
                        label: "First",
                        trigger: .key("gamepad_button_a"),
                        inputSource: .gamepadButton(.a),
                        action: .tap(at: .center)
                    ),
                    ControlBinding(
                        id: secondID,
                        label: "Second",
                        trigger: .key("gamepad_button_a_2"),
                        inputSource: .gamepadButton(.a),
                        action: .tap(at: .center)
                    )
                ]
            ).validated()
        ) { error in
            XCTAssertEqual(
                error as? ControlValidationError,
                .duplicateInputSource(.gamepadButton(.a))
            )
        }
    }

    func testStickMappingRejectsNonAnalogExistingAction() throws {
        let tapID = UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!
        let controls = try profile([
            binding(
                tapID.uuidString,
                label: "Tap",
                action: .tap(at: point(0.5, 0.5))
            )
        ])
        XCTAssertThrowsError(
            try GamepadControlProfile(
                packageID: controls.packageID,
                leftStick: GamepadStickMapping(bindingID: tapID)
            ).validated(against: controls)
        ) { error in
            XCTAssertEqual(error as? GamepadProfileValidationError, .unsupportedBindingAction(tapID))
        }
    }
}
