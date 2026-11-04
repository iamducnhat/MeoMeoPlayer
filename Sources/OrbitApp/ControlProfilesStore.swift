import Foundation
import SwiftUI
import UniformTypeIdentifiers
import EmulatorCore

/// A host-side control profile.  The profile is deliberately display
/// independent: marker positions are normalized to the Android content
/// rectangle, so a profile survives a change of window size, Retina scale,
/// and the guest's configured resolution.
struct HostControlProfile: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    /// An optional Android package name.  `nil` means the profile is the
    /// manual/default profile and is never silently selected for another app.
    var packageIdentifier: String?
    var bindings: [HostControlBinding]
    var overlay: HostControlOverlay
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String = "Default controls",
        packageIdentifier: String? = nil,
        bindings: [HostControlBinding] = [],
        overlay: HostControlOverlay = .init(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.packageIdentifier = packageIdentifier
        self.bindings = bindings
        self.overlay = overlay
        self.updatedAt = updatedAt
    }

    /// Compatibility with the existing input bridge.  Only the simple
    /// keyboard-to-touch bindings are projected here; richer actions remain
    /// in the profile until the core planner consumes them.  This avoids
    /// pretending that an analog stick or pinch can be expressed as one
    /// static `KeyMapping`.
    var legacyKeyMappings: [KeyMapping] {
        bindings.compactMap { binding in
            guard binding.trigger == .keyboard,
                  binding.action == .touch,
                  binding.triggerValue.count == 1,
                  binding.x.isFinite, binding.y.isFinite else { return nil }
            return KeyMapping(
                id: binding.id,
                key: binding.triggerValue,
                x: min(1, max(0, binding.x)),
                y: min(1, max(0, binding.y)),
                label: binding.label
            )
        }
    }

    /// The profile toggle represents the shared core profile, not just the
    /// legacy keyboard-to-touch projection.  Rich controls such as an analog
    /// stick, aimed skill, pinch, or a guest-key action still need the host
    /// input planner even when they have no `KeyMapping` counterpart.
    var mappingEnabled: Bool {
        !coreProfile.bindings.isEmpty && coreValidationMessage == nil
    }

    mutating func touchUpToDate() {
        updatedAt = Date()
    }
}

enum HostControlTrigger: String, Codable, CaseIterable, Identifiable, Sendable {
    case keyboard
    case primaryClick
    case secondaryClick
    case middleClick
    case scroll
    case pinch
    case gamepadButton
    case gamepadLeftStick
    case gamepadRightStick

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keyboard: return "Keyboard"
        case .primaryClick: return "Primary click"
        case .secondaryClick: return "Secondary click"
        case .middleClick: return "Middle click"
        case .scroll: return "Scroll"
        case .pinch: return "Pinch"
        case .gamepadButton: return "Gamepad button"
        case .gamepadLeftStick: return "Gamepad left stick"
        case .gamepadRightStick: return "Gamepad right stick"
        }
    }

    var isGamepad: Bool {
        switch self {
        case .gamepadButton, .gamepadLeftStick, .gamepadRightStick: return true
        default: return false
        }
    }
}

enum HostControlAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case touch
    case hold
    case analogStick
    case dpad
    case aim
    case swipe
    case scroll
    case pinch
    case skill
    case key
    case systemKey

    var id: String { rawValue }

    var title: String {
        switch self {
        case .touch: return "Touch"
        case .hold: return "Hold"
        case .analogStick: return "Analog stick"
        case .dpad: return "Directional pad"
        case .aim: return "Aim"
        case .swipe: return "Swipe"
        case .scroll: return "Scroll"
        case .pinch: return "Pinch"
        case .skill: return "Skill"
        case .key: return "Android key"
        case .systemKey: return "System key"
        }
    }
}

/// Four physical keys that share one continuous joystick contact. Keeping the
/// group together is what lets W+A become a normalized diagonal and lets a
/// released key fall back to the other held direction without lifting the
/// guest pointer.
struct HostDirectionalKeys: Codable, Equatable, Sendable {
    var up: String
    var down: String
    var left: String
    var right: String

    init(up: String = "w", down: String = "s", left: String = "a", right: String = "d") {
        self.up = up
        self.down = down
        self.left = left
        self.right = right
    }

    static let wasd = HostDirectionalKeys()

    var coreGroup: ControlDirectionalKeyGroup {
        ControlDirectionalKeyGroup(up: up, down: down, left: left, right: right)
    }

    var values: [String] { [up, down, left, right] }

    var isValid: Bool {
        values.allSatisfy { MeoControlKeyCodec.isValid($0) }
            && Set(values.map(MeoControlKeyCodec.normalized)).count == values.count
    }
}

/// One mapping marker and its input trigger.  The model intentionally keeps
/// the geometry as normalized scalars so the editor and runtime share one
/// coordinate contract.  `x2/y2` are used by swipes and `radius` by analog
/// sticks; unused fields remain harmlessly persisted for editing continuity.
struct HostControlBinding: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var label: String
    var trigger: HostControlTrigger
    var triggerValue: String
    var action: HostControlAction
    var x: Double
    var y: Double
    var x2: Double
    var y2: Double
    var radius: Double
    var duration: Double
    var repeatCount: Int
    var value: Double
    /// Android key emitted by an `.key` or `.systemKey` action.  This is
    /// intentionally separate from `triggerValue`: a physical `W` trigger
    /// may cast an Android DPAD event, and conflating the two made that
    /// mapping impossible to express safely.
    var targetKey: String
    /// Present for directional joystick and d-pad actions.  Older profiles
    /// leave it nil and continue to use their saved endpoint vector until the
    /// user edits the control.
    var directionalKeys: HostDirectionalKeys?

    init(
        id: UUID = UUID(),
        label: String = "New control",
        trigger: HostControlTrigger = .keyboard,
        triggerValue: String = "",
        action: HostControlAction = .touch,
        x: Double = 0.5,
        y: Double = 0.5,
        x2: Double = 0.7,
        y2: Double = 0.5,
        radius: Double = 0.12,
        duration: Double = 0.25,
        repeatCount: Int = 1,
        value: Double = 1,
        targetKey: String = "",
        directionalKeys: HostDirectionalKeys? = nil
    ) {
        self.id = id
        self.label = label
        self.trigger = trigger
        self.triggerValue = triggerValue
        self.action = action
        self.x = x
        self.y = y
        self.x2 = x2
        self.y2 = y2
        self.radius = radius
        self.duration = duration
        self.repeatCount = repeatCount
        self.value = value
        self.targetKey = targetKey
        self.directionalKeys = directionalKeys
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, trigger, triggerValue, action, x, y, x2, y2, radius,
             duration, repeatCount, value, targetKey, directionalKeys
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        label = try container.decode(String.self, forKey: .label)
        trigger = try container.decode(HostControlTrigger.self, forKey: .trigger)
        triggerValue = try container.decode(String.self, forKey: .triggerValue)
        action = try container.decode(HostControlAction.self, forKey: .action)
        x = try container.decode(Double.self, forKey: .x)
        y = try container.decode(Double.self, forKey: .y)
        x2 = try container.decode(Double.self, forKey: .x2)
        y2 = try container.decode(Double.self, forKey: .y2)
        radius = try container.decode(Double.self, forKey: .radius)
        duration = try container.decode(Double.self, forKey: .duration)
        repeatCount = try container.decode(Int.self, forKey: .repeatCount)
        value = try container.decode(Double.self, forKey: .value)
        // Older profile documents used triggerValue for both halves of a
        // key mapping. Keep loading them while making the new field explicit
        // in every subsequently written document.
        targetKey = try container.decodeIfPresent(String.self, forKey: .targetKey)
            ?? ([.key, .systemKey].contains(action) ? triggerValue : "")
        directionalKeys = try container.decodeIfPresent(HostDirectionalKeys.self, forKey: .directionalKeys)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(label, forKey: .label)
        try container.encode(trigger, forKey: .trigger)
        try container.encode(triggerValue, forKey: .triggerValue)
        try container.encode(action, forKey: .action)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(x2, forKey: .x2)
        try container.encode(y2, forKey: .y2)
        try container.encode(radius, forKey: .radius)
        try container.encode(duration, forKey: .duration)
        try container.encode(repeatCount, forKey: .repeatCount)
        try container.encode(value, forKey: .value)
        try container.encode(targetKey, forKey: .targetKey)
        try container.encodeIfPresent(directionalKeys, forKey: .directionalKeys)
    }

    var isValid: Bool {
        guard x.isFinite, y.isFinite, x >= 0, x <= 1, y >= 0, y <= 1,
              x2.isFinite, y2.isFinite,
              radius.isFinite, radius >= 0.01, radius <= 0.25,
              duration.isFinite, duration >= 0.01, duration <= 10,
              value.isFinite, (1...32).contains(repeatCount) else { return false }
        switch action {
        case .swipe, .analogStick, .dpad:
            guard (0...1).contains(x2), (0...1).contains(y2) else { return false }
        case .scroll:
            guard abs(x2) <= 2_048, abs(y2) <= 2_048 else { return false }
        default:
            break
        }
        switch trigger {
        case .keyboard:
            guard MeoControlKeyCodec.isValid(triggerValue) else { return false }
        case .gamepadButton:
            guard GamepadButton(rawValue: triggerValue) != nil else { return false }
        default:
            break
        }
        switch (trigger, action) {
        case (.scroll, .scroll), (.pinch, .pinch):
            break
        case (.scroll, _), (.pinch, _):
            return false
        default:
            break
        }
        switch trigger {
        case .gamepadButton where [.scroll, .pinch].contains(action):
            return false
        case .gamepadLeftStick, .gamepadRightStick:
            guard [.analogStick, .dpad, .aim, .skill].contains(action) else { return false }
        default:
            break
        }
        if action == .key, !MeoControlKeyCodec.isValid(targetKey) {
            return false
        }
        if action == .systemKey, ControlSystemKey(named: targetKey) == nil {
            return false
        }
        if [.analogStick, .dpad].contains(action), let directionalKeys {
            guard directionalKeys.isValid, trigger == .keyboard else { return false }
        }
        if action == .pinch && !(0.1...4).contains(value) { return false }
        if [.analogStick, .dpad].contains(action) && abs(x2 - x) + abs(y2 - y) <= 0.0001 { return false }
        if [.aim, .skill].contains(action) && !(0.01...8).contains(value) { return false }
        return true
    }

    var validationMessage: String? {
        guard x.isFinite, y.isFinite, x >= 0, x <= 1, y >= 0, y <= 1 else {
            return "Place the control inside the Android display (0 to 100%)."
        }
        if trigger == .keyboard {
            if !MeoControlKeyCodec.isValid(triggerValue) {
                return "Press one physical key for this control."
            }
        }
        if trigger == .gamepadButton, GamepadButton(rawValue: triggerValue) == nil {
            return "Choose a gamepad button for this control."
        }
        switch (trigger, action) {
        case (.scroll, .scroll), (.pinch, .pinch):
            break
        case (.scroll, _):
            return "A native scroll trigger must drive a scroll action."
        case (.pinch, _):
            return "A native pinch trigger must drive a pinch action."
        default:
            break
        }
        switch trigger {
        case .gamepadButton where [.scroll, .pinch].contains(action):
            return "A gamepad button must drive a mapped control or Android key."
        case .gamepadLeftStick, .gamepadRightStick:
            guard [.analogStick, .dpad, .aim, .skill].contains(action) else {
                return "A gamepad stick must drive analog movement, a d-pad, aim, or a skill."
            }
        default:
            break
        }
        if [.swipe, .analogStick, .dpad].contains(action),
           (!(0...1).contains(x2) || !(0...1).contains(y2)) {
            return "The end point must stay inside the Android display."
        }
        if [.analogStick, .dpad].contains(action), let directionalKeys {
            if trigger != .keyboard {
                return "Directional movement uses a keyboard key group."
            }
            if !directionalKeys.isValid {
                return "Use four different keys for up, down, left, and right."
            }
        }
        if action == .scroll, abs(x2) > 2_048 || abs(y2) > 2_048 {
            return "Scroll deltas must stay within 2048 units."
        }
        if !radius.isFinite || radius < 0.01 || radius > 0.25 {
            return "Radius must be between 1% and 25% of the display."
        }
        if !duration.isFinite || duration < 0.01 || duration > 10 {
            return "Duration must be between 0.01 and 10 seconds."
        }
        if !(1...32).contains(repeatCount) {
            return "Repeat count must be between 1 and 32."
        }
        if action == .key {
            if !MeoControlKeyCodec.isValid(targetKey) {
                return "Choose the Android key to send. Command shortcuts stay with macOS."
            }
        }
        if action == .systemKey, ControlSystemKey(named: targetKey) == nil {
            return "Choose GoBack, GoHome, AppSwitch, or Power for a system key."
        }
        if action == .pinch && !(0.1...4).contains(value) {
            return "Pinch scale must be between 0.1× and 4×."
        }
        if [.analogStick, .dpad].contains(action) && abs(x2 - x) + abs(y2 - y) <= 0.0001 {
            return "Move the stick endpoint away from its center."
        }
        if [.aim, .skill].contains(action) && !(0.01...8).contains(value) {
            return "Sensitivity must be between 0.01 and 8."
        }
        return nil
    }

}

struct HostControlOverlay: Codable, Equatable, Sendable {
    var isVisible: Bool = true
    var showLabels: Bool = true
    var showGuides: Bool = true
    var opacity: Double = 0.84

    init(isVisible: Bool = true, showLabels: Bool = true, showGuides: Bool = true, opacity: Double = 0.84) {
        self.isVisible = isVisible
        self.showLabels = showLabels
        self.showGuides = showGuides
        self.opacity = min(1, max(0, opacity))
    }
}

extension HostControlProfile {
    /// Converts the editor model to the shared EmulatorCore contract.  The
    /// editor keeps a compact, inspector-friendly representation; the core
    /// owns validation, contact allocation, and runtime semantics.
    var coreProfile: ControlProfile {
        var nextContactID = ControlContactID.mappingRange.lowerBound
        let coreBindings = bindings.compactMap { binding -> ControlBinding? in
            guard let action = binding.coreAction else { return nil }
            let trigger: ControlTrigger
            let inputSource: ControlBindingInputSource?
            let directionalGroup = binding.directionalKeys?.coreGroup
            switch binding.trigger {
            case .keyboard:
                inputSource = nil
                if [.analogStick, .dpad].contains(binding.action), let directionalGroup {
                    trigger = .directionalKeys(directionalGroup)
                } else {
                    trigger = .key(MeoControlKeyCodec.normalized(binding.triggerValue))
                }
            case .primaryClick:
                inputSource = nil
                trigger = .mouseButton(.left)
            case .secondaryClick:
                inputSource = nil
                trigger = .mouseButton(.right)
            case .middleClick:
                inputSource = nil
                trigger = .mouseButton(.middle)
            case .scroll:
                inputSource = nil
                trigger = .scroll
            case .pinch:
                inputSource = nil
                trigger = .pinch
            case .gamepadButton:
                guard let button = GamepadButton(rawValue: binding.triggerValue) else { return nil }
                inputSource = .gamepadButton(button)
                trigger = .key("gamepad_button_\(button.rawValue)")
            case .gamepadLeftStick:
                inputSource = .gamepadStick(.left)
                trigger = .key("gamepad_stick_left")
            case .gamepadRightStick:
                inputSource = .gamepadStick(.right)
                trigger = .key("gamepad_stick_right")
            }
            let contactID: Int?
            if action.requiresMappingContact {
                // Keep an over-capacity binding in the core profile with no
                // slot so `validated()` reports the real profile error.  Do
                // not silently drop an edited control during projection.
                if nextContactID <= ControlContactID.mappingRange.upperBound {
                    contactID = nextContactID
                    nextContactID += 1
                } else {
                    contactID = nil
                }
            } else {
                contactID = nil
            }
            return ControlBinding(
                id: binding.id,
                label: binding.label.isEmpty ? binding.action.title : binding.label,
                trigger: trigger,
                inputSource: inputSource,
                action: action,
                contactID: contactID
            )
        }
        return ControlProfile(
            id: id,
            name: name,
            packageID: packageIdentifier,
            bindings: coreBindings,
            updatedAt: updatedAt
        )
    }

    var coreValidationMessage: String? {
        do {
            guard bindings.allSatisfy(\.isValid) else {
                return bindings.first(where: { !$0.isValid })?.validationMessage ?? "Fix the invalid control mapping."
            }
            _ = try coreProfile.validated()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// The physical-controller scheme is derived from the same typed binding
    /// records consumed by `ControlPlanner`; config-only catalog entries never
    /// become runtime bindings.
    var gamepadProfile: GamepadControlProfile {
        GamepadControlProfile.derived(from: coreProfile)
    }

    var gamepadValidationMessage: String? {
        do {
            _ = try gamepadProfile.validated(against: coreProfile)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

private extension HostControlBinding {
    var coreAction: ControlAction? {
        guard x.isFinite, y.isFinite else { return nil }
        guard let point = try? ControlPoint(x: min(1, max(0, x)), y: min(1, max(0, y))) else { return nil }
        switch action {
        case .touch:
            if repeatCount > 1 {
                return .repeatTap(at: point, count: min(100, repeatCount), interval: min(5, max(0.01, duration)))
            }
            return .tap(at: point)
        case .hold:
            return .hold(at: point)
        case .analogStick:
            if directionalKeys != nil {
                return .directionalJoystick(center: point, radius: min(0.25, max(0.01, radius)))
            }
            guard let vector = try? ControlVector(x: min(1, max(-1, x2 - x)), y: min(1, max(-1, y2 - y))) else { return nil }
            return .joystick(center: point, radius: min(0.25, max(0.01, radius)), vector: vector)
        case .dpad:
            if directionalKeys != nil {
                return .directionalDpad(center: point, radius: min(0.25, max(0.01, radius)))
            }
            guard let vector = try? ControlVector(x: min(1, max(-1, x2 - x)), y: min(1, max(-1, y2 - y))) else { return nil }
            return .dpad(center: point, radius: min(0.25, max(0.01, radius)), direction: vector)
        case .aim:
            return .aim(center: point, radius: min(0.25, max(0.01, radius)), sensitivity: min(8, max(0.01, value)))
        case .swipe:
            guard let end = try? ControlPoint(x: min(1, max(0, x2)), y: min(1, max(0, y2))) else { return nil }
            return .swipe(from: point, to: end, duration: min(30, max(0, duration)))
        case .scroll:
            return .scroll(at: point, deltaX: x2, deltaY: y2)
        case .pinch:
            return .pinch(center: point, radius: min(0.25, max(0.01, radius)), scale: min(4, max(0.1, value)))
        case .skill:
            return .aimedSkill(
                at: point,
                radius: min(0.25, max(0.01, radius)),
                sensitivity: min(8, max(0.01, value))
            )
        case .key:
            let key = MeoControlKeyCodec.normalized(targetKey)
            return key.isEmpty ? nil : .guestKey(key)
        case .systemKey:
            guard let key = ControlSystemKey(named: targetKey) else { return nil }
            return .systemKey(key)
        }
    }
}

enum ControlProfilesStoreError: LocalizedError, Equatable {
    case invalidProfile
    case readFailed(String)
    case writeFailed(String)
    case unsupportedDocument

    var errorDescription: String? {
        switch self {
        case .invalidProfile: return "This control profile contains an invalid trigger or marker."
        case .readFailed(let message): return "Could not read the control profile: \(message)"
        case .writeFailed(let message): return "Could not save the control profile: \(message)"
        case .unsupportedDocument: return "Choose a MeoMeoPlayer control profile (.json)."
        }
    }
}

/// An isolated, atomic JSON store for per-device profiles.  It does not write
/// `devices.json`; this keeps profile edits safe while a device child process
/// updates its own lifecycle fields.
@MainActor
final class ControlProfilesStore: ObservableObject {
    @Published private(set) var profiles: [HostControlProfile] = []
    @Published var selectedID: UUID?
    @Published private(set) var error: String?

    let deviceID: UUID
    let baseURL: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(deviceID: UUID, baseURL: URL, fileManager: FileManager = .default) {
        self.deviceID = deviceID
        self.baseURL = baseURL
        self.fileManager = fileManager
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
        load()
    }

    var selected: HostControlProfile? {
        guard let selectedID else { return profiles.first }
        return profiles.first(where: { $0.id == selectedID }) ?? profiles.first
    }

    var selectedIndex: Int? {
        guard let profileID = selected?.id else { return nil }
        return profiles.firstIndex(where: { $0.id == profileID })
    }

    /// Chooses a package-specific profile when the foreground watcher has a
    /// verified package name. A manual profile remains the safe fallback for
    /// the launcher, settings, and any app without a matching profile.
    func profile(forPackageIdentifier packageIdentifier: String?) -> HostControlProfile? {
        if let packageIdentifier, !packageIdentifier.isEmpty,
           let match = profiles.first(where: { $0.packageIdentifier == packageIdentifier }) {
            return match
        }
        // The selected profile may be scoped to the last game the user edited.
        // It must never become a global profile just because Android is on a
        // different package, or because the foreground watcher is between
        // observations. An explicitly unscoped selection is the intentional
        // global/manual profile; otherwise use the persisted default profile
        // by name and leave the surface unconfigured when neither exists.
        if let selected, selected.packageIdentifier == nil {
            return selected
        }
        return profiles.first {
            $0.packageIdentifier == nil && $0.name == "Default controls"
        }
    }

    func load() {
        do {
            let url = fileURL
            guard fileManager.fileExists(atPath: url.path) else {
                profiles = [HostControlProfile()]
                selectedID = profiles.first?.id
                try persist()
                return
            }
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            let loaded = try decoder.decode([HostControlProfile].self, from: data)
            guard !loaded.isEmpty, loaded.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw ControlProfilesStoreError.invalidProfile
            }
            profiles = loaded
            selectedID = loaded.first?.id
            error = nil
        } catch let caughtError {
            profiles = [HostControlProfile()]
            selectedID = profiles.first?.id
            error = caughtError.localizedDescription
        }
    }

    func select(_ id: UUID?) {
        guard let id, profiles.contains(where: { $0.id == id }) else { return }
        selectedID = id
        error = nil
    }

    @discardableResult
    func create(name: String = "New controls", packageIdentifier: String? = nil) -> HostControlProfile {
        let profile = HostControlProfile(name: uniqueName(name), packageIdentifier: packageIdentifier)
        profiles.insert(profile, at: 0)
        selectedID = profile.id
        commit()
        return profile
    }

    @discardableResult
    func duplicateSelected() -> HostControlProfile? {
        guard var selected else { return nil }
        selected.id = UUID()
        selected.name = uniqueName("\(selected.name) Copy")
        selected.updatedAt = Date()
        profiles.insert(selected, at: 0)
        selectedID = selected.id
        commit()
        return selected
    }

    func updateSelected(_ update: (inout HostControlProfile) -> Void) {
        guard let index = selectedIndex else { return }
        update(&profiles[index])
        profiles[index].overlay.opacity = min(1, max(0, profiles[index].overlay.opacity))
        profiles[index].updatedAt = Date()
        commit()
    }

    /// Atomically persists one existing profile before publishing it in
    /// memory. Unlike updateSelected, this method never exposes a draft
    /// whose disk write failed: the old profile and selection remain intact
    /// and the caller receives the mapped store error for retry or recovery.
    func saveProfile(_ profile: HostControlProfile) throws {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else {
            let failure = ControlProfilesStoreError.invalidProfile
            error = failure.localizedDescription
            throw failure
        }

        let previousProfiles = profiles
        let previousSelection = selectedID
        var nextProfile = profile
        nextProfile.overlay.opacity = min(1, max(0, nextProfile.overlay.opacity))
        nextProfile.updatedAt = Date()
        var nextProfiles = profiles
        nextProfiles[index] = nextProfile

        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(nextProfiles)
            try data.write(to: fileURL, options: .atomic)
            profiles = nextProfiles
            selectedID = nextProfile.id
            error = nil
        } catch let caughtError as ControlProfilesStoreError {
            profiles = previousProfiles
            selectedID = previousSelection
            error = caughtError.localizedDescription
            throw caughtError
        } catch {
            profiles = previousProfiles
            selectedID = previousSelection
            let failure = ControlProfilesStoreError.writeFailed(error.localizedDescription)
            self.error = failure.localizedDescription
            throw failure
        }
    }

    func deleteSelected() {
        guard profiles.count > 1, let index = selectedIndex else { return }
        profiles.remove(at: index)
        selectedID = profiles[min(index, profiles.count - 1)].id
        commit()
    }

    func resetSelected() {
        guard let index = selectedIndex else { return }
        let old = profiles[index]
        profiles[index] = HostControlProfile(id: old.id, name: old.name, packageIdentifier: old.packageIdentifier)
        selectedID = old.id
        commit()
    }

    func seedLegacyMappings(_ mappings: [KeyMapping], enabled: Bool) {
        guard let index = selectedIndex, profiles[index].bindings.isEmpty, !mappings.isEmpty else { return }
        profiles[index].bindings = mappings.map { mapping in
            HostControlBinding(
                id: mapping.id,
                label: mapping.label.isEmpty ? mapping.key.uppercased() : mapping.label,
                trigger: .keyboard,
                triggerValue: mapping.key,
                action: .touch,
                x: mapping.x,
                y: mapping.y
            )
        }
        profiles[index].overlay.isVisible = enabled
        profiles[index].updatedAt = Date()
        commit()
    }

    func importProfile(from url: URL) throws {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        var profile = try decoder.decode(HostControlProfile.self, from: data)
        guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profile.bindings.allSatisfy(\.isValid),
              profile.coreValidationMessage == nil,
              profile.gamepadValidationMessage == nil else { throw ControlProfilesStoreError.invalidProfile }
        profile.id = UUID()
        profile.name = uniqueName(profile.name)
        profile.updatedAt = Date()
        profiles.insert(profile, at: 0)
        selectedID = profile.id
        try persist()
    }

    func exportSelected(to url: URL) throws {
        guard let selected else { throw ControlProfilesStoreError.invalidProfile }
        guard selected.bindings.allSatisfy(\.isValid),
              selected.coreValidationMessage == nil,
              selected.gamepadValidationMessage == nil else {
            throw ControlProfilesStoreError.invalidProfile
        }
        let data = try encoder.encode(selected)
        do {
            try data.write(to: url, options: .atomic)
        } catch { throw ControlProfilesStoreError.writeFailed(error.localizedDescription) }
    }

    func document(for profile: HostControlProfile) -> ControlProfileDocument {
        ControlProfileDocument(profile: profile)
    }

    func commit() {
        do { try persist(); error = nil }
        catch let caughtError { error = caughtError.localizedDescription }
    }

    private var fileURL: URL {
        baseURL
            .appendingPathComponent("ControlProfiles", isDirectory: true)
            .appendingPathComponent(deviceID.uuidString.lowercased())
            .appendingPathExtension("json")
    }

    private func persist() throws {
        do {
            try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(profiles)
            try data.write(to: fileURL, options: .atomic)
        } catch let error as ControlProfilesStoreError { throw error }
        catch { throw ControlProfilesStoreError.writeFailed(error.localizedDescription) }
    }

    private func uniqueName(_ requested: String) -> String {
        let base = requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New controls" : requested
        guard profiles.contains(where: { $0.name == base }) else { return base }
        var index = 2
        while profiles.contains(where: { $0.name == "\(base) \(index)" }) { index += 1 }
        return "\(base) \(index)"
    }
}

struct ControlProfileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    static var writableContentTypes: [UTType] { [.json] }

    var profile: HostControlProfile

    init(profile: HostControlProfile = HostControlProfile()) { self.profile = profile }

    init(configuration: ReadConfiguration) throws {
        guard let profile = try? JSONDecoder().decode(HostControlProfile.self, from: configuration.file.regularFileContents ?? Data()) else {
            throw ControlProfilesStoreError.unsupportedDocument
        }
        self.profile = profile
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return FileWrapper(regularFileWithContents: try encoder.encode(profile))
    }
}
