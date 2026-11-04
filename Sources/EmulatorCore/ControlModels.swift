import Foundation

/// Normalized guest coordinates. A control profile is independent of the
/// guest's physical pixel size and the host window's Retina scale.
public struct ControlPoint: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) throws {
        try Self.validate(x: x, y: y)
        self.x = x
        self.y = y
    }

    public func validate() throws {
        try Self.validate(x: x, y: y)
    }

    private static func validate(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
            throw ControlValidationError.invalidPoint(x: x, y: y)
        }
    }

    public static let center = try! ControlPoint(x: 0.5, y: 0.5)
}

public struct ControlVector: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) throws {
        try Self.validate(x: x, y: y)
        self.x = x
        self.y = y
    }

    public func validate() throws {
        try Self.validate(x: x, y: y)
    }

    private static func validate(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite, abs(x) <= 1, abs(y) <= 1 else {
            throw ControlValidationError.invalidVector(x: x, y: y)
        }
    }

    public static let zero = try! ControlVector(x: 0, y: 0)
}

/// Physical guest dimensions used to convert short-edge control distances to
/// the guest's independently normalized x/y coordinates. A profile remains
/// resolution independent: this value belongs to the active guest session,
/// not to persisted profile data.
public struct ControlDisplayMetrics: Codable, Equatable, Hashable, Sendable {
    public let width: Double
    public let height: Double
    public let shortEdge: Double

    public init(width: Double, height: Double) throws {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw ControlValidationError.invalidDisplaySize(width: width, height: height)
        }
        self.width = width
        self.height = height
        self.shortEdge = min(width, height)
    }

    /// Unit-square fallback retained for existing callers that do not yet
    /// have a guest frame size. It preserves the historical normalized math.
    public static let normalized = try! ControlDisplayMetrics(width: 1, height: 1)
}

public enum ControlMouseButton: String, Codable, CaseIterable, Hashable, Sendable {
    case left
    case right
    case middle
}

public enum ControlGesturePhase: String, Codable, Hashable, Sendable {
    case began
    case changed
    case ended
    case cancelled
}

/// The contact ranges are part of the input bridge contract. They keep
/// physical mouse contacts, pinch contacts, editable game mappings, and macro
/// playback from silently reusing the same Android pointer ID.
public enum ControlContactID {
    /// The host control contract reserves sixteen physical pointer slots.
    /// RuntimeBridge currently accepts at most ten active points per touch
    /// event (see `RuntimeBridge/runtime_bridge.py:53`); its protobuf
    /// identifier is a separate int32 field. Macro scripts may use a larger
    /// logical ID namespace, but those IDs must be mapped into this bounded
    /// host range before a frame is sent to Android.
    public static let physicalRange = 0...15
    /// Macro scripts intentionally keep a wider logical namespace than the
    /// Android transport.  The coordinator maps this range to a free
    /// physical slot before a touch is sent; the script value is never sent
    /// to Android as an identifier.
    public static let macroLogicalRange = 0...1_024
    public static let manualPrimary = 0
    public static let manualSecondary = 1
    public static let pinchFirst = 2
    public static let pinchSecond = 3
    public static let mappingRange = 4...13
    public static let macroRange = 14...15
    public static let maximumPhysicalID = physicalRange.upperBound
    /// Descriptive compatibility alias: this is a physical ID, never a
    /// macro script ID.
    public static let maximumPlannerID = maximumPhysicalID
}

/// A logical owner of a physical guest contact. The allocator keeps a slot
/// stable until that owner releases it and never releases another owner's
/// contact as a side effect.
public enum ControlContactOwner: Codable, Equatable, Hashable, Sendable {
    case manualPrimary
    case manualSecondary
    case pinchFirst
    case pinchSecond
    case mapping(UUID)
    case macro(Int)

    public var displayName: String {
        switch self {
        case .manualPrimary: return "manual primary"
        case .manualSecondary: return "manual secondary"
        case .pinchFirst: return "pinch first"
        case .pinchSecond: return "pinch second"
        case .mapping(let id): return "mapping \(id.uuidString)"
        case .macro(let id): return "macro \(id)"
        }
    }
}

public enum ControlContactAllocationError: LocalizedError, Equatable, Sendable {
    case invalidCapacity(Int)
    case capacityExceeded(requested: Int, maximum: Int)
    case noPhysicalSlot(ControlContactOwner)

    public var errorDescription: String? {
        switch self {
        case .invalidCapacity(let capacity):
            return "The guest input backend capacity must be between 1 and \(ControlContactID.physicalRange.count) contacts (received \(capacity))."
        case .capacityExceeded(let requested, let maximum):
            return "The control plan needs \(requested) simultaneous contacts, but the guest backend accepts at most \(maximum)."
        case .noPhysicalSlot(let owner):
            return "No physical contact slot is available for \(owner.displayName)."
        }
    }
}

/// Central contact allocator shared by manual input, editable game mappings,
/// and macro playback. A macro's logical `touch(id:)` value is not used as an
/// Android pointer ID directly.
public struct ControlContactAllocator: Codable, Equatable, Sendable {
    private var allocations: [ControlContactOwner: Int]
    public let maximumActiveContacts: Int

    /// RuntimeBridge/runtime_bridge.py declares `MAX_TOUCHES = 10` and
    /// rejects a TouchEvent whose `touches` array is larger than that value.
    /// Keep this default tied to that source fact; a different backend must
    /// negotiate and inject its own truthful capability.
    public static let defaultMaximumActiveContacts = 10

    public init(maximumActiveContacts: Int = ControlContactAllocator.defaultMaximumActiveContacts) {
        // Keep the non-throwing convenience initializer safe for restored
        // settings. Call `init(validatingMaximumActiveContacts:)` when a
        // malformed backend capability must be surfaced to the caller.
        self.maximumActiveContacts = min(
            max(maximumActiveContacts, 1),
            ControlContactID.physicalRange.count
        )
        allocations = [
            .manualPrimary: ControlContactID.manualPrimary,
            .manualSecondary: ControlContactID.manualSecondary,
            .pinchFirst: ControlContactID.pinchFirst,
            .pinchSecond: ControlContactID.pinchSecond
        ]
    }

    public init(validatingMaximumActiveContacts maximumActiveContacts: Int) throws {
        guard (1...ControlContactID.physicalRange.count).contains(maximumActiveContacts) else {
            throw ControlContactAllocationError.invalidCapacity(maximumActiveContacts)
        }
        self.init(maximumActiveContacts: maximumActiveContacts)
    }

    public var allocatedIDs: Set<Int> { Set(allocations.values) }
    public var owners: [ControlContactOwner: Int] { allocations }

    public func id(for owner: ControlContactOwner) -> Int? {
        allocations[owner]
    }

    public func owner(for physicalID: Int) -> ControlContactOwner? {
        allocations.first(where: { $0.value == physicalID })?.key
    }

    public func validate(activeContactCount: Int) throws {
        guard activeContactCount >= 0 else {
            throw ControlContactAllocationError.capacityExceeded(
                requested: activeContactCount,
                maximum: maximumActiveContacts
            )
        }
        guard activeContactCount <= maximumActiveContacts else {
            throw ControlContactAllocationError.capacityExceeded(
                requested: activeContactCount,
                maximum: maximumActiveContacts
            )
        }
    }

    public func canRepresent(activeContactCount: Int) -> Bool {
        (0...maximumActiveContacts).contains(activeContactCount)
    }

    /// Acquires a stable slot. Mapping owners normally use 4…13. Macro
    /// owners prefer 14…15 and then use another free mapping slot. Manual
    /// and pinch IDs are deliberately excluded because those contacts are
    /// owned by AppKit and must never be reused by a macro.
    public mutating func acquire(
        owner: ControlContactOwner,
        preferredRange: ClosedRange<Int>? = nil,
        excluding excludedIDs: Set<Int> = []
    ) -> Int? {
        if let existing = allocations[owner] { return existing }

        let preferred: [Int]
        if let preferredRange {
            preferred = physicalIDs(in: preferredRange)
        } else {
            switch owner {
            case .mapping:
                preferred = Array(ControlContactID.mappingRange)
            case .macro:
                preferred = Array(ControlContactID.macroRange)
                    + Array(ControlContactID.mappingRange)
            default:
                preferred = Array(ControlContactID.physicalRange)
            }
        }

        guard let candidate = preferred.first(where: {
            !allocatedIDs.contains($0) && !excludedIDs.contains($0)
        }) else {
            return nil
        }
        allocations[owner] = candidate
        return candidate
    }

    public mutating func acquireOrThrow(
        owner: ControlContactOwner,
        preferredRange: ClosedRange<Int>? = nil
    ) throws -> Int {
        guard let id = acquire(owner: owner, preferredRange: preferredRange) else {
            throw ControlContactAllocationError.noPhysicalSlot(owner)
        }
        return id
    }

    /// Built-in manual and pinch owners remain reserved. Dynamic owners can
    /// only release their own logical allocation.
    public mutating func release(owner: ControlContactOwner) {
        switch owner {
        case .manualPrimary, .manualSecondary, .pinchFirst, .pinchSecond:
            return
        case .mapping, .macro:
            allocations.removeValue(forKey: owner)
        }
    }

    public mutating func reset() {
        self = ControlContactAllocator(maximumActiveContacts: maximumActiveContacts)
    }

    private func physicalIDs(in range: ClosedRange<Int>) -> [Int] {
        let lower = max(range.lowerBound, ControlContactID.physicalRange.lowerBound)
        let upper = min(range.upperBound, ControlContactID.physicalRange.upperBound)
        guard lower <= upper else { return [] }
        return Array(lower...upper)
    }
}

/// Four keyboard directions that drive one continuous guest contact.  The
/// group is a typed trigger rather than four unrelated bindings, so pressing
/// W+A produces one diagonal contact and releasing A returns that same
/// contact to W without lifting it.
public struct ControlDirectionalKeyGroup: Codable, Equatable, Hashable, Sendable {
    public let up: String
    public let down: String
    public let left: String
    public let right: String

    public init(up: String, down: String, left: String, right: String) {
        self.up = Self.normalized(up)
        self.down = Self.normalized(down)
        self.left = Self.normalized(left)
        self.right = Self.normalized(right)
    }

    public static let wasd = ControlDirectionalKeyGroup(
        up: "W",
        down: "S",
        left: "A",
        right: "D"
    )

    public var keys: Set<String> {
        [up, down, left, right]
    }

    public func validate() throws {
        let values = [up, down, left, right]
        guard values.allSatisfy({ !$0.isEmpty }) else {
            throw ControlValidationError.invalidAction("directional key groups need four non-empty keys")
        }
        guard values.count == Set(values).count else {
            throw ControlValidationError.invalidAction("directional key groups need four distinct keys")
        }
        for (index, value) in values.enumerated() {
            try ControlAction.validateKey(value, field: "direction key \(index + 1)")
        }
    }

    /// Returns a normalized vector in the guest screen coordinate system.
    /// Positive y points down, so the conventional W/A/S/D group maps W to
    /// (0,-1) and S to (0,1). Opposite keys cancel and diagonals are scaled
    /// to unit length instead of becoming faster than cardinal movement.
    public func vector(for activeKeys: Set<String>) -> ControlVector {
        let active = Set(activeKeys.map(Self.normalized))
        var x = (active.contains(right) ? 1.0 : 0.0) - (active.contains(left) ? 1.0 : 0.0)
        var y = (active.contains(down) ? 1.0 : 0.0) - (active.contains(up) ? 1.0 : 0.0)
        let length = hypot(x, y)
        if length > 1 {
            x /= length
            y /= length
        }
        return try! ControlVector(x: x, y: y)
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public enum ControlTrigger: Codable, Equatable, Hashable, Sendable {
    case key(String)
    case mouseButton(ControlMouseButton)
    case directionalKeys(ControlDirectionalKeyGroup)
    /// A native scroll gesture. Its physical delta is supplied by the input
    /// event, so a persisted trigger has no textual payload.
    case scroll
    /// A native trackpad magnification gesture. Its signed delta is supplied
    /// by the input event and accumulated for the configured marker.
    case pinch

    public func validate() throws {
        switch self {
        case .key(let key):
            try ControlAction.validateKey(key, field: "trigger key")
        case .mouseButton:
            break
        case .directionalKeys(let group):
            try group.validate()
        case .scroll, .pinch:
            break
        }
    }
}

/// Identifies an optional physical source for a binding while preserving the
/// existing keyboard/mouse trigger contract. A gamepad source is consumed by
/// `GamepadInputPlanner`; the regular `ControlPlanner` still owns the action,
/// contact allocation, and bridge-facing command generation.
public enum ControlBindingInputSource: Codable, Equatable, Hashable, Sendable {
    case gamepadButton(GamepadButton)
    case gamepadStick(GamepadStick)
}

/// Canonical Android system actions. These are deliberately typed so a
/// profile cannot route an arbitrary guest key through the named-key bridge
/// command. The aliases keep older editor values readable while every
/// runtime command uses the canonical Android spelling.
public enum ControlSystemKey: String, Codable, CaseIterable, Hashable, Sendable {
    case goBack = "GoBack"
    case goHome = "GoHome"
    case appSwitch = "AppSwitch"
    case power = "Power"

    public init?(named value: String) {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "back", "goback":
            self = .goBack
        case "home", "gohome":
            self = .goHome
        case "recent", "recentapps", "appswitch":
            self = .appSwitch
        case "power":
            self = .power
        default:
            return nil
        }
    }
}

/// Actions are semantic guest operations. Host Command shortcuts are not a
/// valid trigger: those shortcuts remain commands for macOS and never become
/// accidental in-game controls.
public enum ControlAction: Codable, Equatable, Hashable, Sendable {
    case tap(at: ControlPoint)
    case hold(at: ControlPoint)
    case repeatTap(at: ControlPoint, count: Int, interval: TimeInterval)
    case swipe(from: ControlPoint, to: ControlPoint, duration: TimeInterval)
    case dpad(center: ControlPoint, radius: Double, direction: ControlVector)
    case joystick(center: ControlPoint, radius: Double, vector: ControlVector)
    /// A directional group drives this one contact. The vector is derived
    /// from the group's currently pressed keys rather than stored per key.
    case directionalDpad(center: ControlPoint, radius: Double)
    case directionalJoystick(center: ControlPoint, radius: Double)
    case aim(center: ControlPoint, radius: Double, sensitivity: Double)
    case skill(at: ControlPoint)
    /// Holds a skill contact from key-down through mouse movement and
    /// releases/casts it on key-up. Mouse movement updates this contact while
    /// any other active joystick contacts remain in the same touch frame.
    case aimedSkill(at: ControlPoint, radius: Double, sensitivity: Double)
    case scroll(at: ControlPoint, deltaX: Double, deltaY: Double)
    case pinch(center: ControlPoint, radius: Double, scale: Double)
    case guestKey(String)
    case systemKey(ControlSystemKey)

    public var requiresMappingContact: Bool {
        switch self {
        case .tap, .hold, .repeatTap, .swipe, .dpad, .joystick,
             .directionalDpad, .directionalJoystick, .aim, .skill, .aimedSkill:
            return true
        case .scroll, .pinch, .guestKey, .systemKey:
            return false
        }
    }

    public var isPointerDriven: Bool {
        switch self {
        case .aim, .aimedSkill:
            return true
        default:
            return false
        }
    }

    public func validate() throws {
        switch self {
        case .tap(let point), .hold(let point), .skill(let point):
            try point.validate()
        case .repeatTap(let point, let count, let interval):
            try point.validate()
            guard (1...100).contains(count), interval.isFinite, (0.01...5).contains(interval) else {
                throw ControlValidationError.invalidAction("repeat tap count must be 1…100 and interval must be 0.01…5 seconds")
            }
        case .swipe(let from, let to, let duration):
            try from.validate(); try to.validate()
            guard duration.isFinite, (0...30).contains(duration) else {
                throw ControlValidationError.invalidAction("swipe duration must be 0…30 seconds")
            }
        case .dpad(let center, let radius, let direction), .joystick(let center, let radius, let direction):
            try center.validate()
            try direction.validate()
            try Self.validateRadius(radius)
            try Self.validateVector(direction)
        case .directionalDpad(let center, let radius), .directionalJoystick(let center, let radius):
            try center.validate()
            try Self.validateRadius(radius)
        case .aim(let center, let radius, let sensitivity):
            try center.validate()
            try Self.validateRadius(radius)
            guard sensitivity.isFinite, (0.01...8).contains(sensitivity) else {
                throw ControlValidationError.invalidAction("aim sensitivity must be 0.01…8")
            }
        case .aimedSkill(let point, let radius, let sensitivity):
            try point.validate()
            try Self.validateRadius(radius)
            guard sensitivity.isFinite, (0.01...8).contains(sensitivity) else {
                throw ControlValidationError.invalidAction("aimed skill sensitivity must be 0.01…8")
            }
        case .scroll(let point, let deltaX, let deltaY):
            try point.validate()
            guard deltaX.isFinite, deltaY.isFinite, abs(deltaX) <= 2_048, abs(deltaY) <= 2_048 else {
                throw ControlValidationError.invalidAction("scroll deltas must be finite and within ±2048")
            }
        case .pinch(let center, let radius, let scale):
            try center.validate()
            try Self.validateRadius(radius)
            guard scale.isFinite, (0.1...4).contains(scale) else {
                throw ControlValidationError.invalidAction("pinch scale must be 0.1…4")
            }
        case .guestKey(let key):
            try Self.validateKey(key, field: "guest key")
        case .systemKey:
            break
        }
    }

    static func validateRadius(_ radius: Double) throws {
        guard radius.isFinite, (0.01...0.25).contains(radius) else {
            throw ControlValidationError.invalidAction("contact radius must be 0.01…0.25 of the guest display short edge")
        }
    }

    static func validateVector(_ vector: ControlVector) throws {
        guard vector.x.isFinite, vector.y.isFinite,
              abs(vector.x) <= 1, abs(vector.y) <= 1,
              abs(vector.x) + abs(vector.y) > 0 else {
            throw ControlValidationError.invalidAction("direction must be finite and non-zero")
        }
    }

    static func validateKey(_ key: String, field: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 64 else {
            throw ControlValidationError.invalidAction("\(field) must not be empty and must be at most 64 characters")
        }
        let lower = value.lowercased()
        guard !lower.contains("command"), !lower.contains("cmd"), !value.contains("⌘") else {
            throw ControlValidationError.commandShortcutNotAllowed(key)
        }
    }
}

public struct ControlBinding: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var label: String
    public var trigger: ControlTrigger
    /// Optional typed host source. Existing profiles decode with `nil`; this
    /// field lets a gamepad mapping point at the same binding without creating
    /// a second touch or key action language.
    public var inputSource: ControlBindingInputSource?
    public var action: ControlAction
    /// Optional explicit mapping slot. When nil, the planner assigns the next
    /// deterministic slot in `ControlContactID.mappingRange`.
    public var contactID: Int?
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        label: String,
        trigger: ControlTrigger,
        inputSource: ControlBindingInputSource? = nil,
        action: ControlAction,
        contactID: Int? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.trigger = trigger
        self.inputSource = inputSource
        self.action = action
        self.contactID = contactID
        self.isEnabled = isEnabled
    }
}

public enum ControlValidationError: LocalizedError, Equatable, Sendable {
    case emptyProfileName
    case unsupportedSchemaVersion(Int)
    case invalidDisplaySize(width: Double, height: Double)
    case emptyBindingLabel
    case invalidPoint(x: Double, y: Double)
    case invalidVector(x: Double, y: Double)
    case invalidAction(String)
    case duplicateBindingID(UUID)
    case duplicateInputSource(ControlBindingInputSource)
    case duplicateTrigger(ControlTrigger)
    case duplicateContactID(Int)
    case unsupportedContactID(Int)
    case tooManyContactBindings(Int)
    case commandShortcutNotAllowed(String)
    case invalidTimestamp(previous: TimeInterval, requested: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .emptyProfileName:
            return "Control profile name must not be empty."
        case .unsupportedSchemaVersion(let version):
            return "Control profile schema version \(version) is not supported."
        case .invalidDisplaySize(let width, let height):
            return "Guest display size must be finite and positive (received \(width) × \(height))."
        case .emptyBindingLabel:
            return "Control label must not be empty."
        case .invalidPoint(let x, let y):
            return "Control point must be finite and normalized to 0…1 (received \(x), \(y))."
        case .invalidVector(let x, let y):
            return "Control vector must be finite and within ±1 (received \(x), \(y))."
        case .invalidAction(let message):
            return "Invalid control action: \(message)."
        case .duplicateBindingID(let id):
            return "Control binding ID \(id.uuidString) is used more than once."
        case .duplicateInputSource(let source):
            switch source {
            case .gamepadButton(let button):
                return "Gamepad button \(button.title) is assigned to more than one control."
            case .gamepadStick(let stick):
                return "Gamepad \(stick.title.lowercased()) is assigned to more than one control."
            }
        case .duplicateTrigger(let trigger):
            return "The trigger \(trigger.displayName) is assigned more than once."
        case .duplicateContactID(let id):
            return "Touch contact ID \(id) is assigned more than once."
        case .unsupportedContactID(let id):
            return "Touch contact ID \(id) is reserved or outside the editable mapping range."
        case .tooManyContactBindings(let count):
            return "This profile needs \(count) mapping contacts; the editable range supports at most \(ControlContactID.mappingRange.count)."
        case .commandShortcutNotAllowed(let key):
            return "Host Command shortcuts stay with macOS and cannot be mapped to Android: \(key)."
        case .invalidTimestamp(let previous, let requested):
            return "Planner time moved backwards from \(previous) to \(requested)."
        }
    }
}

private extension ControlTrigger {
    var displayName: String {
        switch self {
        case .key(let key): return "key \(key)"
        case .mouseButton(let button): return "mouse \(button.rawValue)"
        case .directionalKeys(let group):
            return "directional keys \(group.up)/\(group.left)/\(group.down)/\(group.right)"
        case .scroll: return "native scroll"
        case .pinch: return "native pinch"
        }
    }
}

/// A per-game control profile. The optional package ID allows the launcher to
/// select the profile after it identifies the foreground Android package.
public struct ControlProfile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var packageID: String?
    public var bindings: [ControlBinding]
    public var mouseSensitivity: Double
    public var updatedAt: Date
    public var schemaVersion: Int

    public init(
        id: UUID = UUID(),
        name: String,
        packageID: String? = nil,
        bindings: [ControlBinding] = [],
        mouseSensitivity: Double = 1,
        updatedAt: Date = Date(),
        schemaVersion: Int = 1
    ) {
        self.id = id
        self.name = name
        self.packageID = packageID
        self.bindings = bindings
        self.mouseSensitivity = mouseSensitivity
        self.updatedAt = updatedAt
        self.schemaVersion = schemaVersion
    }

    public func validated() throws -> ControlProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ControlValidationError.emptyProfileName }
        guard schemaVersion == 1 else {
            throw ControlValidationError.unsupportedSchemaVersion(schemaVersion)
        }
        guard mouseSensitivity.isFinite, (0.01...8).contains(mouseSensitivity) else {
            throw ControlValidationError.invalidAction("mouse sensitivity must be 0.01…8")
        }
        var triggers = Set<ControlTrigger>()
        var inputSources = Set<ControlBindingInputSource>()
        var bindingIDs = Set<UUID>()
        var contactIDs = Set<Int>()
        for binding in bindings where binding.isEnabled {
            guard bindingIDs.insert(binding.id).inserted else {
                throw ControlValidationError.duplicateBindingID(binding.id)
            }
            guard !binding.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ControlValidationError.emptyBindingLabel
            }
            try binding.trigger.validate()
            if let inputSource = binding.inputSource {
                guard inputSources.insert(inputSource).inserted else {
                    throw ControlValidationError.duplicateInputSource(inputSource)
                }
            } else {
                guard triggers.insert(binding.trigger).inserted else {
                    throw ControlValidationError.duplicateTrigger(binding.trigger)
                }
            }
            try binding.action.validate()
            switch (binding.trigger, binding.action) {
            case (.scroll, .scroll), (.pinch, .pinch):
                break
            case (.scroll, _):
                throw ControlValidationError.invalidAction("a native scroll trigger must drive a scroll action")
            case (.pinch, _):
                throw ControlValidationError.invalidAction("a native pinch trigger must drive a pinch action")
            default:
                break
            }
            if case .directionalKeys = binding.trigger {
                switch binding.action {
                case .dpad, .joystick, .directionalDpad, .directionalJoystick:
                    break
                default:
                    throw ControlValidationError.invalidAction(
                        "directional key groups must drive a dpad or joystick action"
                    )
                }
            }
            if binding.action.requiresMappingContact {
                if let id = binding.contactID {
                    guard ControlContactID.mappingRange.contains(id) else {
                        throw ControlValidationError.unsupportedContactID(id)
                    }
                    guard contactIDs.insert(id).inserted else {
                        throw ControlValidationError.duplicateContactID(id)
                    }
                }
            } else if let id = binding.contactID {
                throw ControlValidationError.unsupportedContactID(id)
            }
        }
        var copy = self
        copy.name = trimmed
        return copy
    }

    /// Converts the original `KeyMapping` schema without changing that schema
    /// or its Codable representation. Values in [0,1] are already normalized;
    /// legacy pixel coordinates are normalized using the caller's display size.
    public static func migrating(
        legacy mappings: [KeyMapping],
        displayWidth: Int = 1_600,
        displayHeight: Int = 900,
        name: String = "Default Controls"
    ) throws -> ControlProfile {
        let width = max(1, displayWidth)
        let height = max(1, displayHeight)
        let bindings = try mappings.map { mapping in
            let x = mapping.x >= 0 && mapping.x <= 1 ? mapping.x : mapping.x / Double(width)
            let y = mapping.y >= 0 && mapping.y <= 1 ? mapping.y : mapping.y / Double(height)
            let point = try ControlPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
            return ControlBinding(
                label: mapping.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? mapping.key : mapping.label,
                trigger: .key(mapping.key),
                action: .tap(at: point)
            )
        }
        return try ControlProfile(name: name, bindings: bindings).validated()
    }

    public func duplicated(name: String? = nil) throws -> ControlProfile {
        var copy = self
        copy.id = UUID()
        copy.name = name ?? "\(self.name) Copy"
        copy.updatedAt = Date()
        return try copy.validated()
    }

    public static func empty(name: String = "New Game Controls", packageID: String? = nil) -> ControlProfile {
        ControlProfile(name: name, packageID: packageID)
    }
}

public struct ControlProfileLibrary: Codable, Equatable, Sendable {
    public var profiles: [ControlProfile]
    public var selectedProfileID: UUID?

    public init(profiles: [ControlProfile] = [], selectedProfileID: UUID? = nil) {
        self.profiles = profiles
        self.selectedProfileID = selectedProfileID
    }

    public func validated() throws -> ControlProfileLibrary {
        var seen = Set<UUID>()
        var copy = self
        for profile in profiles {
            guard seen.insert(profile.id).inserted else { throw ControlValidationError.invalidAction("profile IDs must be unique") }
            _ = try profile.validated()
        }
        if let selectedProfileID, !seen.contains(selectedProfileID) {
            copy.selectedProfileID = nil
        }
        return copy
    }
}
