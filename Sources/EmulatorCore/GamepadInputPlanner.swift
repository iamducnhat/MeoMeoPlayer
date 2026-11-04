import Foundation

public enum GamepadPlanFailure: LocalizedError, Equatable, Sendable {
    case ignoredDevice(UUID)

    public var errorDescription: String? {
        switch self {
        case .ignoredDevice(let id):
            return "Input from game controller \(id.uuidString) was ignored because another controller owns this session."
        }
    }
}

public struct GamepadPlan: Equatable, Sendable {
    public let events: [ControlInputEvent]
    public let failure: GamepadPlanFailure?

    public init(events: [ControlInputEvent] = [], failure: GamepadPlanFailure? = nil) {
        self.events = events
        self.failure = failure
    }
}

/// Converts a typed physical-controller stream into the existing control
/// planner's input events. It owns button/axis state so every terminal event
/// (disconnect, focus loss, stop or profile replacement) releases the same
/// control bindings that were activated by the controller.
public struct GamepadInputPlanner: Sendable {
    private let controlProfile: ControlProfile
    private let gamepadProfile: GamepadControlProfile
    private let buttonMappings: [GamepadButton: GamepadButtonMapping]
    private let stickMappings: [GamepadStick: GamepadStickMapping]

    private var activeDeviceID: UUID?
    private var inputEnabled = false
    private var activeButtons: [GamepadButton: UUID] = [:]
    private var activeStickBindings: [GamepadStick: UUID] = [:]
    private var axisValues: [GamepadAxis: Double] = [:]

    public init(
        controlProfile: ControlProfile,
        gamepadProfile: GamepadControlProfile
    ) throws {
        let validatedControls = try controlProfile.validated()
        let validatedGamepad = try gamepadProfile.validated(against: validatedControls)
        self.controlProfile = validatedControls
        self.gamepadProfile = validatedGamepad
        self.buttonMappings = Dictionary(
            uniqueKeysWithValues: validatedGamepad.buttons.map { ($0.button, $0) }
        )
        var mappings: [GamepadStick: GamepadStickMapping] = [:]
        if let left = validatedGamepad.leftStick { mappings[.left] = left }
        if let right = validatedGamepad.rightStick { mappings[.right] = right }
        self.stickMappings = mappings
    }

    public var connectedDeviceID: UUID? { activeDeviceID }
    public var isInputEnabled: Bool { inputEnabled }
    public var heldButtons: Set<GamepadButton> { Set(activeButtons.keys) }
    public var activeSticks: Set<GamepadStick> { Set(activeStickBindings.keys) }

    public mutating func step(_ event: GamepadInputEvent) -> GamepadPlan {
        switch event {
        case .focusGained(let deviceID):
            inputEnabled = true
            if let deviceID, activeDeviceID == nil {
                activeDeviceID = deviceID
            }
            return GamepadPlan()
        case .connected(let device):
            return connect(deviceID: device.id)
        case .disconnected(let deviceID):
            guard owns(deviceID) else { return GamepadPlan() }
            return terminalCleanup(clearDevice: true)
        case .buttonChanged(let deviceID, let button, let pressed):
            guard inputEnabled else { return GamepadPlan() }
            guard owns(deviceID) else { return ignored(deviceID) }
            return buttonChanged(button: button, pressed: pressed)
        case .axisChanged(let deviceID, let axis, let value):
            guard inputEnabled else { return GamepadPlan() }
            guard owns(deviceID) else { return ignored(deviceID) }
            axisValues[axis] = sanitizedAxis(value)
            guard let stick = axis.stick else { return GamepadPlan() }
            return update(sticks: [stick])
        case .axisFrame(let frame):
            guard inputEnabled else { return GamepadPlan() }
            guard owns(frame.deviceID) else { return ignored(frame.deviceID) }
            var sticks = Set<GamepadStick>()
            for (axis, value) in frame.values {
                axisValues[axis] = sanitizedAxis(value)
                if let stick = axis.stick { sticks.insert(stick) }
            }
            return update(sticks: sticks)
        case .focusLost(let deviceID):
            guard deviceID == nil || deviceID == activeDeviceID else { return GamepadPlan() }
            inputEnabled = false
            return terminalCleanup(clearDevice: true)
        case .stopped, .profileChanged:
            inputEnabled = false
            return terminalCleanup(clearDevice: true)
        }
    }

    /// Explicitly releases current gamepad ownership. Host lifecycle code can
    /// use this when a player window is torn down without waiting for a
    /// GameController disconnect notification.
    public mutating func cancelAll() -> GamepadPlan {
        inputEnabled = false
        return terminalCleanup(clearDevice: true)
    }

    private mutating func connect(deviceID: UUID) -> GamepadPlan {
        guard inputEnabled else { return GamepadPlan() }
        if let activeDeviceID, activeDeviceID != deviceID {
            return ignored(deviceID)
        }
        activeDeviceID = deviceID
        return GamepadPlan()
    }

    private func owns(_ deviceID: UUID) -> Bool {
        activeDeviceID == deviceID
    }

    private func ignored(_ deviceID: UUID) -> GamepadPlan {
        // A second physical controller must not mutate the first controller's
        // held state. Ignoring it is observable by the host without becoming
        // an Android input command.
        GamepadPlan(failure: .ignoredDevice(deviceID))
    }

    private mutating func buttonChanged(button: GamepadButton, pressed: Bool) -> GamepadPlan {
        guard let mapping = buttonMappings[button] else { return GamepadPlan() }
        if pressed {
            guard activeButtons[button] == nil else { return GamepadPlan() }
            activeButtons[button] = mapping.bindingID
            return GamepadPlan(events: [
                .bindingDown(bindingID: mapping.bindingID, direction: mapping.direction)
            ])
        }

        guard let bindingID = activeButtons.removeValue(forKey: button) else {
            return GamepadPlan()
        }
        return GamepadPlan(events: [.bindingUp(bindingID: bindingID)])
    }

    private mutating func update(sticks: Set<GamepadStick>) -> GamepadPlan {
        var events: [ControlInputEvent] = []
        for stick in [GamepadStick.left, .right] where sticks.contains(stick) {
            guard let mapping = stickMappings[stick] else { continue }
            let axes = stick.axes
            let vector = GamepadAxisMath.normalized(
                x: axisValues[axes.x] ?? 0,
                y: axisValues[axes.y] ?? 0,
                deadzone: gamepadProfile.deadzone,
                invertY: mapping.invertY
            )
            let isActive = vector != .zero
            if isActive {
                if activeStickBindings[stick] == nil {
                    activeStickBindings[stick] = mapping.bindingID
                    events.append(
                        .bindingDown(bindingID: mapping.bindingID, direction: vector)
                    )
                }
                events.append(
                    .joystickVector(
                        bindingID: mapping.bindingID,
                        vector: applySensitivity(vector, sensitivity: mapping.sensitivity)
                    )
                )
            } else if let bindingID = activeStickBindings.removeValue(forKey: stick) {
                // Return the touch to the configured center before releasing
                // it. This avoids leaving the mapped joystick at its last
                // non-zero point when the hardware returns to rest.
                events.append(.joystickVector(bindingID: bindingID, vector: .zero))
                events.append(.bindingUp(bindingID: bindingID))
            }
        }
        return GamepadPlan(events: events)
    }

    private mutating func terminalCleanup(clearDevice: Bool) -> GamepadPlan {
        var events: [ControlInputEvent] = []
        // Release buttons in a stable semantic order, then sticks. The order
        // is deterministic for tests and keeps terminal touch frames easy to
        // inspect while the existing ControlPlanner preserves every contact.
        for button in GamepadButton.allCases where activeButtons[button] != nil {
            if let bindingID = activeButtons.removeValue(forKey: button) {
                events.append(.bindingUp(bindingID: bindingID))
            }
        }
        for stick in [GamepadStick.left, .right] {
            guard let bindingID = activeStickBindings.removeValue(forKey: stick) else { continue }
            events.append(.joystickVector(bindingID: bindingID, vector: .zero))
            events.append(.bindingUp(bindingID: bindingID))
        }
        axisValues.removeAll(keepingCapacity: true)
        if clearDevice { activeDeviceID = nil }
        return GamepadPlan(events: events)
    }

    private func applySensitivity(_ vector: ControlVector, sensitivity: Double) -> ControlVector {
        let magnitude = hypot(vector.x, vector.y)
        guard magnitude.isFinite, magnitude > 0 else { return .zero }

        // Scale the radial magnitude once and clamp that magnitude, rather
        // than clamping x/y independently. Independent clamps bend diagonal
        // input (for example (.8, .2) * 2 becoming (1, .4)).
        let adjustedMagnitude = min(1, max(0, magnitude * sensitivity))
        let scale = adjustedMagnitude / magnitude
        return try! ControlVector(
            x: vector.x * scale,
            y: vector.y * scale
        )
    }

    private func sanitizedAxis(_ value: Double) -> Double {
        value.isFinite ? min(1, max(-1, value)) : 0
    }
}
