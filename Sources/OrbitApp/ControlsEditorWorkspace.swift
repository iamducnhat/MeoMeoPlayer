import CoreTransferable
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// The controls that can be placed from the editor palette.
///
/// This is intentionally the set of operations the host input planner
/// already understands.  A palette item never implies a BlueStacks feature
/// that the runtime cannot execute.
enum ControlTool: String, CaseIterable, Codable, Identifiable, Sendable {
    case tap
    case repeatedTap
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
        case .tap: return "Tap"
        case .repeatedTap: return "Repeated tap"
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

    /// The short copy used in a palette row.
    var summary: String {
        switch self {
        case .tap: return "Press a key at one point"
        case .repeatedTap: return "Repeat a tap from one key"
        case .hold: return "Hold a touch while a key is down"
        case .analogStick: return "Drive a stick with W, A, S and D"
        case .dpad: return "Drive four directions with W, A, S and D"
        case .aim: return "Move an aim area with pointer input"
        case .swipe: return "Send a touch between two points"
        case .scroll: return "Send a scroll delta at a point"
        case .pinch: return "Send a two-finger scale gesture"
        case .skill: return "Press a skill point and aim it"
        case .key: return "Send an Android key event"
        case .systemKey: return "Send a system key event"
        }
    }

    /// The longer explanation shown in the editor's information column.
    var details: String {
        switch self {
        case .tap:
            return "Place the marker on the guest display, then assign one physical key or mouse button."
        case .repeatedTap:
            return "A single trigger emits three taps using the runtime's repeated-tap action."
        case .hold:
            return "The guest contact stays down for as long as its physical trigger remains active."
        case .analogStick:
            return "The four WASD keys drive one continuous contact around the marker's center."
        case .dpad:
            return "The four WASD keys drive a directional pad around the marker's center."
        case .aim:
            return "Pointer motion controls the active aim contact while the assigned trigger is held."
        case .swipe:
            return "Place the start and end points on the guest display and choose a trigger."
        case .scroll:
            return "The configured delta is emitted at the marker when its trigger fires."
        case .pinch:
            return "The configured scale is emitted as a guest pinch gesture at the marker."
        case .skill:
            return "The runtime holds a skill contact while pointer movement controls its aim."
        case .key:
            return "The physical trigger is kept separate from the Android key that it sends."
        case .systemKey:
            return "Sends a supported Android system key while keeping macOS Command shortcuts local."
        }
    }

    /// Phosphor asset names already shipped by the host app.
    var icon: String {
        switch self {
        case .tap: return "cursor-click"
        case .repeatedTap: return "cursor-click"
        case .hold: return "hand"
        case .analogStick: return "game-controller"
        case .dpad: return "game-controller"
        case .aim: return "crosshair"
        case .swipe: return "arrows-out"
        case .scroll: return "arrow-line-down"
        case .pinch: return "arrows-in"
        case .skill: return "crosshair"
        case .key: return "keyboard"
        case .systemKey: return "terminal"
        }
    }

    /// Returns a valid starting shape where the runtime can infer one.
    /// Keyboard-driven tools intentionally start without a physical key so
    /// the editor makes the missing assignment visible before saving. The
    /// directional tools are the exception: their four-key group begins with
    /// W as the primary trigger and uses the existing WASD runtime contract.
    func makeBinding(at point: CGPoint) -> HostControlBinding {
        let normalized = Self.clamped(point)
        let end = CGPoint(x: min(1, normalized.x + 0.18), y: normalized.y)
        let x = Double(normalized.x)
        let y = Double(normalized.y)
        let endX = Double(end.x)
        let endY = Double(end.y)

        switch self {
        case .tap:
            return HostControlBinding(label: title, x: x, y: y)
        case .repeatedTap:
            return HostControlBinding(
                label: title,
                action: .touch,
                x: x,
                y: y,
                repeatCount: 3
            )
        case .hold:
            return HostControlBinding(label: title, action: .hold, x: x, y: y)
        case .analogStick:
            return HostControlBinding(
                label: title,
                triggerValue: "w",
                action: .analogStick,
                x: x,
                y: y,
                x2: endX,
                y2: endY,
                directionalKeys: .wasd
            )
        case .dpad:
            return HostControlBinding(
                label: title,
                triggerValue: "w",
                action: .dpad,
                x: x,
                y: y,
                x2: endX,
                y2: endY,
                directionalKeys: .wasd
            )
        case .aim:
            return HostControlBinding(label: title, action: .aim, x: x, y: y)
        case .swipe:
            return HostControlBinding(
                label: title,
                action: .swipe,
                x: x,
                y: y,
                x2: endX,
                y2: endY
            )
        case .scroll:
            return HostControlBinding(
                label: title,
                trigger: .scroll,
                action: .scroll,
                x: x,
                y: y,
                x2: 0,
                y2: 120
            )
        case .pinch:
            return HostControlBinding(
                label: title,
                trigger: .pinch,
                action: .pinch,
                x: x,
                y: y,
                value: 1.15
            )
        case .skill:
            return HostControlBinding(label: title, action: .skill, x: x, y: y)
        case .key:
            return HostControlBinding(label: title, action: .key, x: x, y: y)
        case .systemKey:
            return HostControlBinding(label: title, action: .systemKey, x: x, y: y)
        }
    }

    init?(binding: HostControlBinding) {
        switch binding.action {
        case .touch where binding.repeatCount > 1:
            self = .repeatedTap
        case .touch: self = .tap
        case .hold: self = .hold
        case .analogStick: self = .analogStick
        case .dpad: self = .dpad
        case .aim: self = .aim
        case .swipe: self = .swipe
        case .scroll: self = .scroll
        case .pinch: self = .pinch
        case .skill: self = .skill
        case .key: self = .key
        case .systemKey: self = .systemKey
        }
    }

    private static func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: point.x.isFinite ? min(1, max(0, point.x)) : 0.5,
            y: point.y.isFinite ? min(1, max(0, point.y)) : 0.5
        )
    }
}

private extension HostControlBinding {
    /// The action enum is intentionally private to the existing projection;
    /// this helper keeps the editor catalog independent from core internals.
    var editorTool: ControlTool? { ControlTool(binding: self) }
}

private extension CGPoint {
    var isFinitePoint: Bool { x.isFinite && y.isFinite }
}

/// A typed drag payload scoped to one device and one editor session.
///
/// The device and session fences prevent a palette item dragged from one
/// instance from being accepted by another instance's live display.
struct ControlToolPayload: Codable, Equatable, Hashable, Sendable, Transferable {
    static let transferType = UTType(exportedAs: "dev.meomeoplayer.control-tool", conformingTo: .data)

    let deviceID: UUID
    let sessionID: UUID
    /// The persisted `ControlTool.rawValue`, kept as text for a stable drag
    /// document even if the enum gains a future case.
    let tool: String

    init(deviceID: UUID, sessionID: UUID, tool: ControlTool) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.tool = tool.rawValue
    }

    init(deviceID: UUID, sessionID: UUID, toolRawValue: String) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.tool = toolRawValue
    }

    var toolRawValue: String { tool }
    var controlTool: ControlTool? { ControlTool(rawValue: tool) }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: transferType)
    }
}

/// The aspect-fit relationship between a host display view and the Android
/// guest content rectangle. The editor uses this to place controls on the
/// actual displayed guest surface and to reject the surrounding letterbox.
struct GuestControlGeometry: Equatable, Sendable {
    let viewSize: CGSize
    let guestSize: CGSize

    var contentRect: CGRect {
        guard viewSize.width.isFinite, viewSize.height.isFinite,
              guestSize.width.isFinite, guestSize.height.isFinite,
              viewSize.width > 0, viewSize.height > 0,
              guestSize.width > 0, guestSize.height > 0 else { return .zero }

        let scale = min(viewSize.width / guestSize.width, viewSize.height / guestSize.height)
        let size = CGSize(width: guestSize.width * scale, height: guestSize.height * scale)
        return CGRect(
            x: (viewSize.width - size.width) / 2,
            y: (viewSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    func normalizedPoint(at point: CGPoint) -> CGPoint? {
        let rect = contentRect
        guard !rect.isEmpty, rect.contains(point) else { return nil }
        return CGPoint(
            x: (point.x - rect.minX) / rect.width,
            y: (point.y - rect.minY) / rect.height
        )
    }

    func point(for normalized: CGPoint) -> CGPoint {
        let rect = contentRect
        guard !rect.isEmpty else { return .zero }
        let x = normalized.x.isFinite ? min(1, max(0, normalized.x)) : 0.5
        let y = normalized.y.isFinite ? min(1, max(0, normalized.y)) : 0.5
        return CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
    }
}

enum ControlEndpoint: String, CaseIterable, Sendable {
    case start
    case end
}

enum ControlsEditorWorkspaceError: LocalizedError, Equatable {
    case unsavedChanges
    case profileNotFound(UUID)
    case invalidProfile(String)
    case persistenceFailed(String)
    case notEditing
    case invalidTool

    var errorDescription: String? {
        switch self {
        case .unsavedChanges:
            return "Save or cancel the current control changes before switching profiles."
        case .profileNotFound(let id):
            return "The control profile \(id.uuidString) is no longer available."
        case .invalidProfile(let message):
            return message
        case .persistenceFailed(let message):
            return "Could not save controls: \(message)"
        case .notEditing:
            return "Open the control editor before placing a control."
        case .invalidTool:
            return "This control is no longer supported by the runtime."
        }
    }
}

/// Shared draft/session state used by the separate controls window and the
/// live Android display overlay. It is main-actor isolated because the store
/// and SwiftUI presentation both live on the main actor.
@MainActor
final class ControlsEditorWorkspace: ObservableObject {
    let deviceID: UUID
    let store: ControlProfilesStore

    @Published var draft: HostControlProfile {
        willSet {
            // A save message only describes the clean draft that was just
            // persisted. Any later edit must clear that success message so
            // the status cannot claim that an invalid draft is saved.
            if status == "Controls saved" {
                status = nil
            }
        }
    }
    @Published var selectedBindingID: UUID?
    @Published var selectedTool: ControlTool?
    @Published private(set) var isEditing = false
    @Published private(set) var error: String?
    @Published private(set) var status: String?

    private var savedDraft: HostControlProfile
    private(set) var sessionID = UUID()

    init(deviceID: UUID, baseURL: URL) {
        self.deviceID = deviceID
        let store = ControlProfilesStore(deviceID: deviceID, baseURL: baseURL)
        self.store = store
        let initial = store.selected ?? HostControlProfile()
        self.draft = initial
        self.savedDraft = initial
        self.selectedBindingID = nil
        self.selectedTool = nil
    }

    var hasChanges: Bool { draft != savedDraft }

    var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.bindings.allSatisfy(\.isValid)
            && draft.coreValidationMessage == nil
    }

    var selectedBindingIndex: Int? {
        guard let selectedBindingID else { return nil }
        return draft.bindings.firstIndex(where: { $0.id == selectedBindingID })
    }

    var selectedBinding: HostControlBinding? {
        guard let selectedBindingIndex else { return nil }
        return draft.bindings[selectedBindingIndex]
    }

    /// Returns an ID-bound projection for an inspector control.
    ///
    /// SwiftUI may retain a `Binding` while the draft is replaced by Cancel,
    /// profile switching, or a reorder.  Looking up the binding by its stable
    /// UUID on every access keeps that retained projection safe: reads fall
    /// back to the value that existed when the projection was created, and a
    /// write becomes a no-op when that control no longer exists.
    func binding<Value>(
        for bindingID: UUID,
        keyPath: WritableKeyPath<HostControlBinding, Value>,
        fallback: Value
    ) -> Binding<Value> {
        Binding(
            get: {
                self.draft.bindings.first(where: { $0.id == bindingID })?[keyPath: keyPath] ?? fallback
            },
            set: { newValue in
                guard let index = self.draft.bindings.firstIndex(where: { $0.id == bindingID }) else {
                    return
                }
                self.draft.bindings[index][keyPath: keyPath] = newValue
                self.selectedTool = ControlTool(binding: self.draft.bindings[index])
            }
        )
    }

    /// Starts or resumes this workspace. An editor session gets a fresh drag
    /// fence each time it is opened after a close.
    func begin() {
        guard !isEditing else { return }
        sessionID = UUID()
        if !hasChanges {
            let selected = store.selected ?? HostControlProfile()
            draft = selected
            savedDraft = selected
        }
        isEditing = true
        error = nil
        status = nil
    }

    /// Closes the workspace. A normal close leaves an unsaved draft available
    /// for the next open; an explicit discard restores the last saved copy.
    func end(discard: Bool = false) {
        guard isEditing else { return }
        if discard { restoreSavedDraft() }
        isEditing = false
        error = nil
        status = discard ? "Changes discarded" : nil
    }

    func cancel() {
        restoreSavedDraft()
        isEditing = false
        error = nil
        status = "Changes discarded"
    }

    /// Reconciles the draft with the store after a profile reset, delete, or
    /// external profile selection. A dirty draft is left untouched so a
    /// destructive library action cannot silently discard editor changes.
    @discardableResult
    func reloadSavedSelection() -> Bool {
        guard !hasChanges else {
            let failure = ControlsEditorWorkspaceError.unsavedChanges
            error = failure.localizedDescription
            return false
        }
        guard let selected = store.selected else {
            let failure = ControlsEditorWorkspaceError.profileNotFound(draft.id)
            error = failure.localizedDescription
            return false
        }
        draft = selected
        savedDraft = selected
        selectedBindingID = nil
        selectedTool = nil
        error = nil
        status = nil
        return true
    }

    /// Persists the draft into the selected profile and keeps the editor open.
    @discardableResult
    func save() throws -> HostControlProfile {
        guard isEditing else {
            let failure = ControlsEditorWorkspaceError.notEditing
            error = failure.localizedDescription
            throw failure
        }
        guard canSave else {
            let message = draft.coreValidationMessage
                ?? (draft.bindings.first(where: { !$0.isValid })?.validationMessage)
                ?? "Give the profile a name and assign each control a valid trigger."
            let failure = ControlsEditorWorkspaceError.invalidProfile(message)
            error = failure.localizedDescription
            throw failure
        }
        guard store.profiles.contains(where: { $0.id == draft.id }) else {
            let failure = ControlsEditorWorkspaceError.profileNotFound(draft.id)
            error = failure.localizedDescription
            throw failure
        }

        store.select(draft.id)
        do {
            try store.saveProfile(draft)
        } catch {
            let message = error.localizedDescription
            let failure = ControlsEditorWorkspaceError.persistenceFailed(message)
            self.error = failure.localizedDescription
            throw failure
        }
        let persisted = store.selected ?? draft
        draft = persisted
        savedDraft = persisted
        error = nil
        status = "Controls saved"
        return persisted
    }

    /// Selects a different profile only when the current draft is clean.
    @discardableResult
    func selectProfile(_ id: UUID) throws -> Bool {
        guard store.profiles.contains(where: { $0.id == id }) else {
            let failure = ControlsEditorWorkspaceError.profileNotFound(id)
            error = failure.localizedDescription
            throw failure
        }
        if id == draft.id { return true }
        guard !hasChanges else {
            let failure = ControlsEditorWorkspaceError.unsavedChanges
            error = failure.localizedDescription
            throw failure
        }

        store.select(id)
        let selected = store.selected ?? HostControlProfile(id: id)
        draft = selected
        savedDraft = selected
        selectedBindingID = nil
        selectedTool = nil
        error = nil
        status = nil
        return true
    }

    @discardableResult
    func add(tool: ControlTool, at point: CGPoint) -> HostControlBinding? {
        guard isEditing else {
            error = ControlsEditorWorkspaceError.notEditing.localizedDescription
            return nil
        }
        let binding = tool.makeBinding(at: point)
        draft.bindings.append(binding)
        selectedBindingID = binding.id
        selectedTool = tool
        error = nil
        status = "\(tool.title) placed"
        return binding
    }

    @discardableResult
    func removeSelected() -> Bool {
        guard let index = selectedBindingIndex else { return false }
        draft.bindings.remove(at: index)
        if draft.bindings.indices.contains(index) {
            selectedBindingID = draft.bindings[index].id
            selectedTool = ControlTool(binding: draft.bindings[index])
        } else if let last = draft.bindings.last {
            selectedBindingID = last.id
            selectedTool = ControlTool(binding: last)
        } else {
            selectedBindingID = nil
            selectedTool = nil
        }
        status = "Control removed"
        return true
    }

    func selectBinding(_ id: UUID?) {
        selectedBindingID = id
        selectedTool = draft.bindings.first(where: { $0.id == id }).flatMap(ControlTool.init(binding:))
    }

    /// Moves a marker and its endpoint as one rigid shape. The translation is
    /// reduced at the edge so the endpoint vector remains intact whenever the
    /// whole shape can fit in the normalized guest rectangle.
    @discardableResult
    func move(bindingID: UUID, to point: CGPoint) -> Bool {
        guard isEditing, let index = draft.bindings.firstIndex(where: { $0.id == bindingID }) else { return false }
        var binding = draft.bindings[index]
        let target = Self.clamped(point)
        let requestedDX = Double(target.x) - binding.x
        let requestedDY = Double(target.y) - binding.y
        let movesEndpoint = [.swipe, .analogStick, .dpad].contains(binding.action)
        let dx = movesEndpoint
            ? Self.clampedTranslation(requested: requestedDX, first: binding.x, second: binding.x2)
            : min(1 - binding.x, max(-binding.x, requestedDX))
        let dy = movesEndpoint
            ? Self.clampedTranslation(requested: requestedDY, first: binding.y, second: binding.y2)
            : min(1 - binding.y, max(-binding.y, requestedDY))
        binding.x += dx
        binding.y += dy
        if movesEndpoint {
            binding.x2 += dx
            binding.y2 += dy
        }
        draft.bindings[index] = binding
        selectedBindingID = bindingID
        selectedTool = ControlTool(binding: binding)
        return true
    }

    @discardableResult
    func moveEndpoint(bindingID: UUID, endpoint: ControlEndpoint, to point: CGPoint) -> Bool {
        guard isEditing, let index = draft.bindings.firstIndex(where: { $0.id == bindingID }) else { return false }
        var binding = draft.bindings[index]
        let target = Self.clamped(point)
        switch endpoint {
        case .start:
            binding.x = target.x
            binding.y = target.y
        case .end:
            binding.x2 = target.x
            binding.y2 = target.y
        }
        draft.bindings[index] = binding
        selectedBindingID = bindingID
        selectedTool = ControlTool(binding: binding)
        return true
    }

    @discardableResult
    func moveEndpoint(bindingID: UUID, to point: CGPoint, endpoint: ControlEndpoint) -> Bool {
        moveEndpoint(bindingID: bindingID, endpoint: endpoint, to: point)
    }

    func payload(for tool: ControlTool) -> ControlToolPayload? {
        guard isEditing else { return nil }
        return ControlToolPayload(deviceID: deviceID, sessionID: sessionID, tool: tool)
    }

    func accepts(_ payload: ControlToolPayload) -> Bool {
        isEditing && payload.deviceID == deviceID && payload.sessionID == sessionID && payload.controlTool != nil
    }

    private func restoreSavedDraft() {
        draft = savedDraft
        selectedBindingID = nil
        selectedTool = nil
    }

    private static func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: point.x.isFinite ? min(1, max(0, point.x)) : 0.5,
            y: point.y.isFinite ? min(1, max(0, point.y)) : 0.5
        )
    }

    private static func clampedTranslation(requested: Double, first: Double, second: Double) -> Double {
        let low = -min(first, second)
        let high = 1 - max(first, second)
        return min(high, max(low, Double(requested)))
    }
}
