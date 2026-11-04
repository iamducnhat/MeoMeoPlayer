import Foundation

/// Logical buttons exposed by Apple's standard game controller profiles.
///
/// These values deliberately describe the controller's semantic buttons rather
/// than a vendor's HID usage. `GameControllerInputAdapter` performs the vendor
/// and profile-specific translation once, before events enter EmulatorCore.
public enum GamepadButton: String, Codable, CaseIterable, Hashable, Sendable {
    case a
    case b
    case x
    case y
    case leftShoulder
    case rightShoulder
    case leftTrigger
    case rightTrigger
    case leftThumbstick
    case rightThumbstick
    case dpadUp
    case dpadDown
    case dpadLeft
    case dpadRight
    case menu
    case options
    case home
    case guide
    case share

    public var title: String {
        switch self {
        case .a: return "A"
        case .b: return "B"
        case .x: return "X"
        case .y: return "Y"
        case .leftShoulder: return "Left shoulder"
        case .rightShoulder: return "Right shoulder"
        case .leftTrigger: return "Left trigger"
        case .rightTrigger: return "Right trigger"
        case .leftThumbstick: return "Left stick click"
        case .rightThumbstick: return "Right stick click"
        case .dpadUp: return "D-pad up"
        case .dpadDown: return "D-pad down"
        case .dpadLeft: return "D-pad left"
        case .dpadRight: return "D-pad right"
        case .menu: return "Menu"
        case .options: return "Options"
        case .home: return "Home"
        case .guide: return "Guide"
        case .share: return "Share"
        }
    }
}

/// The analogue axes that the host adapter can publish. Trigger values are
/// included because GameController exposes them as analogue button values, but
/// the initial mapping surface intentionally maps only the two stick pairs to
/// existing touch controls.
public enum GamepadAxis: String, Codable, CaseIterable, Hashable, Sendable {
    case leftX
    case leftY
    case rightX
    case rightY
    case leftTrigger
    case rightTrigger

    public var stick: GamepadStick? {
        switch self {
        case .leftX, .leftY: return .left
        case .rightX, .rightY: return .right
        case .leftTrigger, .rightTrigger: return nil
        }
    }
}

public enum GamepadStick: String, Codable, CaseIterable, Hashable, Sendable {
    case left
    case right

    public var title: String {
        switch self {
        case .left: return "Left stick"
        case .right: return "Right stick"
        }
    }

    public var axes: (x: GamepadAxis, y: GamepadAxis) {
        switch self {
        case .left: return (.leftX, .leftY)
        case .right: return (.rightX, .rightY)
        }
    }
}

public struct GamepadDevice: Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let name: String

    public init(id: UUID, name: String = "Game Controller") {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Game Controller"
            : name
    }
}

/// A coalesced set of analogue updates from one GameController callback
/// interval. Button transitions stay discrete events; only axes are coalesced
/// so a left-stick x/y callback pair produces one touch update.
public struct GamepadAxisFrame: Equatable, Sendable {
    public let deviceID: UUID
    public let values: [GamepadAxis: Double]

    public init(deviceID: UUID, values: [GamepadAxis: Double]) {
        self.deviceID = deviceID
        self.values = values.reduce(into: [:]) { result, entry in
            let value = entry.value.isFinite ? entry.value : 0
            result[entry.key] = min(1, max(-1, value))
        }
    }
}

/// Typed physical-controller input. The event stream stops at the host
/// control plane; it does not claim that Android received a native HID event.
public enum GamepadInputEvent: Equatable, Sendable {
    /// The host input surface has become the focused recipient. A controller
    /// is not admitted by `GamepadInputPlanner` until this event has opened a
    /// focus generation; the adapter follows it with connected events for
    /// the controllers currently present.
    case focusGained(deviceID: UUID?)
    case connected(GamepadDevice)
    case disconnected(deviceID: UUID)
    case buttonChanged(deviceID: UUID, button: GamepadButton, pressed: Bool)
    case axisChanged(deviceID: UUID, axis: GamepadAxis, value: Double)
    case axisFrame(GamepadAxisFrame)
    case focusLost(deviceID: UUID?)
    case stopped
    case profileChanged
}

/// Deterministic radial deadzone and clamp math shared by every physical
/// analogue source. Y inversion is applied in this one function so no later
/// layer can invert it a second time.
public enum GamepadAxisMath {
    public static func normalized(
        x rawX: Double,
        y rawY: Double,
        deadzone rawDeadzone: Double,
        invertY: Bool
    ) -> ControlVector {
        let x = rawX.isFinite ? min(1, max(-1, rawX)) : 0
        var y = rawY.isFinite ? min(1, max(-1, rawY)) : 0
        if invertY { y = -y }

        let deadzone = rawDeadzone.isFinite ? min(0.99, max(0, rawDeadzone)) : 0.99
        let magnitude = hypot(x, y)
        guard magnitude > deadzone, magnitude > 0 else { return .zero }

        // Rescale the post-deadzone magnitude to [0, 1], then clamp the
        // vector once more for callers that supplied a diagonal above unit
        // length. No per-axis deadzone is applied here.
        let scaledMagnitude = min(1, max(0, (magnitude - deadzone) / (1 - deadzone)))
        let scale = scaledMagnitude / magnitude
        let normalizedX = x * scale
        let normalizedY = y * scale
        return try! ControlVector(
            x: min(1, max(-1, normalizedX)),
            y: min(1, max(-1, normalizedY))
        )
    }
}

public struct GamepadButtonMapping: Codable, Equatable, Hashable, Sendable {
    public let button: GamepadButton
    public let bindingID: UUID
    /// Direction override for an existing directional d-pad/joystick action.
    /// A normal button mapping leaves this nil and uses the action's saved
    /// vector or key-group state.
    public let direction: ControlVector?

    public init(
        button: GamepadButton,
        bindingID: UUID,
        direction: ControlVector? = nil
    ) {
        self.button = button
        self.bindingID = bindingID
        self.direction = direction
    }
}

public struct GamepadStickMapping: Codable, Equatable, Hashable, Sendable {
    public let bindingID: UUID
    public let invertY: Bool
    public let sensitivity: Double

    public init(bindingID: UUID, invertY: Bool = false, sensitivity: Double = 1) {
        self.bindingID = bindingID
        self.invertY = invertY
        self.sensitivity = sensitivity
    }
}

public enum GamepadProfileValidationError: LocalizedError, Equatable, Sendable {
    case emptyProfileName
    case unsupportedSchemaVersion(Int)
    case invalidDeadzone(Double)
    case invalidSensitivity(Double)
    case duplicateButton(GamepadButton)
    case duplicateBinding(UUID)
    case missingBinding(UUID)
    case unsupportedBindingAction(UUID)
    case packageMismatch(expected: String, actual: String)

    public var errorDescription: String? {
        switch self {
        case .emptyProfileName:
            return "Gamepad profile name must not be empty."
        case .unsupportedSchemaVersion(let version):
            return "Gamepad profile schema version \(version) is not supported."
        case .invalidDeadzone(let value):
            return "Gamepad radial deadzone must be finite and between 0 and 0.99 (received \(value))."
        case .invalidSensitivity(let value):
            return "Gamepad stick sensitivity must be finite and between 0.01 and 8 (received \(value))."
        case .duplicateButton(let button):
            return "Gamepad button \(button.rawValue) is mapped more than once."
        case .duplicateBinding(let id):
            return "Control binding \(id.uuidString) is mapped more than once by this gamepad profile."
        case .missingBinding(let id):
            return "Gamepad mapping references missing control binding \(id.uuidString)."
        case .unsupportedBindingAction(let id):
            return "Control binding \(id.uuidString) cannot receive this gamepad mapping."
        case .packageMismatch(let expected, let actual):
            return "Gamepad profile targets package \(expected), but the active controls target \(actual)."
        }
    }
}

/// A host gamepad scheme that points at existing `ControlBinding` records.
/// It does not create a second touch/key action language, so the same planner,
/// contact allocator, bridge and macro recording path can consume the result.
public struct GamepadControlProfile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var packageID: String?
    public var buttons: [GamepadButtonMapping]
    public var leftStick: GamepadStickMapping?
    public var rightStick: GamepadStickMapping?
    public var deadzone: Double
    public var schemaVersion: Int

    public init(
        id: UUID = UUID(),
        name: String = "Gamepad Controls",
        packageID: String? = nil,
        buttons: [GamepadButtonMapping] = [],
        leftStick: GamepadStickMapping? = nil,
        rightStick: GamepadStickMapping? = nil,
        deadzone: Double = 0.12,
        schemaVersion: Int = 1
    ) {
        self.id = id
        self.name = name
        self.packageID = packageID
        self.buttons = buttons
        self.leftStick = leftStick
        self.rightStick = rightStick
        self.deadzone = deadzone
        self.schemaVersion = schemaVersion
    }

    /// Derives the physical-controller map from the same control bindings used
    /// by keyboard and pointer input. A host editor opts a binding in by
    /// attaching a typed `ControlBindingInputSource`; no separate action or
    /// config-only catalog entry is created.
    public static func derived(
        from controlProfile: ControlProfile,
        deadzone: Double = 0.12
    ) -> GamepadControlProfile {
        var buttons: [GamepadButtonMapping] = []
        var leftStick: GamepadStickMapping?
        var rightStick: GamepadStickMapping?

        for binding in controlProfile.bindings where binding.isEnabled {
            guard let source = binding.inputSource else { continue }
            switch source {
            case .gamepadButton(let button):
                buttons.append(GamepadButtonMapping(button: button, bindingID: binding.id))
            case .gamepadStick(let stick):
                let sensitivity: Double
                switch binding.action {
                case .aim(_, _, let value), .aimedSkill(_, _, let value):
                    sensitivity = min(8, max(0.01, value))
                default:
                    sensitivity = 1
                }
                let mapping = GamepadStickMapping(
                    bindingID: binding.id,
                    // GameController's positive y axis is the physical
                    // "up" direction; ControlVector uses positive y down
                    // for the guest's top-left coordinate system. Keep this
                    // conversion in the one shared normalization function.
                    invertY: true,
                    sensitivity: sensitivity
                )
                switch stick {
                case .left: leftStick = mapping
                case .right: rightStick = mapping
                }
            }
        }

        return GamepadControlProfile(
            id: controlProfile.id,
            name: controlProfile.name,
            packageID: controlProfile.packageID,
            buttons: buttons,
            leftStick: leftStick,
            rightStick: rightStick,
            deadzone: deadzone
        )
    }

    public func validated() throws -> GamepadControlProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GamepadProfileValidationError.emptyProfileName }
        guard schemaVersion == 1 else {
            throw GamepadProfileValidationError.unsupportedSchemaVersion(schemaVersion)
        }
        guard deadzone.isFinite, (0...0.99).contains(deadzone) else {
            throw GamepadProfileValidationError.invalidDeadzone(deadzone)
        }

        var seenButtons = Set<GamepadButton>()
        var seenBindings = Set<UUID>()
        for mapping in buttons {
            guard seenButtons.insert(mapping.button).inserted else {
                throw GamepadProfileValidationError.duplicateButton(mapping.button)
            }
            guard seenBindings.insert(mapping.bindingID).inserted else {
                throw GamepadProfileValidationError.duplicateBinding(mapping.bindingID)
            }
            try mapping.direction?.validate()
        }
        for mapping in [leftStick, rightStick].compactMap({ $0 }) {
            guard mapping.sensitivity.isFinite, (0.01...8).contains(mapping.sensitivity) else {
                throw GamepadProfileValidationError.invalidSensitivity(mapping.sensitivity)
            }
            guard seenBindings.insert(mapping.bindingID).inserted else {
                throw GamepadProfileValidationError.duplicateBinding(mapping.bindingID)
            }
        }

        var copy = self
        copy.name = trimmed
        return copy
    }

    /// Validates the references against the profile that owns the touch/key
    /// actions. This is the compatibility gate used before a live session is
    /// allowed to consume a physical controller.
    public func validated(against controlProfile: ControlProfile) throws -> GamepadControlProfile {
        let validatedGamepad = try validated()
        let validatedControls = try controlProfile.validated()
        if let expected = validatedGamepad.packageID,
           let actual = validatedControls.packageID,
           expected != actual {
            throw GamepadProfileValidationError.packageMismatch(expected: expected, actual: actual)
        }

        let bindings = Dictionary(
            uniqueKeysWithValues: validatedControls.bindings
                .filter(\.isEnabled)
                .map { ($0.id, $0) }
        )
        for mapping in validatedGamepad.buttons {
            guard let binding = bindings[mapping.bindingID] else {
                throw GamepadProfileValidationError.missingBinding(mapping.bindingID)
            }
            guard binding.action.canReceiveGamepadInput else {
                throw GamepadProfileValidationError.unsupportedBindingAction(mapping.bindingID)
            }
        }
        for mapping in [validatedGamepad.leftStick, validatedGamepad.rightStick].compactMap({ $0 }) {
            guard let binding = bindings[mapping.bindingID] else {
                throw GamepadProfileValidationError.missingBinding(mapping.bindingID)
            }
            guard binding.action.canReceiveGamepadStickInput else {
                throw GamepadProfileValidationError.unsupportedBindingAction(mapping.bindingID)
            }
        }
        return validatedGamepad
    }
}

private extension ControlAction {
    var canReceiveGamepadInput: Bool {
        switch self {
        case .tap, .hold, .repeatTap, .swipe,
             .dpad, .joystick, .directionalDpad, .directionalJoystick,
             .aim, .skill, .aimedSkill, .guestKey, .systemKey:
            return true
        case .scroll, .pinch:
            return false
        }
    }

    var canReceiveGamepadStickInput: Bool {
        switch self {
        case .dpad, .joystick, .directionalDpad, .directionalJoystick,
             .aim, .skill, .aimedSkill:
            return true
        case .tap, .hold, .repeatTap, .swipe, .scroll, .pinch, .guestKey, .systemKey:
            return false
        }
    }
}

/// Coalesces only axis samples. Button transitions are delivered immediately
/// by the host adapter, so a quick press/release cannot disappear inside one
/// frame. The latest value wins for each axis in a frame.
public struct GamepadAxisFrameCoalescer: Sendable {
    private var pending: [UUID: [GamepadAxis: Double]] = [:]

    public init() {}

    public mutating func append(deviceID: UUID, axis: GamepadAxis, value: Double) {
        let safeValue = value.isFinite ? min(1, max(-1, value)) : 0
        pending[deviceID, default: [:]][axis] = safeValue
    }

    public mutating func flush(deviceID: UUID) -> GamepadInputEvent? {
        guard let values = pending.removeValue(forKey: deviceID), !values.isEmpty else { return nil }
        return .axisFrame(GamepadAxisFrame(deviceID: deviceID, values: values))
    }

    public mutating func flushAll() -> [GamepadInputEvent] {
        let deviceIDs = pending.keys.sorted { $0.uuidString < $1.uuidString }
        return deviceIDs.compactMap { flush(deviceID: $0) }
    }

    public mutating func reset(deviceID: UUID? = nil) {
        if let deviceID {
            pending.removeValue(forKey: deviceID)
        } else {
            pending.removeAll(keepingCapacity: true)
        }
    }
}
