import AppKit
import EmulatorCore
import EmulatorPlatform
import os
import SwiftUI

/// A SwiftUI player surface backed by the real emulator gRPC frame stream.
///
/// Coordinates are calculated against the displayed content rectangle, then
/// converted to guest pixels. Window/Retina scale therefore cannot silently
/// double the touch coordinates. The view preserves active touch identifiers
/// and always emits a zero-pressure release, which is important for MOBA aim
/// cancellation and simultaneous joystick/skill contacts.
public struct AndroidDisplayView: View {
    @ObservedObject private var bridge: DisplayBridge
    /// Keep the high-rate image observation in a leaf view. The parent also
    /// observes the bridge for clipboard/session state, but never subscribes
    /// to the frame store itself; this prevents guest frames from rebuilding
    /// the surrounding player and its native toolbar.
    private let frameStore: DisplayFrameStore
    private var mappings: [KeyMapping]
    private var mappingEnabled: Bool
    private var controlProfile: ControlProfile?
    private var contactCoordinator: ControlContactCoordinator?
    private var clipboardEnabled: Bool
    private var scrollSensitivity: CGFloat
    private var invertScroll: Bool
    private var keyboardCapture: Bool
    /// The controls editor temporarily owns the display surface while it
    /// places and moves markers. Removing the input view at that boundary is
    /// deliberate: a drag on an editor marker must never become an Android
    /// touch or a key event.
    private var inputEnabled: Bool
    /// Native toolbar actions can leave their button as first responder after
    /// sending an Android navigation event. Each increment requests an
    /// explicit handoff back to the display input view.
    private var focusRequest: Int
    private var relativeMouseCaptureRequested: Bool
    private var onRelativeMouseCaptureChange: (Bool, String?) -> Void
    @State private var planFailure: ControlPlanFailure?

    public init(
        bridge: DisplayBridge,
        mappings: [KeyMapping] = [],
        mappingEnabled: Bool = false,
        controlProfile: ControlProfile? = nil,
        contactCoordinator: ControlContactCoordinator? = nil,
        clipboardEnabled: Bool = true,
        scrollSensitivity: CGFloat = 1,
        invertScroll: Bool = false,
        keyboardCapture: Bool = true,
        inputEnabled: Bool = true,
        focusRequest: Int = 0,
        relativeMouseCaptureRequested: Bool = false,
        onRelativeMouseCaptureChange: @escaping (Bool, String?) -> Void = { _, _ in }
    ) {
        self.bridge = bridge
        self.frameStore = bridge.frameStore
        // A profile is projected once at view construction.  Runtime input
        // still flows through DisplayBridge; this is not an ADB-per-frame
        // path.  The device toggle remains the single admission gate for
        // both legacy and rich profile actions. Keeping the effective
        // profile nil while disabled also prevents it from reserving
        // coordinator slots and lets macro/manual ownership continue.
        let effectiveProfile = mappingEnabled ? controlProfile : nil
        self.mappings = effectiveProfile.map(Self.legacyMappings(from:)) ?? mappings
        self.mappingEnabled = mappingEnabled
        self.controlProfile = effectiveProfile
        self.contactCoordinator = contactCoordinator
        self.clipboardEnabled = clipboardEnabled
        self.scrollSensitivity = max(0.1, min(8, scrollSensitivity))
        self.invertScroll = invertScroll
        self.keyboardCapture = keyboardCapture
        self.inputEnabled = inputEnabled
        self.focusRequest = focusRequest
        self.relativeMouseCaptureRequested = relativeMouseCaptureRequested
        self.onRelativeMouseCaptureChange = onRelativeMouseCaptureChange
    }

    public var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            AndroidMetalFrameView(
                store: frameStore,
                presentationTransform: bridge.presentationTransform,
                onWindowMaximumFramesPerSecondChange: { maximumFPS in
                    bridge.updateWindowMaximumFPS(maximumFPS)
                },
                onFrameConsumptionOcclusionChange: { occluded in
                    bridge.setFrameConsumptionOccluded(occluded)
                }
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if inputEnabled {
                AndroidInputSurface(
                    bridge: bridge,
                    mappings: mappings,
                    mappingEnabled: mappingEnabled,
                    controlProfile: controlProfile,
                    contactCoordinator: contactCoordinator,
                    clipboardEnabled: clipboardEnabled,
                    scrollSensitivity: scrollSensitivity,
                    invertScroll: invertScroll,
                    keyboardCapture: keyboardCapture,
                    focusRequest: focusRequest,
                    relativeMouseCaptureRequested: relativeMouseCaptureRequested,
                    onRelativeMouseCaptureChange: onRelativeMouseCaptureChange,
                    presentationTransform: bridge.presentationTransform,
                    onPlanFailure: { failure in
                        planFailure = failure
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let planFailure {
                ErrorBanner(message: planFailure.userMessage, dismiss: { self.planFailure = nil })
                    .padding(12)
                    .frame(maxWidth: 520, alignment: .leading)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .zIndex(2)
            }

        }
        .onChange(of: bridge.guestClipboard) { _, value in
            if clipboardEnabled, let value { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
        }
        // The SwiftUI surface owns the bridge's consumer lifetime. AppKit
        // visibility below handles occlusion/minimization while this gate
        // covers the surface being detached from the player hierarchy.
        .onAppear {
            bridge.setFrameConsumptionEnabled(true)
        }
        .onDisappear {
            bridge.setFrameConsumptionEnabled(false)
        }
        .clipped()
        .accessibilityLabel("Android emulator display")
    }

    private static func legacyMappings(from profile: ControlProfile) -> [KeyMapping] {
        profile.bindings.compactMap { binding in
            guard binding.inputSource == nil,
                  case .key(let key) = binding.trigger,
                  case .tap(let point) = binding.action else { return nil }
            return KeyMapping(id: binding.id, key: key, x: point.x, y: point.y, label: binding.label)
        }
    }
}

internal enum AndroidDisplayFocusPolicy {
    static func shouldRestoreFocus(
        previousRequest: Int,
        currentRequest: Int,
        keyboardCapture: Bool
    ) -> Bool {
        keyboardCapture && previousRequest != currentRequest
    }
}

/// Decides whether a coordinate input path has enough geometry to reach the
/// guest. Legacy gRPC/MMAP sessions use the frame's raw logical dimensions
/// and deliberately do not publish an orientation transform; managed native
/// IOSurface sessions opt into the stricter transform fence. An explicit old
/// transform is also valid while draining contacts during a presentation
/// change.
internal enum AndroidCoordinateInputPolicy {
    static func allows(
        requiresGuestDisplayOrientation: Bool,
        hasCurrentTransform: Bool,
        hasOverrideTransform: Bool
    ) -> Bool {
        hasOverrideTransform || hasCurrentTransform || !requiresGuestDisplayOrientation
    }
}

/// Input diagnostics are intentionally bounded.  They make it possible to
/// distinguish an AppKit event-receipt problem from a guest-display delivery
/// problem without turning normal pointer input into a logging stream.
internal enum AndroidInputInteractionPolicy {
    static let acceptsFirstMouse = true
    static let mouseDownDiagnosticBudget = 8
}

/// Selects the typed planner event for a mouse-down. A relative event is
/// admitted only while the native capture coordinator is active and carries
/// no absolute host point; the ordinary path retains its existing point
/// semantics when capture is off.
internal enum AndroidPointerDownPolicy {
    static func event(
        button: ControlMouseButton,
        relativeCaptureActive: Bool,
        absolutePoint: ControlPoint?
    ) -> ControlInputEvent? {
        if relativeCaptureActive {
            return .relativePointerDown(button: button)
        }
        guard let absolutePoint else { return nil }
        return .pointerDown(button: button, at: absolutePoint)
    }

    /// A captured stream owns the pointer boundary even when a pressed
    /// button has no planner binding. Never fall through to an absolute
    /// guest touch or release in that state.
    static func allowsAbsoluteFallback(relativeCaptureActive: Bool) -> Bool {
        !relativeCaptureActive
    }
}

/// A physical mouse-up can arrive after AppKit capture has already been
/// released. Keep that up tied to the capture epoch so it cannot become an
/// unrelated absolute/manual release in the next input state.
internal enum AndroidPointerReleasePolicy {
    static func shouldSuppressLateCaptureRelease(
        captureActive: Bool,
        capturedEpoch: UInt64?,
        currentCaptureEpoch: UInt64?
    ) -> Bool {
        guard let capturedEpoch else { return false }
        return !captureActive || capturedEpoch != currentCaptureEpoch
    }
}

/// Tracks the physical button that began inside a relative capture epoch.
/// An uncaptured down explicitly clears that button, so a fresh ordinary
/// click cannot inherit a stale late-up fence from an earlier capture.
internal struct AndroidRelativePointerButtonLedger: Equatable, Sendable {
    private var capturedEpochs: [ControlMouseButton: UInt64] = [:]

    mutating func recordDown(
        button: ControlMouseButton,
        captureEpoch: UInt64?
    ) {
        if let captureEpoch {
            capturedEpochs[button] = captureEpoch
        } else {
            capturedEpochs.removeValue(forKey: button)
        }
    }

    mutating func consumeRelease(
        button: ControlMouseButton,
        captureActive: Bool,
        currentCaptureEpoch: UInt64?
    ) -> Bool {
        let capturedEpoch = capturedEpochs.removeValue(forKey: button)
        return AndroidPointerReleasePolicy.shouldSuppressLateCaptureRelease(
            captureActive: captureActive,
            capturedEpoch: capturedEpoch,
            currentCaptureEpoch: currentCaptureEpoch
        )
    }

    mutating func reset() {
        capturedEpochs.removeAll(keepingCapacity: true)
    }
}

/// Text callbacks share the same fail-closed boundary as physical input. A
/// callback that arrives while key recovery owns the stream is consumed and
/// cannot leave a marked composition available for a later unmark callback.
internal enum AndroidTextInputAdmissionPolicy {
    static func allows(
        keyboardCapture: Bool,
        recoveryConsumed: Bool
    ) -> Bool {
        keyboardCapture && !recoveryConsumed
    }

    @discardableResult
    static func admit(
        keyboardCapture: Bool,
        recoveryConsumed: Bool,
        composition: inout AndroidIMECompositionState
    ) -> Bool {
        guard allows(
            keyboardCapture: keyboardCapture,
            recoveryConsumed: recoveryConsumed
        ) else {
            composition.cancel()
            return false
        }
        return true
    }
}

private struct AndroidInputSurface: NSViewRepresentable {
    let bridge: DisplayBridge
    let mappings: [KeyMapping]
    let mappingEnabled: Bool
    let controlProfile: ControlProfile?
    let contactCoordinator: ControlContactCoordinator?
    let clipboardEnabled: Bool
    let scrollSensitivity: CGFloat
    let invertScroll: Bool
    let keyboardCapture: Bool
    let focusRequest: Int
    let relativeMouseCaptureRequested: Bool
    let onRelativeMouseCaptureChange: (Bool, String?) -> Void
    let presentationTransform: GuestDisplayPresentationTransform?
    let onPlanFailure: (ControlPlanFailure) -> Void

    func makeNSView(context: Context) -> AndroidInputView {
        AndroidInputView(
            bridge: bridge,
            mappings: mappings,
            mappingEnabled: mappingEnabled,
            controlProfile: controlProfile,
            contactCoordinator: contactCoordinator,
            clipboardEnabled: clipboardEnabled,
            scrollSensitivity: scrollSensitivity,
            invertScroll: invertScroll,
            keyboardCapture: keyboardCapture,
            focusRequest: focusRequest,
            relativeMouseCaptureRequested: relativeMouseCaptureRequested,
            onRelativeMouseCaptureChange: onRelativeMouseCaptureChange,
            presentationTransform: presentationTransform,
            onPlanFailure: onPlanFailure
        )
    }

    func updateNSView(_ nsView: AndroidInputView, context: Context) {
        nsView.update(
            bridge: bridge,
            mappings: mappings,
            mappingEnabled: mappingEnabled,
            controlProfile: controlProfile,
            contactCoordinator: contactCoordinator,
            clipboardEnabled: clipboardEnabled,
            scrollSensitivity: scrollSensitivity,
            invertScroll: invertScroll,
            keyboardCapture: keyboardCapture,
            focusRequest: focusRequest,
            relativeMouseCaptureRequested: relativeMouseCaptureRequested,
            onRelativeMouseCaptureChange: onRelativeMouseCaptureChange,
            presentationTransform: presentationTransform,
            onPlanFailure: onPlanFailure
        )
    }

    static func dismantleNSView(_ nsView: AndroidInputView, coordinator: ()) {
        // SwiftUI can remove the representable before AppKit has delivered
        // viewDidMoveToWindow. Release all planner, keyboard, pointer, and
        // mapped contacts at the explicit input ownership boundary as well.
        nsView.prepareForRemoval()
    }
}

/// Builds the bounded touch batches that a planner command may emit.
///
/// RuntimeBridge accepts at most ten points in one touch event.  A planner
/// command can also release contacts that are no longer active.  Sending the
/// active set and those releases in one array can therefore exceed the wire
/// limit even when the resulting active set is valid.  Keep admission pure so
/// the caller can validate the complete transition before committing either
/// planner state or the coordinator's external-contact view.
internal enum AndroidTouchFrameAdmission {
    /// Returns release-only batches followed by the new active set. `nil`
    /// means the active set itself cannot fit in the backend's one-frame
    /// capacity, so no state or frame should be committed.
    static func batches(
        manual: [TouchPoint],
        planner: [TouchPoint],
        released: [TouchPoint],
        maximumPointsPerFrame: Int = ControlContactAllocator.defaultMaximumActiveContacts
    ) -> [[TouchPoint]]? {
        guard maximumPointsPerFrame > 0 else { return nil }

        var activeByID: [Int: TouchPoint] = [:]
        // Preserve the existing precedence: a host/manual point wins if a
        // malformed profile happens to reuse its physical identifier.
        for point in manual where point.pressure > 0 {
            if activeByID[point.identifier] == nil { activeByID[point.identifier] = point }
        }
        for point in planner where point.pressure > 0 {
            if activeByID[point.identifier] == nil { activeByID[point.identifier] = point }
        }
        guard activeByID.count <= maximumPointsPerFrame else { return nil }

        var releasedByID: [Int: TouchPoint] = [:]
        for point in released {
            guard point.pressure == 0,
                  activeByID[point.identifier] == nil,
                  releasedByID[point.identifier] == nil else { continue }
            releasedByID[point.identifier] = point
        }

        let active = activeByID.values.sorted { $0.identifier < $1.identifier }
        let releases = releasedByID.values.sorted { $0.identifier < $1.identifier }
        var frames: [[TouchPoint]] = []
        var offset = 0
        while offset < releases.count {
            let end = min(offset + maximumPointsPerFrame, releases.count)
            frames.append(Array(releases[offset..<end]))
            offset = end
        }
        if !active.isEmpty { frames.append(active) }
        return frames
    }
}

/// Host-side policy for classifying text and numeric guest key codes before
/// they reach the RuntimeBridge wire. Numeric strings are the existing
/// Evdev profile representation by default, while callers that already hold
/// native AppKit key codes can opt into the Mac code space explicitly.
internal struct AndroidGuestKeyCode: Equatable, Sendable {
    internal let code: Int
    internal let codeType: KeyCodeType
}

internal enum AndroidInputKeyPolicy {
    internal static func numericGuestKey(
        _ key: String,
        codeType: KeyCodeType = .evdev
    ) -> AndroidGuestKeyCode? {
        let normalized = MeoControlKeyCodec.normalized(key)
        guard let code = Int(normalized), (0...255).contains(code) else { return nil }
        return AndroidGuestKeyCode(code: code, codeType: codeType)
    }

    /// AppKit uses U+F700...U+F8FF for non-text key constants. Every other
    /// scalar is admitted here unless it is a Unicode control or DEL. This
    /// keeps combining marks, CJK compatibility ideographs, supplementary
    /// emoji, and variation selectors on the text/IME path.
    internal static func acceptsText(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            let code = scalar.value
            return scalar.properties.generalCategory != .control
                && code != 0x7F
                && !(0xF700...0xF8FF).contains(code)
        }
    }
}

/// Sends a bounded touch transition without committing the host ledger before
/// RuntimeBridge accepts every frame. A transition can contain a release-only
/// prefix followed by the active set; if only the prefix is accepted, retain a
/// capped union of the committed and candidate contacts for cleanup/retry.
internal struct AndroidTouchFrameDelivery {
    private(set) var recoveryActive: [Int: TouchPoint] = [:]
    private(set) var recoveryReleased: [Int: TouchPoint] = [:]

    /// A failed frame enqueue leaves a bounded release ledger.  Callers must
    /// drain it before admitting another gesture; otherwise a later down can
    /// be accepted while Android still owns the failed contact.
    var hasPendingRecovery: Bool {
        !recoveryActive.isEmpty || !recoveryReleased.isEmpty
    }

    @discardableResult
    mutating func send(
        frames: [[TouchPoint]],
        committedActive: [Int: TouchPoint],
        candidateActive: [Int: TouchPoint],
        released: [TouchPoint],
        sendFrame: ([TouchPoint]) -> Bool
    ) -> Bool {
        for frame in frames {
            guard sendFrame(frame) else {
                retainRecovery(
                    committedActive: committedActive,
                    candidateActive: candidateActive,
                    released: released
                )
                return false
            }
        }
        clearRecovery(afterCandidate: candidateActive, released: released)
        return true
    }

    /// Drain a prior failed transition before accepting a new candidate.
    /// Recovery is bounded to the same ten-contact wire limit as normal input
    /// and remains pending when any frame is rejected.
    @discardableResult
    mutating func sendAfterRecovery(
        frames: [[TouchPoint]],
        committedActive: [Int: TouchPoint],
        candidateActive: [Int: TouchPoint],
        released: [TouchPoint],
        sendFrame: ([TouchPoint]) -> Bool
    ) -> Bool {
        let hadPendingRecovery = hasPendingRecovery
        guard finishTerminal(sendFrame: sendFrame) else { return false }
        // A terminal recovery consumes the event that discovered it.  Do not
        // append a new gesture to the same frame; the caller must receive a
        // fresh began/down event after the bounded release has succeeded.
        guard !hadPendingRecovery else { return false }
        return send(
            frames: frames,
            committedActive: committedActive,
            candidateActive: candidateActive,
            released: released,
            sendFrame: sendFrame
        )
    }

    /// Finish a pointer or native gesture synchronously.  This deliberately
    /// does not defer cleanup to a later event: a failed terminal event must
    /// keep its release ledger so the next admission remains fail-closed.
    @discardableResult
    mutating func finishTerminal(sendFrame: ([TouchPoint]) -> Bool) -> Bool {
        guard hasPendingRecovery else { return true }
        let releases = recoveryReleasePoints
        guard !releases.isEmpty else {
            clear()
            return true
        }
        guard let frames = AndroidTouchFrameAdmission.batches(
            manual: [],
            planner: [],
            released: releases
        ) else {
            return false
        }
        for frame in frames {
            guard sendFrame(frame) else { return false }
        }
        clearRecovery(afterCandidate: [:], released: releases)
        return !hasPendingRecovery
    }

    var recoveryReleasePoints: [TouchPoint] {
        let activeReleases = recoveryActive.values.map {
            TouchPoint(identifier: $0.identifier, x: $0.x, y: $0.y, pressure: 0)
        }
        var points: [Int: TouchPoint] = [:]
        for point in activeReleases + Array(recoveryReleased.values) {
            points[point.identifier] = point
        }
        return points.values.sorted { $0.identifier < $1.identifier }
    }

    mutating func clear() {
        recoveryActive.removeAll(keepingCapacity: true)
        recoveryReleased.removeAll(keepingCapacity: true)
    }

    /// A new RuntimeBridge session cannot receive release frames belonging to
    /// the old session. Discard the old recovery ledger at that boundary so a
    /// later gesture is never released into, or prefixed by, a replacement
    /// guest session.
    mutating func resetForSessionBoundary() {
        clear()
    }

    private mutating func retainRecovery(
        committedActive: [Int: TouchPoint],
        candidateActive: [Int: TouchPoint],
        released: [TouchPoint]
    ) {
        var active = recoveryActive
        for (identifier, point) in committedActive { active[identifier] = point }
        for (identifier, point) in candidateActive { active[identifier] = point }
        let boundedActive = active.values
            .sorted { $0.identifier < $1.identifier }
            .prefix(ControlContactAllocator.defaultMaximumActiveContacts)
        recoveryActive = Dictionary(uniqueKeysWithValues: boundedActive.map { ($0.identifier, $0) })

        let knownActiveIDs = Set(recoveryActive.keys)
        var releaseLedger = recoveryReleased.filter { !knownActiveIDs.contains($0.key) }
        for point in released where !knownActiveIDs.contains(point.identifier) {
            releaseLedger[point.identifier] = point
        }
        recoveryReleased = Dictionary(
            uniqueKeysWithValues: releaseLedger.values
                .sorted { $0.identifier < $1.identifier }
                .prefix(ControlContactAllocator.defaultMaximumActiveContacts)
                .map { ($0.identifier, $0) }
        )
    }

    private mutating func clearRecovery(
        afterCandidate candidateActive: [Int: TouchPoint],
        released: [TouchPoint]
    ) {
        let releasedIDs = Set(released.map(\.identifier))
        recoveryActive = recoveryActive.filter { identifier, _ in
            candidateActive[identifier] == nil && !releasedIDs.contains(identifier)
        }
        for identifier in releasedIDs {
            recoveryReleased.removeValue(forKey: identifier)
        }
    }
}

/// Keeps host-side physical key ownership truthful when RuntimeBridge rejects
/// an enqueue. A false result does not prove that Android did not see the
/// command, so the command remains uncertain and the input surface becomes
/// fail-closed until a bounded key-up/system retry succeeds or the session is
/// replaced. The caller consumes the event that performs recovery; the next
/// physical key-down is therefore always a fresh admission.
internal struct AndroidKeyDeliveryLedger: Sendable {
    internal enum Command: Hashable, Sendable {
        case physical(code: Int, codeType: String)
        case system(name: String)
    }

    internal enum Phase: Equatable, Sendable {
        case down
        case up
        case system
    }

    internal enum RecoveryResult: Equatable, Sendable {
        case idle
        case recovered
        case pending(attempt: Int, unresolved: Int)
        case exhausted(unresolved: Int)
    }

    internal static let maximumRecoveryAttempts = 3

    private(set) internal var held: Set<Command> = []
    private(set) internal var uncertain: Set<Command> = []
    private(set) internal var recoveryAttempts = 0
    private(set) internal var blocked = false

    internal var hasPendingRecovery: Bool { !uncertain.isEmpty }

    @discardableResult
    internal mutating func keyDown(
        _ command: Command,
        send: (Command, Phase) -> Bool
    ) -> Bool {
        guard !blocked else { return false }
        guard send(command, .down) else {
            markUncertain(command)
            return false
        }
        held.insert(command)
        return true
    }

    @discardableResult
    internal mutating func keyUp(
        _ command: Command,
        send: (Command, Phase) -> Bool
    ) -> Bool {
        guard !blocked else { return false }
        // An unknown key-up has no host-owned key to release. The caller may
        // still send its compatibility event, but it must not create a
        // recovery obligation for a key this ledger never admitted.
        guard held.contains(command) else { return true }
        guard send(command, .up) else {
            markUncertain(command)
            return false
        }
        held.remove(command)
        return true
    }

    @discardableResult
    internal mutating func systemKey(
        _ command: Command,
        send: (Command, Phase) -> Bool
    ) -> Bool {
        guard !blocked else { return false }
        guard case .system = command else { return false }
        guard send(command, .system) else {
            markUncertain(command)
            return false
        }
        return true
    }

    /// Marks every admitted key for terminal release and performs one bounded
    /// retry pass. Unresolved commands remain in `uncertain`; callers must not
    /// clear their physical ledgers merely because this pass was attempted.
    @discardableResult
    internal mutating func cancel(
        send: (Command, Phase) -> Bool
    ) -> RecoveryResult {
        uncertain.formUnion(held)
        held.removeAll(keepingCapacity: true)
        if !uncertain.isEmpty { blocked = true }
        return retry(send: send)
    }

    /// Performs one terminal retry pass. The retry budget is shared by the
    /// uncertain set so a failed bridge cannot be driven indefinitely by a
    /// stream of AppKit key events.
    @discardableResult
    internal mutating func retry(
        send: (Command, Phase) -> Bool
    ) -> RecoveryResult {
        guard !uncertain.isEmpty else {
            return blocked ? .exhausted(unresolved: 0) : .idle
        }
        guard recoveryAttempts < Self.maximumRecoveryAttempts else {
            blocked = true
            return .exhausted(unresolved: uncertain.count)
        }

        recoveryAttempts += 1
        for command in Array(uncertain) {
            let phase: Phase = {
                if case .system = command { return .system }
                return .up
            }()
            guard send(command, phase) else { continue }
            uncertain.remove(command)
            held.remove(command)
        }

        guard uncertain.isEmpty else {
            blocked = true
            if recoveryAttempts >= Self.maximumRecoveryAttempts {
                return .exhausted(unresolved: uncertain.count)
            }
            return .pending(attempt: recoveryAttempts, unresolved: uncertain.count)
        }

        blocked = false
        recoveryAttempts = 0
        return .recovered
    }

    /// Returns a result only when this event is the recovery terminal. The
    /// view uses that distinction to consume the event even if the retry
    /// succeeds; callers must wait for a subsequent fresh key-down.
    internal mutating func consumeRecovery(
        send: (Command, Phase) -> Bool
    ) -> RecoveryResult? {
        guard hasPendingRecovery || blocked else { return nil }
        return retry(send: send)
    }

    internal mutating func reset() {
        held.removeAll(keepingCapacity: true)
        uncertain.removeAll(keepingCapacity: true)
        recoveryAttempts = 0
        blocked = false
    }

    private mutating func markUncertain(_ command: Command) {
        uncertain.insert(command)
        blocked = true
    }
}

/// Dispatches a short host editing chord through one typed modifier ledger.
/// The modifier-up is attempted even when the keypress is rejected, and it
/// reuses the exact typed command admitted by the modifier-down.
internal enum AndroidKeyChordDispatch {
    @discardableResult
    internal static func send(
        modifier: Int,
        key: Int,
        codeType: KeyCodeType = .mac,
        ledger: inout AndroidKeyDeliveryLedger,
        sendPhysical: (AndroidKeyDeliveryLedger.Command, AndroidKeyDeliveryLedger.Phase) -> Bool,
        sendPress: (Int, KeyCodeType) -> Bool
    ) -> Bool {
        let modifierCommand = AndroidKeyDeliveryLedger.Command.physical(
            code: modifier,
            codeType: codeType.rawValue
        )
        guard ledger.keyDown(modifierCommand, send: sendPhysical) else { return false }
        let keyAccepted = sendPress(key, codeType)
        let modifierReleased = ledger.keyUp(modifierCommand, send: sendPhysical)
        return keyAccepted && modifierReleased
    }
}

/// Clears AppKit-side key ownership only after the ledger has completed a
/// terminal recovery. Keeping this operation shared prevents cancellation
/// cleanup and a later event-driven recovery from leaving different host
/// ledgers behind.
internal enum AndroidKeyDeliveryState {
    static func clearAfterSuccessfulRecovery(
        modifierKeys: inout Set<UInt16>,
        rawKeys: inout Set<UInt16>,
        profileKeyDowns: inout [UInt16: String],
        didReportKeyDeliveryFailure: inout Bool
    ) {
        modifierKeys.removeAll()
        rawKeys.removeAll()
        profileKeyDowns.removeAll()
        didReportKeyDeliveryFailure = false
    }

    /// A replacement RuntimeBridge session cannot safely retry commands from
    /// the old pipe. Clear both the transport ledger and every AppKit-side
    /// key owner without sending anything through the new session.
    static func resetForSessionBoundary(
        keyDeliveryLedger: inout AndroidKeyDeliveryLedger,
        modifierKeys: inout Set<UInt16>,
        rawKeys: inout Set<UInt16>,
        profileKeyDowns: inout [UInt16: String],
        textKeys: inout Set<UInt16>,
        didReportKeyDeliveryFailure: inout Bool
    ) {
        keyDeliveryLedger.reset()
        modifierKeys.removeAll()
        rawKeys.removeAll()
        profileKeyDowns.removeAll()
        textKeys.removeAll()
        didReportKeyDeliveryFailure = false
    }
}

/// Command editing chords belong to the guest only when Command is the sole
/// active command modifier. Modified Command combinations remain available to
/// native host menus and window commands. Caps Lock changes letter casing but
/// is not treated as an additional shortcut modifier.
internal enum AndroidCommandShortcutPolicy {
    static func shouldInterceptEditingShortcut(_ flags: NSEvent.ModifierFlags) -> Bool {
        guard flags.contains(.command) else { return false }
        return !flags.contains(.shift)
            && !flags.contains(.option)
            && !flags.contains(.control)
            && !flags.contains(.function)
    }
}

/// Native Command key-ups must remain available to AppKit only when the
/// display has no guest-owned key or text state for that physical key. A
/// Command modifier can be present on the release of a mapped/raw guest key;
/// deferring that release would strand the Android contact.
internal enum AndroidCommandKeyUpPolicy {
    static func shouldDeferToNativeHost(
        hasCommandModifier: Bool,
        hasProfileOwnership: Bool,
        hasMappedOwnership: Bool,
        hasRawOwnership: Bool,
        hasTextOwnership: Bool
    ) -> Bool {
        hasCommandModifier
            && !hasProfileOwnership
            && !hasMappedOwnership
            && !hasRawOwnership
            && !hasTextOwnership
    }
}

/// Pairs the Escape key-up that follows a relative-capture Escape key-down.
/// The local AppKit monitor consumes that key-down before `AndroidInputView`
/// sees it, so forwarding the later key-up would manufacture an Android key
/// transition with no corresponding key-down.
internal struct AndroidCaptureEscapeKeyUpLedger: Equatable, Sendable {
    internal static let escapeKeyCode: UInt16 = 53

    private(set) internal var hasPendingEscapeKeyUp = false

    internal mutating func markCaptureEscape() {
        hasPendingEscapeKeyUp = true
    }

    internal mutating func consumeIfPending(keyCode: UInt16) -> Bool {
        guard hasPendingEscapeKeyUp, keyCode == Self.escapeKeyCode else { return false }
        hasPendingEscapeKeyUp = false
        return true
    }

    internal mutating func reset() {
        hasPendingEscapeKeyUp = false
    }
}

/// Identifies the lifetime in which a notification callback was installed.
/// AppKit may queue a notification callback while SwiftUI is removing this
/// view, or while the same view is being rebound to a replacement guest
/// window. The callback must be dropped in either case instead of releasing
/// input belonging to the replacement lifetime.
internal struct AndroidInputNotificationFence: Equatable, Sendable {
    let generation: UInt64
    let sessionGeneration: UInt64
    let windowIdentifier: UInt?
}

/// Small state machine for the notification-to-main-actor bridge. The state
/// advances before observers are removed, so already queued work cannot pass
/// the next lifetime's admission check. Keeping this independent from AppKit
/// makes the removal/rebind behavior directly testable without synthesizing a
/// window notification or touching guest input.
internal struct AndroidInputNotificationLifetime: Sendable {
    private(set) var generation: UInt64 = 0

    mutating func begin(
        windowIdentifier: UInt?,
        sessionGeneration: UInt64
    ) -> AndroidInputNotificationFence {
        generation &+= 1
        return AndroidInputNotificationFence(
            generation: generation,
            sessionGeneration: sessionGeneration,
            windowIdentifier: windowIdentifier
        )
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func accepts(
        _ fence: AndroidInputNotificationFence,
        windowIdentifier: UInt?,
        sessionGeneration: UInt64
    ) -> Bool {
        fence.generation == generation
            && fence.sessionGeneration == sessionGeneration
            && fence.windowIdentifier == windowIdentifier
    }
}

/// A resign notification is queued before its MainActor task runs. Re-check
/// the live focus state at admission time so a notification from the previous
/// focus interval cannot release a capture that was started after focus was
/// restored on the same window.
internal enum AndroidInputNotificationFocusPolicy {
    static func shouldReleaseWindowResign(
        currentWindowIsKey: Bool,
        applicationIsActive: Bool
    ) -> Bool {
        !currentWindowIsKey || !applicationIsActive
    }

    static func shouldReleaseApplicationResign(
        applicationIsActive: Bool
    ) -> Bool {
        !applicationIsActive
    }
}

@MainActor
private final class AndroidInputView: NSView, @preconcurrency NSTextInputClient {
    private var bridge: DisplayBridge
    private var mappings: [KeyMapping]
    private var mappingEnabled: Bool
    private var controlProfile: ControlProfile?
    private var contactCoordinator: ControlContactCoordinator?
    private var clipboardEnabled: Bool
    private var scrollSensitivity: CGFloat
    private var invertScroll: Bool
    private var keyboardCapture: Bool
    private var focusRequest: Int
    private var relativeMouseCaptureRequested: Bool
    private var onRelativeMouseCaptureChange: (Bool, String?) -> Void
    private var presentationTransform: GuestDisplayPresentationTransform?
    private var boundLogicalFrameSize: CGSize
    /// The bridge instance is mutable across a guest restart. Cache the
    /// generation bound to this view so a restart on the same bridge object
    /// still tears down old input ownership before the new session.
    private var boundSessionGeneration: UInt64
    private var presentationChangeObserverToken: UUID?
    private var onPlanFailure: (ControlPlanFailure) -> Void
    private var windowObserver: NSObjectProtocol?
    private var keyObserver: NSObjectProtocol?
    private var applicationObserver: NSObjectProtocol?
    private var applicationActiveObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var imeComposition = AndroidIMECompositionState()
    private var textKeys = Set<UInt16>()
    /// Keeps the normalized profile trigger accepted on key-down. AppKit can
    /// provide a different character payload on key-up, especially for named
    /// keys such as Space, so release routing must use the physical key that
    /// actually activated the planner binding.
    private var profileKeyDowns: [UInt16: String] = [:]
    private var modifierKeys = Set<UInt16>()
    private var rawKeys = Set<UInt16>()
    private var keyDeliveryLedger = AndroidKeyDeliveryLedger()
    private var captureEscapeKeyUpLedger = AndroidCaptureEscapeKeyUpLedger()
    private var didReportKeyDeliveryFailure = false
    private var scrollDeltaAccumulator = NativeScrollDeltaAccumulator()
    private var touchDelivery = AndroidTouchFrameDelivery()
    private var activeTouches: [Int: TouchPoint] = [:]
    private var mappedKeys: [UInt16: (slot: Int, point: TouchPoint, owner: ControlContactOwner)] = [:]
    private var legacyContactAllocator = ControlContactAllocator()
    private enum PinchOwner {
        case planner
        case manual
        case recovery
    }
    private var pinchOwner: PinchOwner?
    private var pinchRadiusAccumulator = NativePinchRadiusAccumulator(radius: nil)
    private var pinchRadius: CGFloat = 80
    private var planner: ControlPlanner?
    /// The coordinator's actual mapping assignment.  Keeping this beside the
    /// planner prevents a profile rebuild from independently starting at the
    /// first free mapping slot while a macro owns one of those slots.
    private var plannerContactAssignments: [UUID: Int]?
    private var plannerContacts: [Int: ControlContact] = [:]
    private var lastGuestPoints: [ControlMouseButton: ControlPoint] = [:]
    private var lastPlanFailureAt: TimeInterval = 0
    private var plannerDeadlineTask: Task<Void, Never>?
    private var plannerDeadline: TimeInterval?
    private var gamepadDispatcher: GameControllerInputDispatcher?
    private var isLiveResizing = false
    private var gamepadGeometrySuspended = false
    private var gamepadRouteFailureGate = false
    private var mouseCaptureCoordinator: MouseCaptureCoordinator?
    private var relativeCaptureButtonLedger = AndroidRelativePointerButtonLedger()
    private var relativeCapturePublicationGeneration: UInt64 = 0
    private var notificationLifetime = AndroidInputNotificationLifetime()
    private var mouseDownDiagnosticsRemaining = AndroidInputInteractionPolicy.mouseDownDiagnosticBudget
    private let inputDiagnosticsLogger = Logger(
        subsystem: "dev.meomeoplayer.input",
        category: "diagnostics"
    )

    /// A planner event is first evaluated speculatively.  If its merged
    /// touch frame cannot fit alongside host-owned contacts, `execute` uses
    /// this snapshot to restore the logical planner state before the next
    /// event.  This keeps a rejected physical frame from leaving a logical
    /// joystick or skill held forever.
    private struct PlannedExecution {
        let plan: ControlPlan
        let previousPlanner: ControlPlanner
        let previousDeadline: TimeInterval?
    }

    init(
        bridge: DisplayBridge,
        mappings: [KeyMapping],
        mappingEnabled: Bool,
        controlProfile: ControlProfile?,
        contactCoordinator: ControlContactCoordinator?,
        clipboardEnabled: Bool,
        scrollSensitivity: CGFloat,
        invertScroll: Bool,
        keyboardCapture: Bool,
        focusRequest: Int,
        relativeMouseCaptureRequested: Bool,
        onRelativeMouseCaptureChange: @escaping (Bool, String?) -> Void,
        presentationTransform: GuestDisplayPresentationTransform?,
        onPlanFailure: @escaping (ControlPlanFailure) -> Void
    ) {
        self.bridge = bridge
        let effectiveProfile = mappingEnabled ? controlProfile : nil
        self.mappings = mappings
        self.mappingEnabled = mappingEnabled
        self.controlProfile = effectiveProfile
        self.contactCoordinator = contactCoordinator
        let assignments: [UUID: Int]?
        if let contactCoordinator {
            assignments = contactCoordinator.sync(profile: effectiveProfile)
        } else {
            assignments = [:]
        }
        self.plannerContactAssignments = assignments
        self.planner = effectiveProfile.flatMap {
            guard let assignments else { return nil }
            return Self.makePlanner(
                profile: $0,
                frameSize: bridge.frameSize,
                assignedContactIDs: assignments
            )
        }
        self.clipboardEnabled = clipboardEnabled
        self.scrollSensitivity = max(0.1, min(8, scrollSensitivity))
        self.invertScroll = invertScroll
        self.keyboardCapture = keyboardCapture
        self.focusRequest = focusRequest
        self.relativeMouseCaptureRequested = relativeMouseCaptureRequested
        self.onRelativeMouseCaptureChange = onRelativeMouseCaptureChange
        self.presentationTransform = presentationTransform
        self.boundLogicalFrameSize = bridge.frameSize
        self.boundSessionGeneration = bridge.sessionGeneration
        self.onPlanFailure = onPlanFailure
        self.gamepadDispatcher = nil
        self.mouseCaptureCoordinator = nil
        self.presentationChangeObserverToken = nil
        super.init(frame: .zero)
        self.presentationChangeObserverToken = bridge.addGuestDisplayPresentationChangeObserver { [weak self] oldTransform, _ in
            self?.presentationWillChange(from: oldTransform)
        }
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        self.mouseCaptureCoordinator = MouseCaptureCoordinator(
            onInput: { [weak self] event in
                self?.receiveRelativeMouseInput(event)
            },
            onTransition: { [weak self] transition in
                self?.handleRelativeMouseTransition(transition)
            }
        )
        configureGamepadDispatcher(for: effectiveProfile)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var acceptsFirstResponder: Bool { true }

    /// Activating the player window must not discard the click that activated
    /// it.  This is the guest display's direct-manipulation surface; ordinary
    /// host controls keep AppKit's standard first-click behavior.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        AndroidInputInteractionPolicy.acceptsFirstMouse
    }

    private func recordMouseDownDiagnostic(
        pointAvailable: Bool,
        deliveryResult: Bool?,
        reason: String
    ) {
        guard mouseDownDiagnosticsRemaining > 0 else { return }
        mouseDownDiagnosticsRemaining -= 1
        let delivery = deliveryResult.map { $0 ? "true" : "false" } ?? "not-attempted"
        logInputDiagnostic(
            "MeoMeoPlayer mouseDown received=true reason=\(reason) "
                + "bounds=\(bounds.width)x\(bounds.height) "
                + "frame=\(bridge.frameSize.width)x\(bridge.frameSize.height) "
                + "requiresOrientation=\(bridge.requiresGuestDisplayOrientation) "
                + "hasTransform=\(presentationTransform != nil) "
                + "pointAvailable=\(pointAvailable) delivery=\(delivery)"
        )
    }

    private func logInputDiagnostic(_ message: String) {
        inputDiagnosticsLogger.notice("\(message, privacy: .public)")
    }

    func update(
        bridge: DisplayBridge,
        mappings: [KeyMapping],
        mappingEnabled: Bool,
        controlProfile: ControlProfile?,
        contactCoordinator: ControlContactCoordinator?,
        clipboardEnabled: Bool,
        scrollSensitivity: CGFloat,
        invertScroll: Bool,
        keyboardCapture: Bool,
        focusRequest: Int,
        relativeMouseCaptureRequested: Bool,
        onRelativeMouseCaptureChange: @escaping (Bool, String?) -> Void,
        presentationTransform: GuestDisplayPresentationTransform?,
        onPlanFailure: @escaping (ControlPlanFailure) -> Void
    ) {
        let effectiveProfile = mappingEnabled ? controlProfile : nil
        let profileChanged = self.controlProfile != effectiveProfile
        let gamepadRouteChanged = profileChanged || self.mappingEnabled != mappingEnabled
        let relativeCaptureRequestChanged = self.relativeMouseCaptureRequested != relativeMouseCaptureRequested
        let nextScrollSensitivity = max(0.1, min(8, scrollSensitivity))
        var assignments = plannerContactAssignments
        if profileChanged || plannerContactAssignments == nil {
            if let contactCoordinator {
                // Do this before cancelling the old planner.  A failed
                // transition leaves the old profile and its live contacts
                // untouched, so a macro cannot force a partial profile swap.
                guard let synced = contactCoordinator.sync(profile: effectiveProfile) else {
                    return
                }
                assignments = synced
            } else {
                assignments = [:]
            }
        }

        let frameSizeChanged = boundLogicalFrameSize != bridge.frameSize
        let presentationTransformChanged = self.presentationTransform != presentationTransform
        let keyboardCaptureChanged = self.keyboardCapture != keyboardCapture
        let bridgeChanged = self.bridge !== bridge
        let inputRouteChanged = bridgeChanged
            || profileChanged
            || frameSizeChanged
            || presentationTransformChanged
            || self.mappingEnabled != mappingEnabled
        let scrollSettingsChanged = self.scrollSensitivity != nextScrollSensitivity
            || self.invertScroll != invertScroll
        let sessionChanged = self.bridge !== bridge
            || self.boundSessionGeneration != bridge.sessionGeneration
        if sessionChanged {
            mouseCaptureCoordinator?.releaseCapture(reason: .stopped)
        } else if profileChanged || frameSizeChanged || presentationTransformChanged {
            mouseCaptureCoordinator?.releaseCapture(reason: .disabled)
        } else if !relativeMouseCaptureRequested {
            mouseCaptureCoordinator?.releaseCapture(reason: .disabled)
        }
        if frameSizeChanged || presentationTransformChanged {
            suspendGamepadForGeometry()
        }
        if gamepadRouteChanged || sessionChanged {
            gamepadDispatcher?.profileChanged()
            gamepadDispatcher?.stop()
            gamepadDispatcher = nil
        }
        if sessionChanged {
            // A replacement RuntimeBridge owns a new guest session. Release
            // attempts from the old pipe must never be prefixed onto the new
            // session, so discard every local owner without sending through
            // this bridge.
            resetInputStateForSessionBoundary()
        }
        if presentationTransformChanged {
            // Release every live contact through the old logical-to-physical
            // mapping before accepting the newly published transform. This
            // also covers a 180° turn whose logical dimensions are unchanged.
            cancelAllInput(using: self.presentationTransform)
        }
        if frameSizeChanged {
            cancelAllInput()
        }
        if keyboardCaptureChanged {
            // Changing capture while a key, mapped touch, IME composition or
            // pointer contact is held must leave Android in a clean state.
            // The next setting is applied only after these releases are sent.
            if !keyboardCapture {
                // A key-up will go to AppKit once keyboard capture is off, so
                // no consumed relative-capture Escape key-up may remain
                // pending in the Android path.
                captureEscapeKeyUpLedger.reset()
            }
            suspendGamepadForGeometry()
            cancelAllInput()
        }
        if profileChanged {
            cancelAllInput()
        }
        if inputRouteChanged || scrollSettingsChanged { resetGestureAccumulators() }
        let wasKeyboardCapture = self.keyboardCapture
        let shouldRestoreFocus = AndroidDisplayFocusPolicy.shouldRestoreFocus(
            previousRequest: self.focusRequest,
            currentRequest: focusRequest,
            keyboardCapture: keyboardCapture
        )
        if bridgeChanged {
            if let token = presentationChangeObserverToken {
                self.bridge.removeGuestDisplayPresentationChangeObserver(token)
            }
            presentationChangeObserverToken = bridge.addGuestDisplayPresentationChangeObserver { [weak self] oldTransform, _ in
                self?.presentationWillChange(from: oldTransform)
            }
        }
        self.bridge = bridge
        self.boundLogicalFrameSize = bridge.frameSize
        self.boundSessionGeneration = bridge.sessionGeneration
        if sessionChanged {
            // The observer closures capture the session generation at install
            // time. Rebind them after a guest restart so queued notifications
            // from the previous bridge cannot cancel the replacement input
            // session, while new focus/resize notifications remain active.
            rebindWindowNotificationObservers()
        }
        self.presentationTransform = presentationTransform
        self.mappings = mappings
        self.mappingEnabled = mappingEnabled
        self.controlProfile = effectiveProfile
        self.contactCoordinator = contactCoordinator
        self.plannerContactAssignments = assignments
        if profileChanged || frameSizeChanged || planner == nil {
            self.planner = effectiveProfile.flatMap {
                guard let assignments else { return nil }
                return Self.makePlanner(
                    profile: $0,
                    frameSize: bridge.frameSize,
                    assignedContactIDs: assignments
                )
            }
        }
        self.clipboardEnabled = clipboardEnabled
        self.scrollSensitivity = nextScrollSensitivity
        self.invertScroll = invertScroll
        self.keyboardCapture = keyboardCapture
        self.focusRequest = focusRequest
        self.relativeMouseCaptureRequested = relativeMouseCaptureRequested
        self.onRelativeMouseCaptureChange = onRelativeMouseCaptureChange
        self.onPlanFailure = onPlanFailure
        if gamepadRouteChanged || sessionChanged {
            configureGamepadDispatcher(for: effectiveProfile)
        }
        if frameSizeChanged || presentationTransformChanged || keyboardCaptureChanged {
            scheduleGamepadRearmAfterGeometry()
        }
        if relativeCaptureRequestChanged, relativeMouseCaptureRequested,
           !profileChanged, !sessionChanged, !frameSizeChanged,
           !presentationTransformChanged {
            beginRelativeMouseCaptureIfPossible()
        }
        if (!wasKeyboardCapture && keyboardCapture) || shouldRestoreFocus {
            window?.makeFirstResponder(self)
        }
    }

    private func configureGamepadDispatcher(for profile: ControlProfile?) {
        gamepadRouteFailureGate = false
        gamepadGeometrySuspended = false
        guard let profile,
              let gamepadProfile = try? GamepadControlProfile.derived(from: profile)
                .validated(against: profile) else {
            return
        }
        do {
            gamepadDispatcher = try GameControllerInputDispatcher(
                controlProfile: profile,
                gamepadProfile: gamepadProfile,
                onControlEvent: { [weak self] event in
                    self?.receiveGamepadControlEvent(event)
                },
                onFailure: { error in
                    NSLog("MeoMeoPlayer gamepad input was ignored: %@", error.localizedDescription)
                }
            )
            gamepadDispatcher?.start()
            rearmGamepadIfReady(explicitFocus: false)
        } catch {
            gamepadDispatcher = nil
            NSLog("MeoMeoPlayer gamepad profile was not activated: %@", error.localizedDescription)
        }
    }

    private var gamepadFocusGeometryIsReady: Bool {
        guard window?.firstResponder === self,
              window?.isKeyWindow == true,
              NSApp?.isActive == true,
              !isLiveResizing,
              bounds.width.isFinite,
              bounds.height.isFinite,
              bounds.width > 0,
              bounds.height > 0,
              bridge.frameSize.width.isFinite,
              bridge.frameSize.height.isFinite,
              bridge.frameSize.width > 1,
              bridge.frameSize.height > 1 else {
            return false
        }
        return !bridge.requiresGuestDisplayOrientation || presentationTransform != nil
    }

    private func suspendGamepadForGeometry() {
        gamepadGeometrySuspended = true
        gamepadDispatcher?.focusLost()
    }

    private func loseGamepadFocusForBoundary() {
        gamepadGeometrySuspended = false
        gamepadDispatcher?.focusLost()
    }

    private func markGamepadRouteFailure() {
        gamepadRouteFailureGate = true
        gamepadGeometrySuspended = false
        gamepadDispatcher?.focusLost()
    }

    private func rearmGamepadIfReady(explicitFocus: Bool) {
        guard gamepadDispatcher != nil, gamepadFocusGeometryIsReady else { return }
        if explicitFocus {
            // A new user focus boundary is the explicit recovery action after
            // a bridge/input delivery failure. Geometry callbacks alone must
            // never silently re-enable a failed route.
            gamepadRouteFailureGate = false
        }
        guard !gamepadRouteFailureGate else { return }
        gamepadDispatcher?.focusGained()
        gamepadGeometrySuspended = false
    }

    private func scheduleGamepadRearmAfterGeometry() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isLiveResizing else { return }
            self.rearmGamepadIfReady(explicitFocus: false)
        }
    }

    /// Gamepad admission needs the display view to become first responder even
    /// when keyboard injection is disabled. Keyboard delivery still remains
    /// gated by `keyboardCapture` in `keyDown`, `keyUp`, and `flagsChanged`.
    private var shouldAcquireDisplayFocus: Bool {
        keyboardCapture || gamepadDispatcher != nil || relativeMouseCaptureRequested
    }

    private func acquireDisplayFocusIfNeeded() {
        guard shouldAcquireDisplayFocus, let window else { return }
        if window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        rearmGamepadIfReady(explicitFocus: true)
    }

    private var hasValidRelativeAimMapping: Bool {
        guard mappingEnabled, let controlProfile else { return false }
        return controlProfile.bindings.contains { binding in
            binding.isEnabled && binding.action.isPointerDriven
        }
    }

    private func relativeMouseGeometry() -> RelativeMouseGeometry? {
        let width = Double(bounds.width)
        let height = Double(bounds.height)
        let scale = Double(window?.backingScaleFactor ?? 1)
        // The Metal surface already presents the guest in logical host axes;
        // relative deltas therefore use the policy's identity orientation.
        return try? RelativeMouseGeometry(
            width: width,
            height: height,
            backingScale: scale,
            orientation: .portrait
        )
    }

    private func beginRelativeMouseCaptureIfPossible() {
        guard relativeMouseCaptureRequested,
              let mouseCaptureCoordinator,
              !mouseCaptureCoordinator.isCaptured else { return }
        guard hasValidRelativeAimMapping else {
            publishRelativeMouseCapture(
                false,
                error: "Relative mouse capture needs an enabled Aim or Skill control in the active game controls profile."
            )
            return
        }
        guard let window, let geometry = relativeMouseGeometry() else {
            publishRelativeMouseCapture(
                false,
                error: "Relative mouse capture is waiting for the focused Android display surface."
            )
            return
        }
        do {
            try mouseCaptureCoordinator.beginCapture(
                in: window,
                geometry: geometry,
                policy: .default,
                userOptIn: true
            )
        } catch {
            let recovery = (error as? MouseCaptureError)?.recoverySuggestion
            let message = [error.localizedDescription, recovery]
                .compactMap { $0 }
                .joined(separator: " ")
            publishRelativeMouseCapture(false, error: message)
        }
    }

    private func handleRelativeMouseTransition(_ transition: RelativeMouseTransition) {
        switch transition {
        case .began:
            publishRelativeMouseCapture(true, error: nil)
        case .released(let reason, _):
            if reason == .escape {
                captureEscapeKeyUpLedger.markCaptureEscape()
            } else {
                captureEscapeKeyUpLedger.reset()
            }
            releaseRelativePointerContacts()
            publishRelativeMouseCapture(false, error: nil)
        case .delta, .ignored:
            break
        }
    }

    /// SwiftUI owns the opt-in state in `PlayerView`. Publishing from an
    /// AppKit representable update synchronously would mutate that state while
    /// SwiftUI is rendering, so every transition is deferred to the next main
    /// run-loop turn and stale callbacks are discarded.
    private func publishRelativeMouseCapture(_ captured: Bool, error: String?) {
        relativeCapturePublicationGeneration &+= 1
        let generation = relativeCapturePublicationGeneration
        let callback = onRelativeMouseCaptureChange
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.relativeCapturePublicationGeneration == generation else { return }
            callback(captured, error)
        }
    }

    private func receiveRelativeMouseInput(_ event: ControlInputEvent) {
        guard case .pointerMove = event,
              let planned = stepPlanner(event) else { return }
        let delivered = execute(
            planned.plan,
            restoringPlanner: planned.previousPlanner,
            restoringDeadline: planned.previousDeadline
        )
        if !delivered {
            mouseCaptureCoordinator?.releaseCapture(reason: .stopped)
        }
    }

    private func receiveGamepadControlEvent(_ event: ControlInputEvent) {
        guard let planned = stepPlanner(event) else { return }
        let delivered = execute(
            planned.plan,
            restoringPlanner: planned.previousPlanner,
            restoringDeadline: planned.previousDeadline
        )
        if !delivered {
            cancelAllInput(afterGamepadFailure: true)
        }
    }

    private func releaseRelativePointerContacts() {
        guard mappingEnabled else { return }
        var failed = false
        for button in [ControlMouseButton.left, .right] {
            guard let planned = stepPlanner(.pointerUp(button: button, at: nil)) else { continue }
            let delivered = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            failed = !delivered || failed
        }
        if failed {
            cancelAllInput(afterGamepadFailure: true)
        }
    }

    private static func makePlanner(
        profile: ControlProfile,
        frameSize: CGSize,
        assignedContactIDs: [UUID: Int] = [:]
    ) -> ControlPlanner? {
        let width = Double(max(1, frameSize.width.rounded(.down)))
        let height = Double(max(1, frameSize.height.rounded(.down)))
        let metrics = (try? ControlDisplayMetrics(width: width, height: height)) ?? .normalized
        return try? ControlPlanner(
            profile: profile,
            guestDisplaySize: metrics,
            assignedContactIDs: assignedContactIDs
        )
    }

    override func mouseDown(with event: NSEvent) {
        acquireDisplayFocusIfNeeded()
        let relativeCaptureActive = mouseCaptureCoordinator?.isCaptured == true
        relativeCaptureButtonLedger.recordDown(
            button: .left,
            captureEpoch: relativeCaptureActive ? mouseCaptureCoordinator?.captureEpoch : nil
        )
        guard !consumePendingKeyRecovery() else {
            recordMouseDownDiagnostic(
                pointAvailable: false,
                deliveryResult: nil,
                reason: "pending-key-recovery"
            )
            return
        }
        let absolutePoint = relativeCaptureActive
            ? nil
            : normalizedGuestPoint(for: event.locationInWindow)
        if let plannerEvent = AndroidPointerDownPolicy.event(
            button: .left,
            relativeCaptureActive: relativeCaptureActive,
            absolutePoint: absolutePoint
        ),
           let planned = stepPlanner(plannerEvent),
           planned.plan.consumed || planned.plan.failure != nil || !planned.plan.commands.isEmpty {
            let delivered = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            if !delivered, relativeCaptureActive {
                mouseCaptureCoordinator?.releaseCapture(reason: .stopped)
            }
            recordMouseDownDiagnostic(
                pointAvailable: absolutePoint != nil,
                deliveryResult: delivered,
                reason: relativeCaptureActive ? "relative-planner" : "planner"
            )
            return
        }
        guard AndroidPointerDownPolicy.allowsAbsoluteFallback(
            relativeCaptureActive: relativeCaptureActive
        ) else {
            return
        }
        guard let point = guestPoint(for: event.locationInWindow) else {
            recordMouseDownDiagnostic(
                pointAvailable: false,
                deliveryResult: false,
                reason: "guest-point-unavailable"
            )
            return
        }
        if let point = absolutePoint {
            lastGuestPoints[.left] = point
        }
        let delivered = sendTouch(
            id: 0,
            x: point.x,
            y: point.y,
            pressure: TouchPoint.digitalActivePressure
        )
        recordMouseDownDiagnostic(
            pointAvailable: true,
            deliveryResult: delivered,
            reason: "direct"
        )
    }

    override func mouseDragged(with event: NSEvent) {
        guard !consumePendingKeyRecovery() else { return }
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        if let previous = lastGuestPoints[.left],
           let current = normalizedGuestPoint(for: event.locationInWindow) {
            if let planned = stepPlanner(.pointerMove(delta: vector(from: previous, to: current))),
               planned.plan.consumed || planned.plan.failure != nil || !planned.plan.commands.isEmpty {
                execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
            } else {
                sendTouch(id: 0, x: point.x, y: point.y, pressure: TouchPoint.digitalActivePressure)
            }
            lastGuestPoints[.left] = current
            return
        }
        sendTouch(id: 0, x: point.x, y: point.y, pressure: TouchPoint.digitalActivePressure)
    }

    override func mouseUp(with event: NSEvent) {
        let recoveryConsumed = consumePendingKeyRecovery()
        let relativeCaptureActive = mouseCaptureCoordinator?.isCaptured == true
        let suppressLateCaptureRelease = relativeCaptureButtonLedger.consumeRelease(
            button: .left,
            captureActive: relativeCaptureActive,
            currentCaptureEpoch: mouseCaptureCoordinator?.captureEpoch
        )
        let normalized = relativeCaptureActive
            ? nil
            : normalizedGuestPoint(for: event.locationInWindow)
        if !recoveryConsumed, !suppressLateCaptureRelease,
           let planned = stepPlanner(.pointerUp(button: .left, at: normalized)) {
            let delivered = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            if !delivered { cancelAllInput(afterGamepadFailure: true) }
        }
        if suppressLateCaptureRelease {
            lastGuestPoints[.left] = nil
            return
        }
        guard AndroidPointerDownPolicy.allowsAbsoluteFallback(
            relativeCaptureActive: relativeCaptureActive
        ) else {
            lastGuestPoints[.left] = nil
            return
        }
        _ = releaseManualTouch(id: 0)
        _ = finishTouchDelivery()
        lastGuestPoints[.left] = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        acquireDisplayFocusIfNeeded()
        let relativeCaptureActive = mouseCaptureCoordinator?.isCaptured == true
        relativeCaptureButtonLedger.recordDown(
            button: .right,
            captureEpoch: relativeCaptureActive ? mouseCaptureCoordinator?.captureEpoch : nil
        )
        guard !consumePendingKeyRecovery() else {
            return
        }
        let absolutePoint = relativeCaptureActive
            ? nil
            : normalizedGuestPoint(for: event.locationInWindow)
        if let plannerEvent = AndroidPointerDownPolicy.event(
            button: .right,
            relativeCaptureActive: relativeCaptureActive,
            absolutePoint: absolutePoint
        ),
           let planned = stepPlanner(plannerEvent),
           planned.plan.consumed || planned.plan.failure != nil || !planned.plan.commands.isEmpty {
            let delivered = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            if !delivered, relativeCaptureActive {
                mouseCaptureCoordinator?.releaseCapture(reason: .stopped)
            }
            return
        }
        guard AndroidPointerDownPolicy.allowsAbsoluteFallback(
            relativeCaptureActive: relativeCaptureActive
        ) else {
            return
        }
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        if let point = absolutePoint {
            lastGuestPoints[.right] = point
        }
        sendTouch(id: 1, x: point.x, y: point.y, pressure: TouchPoint.digitalActivePressure)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard !consumePendingKeyRecovery() else { return }
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        if let previous = lastGuestPoints[.right],
           let current = normalizedGuestPoint(for: event.locationInWindow) {
            if let planned = stepPlanner(.pointerMove(delta: vector(from: previous, to: current))),
               planned.plan.consumed || planned.plan.failure != nil || !planned.plan.commands.isEmpty {
                execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
            } else {
                sendTouch(id: 1, x: point.x, y: point.y, pressure: TouchPoint.digitalActivePressure)
            }
            lastGuestPoints[.right] = current
            return
        }
        sendTouch(id: 1, x: point.x, y: point.y, pressure: TouchPoint.digitalActivePressure)
    }

    override func rightMouseUp(with event: NSEvent) {
        let recoveryConsumed = consumePendingKeyRecovery()
        let relativeCaptureActive = mouseCaptureCoordinator?.isCaptured == true
        let suppressLateCaptureRelease = relativeCaptureButtonLedger.consumeRelease(
            button: .right,
            captureActive: relativeCaptureActive,
            currentCaptureEpoch: mouseCaptureCoordinator?.captureEpoch
        )
        let normalized = relativeCaptureActive
            ? nil
            : normalizedGuestPoint(for: event.locationInWindow)
        if !recoveryConsumed, !suppressLateCaptureRelease,
           let planned = stepPlanner(.pointerUp(button: .right, at: normalized)) {
            let delivered = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            if !delivered { cancelAllInput(afterGamepadFailure: true) }
        }
        if suppressLateCaptureRelease {
            lastGuestPoints[.right] = nil
            return
        }
        guard AndroidPointerDownPolicy.allowsAbsoluteFallback(
            relativeCaptureActive: relativeCaptureActive
        ) else {
            lastGuestPoints[.right] = nil
            return
        }
        _ = releaseManualTouch(id: 1)
        _ = finishTouchDelivery()
        lastGuestPoints[.right] = nil
    }

    override func scrollWheel(with event: NSEvent) {
        let phase = Self.nativeScrollPhase(event.phase)
        let momentumPhase = Self.nativeScrollPhase(event.momentumPhase)
        scrollDeltaAccumulator.beginIfNeeded(phase: phase, momentumPhase: momentumPhase)
        defer {
            scrollDeltaAccumulator.finishIfNeeded(phase: phase, momentumPhase: momentumPhase)
        }
        guard !consumePendingKeyRecovery() else { return }
        // Wheel events can be delivered while the pointer is just outside an
        // aspect-fitted guest surface. Use the same transform as touch input,
        // but clamp the wheel anchor to the nearest guest edge instead of
        // dropping a valid scroll sample in the letterbox.
        guard activeTouches.isEmpty,
              let point = guestPoint(for: event.locationInWindow, allowingOutsideContent: true)
        else { return }
        let delta = scrollDeltaAccumulator.consume(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            sensitivity: Double(scrollSensitivity),
            inverted: invertScroll,
            precise: event.hasPreciseScrollingDeltas
        )
        let dx = delta.x
        let dy = delta.y
        guard dx != 0 || dy != 0 else { return }
        if let normalized = normalizedGuestPoint(
            for: event.locationInWindow,
            allowingOutsideContent: true
        ),
           let planned = stepPlanner(.scroll(at: normalized, deltaX: Double(dx), deltaY: Double(dy))),
           planned.plan.consumed {
            _ = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            return
        }
        guard bridge.sendLogicalScroll(x: point.x, y: point.y, dx: dx, dy: dy) else {
            reportTouchDeliveryFailure()
            return
        }
    }

    override func magnify(with event: NSEvent) {
        guard !consumePendingKeyRecovery() else { return }
        let guestCenter = guestPoint(for: event.locationInWindow)
        let center = guestCenter ?? (
            x: max(0, Int(bridge.frameSize.width.rounded(.down)) / 2),
            y: max(0, Int(bridge.frameSize.height.rounded(.down)) / 2)
        )
        acquireDisplayFocusIfNeeded()
        let phase: ControlGesturePhase = event.phase == .began
            ? .began
            : (event.phase == .cancelled ? .cancelled : (event.phase == .ended ? .ended : .changed))
        let normalized = normalizedGuestPoint(for: event.locationInWindow)
        let nativeEvent = normalized.map {
            ControlInputEvent.nativePinch(
                center: $0,
                magnification: Double(event.magnification),
                phase: phase
            )
        }

        // A failed terminal enqueue owns the stream until its bounded
        // release ledger is drained. A fresh began may retry only after that
        // synchronous cleanup succeeds.
        if phase == .began, pinchOwner == .recovery {
            guard finishTouchDelivery() else { return }
            pinchOwner = nil
        }

        if phase == .began, pinchOwner == nil,
           let nativeEvent,
           let planned = stepPlanner(nativeEvent), planned.plan.consumed {
            let delivered = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            if delivered {
                pinchOwner = .planner
            } else {
                pinchOwner = .recovery
                cancelAllInput(afterGamepadFailure: true)
                if !touchDelivery.hasPendingRecovery { pinchOwner = nil }
            }
            return
        }

        if pinchOwner == .planner {
            let plannerEvent = nativeEvent ?? .nativePinch(
                center: .center,
                magnification: 0,
                phase: phase
            )
            if let planned = stepPlanner(plannerEvent) {
                let delivered = execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
                if !delivered {
                    pinchOwner = .recovery
                    cancelAllInput(afterGamepadFailure: true)
                    if touchDelivery.hasPendingRecovery { pinchOwner = .recovery }
                }
            }
            if phase == .ended || phase == .cancelled {
                if finishTouchDelivery() {
                    pinchOwner = nil
                } else {
                    pinchOwner = .recovery
                }
            }
            return
        }

        if pinchOwner == .recovery {
            if phase == .ended || phase == .cancelled,
               finishTouchDelivery() {
                pinchOwner = nil
            }
            return
        }

        if pinchOwner == .manual {
            var candidateAccumulator = pinchRadiusAccumulator
            let candidateRadius = candidateAccumulator.update(
                signedMagnification: Double(event.magnification)
            ).map { max(32, min(320, CGFloat($0) * max(bounds.width, 1))) } ?? pinchRadius
            let contacts = manualPinchContacts(center: center, radius: candidateRadius)
            let ending = phase == .ended || phase == .cancelled
            if ending {
                let releasedFromCoordinator = contactCoordinator?.setManualContacts(
                    [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
                    active: false
                ) ?? true
                guard releasedFromCoordinator else {
                    reportManualContactAdmissionFailure(requestedAdditional: 1)
                    pinchOwner = .recovery
                    _ = finishTouchDelivery()
                    _ = pinchRadiusAccumulator.finish()
                    return
                }
                let delivered = sendManualPinch(
                    first: contacts.first,
                    second: contacts.second,
                    ending: true
                )
                if !delivered {
                    _ = contactCoordinator?.setManualContacts(
                        [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
                        active: true
                    )
                }
                if finishTouchDelivery() {
                    _ = contactCoordinator?.setManualContacts(
                        [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
                        active: false
                    )
                    pinchOwner = nil
                } else {
                    // Keep the recovery owner while the release ledger is
                    // outstanding; later native samples cannot start another
                    // pair on top of contacts Android may still own.
                    pinchOwner = .recovery
                }
                _ = pinchRadiusAccumulator.finish()
                return
            }
            guard sendManualPinch(
                first: contacts.first,
                second: contacts.second,
                ending: false
            ) else {
                pinchOwner = .recovery
                let recovered = finishTouchDelivery()
                if recovered {
                    _ = contactCoordinator?.setManualContacts(
                        [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
                        active: false
                    )
                    pinchOwner = nil
                }
                return
            }
            pinchRadiusAccumulator = candidateAccumulator
            pinchRadius = candidateRadius
            return
        }

        // A gesture owner is selected only by its began event. If AppKit
        // delivers a late changed/ended sample without that began, do not
        // invent a manual stream that could overlap a planner-owned stream.
        if phase != .began {
            if let nativeEvent,
               let planned = stepPlanner(nativeEvent), planned.plan.consumed {
                let delivered = execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
                if !delivered {
                    pinchOwner = .recovery
                    cancelAllInput(afterGamepadFailure: true)
                    if touchDelivery.hasPendingRecovery { pinchOwner = .recovery }
                }
            }
            if phase == .ended || phase == .cancelled {
                if finishTouchDelivery() {
                    pinchOwner = nil
                } else {
                    pinchOwner = .recovery
                }
            }
            return
        }

        if pinchOwner == nil {
            guard guestCenter != nil else { return }
            guard contactCoordinator?.setManualContacts(
                [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
                active: true
            ) ?? true else {
                reportManualContactAdmissionFailure(requestedAdditional: 2)
                return
            }
            var candidateAccumulator = NativePinchRadiusAccumulator(radius: nil)
            let initialRadius = max(48, min(240, min(bounds.width, bounds.height) * 0.08))
            _ = candidateAccumulator.begin(
                configuredRadius: Double(initialRadius / max(bounds.width, 1))
            )
            let candidateRadius = candidateAccumulator.update(
                signedMagnification: Double(event.magnification)
            ).map { max(32, min(320, CGFloat($0) * max(bounds.width, 1))) } ?? initialRadius
            let contacts = manualPinchContacts(center: center, radius: candidateRadius)
            guard sendManualPinch(
                first: contacts.first,
                second: contacts.second,
                ending: false
            ) else {
                _ = contactCoordinator?.setManualContacts(
                    [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
                    active: false
                )
                pinchOwner = .recovery
                if finishTouchDelivery() { pinchOwner = nil }
                _ = candidateAccumulator.finish()
                return
            }
            // Two contacts keep Android's native gesture recognizers in the
            // loop; commit the owner and accumulator only after the complete
            // pair was accepted by the bridge.
            pinchOwner = .manual
            pinchRadiusAccumulator = candidateAccumulator
            pinchRadius = candidateRadius
        }
    }

    override func keyDown(with event: NSEvent) {
        guard keyboardCapture else {
            super.keyDown(with: event)
            return
        }
        if event.modifierFlags.contains(.command) { super.keyDown(with: event); return }
        guard !consumePendingKeyRecovery() else { return }
        let eventKey = profileKey(for: event)
        if let profile = controlProfile,
           profileAcceptsKey(profile, key: eventKey),
           let planned = stepPlanner(.keyDown(eventKey)) {
            let accepted = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            if accepted {
                if !event.isARepeat {
                    profileKeyDowns[event.keyCode] = eventKey
                }
            } else {
                reportKeyDeliveryFailureIfNeeded()
                if !event.isARepeat {
                    // A failed guest-key enqueue must not leave the planner
                    // claiming an active binding. The physical command
                    // remains in keyDeliveryLedger for bounded terminal
                    // recovery.
                    planner = planned.previousPlanner
                    schedulePlannerDeadline(planned.previousDeadline)
                }
            }
            return
        }
        if mappingEnabled, let mapping = mapping(for: event) {
            guard !event.isARepeat, let point = mappingPoint(mapping.mapping) else { return }
            guard activeTouches.count + mappedKeys.count + plannerContacts.count
                < ControlContactAllocator.defaultMaximumActiveContacts else {
                NSSound.beep()
                return
            }
            let owner = ControlContactOwner.mapping(mapping.mapping.id)
            guard let slot = acquireMappingContact(owner: owner) else {
                NSSound.beep()
                return
            }
            let touch = TouchPoint.digital(identifier: slot, x: point.x, y: point.y)
            guard sendTouch(touch) else {
                releaseMappingContact(owner: owner)
                return
            }
            mappedKeys[event.keyCode] = (slot: slot, point: touch, owner: owner)
            return
        }
        if event.keyCode == 53 {
            if hasMarkedText() { imeComposition.cancel(); textKeys.insert(event.keyCode); return }
            let command = AndroidKeyDeliveryLedger.Command.system(name: "GoBack")
            if keyDeliveryLedger.systemKey(command, send: deliverKey) {
                textKeys.insert(event.keyCode)
            } else {
                reportKeyDeliveryFailureIfNeeded()
            }
            return
        }
        let printable = AndroidInputKeyPolicy.acceptsText(event.characters ?? "")
        if !event.modifierFlags.contains(.control) && (printable || hasMarkedText()) {
            textKeys.insert(event.keyCode)
            interpretKeyEvents([event])
            return
        }
        let command = AndroidKeyDeliveryLedger.Command.physical(
            code: Int(event.keyCode),
            codeType: KeyCodeType.mac.rawValue
        )
        if keyDeliveryLedger.keyDown(command, send: deliverKey) {
            rawKeys.insert(event.keyCode)
        } else {
            reportKeyDeliveryFailureIfNeeded()
        }
    }

    override func keyUp(with event: NSEvent) {
        if captureEscapeKeyUpLedger.consumeIfPending(keyCode: event.keyCode) {
            // When keyboard capture is off the paired key-up remains a native
            // AppKit event; when it is on, suppress it because the local
            // relative-capture monitor already consumed its key-down.
            if !keyboardCapture { super.keyUp(with: event) }
            return
        }
        guard keyboardCapture else {
            super.keyUp(with: event)
            return
        }
        guard !consumePendingKeyRecovery() else { return }
        let heldProfileKey = profileKeyDowns[event.keyCode]
        let hadTextOwnership = textKeys.remove(event.keyCode) != nil
        let hasMappedOwnership = mappedKeys[event.keyCode] != nil
        let hasRawOwnership = rawKeys.contains(event.keyCode)
        if AndroidCommandKeyUpPolicy.shouldDeferToNativeHost(
            hasCommandModifier: event.modifierFlags.contains(.command),
            hasProfileOwnership: heldProfileKey != nil,
            hasMappedOwnership: hasMappedOwnership,
            hasRawOwnership: hasRawOwnership,
            hasTextOwnership: hadTextOwnership
        ) { return }
        if heldProfileKey == nil, hadTextOwnership, !hasMappedOwnership, !hasRawOwnership { return }
        let eventKey = heldProfileKey ?? profileKey(for: event)
        if let profile = controlProfile,
           profileAcceptsKey(profile, key: eventKey),
           let planned = stepPlanner(.keyUp(eventKey)) {
            let accepted = execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            if accepted {
                profileKeyDowns.removeValue(forKey: event.keyCode)
            } else {
                reportKeyDeliveryFailureIfNeeded()
            }
            return
        }
        profileKeyDowns.removeValue(forKey: event.keyCode)
        if let mapped = mappedKeys.removeValue(forKey: event.keyCode) {
            let delivered = sendTouch(
                TouchPoint(
                    identifier: mapped.slot,
                    x: mapped.point.x,
                    y: mapped.point.y,
                    pressure: 0
                )
            )
            if delivered {
                releaseMappingContact(owner: mapped.owner)
            } else {
                mappedKeys[event.keyCode] = mapped
            }
            return
        }
        let command = AndroidKeyDeliveryLedger.Command.physical(
            code: Int(event.keyCode),
            codeType: KeyCodeType.mac.rawValue
        )
        if rawKeys.contains(event.keyCode) {
            if keyDeliveryLedger.keyUp(command, send: deliverKey) {
                rawKeys.remove(event.keyCode)
            } else {
                reportKeyDeliveryFailureIfNeeded()
            }
            return
        }
        // Preserve the compatibility release for a key-down that happened
        // before this view began tracking it, without manufacturing ledger
        // ownership for an unknown key-up.
        _ = bridge.key(code: Int(event.keyCode), type: .keyup, codeType: .mac)
    }

    override func flagsChanged(with event: NSEvent) {
        guard keyboardCapture else {
            super.flagsChanged(with: event)
            return
        }
        guard [56, 60, 59, 62, 58, 61].contains(event.keyCode) else { return }
        let down = !modifierKeys.contains(event.keyCode)
        guard !consumePendingKeyRecovery() else { return }
        let command = AndroidKeyDeliveryLedger.Command.physical(
            code: Int(event.keyCode),
            codeType: KeyCodeType.mac.rawValue
        )
        if down {
            if keyDeliveryLedger.keyDown(command, send: deliverKey) {
                modifierKeys.insert(event.keyCode)
            } else {
                reportKeyDeliveryFailureIfNeeded()
            }
        } else if keyDeliveryLedger.keyUp(command, send: deliverKey) {
            modifierKeys.remove(event.keyCode)
        } else {
            reportKeyDeliveryFailureIfNeeded()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard keyboardCapture else { return super.performKeyEquivalent(with: event) }
        guard AndroidCommandShortcutPolicy.shouldInterceptEditingShortcut(event.modifierFlags) else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "v": paste(nil); return true
        case "c": copy(nil); return true
        case "x": cut(nil); return true
        case "a": selectAll(nil); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(paste(_:)), with: sender); return }
        guard admitCapturedTextInput() else { return }
        guard clipboardEnabled, let value = NSPasteboard.general.string(forType: .string) else { NSSound.beep(); return }
        bridge.setClipboard(value); bridge.text(value)
    }

    @objc func copy(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(copy(_:)), with: sender); return }
        guard clipboardEnabled else { NSSound.beep(); return }
        guard !consumePendingKeyRecovery(), sendGuestChord(modifier: 59, key: 8) else { return }
        bridge.requestClipboard()
    }

    @objc func cut(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(cut(_:)), with: sender); return }
        guard clipboardEnabled else { NSSound.beep(); return }
        guard !consumePendingKeyRecovery(), sendGuestChord(modifier: 59, key: 7) else { return }
        bridge.requestClipboard()
    }
    @objc override func selectAll(_ sender: Any?) {
        guard keyboardCapture else { super.selectAll(sender); return }
        guard !consumePendingKeyRecovery(), sendGuestChord(modifier: 59, key: 0) else { return }
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let commit = imeComposition.insertText(string, replacementRange: replacementRange)
        guard keyboardCapture else { return }
        guard admitCapturedTextInput() else { return }
        guard let commit else { return }
        // RuntimeBridge currently accepts committed text only. The model keeps
        // AppKit's replacement range for local correctness and future protocol
        // work, but the existing bridge receives the committed string alone.
        bridge.text(commit.text)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard keyboardCapture else {
            imeComposition.cancel()
            return
        }
        imeComposition.setMarkedText(
            string,
            selectedRange: selectedRange,
            replacementRange: replacementRange
        )
    }

    func unmarkText() {
        // AppKit permits the client to accept still-marked text as a normal
        // insertion when unmarking. The model returns nil after insertText has
        // already completed the composition, so this cannot commit twice.
        let commit = imeComposition.unmarkText()
        guard keyboardCapture else { return }
        guard admitCapturedTextInput() else { return }
        guard let commit else { return }
        bridge.text(commit.text)
    }

    func selectedRange() -> NSRange { imeComposition.selectedRange }
    func markedRange() -> NSRange { imeComposition.markedRange }
    func hasMarkedText() -> Bool { imeComposition.hasMarkedText }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        imeComposition.attributedSubstring(forProposedRange: range, actualRange: actualRange)
    }

    func characterIndex(for point: NSPoint) -> Int {
        let location = imeComposition.selectedRange.location
        return location == NSNotFound ? 0 : location
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        // The guest does not expose caret geometry through the current text
        // bridge. Keep candidate placement in the display view's coordinate
        // system and use a stable in-surface anchor until that protocol exists.
        let edge = min(16, max(8, min(bounds.width, bounds.height) * 0.03))
        let height = min(20, max(1, bounds.height - (edge * 2)))
        let anchor = NSRect(
            x: min(max(bounds.minX, bounds.maxX - 1), bounds.minX + edge),
            y: max(bounds.minY, bounds.maxY - edge - height),
            width: 1,
            height: height
        )
        actualRange?.pointee = range
        let rect = convert(anchor, to: nil)
        return window?.convertToScreen(rect) ?? .zero
    }

    override func doCommand(by selector: Selector) {
        guard keyboardCapture else {
            super.doCommand(by: selector)
            return
        }
        if NSStringFromSelector(selector) == "cancelOperation:" {
            imeComposition.cancel()
            return
        }
        let code: Int?
        switch NSStringFromSelector(selector) {
        case "deleteBackward:": code = 51
        case "insertNewline:": code = 36
        case "insertTab:": code = 48
        case "moveLeft:": code = 123
        case "moveRight:": code = 124
        case "moveUp:": code = 126
        case "moveDown:": code = 125
        default: code = nil
        }
        if let code {
            guard !consumePendingKeyRecovery() else { return }
            if !sendGuestKey(String(code), type: .keypress, codeType: .mac) {
                reportKeyDeliveryFailureIfNeeded()
            }
        }
    }

    private enum InputNotificationAction: Sendable {
        case windowDidResignKey
        case windowDidBecomeKey
        case applicationDidResignActive
        case applicationDidBecomeActive
        case windowDidResize
    }

    private static func windowIdentifier(_ window: NSWindow?) -> UInt? {
        window.map { UInt(bitPattern: ObjectIdentifier($0)) }
    }

    private func removeWindowNotificationObservers() {
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
            self.windowObserver = nil
        }
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        if let applicationObserver {
            NotificationCenter.default.removeObserver(applicationObserver)
            self.applicationObserver = nil
        }
        if let applicationActiveObserver {
            NotificationCenter.default.removeObserver(applicationActiveObserver)
            self.applicationActiveObserver = nil
        }
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
            self.resizeObserver = nil
        }
    }

    /// AppKit notification closures can run on the main dispatch queue without
    /// running on the MainActor executor. Always hop through the documented
    /// actor boundary instead of asserting executor identity. The fence makes
    /// the hop fail closed when view removal, window replacement, or a guest
    /// session restart happened before the task was scheduled.
    private func makeInputNotificationHandler(
        fence: AndroidInputNotificationFence,
        action: InputNotificationAction
    ) -> (Notification) -> Void {
        { [weak self] _ in
            Task { @MainActor [weak self, fence, action] in
                guard let self,
                      self.notificationLifetime.accepts(
                          fence,
                          windowIdentifier: Self.windowIdentifier(self.window),
                          sessionGeneration: self.boundSessionGeneration
                      ) else { return }
                self.handleInputNotification(action)
            }
        }
    }

    private func handleInputNotification(_ action: InputNotificationAction) {
        switch action {
        case .windowDidResignKey:
            guard AndroidInputNotificationFocusPolicy.shouldReleaseWindowResign(
                currentWindowIsKey: window?.isKeyWindow == true,
                applicationIsActive: NSApp?.isActive == true
            ) else { return }
            loseGamepadFocusForBoundary()
            mouseCaptureCoordinator?.releaseCapture(reason: .focusLost)
            cancelAllInput()
        case .applicationDidResignActive:
            guard AndroidInputNotificationFocusPolicy.shouldReleaseApplicationResign(
                applicationIsActive: NSApp?.isActive == true
            ) else { return }
            loseGamepadFocusForBoundary()
            mouseCaptureCoordinator?.releaseCapture(reason: .focusLost)
            cancelAllInput()
        case .windowDidBecomeKey, .applicationDidBecomeActive:
            guard window?.isKeyWindow == true, NSApp?.isActive == true else { return }
            rearmGamepadIfReady(explicitFocus: true)
            beginRelativeMouseCaptureIfPossible()
        case .windowDidResize:
            suspendGamepadForGeometry()
            cancelAllInput()
            scheduleGamepadRearmAfterGeometry()
        }
    }

    private func rebindWindowNotificationObservers() {
        let fence = notificationLifetime.begin(
            windowIdentifier: Self.windowIdentifier(window),
            sessionGeneration: boundSessionGeneration
        )
        // Advance the fence before removing the old tokens so a callback that
        // is already queued cannot enter the replacement lifetime.
        removeWindowNotificationObservers()
        guard let window else { return }

        let center = NotificationCenter.default
        windowObserver = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main,
            using: makeInputNotificationHandler(
                fence: fence,
                action: .windowDidResignKey
            )
        )
        keyObserver = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main,
            using: makeInputNotificationHandler(
                fence: fence,
                action: .windowDidBecomeKey
            )
        )
        applicationObserver = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main,
            using: makeInputNotificationHandler(
                fence: fence,
                action: .applicationDidResignActive
            )
        )
        applicationActiveObserver = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: NSApp,
            queue: .main,
            using: makeInputNotificationHandler(
                fence: fence,
                action: .applicationDidBecomeActive
            )
        )
        resizeObserver = center.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main,
            using: makeInputNotificationHandler(
                fence: fence,
                action: .windowDidResize
            )
        )
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebindWindowNotificationObservers()
        if let window {
            acquireDisplayFocusIfNeeded()
            if window.isKeyWindow, NSApp?.isActive == true {
                rearmGamepadIfReady(explicitFocus: true)
            }
            beginRelativeMouseCaptureIfPossible()
        } else {
            // Keep this direct lifecycle cleanup synchronous. Notification
            // callbacks use an actor hop, but AppKit removal itself must still
            // release held guest contacts before a replacement view appears.
            loseGamepadFocusForBoundary()
            mouseCaptureCoordinator?.releaseCapture(reason: .windowClosed)
            cancelAllInput()
        }
    }

    isolated deinit {
        plannerDeadlineTask?.cancel()
        mouseCaptureCoordinator?.stop()
        gamepadDispatcher?.stop()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        if let applicationObserver { NotificationCenter.default.removeObserver(applicationObserver) }
        if let applicationActiveObserver { NotificationCenter.default.removeObserver(applicationActiveObserver) }
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        if let presentationChangeObserverToken {
            bridge.removeGuestDisplayPresentationChangeObserver(presentationChangeObserverToken)
        }
    }

    override func resignFirstResponder() -> Bool {
        loseGamepadFocusForBoundary()
        mouseCaptureCoordinator?.releaseCapture(reason: .focusLost)
        cancelAllInput()
        return super.resignFirstResponder()
    }

    override func becomeFirstResponder() -> Bool {
        let becameFirstResponder = super.becomeFirstResponder()
        if becameFirstResponder, window?.isKeyWindow == true, NSApp?.isActive == true {
            rearmGamepadIfReady(explicitFocus: true)
            beginRelativeMouseCaptureIfPossible()
        }
        return becameFirstResponder
    }

    override func viewWillStartLiveResize() {
        isLiveResizing = true
        mouseCaptureCoordinator?.releaseCapture(reason: .disabled)
        suspendGamepadForGeometry()
        cancelAllInput()
        super.viewWillStartLiveResize()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        isLiveResizing = false
        scheduleGamepadRearmAfterGeometry()
    }

    /// Called when the live controls editor takes ownership of the display.
    /// This is intentionally separate from `deinit`: the view can be removed
    /// from SwiftUI and later recreated during the same player session.
    func prepareForRemoval() {
        notificationLifetime.invalidate()
        removeWindowNotificationObservers()
        mouseCaptureCoordinator?.releaseForEditor()
        mouseCaptureCoordinator?.stop()
        relativeCaptureButtonLedger.reset()
        mouseCaptureCoordinator = nil
        gamepadDispatcher?.stop()
        gamepadDispatcher = nil
        cancelAllInput()
        if window?.firstResponder === self {
            _ = resignFirstResponder()
        }
        if let presentationChangeObserverToken {
            bridge.removeGuestDisplayPresentationChangeObserver(presentationChangeObserverToken)
            self.presentationChangeObserverToken = nil
        }
    }

    /// Bridge invokes this synchronously before publishing a new transform.
    /// Keep the local transform unavailable until SwiftUI binds the new
    /// state, so an AppKit event cannot be paired with the wrong geometry.
    private func presentationWillChange(from oldTransform: GuestDisplayPresentationTransform?) {
        suspendGamepadForGeometry()
        mouseCaptureCoordinator?.releaseForOrientationChange()
        cancelAllInput(using: oldTransform)
        presentationTransform = nil
    }

    @discardableResult
    private func sendTouch(_ point: TouchPoint) -> Bool {
        sendTouch(id: point.identifier, x: point.x, y: point.y, pressure: point.pressure)
    }

    /// Releases a manual mouse contact even when AppKit reports mouse-up
    /// outside the display. A planner can coexist with this fallback contact
    /// for a held skill/aim mapping, so returning early from the planner must
    /// never strand the manual Android pointer.
    @discardableResult
    private func releaseManualTouch(id: Int) -> Bool {
        guard let point = activeTouches[id] else { return false }
        return sendTouch(TouchPoint(identifier: id, x: point.x, y: point.y, pressure: 0))
    }

    private func stepPlanner(_ event: ControlInputEvent) -> PlannedExecution? {
        guard mappingEnabled else { return nil }
        guard var planner else { return nil }
        let previousPlanner = planner
        let previousDeadline = plannerDeadline
        let plan = planner.step(event, at: ProcessInfo.processInfo.systemUptime)
        self.planner = planner
        return PlannedExecution(
            plan: plan,
            previousPlanner: previousPlanner,
            previousDeadline: previousDeadline
        )
    }

    private func advancePlanner() {
        guard !keyDeliveryLedger.blocked else { return }
        guard var planner else { return }
        let previousPlanner = planner
        let previousDeadline = plannerDeadline
        let plan = planner.advance(to: ProcessInfo.processInfo.systemUptime)
        self.planner = planner
        execute(plan, restoringPlanner: previousPlanner, restoringDeadline: previousDeadline)
    }

    private func schedulePlannerDeadline(_ deadline: TimeInterval?) {
        plannerDeadline = deadline
        plannerDeadlineTask?.cancel()
        guard let deadline, deadline.isFinite else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        plannerDeadlineTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(min(delay, 3_600) * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.advancePlanner()
        }
    }

    private enum PreparedCommand {
        case touchFrames(frames: [[TouchPoint]], released: [TouchPoint])
        case direct(ControlCommand)
    }

    @discardableResult
    private func execute(
        _ plan: ControlPlan,
        restoringPlanner: ControlPlanner? = nil,
        restoringDeadline: TimeInterval? = nil,
        inputTransform: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        if let failure = plan.failure {
            onPlanFailure(failure)
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastPlanFailureAt > 0.25 {
                lastPlanFailureAt = now
                NSSound.beep()
            }
            NSLog("MeoMeoPlayer control plan rejected: %@", String(describing: failure))
            if let restoringPlanner {
                self.planner = restoringPlanner
                schedulePlannerDeadline(restoringDeadline)
            } else {
                schedulePlannerDeadline(nil)
            }
            return false
        }

        let needsCoordinateInput = plan.commands.contains { command in
            switch command {
            case .touchFrame, .scroll: return true
            case .keyDown, .keyUp, .systemKey: return false
            }
        }
        guard !needsCoordinateInput || AndroidCoordinateInputPolicy.allows(
            requiresGuestDisplayOrientation: bridge.requiresGuestDisplayOrientation,
            hasCurrentTransform: presentationTransform != nil,
            hasOverrideTransform: inputTransform != nil
        ) else {
            if let restoringPlanner {
                self.planner = restoringPlanner
                schedulePlannerDeadline(restoringDeadline)
            }
            return false
        }

        // Validate the entire plan before mutating the coordinator or writing
        // any touch frame. A single planner event may contain several
        // touchFrame commands (for example, multiple directional bindings),
        // so the candidate planner table is advanced locally while every
        // merged frame is checked against the ten-point wire limit.
        var candidatePlannerContacts = plannerContacts
        var prepared: [PreparedCommand] = []
        prepared.reserveCapacity(plan.commands.count)
        for command in plan.commands {
            switch command {
            case .touchFrame(let active, let released):
                candidatePlannerContacts = Dictionary(
                    uniqueKeysWithValues: active
                        .filter { $0.pressure > 0 }
                        .map { ($0.identifier, $0) }
                )
                let manual = Array(activeTouches.values)
                let plannerPoints = candidatePlannerContacts.values.map {
                    touchPoint(for: $0, using: inputTransform)
                }
                guard contactCoordinator?.canAdmitPlannerContacts(Set(candidatePlannerContacts.keys)) ?? true else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    } else {
                        schedulePlannerDeadline(nil)
                    }
                    reportManualContactAdmissionFailure(requestedAdditional: 1)
                    return false
                }
                let releasedPoints = released.map {
                    touchPoint(for: $0, using: inputTransform)
                }
                guard let frames = AndroidTouchFrameAdmission.batches(
                    manual: manual,
                    planner: plannerPoints,
                    released: releasedPoints
                ) else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    } else {
                        schedulePlannerDeadline(nil)
                    }
                    reportManualContactAdmissionFailure(requestedAdditional: 1)
                    return false
                }
                prepared.append(.touchFrames(frames: frames, released: releasedPoints))
            default:
                prepared.append(.direct(command))
            }
        }

        let committedActive = mergedTouchPoints(
            manual: activeTouches,
            planner: plannerContacts,
            using: inputTransform
        )
        let candidateActive = mergedTouchPoints(
            manual: activeTouches,
            planner: candidatePlannerContacts,
            using: inputTransform
        )

        for command in prepared {
            switch command {
            case .touchFrames(let frames, let released):
                let hadPendingRecovery = touchDelivery.hasPendingRecovery
                guard touchDelivery.sendAfterRecovery(
                    frames: frames,
                    committedActive: committedActive,
                    candidateActive: candidateActive,
                    released: released,
                    sendFrame: { [weak self] frame in
                        guard let self else { return false }
                        return self.bridge.sendLogicalTouch(frame, using: inputTransform)
                    }
                ) else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    } else {
                        schedulePlannerDeadline(nil)
                    }
                    if hadPendingRecovery, !touchDelivery.hasPendingRecovery {
                        clearRecoveredInputState()
                    }
                    reportTouchDeliveryFailure()
                    return false
                }
            case .direct(.keyDown(let key)):
                guard sendGuestKey(key, type: .keydown) else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    } else {
                        schedulePlannerDeadline(nil)
                    }
                    reportKeyDeliveryFailureIfNeeded()
                    return false
                }
            case .direct(.keyUp(let key)):
                guard sendGuestKey(key, type: .keyup) else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    } else {
                        schedulePlannerDeadline(nil)
                    }
                    reportKeyDeliveryFailureIfNeeded()
                    return false
                }
            case .direct(.systemKey(let key)):
                let command = AndroidKeyDeliveryLedger.Command.system(name: key.rawValue)
                guard keyDeliveryLedger.systemKey(command, send: deliverKey) else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    } else {
                        schedulePlannerDeadline(nil)
                    }
                    reportKeyDeliveryFailureIfNeeded()
                    return false
                }
            case .direct(.scroll(let point, let deltaX, let deltaY)):
                let pixel = guestPixel(for: point, using: inputTransform)
                guard bridge.sendLogicalScroll(
                    x: pixel.x,
                    y: pixel.y,
                    dx: Int(deltaX.rounded()),
                    dy: Int(deltaY.rounded()),
                    using: inputTransform
                ) else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    }
                    reportTouchDeliveryFailure()
                    return false
                }
            case .direct(.touchFrame):
                // Touch frames are converted to bounded batches above.
                assertionFailure("unprepared touch frame")
            }
        }

        if candidatePlannerContacts != plannerContacts {
            plannerContacts = candidatePlannerContacts
            contactCoordinator?.updatePlannerActiveContacts(Set(plannerContacts.keys))
        }
        schedulePlannerDeadline(plan.nextDeadline)
        return true
    }

    private func mergedTouchPoints(
        manual: [Int: TouchPoint],
        planner: [Int: ControlContact],
        using transformOverride: GuestDisplayPresentationTransform?
    ) -> [Int: TouchPoint] {
        var result = manual
        for (identifier, contact) in planner {
            result[identifier] = touchPoint(for: contact, using: transformOverride)
        }
        return result
    }

    private func touchPoint(
        for contact: ControlContact,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> TouchPoint {
        let size = transformOverride?.logicalSize
            ?? GuestDisplaySize(
                width: max(1, Int(bridge.frameSize.width.rounded(.down))),
                height: max(1, Int(bridge.frameSize.height.rounded(.down)))
            )
        let pixel = (
            x: max(0, min(size.width - 1, Int((contact.point.x * Double(max(0, size.width - 1))).rounded()))),
            y: max(0, min(size.height - 1, Int((contact.point.y * Double(max(0, size.height - 1))).rounded())))
        )
        if contact.pressure > 0 {
            return TouchPoint.digital(identifier: contact.identifier, x: pixel.x, y: pixel.y)
        }
        return TouchPoint(identifier: contact.identifier, x: pixel.x, y: pixel.y, pressure: 0)
    }

    private func guestPixel(
        for point: ControlPoint,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> (x: Int, y: Int) {
        let size = transformOverride?.logicalSize
            ?? GuestDisplaySize(
                width: max(1, Int(bridge.frameSize.width.rounded(.down))),
                height: max(1, Int(bridge.frameSize.height.rounded(.down)))
            )
        return (
            max(0, min(size.width - 1, Int((point.x * Double(size.width - 1)).rounded()))),
            max(0, min(size.height - 1, Int((point.y * Double(size.height - 1)).rounded())))
        )
    }

    @discardableResult
    private func sendGuestKey(
        _ key: String,
        type: KeyEventType,
        codeType: KeyCodeType = .evdev
    ) -> Bool {
        let normalized = MeoControlKeyCodec.normalized(key)
        if let routed = AndroidInputKeyPolicy.numericGuestKey(normalized, codeType: codeType) {
            let command = AndroidKeyDeliveryLedger.Command.physical(
                code: routed.code,
                codeType: routed.codeType.rawValue
            )
            switch type {
            case .keydown:
                return keyDeliveryLedger.keyDown(command, send: deliverKey)
            case .keyup:
                return keyDeliveryLedger.keyUp(command, send: deliverKey)
            case .keypress:
                return bridge.key(code: routed.code, type: type, codeType: routed.codeType)
            }
        }
        if let code = Self.guestKeyCodes[normalized] {
            let command = AndroidKeyDeliveryLedger.Command.physical(
                code: code,
                codeType: KeyCodeType.mac.rawValue
            )
            switch type {
            case .keydown:
                return keyDeliveryLedger.keyDown(command, send: deliverKey)
            case .keyup:
                return keyDeliveryLedger.keyUp(command, send: deliverKey)
            case .keypress:
                return bridge.key(code: code, type: type, codeType: .mac)
            }
        }
        if type == .keydown, normalized.count == 1 {
            // RuntimeBridge's text path predates the Bool-returning key API;
            // this is a local enqueue attempt with no guest acknowledgement.
            bridge.text(normalized)
            return true
        }
        // Printable key-up has no matching RuntimeBridge command because the
        // text path is stateless. Preserve that established no-op while
        // rejecting malformed/unsupported command values.
        return type == .keyup && normalized.count == 1
    }

    @discardableResult
    private func sendGuestChord(modifier: Int, key: Int) -> Bool {
        let accepted = AndroidKeyChordDispatch.send(
            modifier: modifier,
            key: key,
            codeType: .mac,
            ledger: &keyDeliveryLedger,
            sendPhysical: { [weak self] command, phase in
                self?.deliverKey(command, phase) ?? false
            },
            sendPress: { [weak self] code, codeType in
                self?.bridge.key(code: code, type: .keypress, codeType: codeType) ?? false
            }
        )
        guard accepted else {
            reportKeyDeliveryFailureIfNeeded()
            return false
        }
        return true
    }

    private func deliverKey(
        _ command: AndroidKeyDeliveryLedger.Command,
        _ phase: AndroidKeyDeliveryLedger.Phase
    ) -> Bool {
        switch command {
        case .physical(let code, let codeType):
            guard let codeType = KeyCodeType(rawValue: codeType) else { return false }
            let eventType: KeyEventType = phase == .up ? .keyup : .keydown
            return bridge.key(code: code, type: eventType, codeType: codeType)
        case .system(let name):
            return bridge.systemKey(name)
        }
    }

    /// Text and paste callbacks are admitted only after the same bounded key
    /// recovery gate used by the other captured input paths. A blocked event
    /// cancels any marked composition before returning so a later AppKit
    /// `unmarkText` cannot commit text from the rejected event.
    private func admitCapturedTextInput() -> Bool {
        let recoveryConsumed = consumePendingKeyRecovery()
        return AndroidTextInputAdmissionPolicy.admit(
            keyboardCapture: keyboardCapture,
            recoveryConsumed: recoveryConsumed,
            composition: &imeComposition
        )
    }

    /// A recovery attempt is itself a terminal event. Returning true tells
    /// every AppKit input path to consume that event; if recovery succeeds,
    /// the following key-down is the first fresh admission after the pipe
    /// uncertainty. An exhausted ledger remains blocked until session reset.
    private func consumePendingKeyRecovery() -> Bool {
        guard let result = keyDeliveryLedger.consumeRecovery(send: deliverKey) else { return false }
        switch result {
        case .idle:
            return false
        case .recovered:
            clearRecoveredKeyState()
        case .pending, .exhausted:
            reportKeyDeliveryFailureIfNeeded()
        }
        return true
    }

    private func clearRecoveredKeyState() {
        AndroidKeyDeliveryState.clearAfterSuccessfulRecovery(
            modifierKeys: &modifierKeys,
            rawKeys: &rawKeys,
            profileKeyDowns: &profileKeyDowns,
            didReportKeyDeliveryFailure: &didReportKeyDeliveryFailure
        )
    }

    private func reportKeyDeliveryFailureIfNeeded() {
        guard !didReportKeyDeliveryFailure else { return }
        didReportKeyDeliveryFailure = true
        NSLog("MeoMeoPlayer input is fail-closed after an uncertain key enqueue; bounded key recovery is still pending or exhausted")
        NSSound.beep()
    }

    private static let guestKeyCodes: [String: Int] = [
        "space": 49, "return": 36, "enter": 36, "tab": 48, "escape": 53, "backspace": 51,
        "deleteforward": 117, "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "pageup": 116, "end": 119, "pagedown": 121, "clear": 71, "help": 114,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79,
        "f19": 80, "f20": 90
    ]

    private func profileKey(for event: NSEvent) -> String {
        let eventKey = MeoControlKeyCodec.eventKey(for: event)
        guard let profile = controlProfile else { return eventKey }
        let normalized = MeoControlKeyCodec.normalized(eventKey)
        return profile.bindings.compactMap { binding -> String? in
            guard binding.isEnabled, binding.inputSource == nil,
                  case .key(let trigger) = binding.trigger else { return nil }
            return MeoControlKeyCodec.normalized(trigger) == normalized ? MeoControlKeyCodec.normalized(trigger) : nil
        }.first ?? normalized
    }

    private func profileAcceptsKey(_ profile: ControlProfile, key: String) -> Bool {
        let normalized = MeoControlKeyCodec.normalized(key)
        guard !normalized.isEmpty else { return false }
        return profile.bindings.contains(where: { binding in
            guard binding.isEnabled, binding.inputSource == nil else { return false }
            switch binding.trigger {
            case .key(let trigger):
                return MeoControlKeyCodec.normalized(trigger) == normalized
            case .directionalKeys(let group):
                return group.keys.contains(normalized)
            case .mouseButton:
                return false
            case .scroll, .pinch:
                return false
            }
        })
    }

    private func manualPinchContacts(
        center: (x: Int, y: Int),
        radius: CGFloat
    ) -> (first: TouchPoint, second: TouchPoint) {
        let scale = bridge.frameSize.width > 0 ? bounds.width / bridge.frameSize.width : 1
        let guestRadius = max(12, Int((radius / max(scale, 0.01)).rounded()))
        let maximumX = max(0, Int(bridge.frameSize.width.rounded(.down)) - 1)
        return (
            TouchPoint.digital(
                identifier: ControlContactID.pinchFirst,
                x: max(0, center.x - guestRadius),
                y: center.y
            ),
            TouchPoint.digital(
                identifier: ControlContactID.pinchSecond,
                x: min(maximumX, center.x + guestRadius),
                y: center.y
            )
        )
    }

    @discardableResult
    private func sendTouch(
        id: Int,
        x: Int,
        y: Int,
        pressure: Int,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        guard AndroidCoordinateInputPolicy.allows(
            requiresGuestDisplayOrientation: bridge.requiresGuestDisplayOrientation,
            hasCurrentTransform: presentationTransform != nil,
            hasOverrideTransform: transformOverride != nil
        ) else { return false }
        let point = TouchPoint(identifier: id, x: x, y: y, pressure: pressure)
        let isManualContact = (ControlContactID.manualPrimary...ControlContactID.pinchSecond).contains(id)
        let previousPoint = activeTouches[id]
        var candidate = activeTouches
        if pressure > 0 {
            candidate[id] = point
        } else {
            candidate.removeValue(forKey: id)
        }
        var coordinatorChanged = false
        if isManualContact {
            let needsAdmission = pressure > 0 ? previousPoint == nil : previousPoint != nil
            let admitted = !needsAdmission || (contactCoordinator?.setManualContact(id, active: pressure > 0) ?? true)
            guard admitted else {
                if pressure > 0 { reportManualContactAdmissionFailure(requestedAdditional: 1) }
                return false
            }
            coordinatorChanged = needsAdmission
        }
        let delivered = sendTouchTransition(
            candidateManual: candidate,
            released: pressure == 0 ? [point] : [],
            using: transformOverride
        )
        if !delivered, isManualContact, coordinatorChanged {
            _ = contactCoordinator?.setManualContact(id, active: pressure == 0)
        }
        return delivered
    }

    @discardableResult
    private func sendManualPinch(
        first: TouchPoint,
        second: TouchPoint,
        ending: Bool,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        guard AndroidCoordinateInputPolicy.allows(
            requiresGuestDisplayOrientation: bridge.requiresGuestDisplayOrientation,
            hasCurrentTransform: presentationTransform != nil,
            hasOverrideTransform: transformOverride != nil
        ) else { return false }
        var candidate = activeTouches
        let released: [TouchPoint]
        if ending {
            candidate.removeValue(forKey: ControlContactID.pinchFirst)
            candidate.removeValue(forKey: ControlContactID.pinchSecond)
            released = [
                TouchPoint(identifier: first.identifier, x: first.x, y: first.y, pressure: 0),
                TouchPoint(identifier: second.identifier, x: second.x, y: second.y, pressure: 0)
            ]
        } else {
            candidate[first.identifier] = first
            candidate[second.identifier] = second
            released = []
        }
        return sendTouchTransition(
            candidateManual: candidate,
            released: released,
            using: transformOverride
        )
    }

    @discardableResult
    private func sendTouchTransition(
        candidateManual: [Int: TouchPoint],
        released: [TouchPoint],
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        guard AndroidCoordinateInputPolicy.allows(
            requiresGuestDisplayOrientation: bridge.requiresGuestDisplayOrientation,
            hasCurrentTransform: presentationTransform != nil,
            hasOverrideTransform: transformOverride != nil
        ) else { return false }
        let plannerPoints = plannerContacts.values.map {
            touchPoint(for: $0, using: transformOverride)
        }
        guard let frames = AndroidTouchFrameAdmission.batches(
            manual: Array(candidateManual.values),
            planner: plannerPoints,
            released: released
        ) else {
            reportManualContactAdmissionFailure(requestedAdditional: max(1, candidateManual.count - activeTouches.count))
            return false
        }
        let committedActive = mergedTouchPoints(
            manual: activeTouches,
            planner: plannerContacts,
            using: transformOverride
        )
        let candidateActive = mergedTouchPoints(
            manual: candidateManual,
            planner: plannerContacts,
            using: transformOverride
        )
        let hadPendingRecovery = touchDelivery.hasPendingRecovery
        guard touchDelivery.sendAfterRecovery(
            frames: frames,
            committedActive: committedActive,
            candidateActive: candidateActive,
            released: released,
            sendFrame: { [weak self] frame in
                guard let self else { return false }
                return self.bridge.sendLogicalTouch(frame, using: transformOverride)
            }
        ) else {
            if hadPendingRecovery, !touchDelivery.hasPendingRecovery {
                clearRecoveredInputState()
            }
            return false
        }
        activeTouches = candidateManual
        return true
    }

    private func reportManualContactAdmissionFailure(requestedAdditional: Int) {
        let current = contactCoordinator?.activeContactCount ?? ControlContactAllocator.defaultMaximumActiveContacts
        onPlanFailure(.contactCapacityExceeded(
            requested: min(ControlContactAllocator.defaultMaximumActiveContacts + 1, current + max(1, requestedAdditional)),
            maximum: ControlContactAllocator.defaultMaximumActiveContacts
        ))
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPlanFailureAt > 0.25 {
            lastPlanFailureAt = now
            NSSound.beep()
        }
    }

    private func reportTouchDeliveryFailure() {
        onPlanFailure(.inputDeliveryFailed)
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPlanFailureAt > 0.25 {
            lastPlanFailureAt = now
            NSSound.beep()
        }
        NSLog("MeoMeoPlayer touch frame enqueue rejected; bounded recovery retained")
    }

    @discardableResult
    private func finishTouchDelivery(
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        let hadPendingRecovery = touchDelivery.hasPendingRecovery
        let delivered = touchDelivery.finishTerminal { [weak self] frame in
            guard let self else { return false }
            return self.bridge.sendLogicalTouch(frame, using: transformOverride)
        }
        if delivered, hadPendingRecovery {
            clearRecoveredInputState()
        }
        if !delivered {
            reportTouchDeliveryFailure()
        }
        return delivered
    }

    /// The release ledger represents every contact that may still be live in
    /// Android, including committed planner contacts. Once that ledger is
    /// drained, reset the host-side owners too; otherwise a failed pointer-up
    /// can leave a restored planner consuming all later gesture samples.
    private func clearRecoveredInputState() {
        plannerDeadlineTask?.cancel()
        plannerDeadlineTask = nil
        plannerDeadline = nil
        if let controlProfile {
            self.planner = Self.makePlanner(
                profile: controlProfile,
                frameSize: bridge.frameSize,
                assignedContactIDs: plannerContactAssignments ?? [:]
            )
        } else {
            planner = nil
        }
        plannerContacts.removeAll()
        contactCoordinator?.updatePlannerActiveContacts([])
        for mappedKey in mappedKeys.values {
            releaseMappingContact(owner: mappedKey.owner)
        }
        mappedKeys.removeAll()
        activeTouches.removeAll()
    }

    /// Discards host-side ownership at a RuntimeBridge session boundary. The
    /// previous transport is no longer a valid destination, so this path must
    /// not call `sendTouch`, `deliverKey`, or any other bridge enqueue method.
    /// Dynamic coordinator leases are released locally before the new session
    /// can admit another gesture.
    private func resetInputStateForSessionBoundary() {
        plannerDeadlineTask?.cancel()
        plannerDeadlineTask = nil
        plannerDeadline = nil

        for mappedKey in mappedKeys.values {
            releaseMappingContact(owner: mappedKey.owner)
        }
        mappedKeys.removeAll()
        _ = contactCoordinator?.setManualContacts(
            [
                ControlContactID.manualPrimary,
                ControlContactID.manualSecondary,
                ControlContactID.pinchFirst,
                ControlContactID.pinchSecond
            ],
            active: false
        )
        contactCoordinator?.updatePlannerActiveContacts([])

        AndroidKeyDeliveryState.resetForSessionBoundary(
            keyDeliveryLedger: &keyDeliveryLedger,
            modifierKeys: &modifierKeys,
            rawKeys: &rawKeys,
            profileKeyDowns: &profileKeyDowns,
            textKeys: &textKeys,
            didReportKeyDeliveryFailure: &didReportKeyDeliveryFailure
        )
        captureEscapeKeyUpLedger.reset()
        touchDelivery.resetForSessionBoundary()
        relativeCaptureButtonLedger.reset()
        activeTouches.removeAll()
        plannerContacts.removeAll()
        planner = nil
        pinchOwner = nil
        lastGuestPoints.removeAll(keepingCapacity: true)
        imeComposition.cancel()
        resetGestureAccumulators()
    }

    private func resetGestureAccumulators() {
        scrollDeltaAccumulator.reset()
        _ = pinchRadiusAccumulator.finish()
        pinchRadius = 80
    }

    private func cancelAllInput(
        using transformOverride: GuestDisplayPresentationTransform? = nil,
        afterGamepadFailure: Bool = false
    ) {
        if afterGamepadFailure {
            markGamepadRouteFailure()
        }
        plannerDeadlineTask?.cancel()
        plannerDeadlineTask = nil
        let hadRecoveryBeforeCancellation = touchDelivery.hasPendingRecovery
        var plannerCancellationDelivered = true
        if var planner {
            let previousPlanner = planner
            let plan = planner.cancelAll()
            self.planner = planner
            plannerCancellationDelivered = execute(
                plan,
                restoringPlanner: previousPlanner,
                inputTransform: transformOverride
            )
            if plannerCancellationDelivered {
                plannerContacts.removeAll()
                contactCoordinator?.updatePlannerActiveContacts([])
            }
        }
        let keyRecovery = keyDeliveryLedger.cancel(send: deliverKey)
        switch keyRecovery {
        case .pending, .exhausted:
            reportKeyDeliveryFailureIfNeeded()
        case .idle, .recovered:
            // Physical ownership is clear only after the bridge accepted all
            // terminal releases. Do not clear the AppKit ledgers on a failed
            // attempt; the unresolved commands remain retryable in the
            // bounded key ledger.
            clearRecoveredKeyState()
        }
        textKeys.removeAll(); imeComposition.cancel()
        pinchOwner = nil
        _ = pinchRadiusAccumulator.finish()
        let active = activeTouches.values.sorted { $0.identifier < $1.identifier }
        let mapped = mappedKeys.values.map(\.point).sorted { $0.identifier < $1.identifier }
        lastGuestPoints.removeAll(keepingCapacity: true)
        var released = Set<Int>()
        var allDelivered = plannerCancellationDelivered
        for point in active + mapped where released.insert(point.identifier).inserted {
            let delivered = sendTouch(
                id: point.identifier,
                x: point.x,
                y: point.y,
                pressure: 0,
                using: transformOverride
            )
            allDelivered = delivered && allDelivered
            if delivered, let mappedKey = mappedKeys.values.first(where: { $0.point.identifier == point.identifier }) {
                releaseMappingContact(owner: mappedKey.owner)
                mappedKeys = mappedKeys.filter { $0.value.point.identifier != point.identifier }
            }
        }
        if allDelivered {
            mappedKeys.removeAll()
            activeTouches.removeAll()
        }
        // A failed down/up can leave no `activeTouches` entry while the
        // delivery helper still owns a bounded release ledger. Always make a
        // terminal recovery attempt, including when an earlier release failed.
        let hadRecoveryBeforeTerminalDrain = touchDelivery.hasPendingRecovery
        let recovered = finishTouchDelivery(using: transformOverride)
        if recovered {
            if !plannerCancellationDelivered,
               hadRecoveryBeforeCancellation || hadRecoveryBeforeTerminalDrain {
                clearRecoveredInputState()
            }
            for mappedKey in mappedKeys.values {
                releaseMappingContact(owner: mappedKey.owner)
            }
            mappedKeys.removeAll()
            activeTouches.removeAll()
        }
        resetGestureAccumulators()
    }

    private func mapping(for event: NSEvent) -> (index: Int, mapping: KeyMapping)? {
        let eventKey = (event.charactersIgnoringModifiers ?? event.characters ?? "").lowercased()
        guard !eventKey.isEmpty else { return nil }
        guard let index = mappings.firstIndex(where: { $0.key.lowercased() == eventKey }) else { return nil }
        return (index, mappings[index])
    }

    private func acquireMappingContact(owner: ControlContactOwner) -> Int? {
        guard case .mapping(let bindingID) = owner else { return nil }
        if let contactCoordinator {
            return contactCoordinator.acquireMapping(bindingID, preferredRange: ControlContactID.mappingRange)
        }
        return legacyContactAllocator.acquire(owner: owner, preferredRange: ControlContactID.mappingRange)
    }

    private func releaseMappingContact(owner: ControlContactOwner) {
        guard case .mapping(let bindingID) = owner else { return }
        if let contactCoordinator {
            contactCoordinator.releaseMapping(bindingID)
        } else {
            legacyContactAllocator.release(owner: owner)
        }
    }

    private func mappingPoint(_ mapping: KeyMapping) -> (x: Int, y: Int)? {
        let size = bridge.frameSize
        guard size.width > 0, size.height > 0 else { return nil }
        // KeyMapping stores normalized coordinates when both values are in
        // [0,1]; values outside that range are explicit guest pixels. This
        // avoids conflating a 50-pixel skill button with a 50-percent button.
        let x = mapping.x >= 0 && mapping.x <= 1 ? mapping.x * size.width : mapping.x
        let y = mapping.y >= 0 && mapping.y <= 1 ? mapping.y * size.height : mapping.y
        return (
            max(0, min(Int(size.width) - 1, Int(x.rounded()))),
            max(0, min(Int(size.height) - 1, Int(y.rounded())))
        )
    }

    private func guestPoint(
        for windowPoint: NSPoint,
        allowingOutsideContent: Bool = false
    ) -> (x: Int, y: Int)? {
        let local = convert(windowPoint, from: nil)
        let topLeft = CGPoint(x: local.x, y: bounds.height - local.y)
        let guest = bridge.frameSize
        guard guest.width > 0, guest.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }

        let scale = min(bounds.width / guest.width, bounds.height / guest.height)
        guard scale > 0 else { return nil }
        let contentWidth = guest.width * scale
        let contentHeight = guest.height * scale
        let origin = CGPoint(
            x: (bounds.width - contentWidth) / 2,
            y: (bounds.height - contentHeight) / 2
        )
        if !allowingOutsideContent {
            guard topLeft.x >= origin.x,
                  topLeft.y >= origin.y,
                  topLeft.x < origin.x + contentWidth,
                  topLeft.y < origin.y + contentHeight else { return nil }
        }
        let x = (topLeft.x - origin.x) / scale
        let y = (topLeft.y - origin.y) / scale
        return (
            max(0, min(Int(guest.width) - 1, Int(x.rounded()))),
            max(0, min(Int(guest.height) - 1, Int(y.rounded())))
        )
    }

    private func normalizedGuestPoint(
        for windowPoint: NSPoint,
        allowingOutsideContent: Bool = false
    ) -> ControlPoint? {
        guard let pixel = guestPoint(
            for: windowPoint,
            allowingOutsideContent: allowingOutsideContent
        ), bridge.frameSize.width > 1, bridge.frameSize.height > 1 else { return nil }
        return try? ControlPoint(
            x: Double(pixel.x) / Double(max(1, Int(bridge.frameSize.width) - 1)),
            y: Double(pixel.y) / Double(max(1, Int(bridge.frameSize.height) - 1))
        )
    }

    private func vector(from start: ControlPoint, to end: ControlPoint) -> ControlVector {
        (try? ControlVector(x: end.x - start.x, y: end.y - start.y)) ?? .zero
    }

    private static func nativeScrollPhase(_ phase: NSEvent.Phase) -> NativeScrollPhase {
        if phase.contains(.cancelled) { return .cancelled }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.began) { return .began }
        if phase.contains(.mayBegin) { return .mayBegin }
        if phase.contains(.changed) { return .changed }
        return .none
    }
}
