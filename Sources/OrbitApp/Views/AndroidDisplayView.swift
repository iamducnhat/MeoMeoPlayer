import AppKit
import EmulatorCore
import EmulatorPlatform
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
        inputEnabled: Bool = true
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
    }

    public var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            AndroidMetalFrameView(
                store: frameStore,
                presentationTransform: bridge.presentationTransform,
                onWindowMaximumFramesPerSecondChange: { maximumFPS in
                    bridge.updateWindowMaximumFPS(maximumFPS)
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
        .clipped()
        .accessibilityLabel("Android emulator display")
    }

    private static func legacyMappings(from profile: ControlProfile) -> [KeyMapping] {
        profile.bindings.compactMap { binding in
            guard case .key(let key) = binding.trigger,
                  case .tap(let point) = binding.action else { return nil }
            return KeyMapping(id: binding.id, key: key, x: point.x, y: point.y, label: binding.label)
        }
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
    private var presentationTransform: GuestDisplayPresentationTransform?
    private var boundLogicalFrameSize: CGSize
    private var presentationChangeObserverToken: UUID?
    private var onPlanFailure: (ControlPlanFailure) -> Void
    private var windowObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var marked = NSAttributedString(string: "")
    private var textKeys = Set<UInt16>()
    /// Keeps the normalized profile trigger accepted on key-down. AppKit can
    /// provide a different character payload on key-up, especially for named
    /// keys such as Space, so release routing must use the physical key that
    /// actually activated the planner binding.
    private var profileKeyDowns: [UInt16: String] = [:]
    private var modifierKeys = Set<UInt16>()
    private var rawKeys = Set<UInt16>()
    private var scrollDeltaAccumulator = NativeScrollDeltaAccumulator()
    private var activeTouches: [Int: TouchPoint] = [:]
    private var mappedKeys: [UInt16: (slot: Int, point: TouchPoint, owner: ControlContactOwner)] = [:]
    private var legacyContactAllocator = ControlContactAllocator()
    private enum PinchOwner {
        case planner
        case manual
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
        self.presentationTransform = presentationTransform
        self.boundLogicalFrameSize = bridge.frameSize
        self.onPlanFailure = onPlanFailure
        self.presentationChangeObserverToken = nil
        super.init(frame: .zero)
        self.presentationChangeObserverToken = bridge.addGuestDisplayPresentationChangeObserver { [weak self] oldTransform, _ in
            self?.presentationWillChange(from: oldTransform)
        }
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var acceptsFirstResponder: Bool { true }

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
        presentationTransform: GuestDisplayPresentationTransform?,
        onPlanFailure: @escaping (ControlPlanFailure) -> Void
    ) {
        let effectiveProfile = mappingEnabled ? controlProfile : nil
        let profileChanged = self.controlProfile != effectiveProfile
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
        if presentationTransformChanged {
            // Release every live contact through the old logical-to-physical
            // mapping before accepting the newly published transform. This
            // also covers a 180° turn whose logical dimensions are unchanged.
            cancelAllInput(using: self.presentationTransform)
        }
        if frameSizeChanged {
            cancelAllInput()
        }
        if self.keyboardCapture != keyboardCapture {
            // Changing capture while a key, mapped touch, IME composition or
            // pointer contact is held must leave Android in a clean state.
            // The next setting is applied only after these releases are sent.
            cancelAllInput()
        }
        if profileChanged {
            cancelAllInput()
        }
        if self.invertScroll != invertScroll {
            scrollDeltaAccumulator.reset()
        }
        let wasKeyboardCapture = self.keyboardCapture
        if self.bridge !== bridge {
            if let token = presentationChangeObserverToken {
                self.bridge.removeGuestDisplayPresentationChangeObserver(token)
            }
            presentationChangeObserverToken = bridge.addGuestDisplayPresentationChangeObserver { [weak self] oldTransform, _ in
                self?.presentationWillChange(from: oldTransform)
            }
        }
        self.bridge = bridge
        self.boundLogicalFrameSize = bridge.frameSize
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
        self.scrollSensitivity = max(0.1, min(8, scrollSensitivity))
        self.invertScroll = invertScroll
        self.keyboardCapture = keyboardCapture
        self.onPlanFailure = onPlanFailure
        if !wasKeyboardCapture, keyboardCapture {
            window?.makeFirstResponder(self)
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
        if keyboardCapture { window?.makeFirstResponder(self) }
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        if let point = normalizedGuestPoint(for: event.locationInWindow) {
            lastGuestPoints[.left] = point
        }
        if let normalized = normalizedGuestPoint(for: event.locationInWindow),
           let planned = stepPlanner(.pointerDown(button: .left, at: normalized)), !planned.plan.commands.isEmpty {
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            return
        }
        sendTouch(id: 0, x: point.x, y: point.y, pressure: 1)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        if let previous = lastGuestPoints[.left],
           let current = normalizedGuestPoint(for: event.locationInWindow) {
            if let planned = stepPlanner(.pointerMove(delta: vector(from: previous, to: current))),
               !planned.plan.commands.isEmpty {
                execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
            } else {
                sendTouch(id: 0, x: point.x, y: point.y, pressure: 1)
            }
            lastGuestPoints[.left] = current
            return
        }
        sendTouch(id: 0, x: point.x, y: point.y, pressure: 1)
    }

    override func mouseUp(with event: NSEvent) {
        let normalized = normalizedGuestPoint(for: event.locationInWindow)
        if let planned = stepPlanner(.pointerUp(button: .left, at: normalized)) {
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
        }
        _ = releaseManualTouch(id: 0)
        lastGuestPoints[.left] = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        if keyboardCapture { window?.makeFirstResponder(self) }
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        if let point = normalizedGuestPoint(for: event.locationInWindow) {
            lastGuestPoints[.right] = point
        }
        if let normalized = normalizedGuestPoint(for: event.locationInWindow),
           let planned = stepPlanner(.pointerDown(button: .right, at: normalized)), !planned.plan.commands.isEmpty {
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            return
        }
        sendTouch(id: 1, x: point.x, y: point.y, pressure: 1)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        if let previous = lastGuestPoints[.right],
           let current = normalizedGuestPoint(for: event.locationInWindow) {
            if let planned = stepPlanner(.pointerMove(delta: vector(from: previous, to: current))),
               !planned.plan.commands.isEmpty {
                execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
            } else {
                sendTouch(id: 1, x: point.x, y: point.y, pressure: 1)
            }
            lastGuestPoints[.right] = current
            return
        }
        sendTouch(id: 1, x: point.x, y: point.y, pressure: 1)
    }

    override func rightMouseUp(with event: NSEvent) {
        let normalized = normalizedGuestPoint(for: event.locationInWindow)
        if let planned = stepPlanner(.pointerUp(button: .right, at: normalized)) {
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
        }
        _ = releaseManualTouch(id: 1)
        lastGuestPoints[.right] = nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard activeTouches.isEmpty, let point = guestPoint(for: event.locationInWindow) else { return }
        let deviceScale = event.hasPreciseScrollingDeltas ? 2.0 : 120.0
        let delta = scrollDeltaAccumulator.consume(
            deltaX: Double(event.scrollingDeltaX) * deviceScale,
            deltaY: Double(event.scrollingDeltaY) * deviceScale,
            sensitivity: Double(scrollSensitivity),
            inverted: invertScroll
        )
        let dx = delta.x
        let dy = delta.y
        guard dx != 0 || dy != 0 else { return }
        if let normalized = normalizedGuestPoint(for: event.locationInWindow),
           let planned = stepPlanner(.scroll(at: normalized, deltaX: Double(dx), deltaY: Double(dy))),
           planned.plan.consumed {
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            return
        }
        _ = bridge.sendLogicalScroll(x: point.x, y: point.y, dx: dx, dy: dy)
    }

    override func magnify(with event: NSEvent) {
        guard let center = guestPoint(for: event.locationInWindow) else { return }
        if keyboardCapture { window?.makeFirstResponder(self) }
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

        if phase == .began, pinchOwner == nil,
           let nativeEvent,
           let planned = stepPlanner(nativeEvent), planned.plan.consumed {
            pinchOwner = .planner
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            return
        }

        if pinchOwner == .planner {
            let plannerEvent = nativeEvent ?? .nativePinch(
                center: .center,
                magnification: 0,
                phase: phase
            )
            if let planned = stepPlanner(plannerEvent) {
                execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
            }
            if phase == .ended || phase == .cancelled { pinchOwner = nil }
            return
        }

        // A gesture owner is selected only by its began event. If AppKit
        // delivers a late changed/ended sample without that began, do not
        // invent a manual stream that could overlap a planner-owned stream.
        if phase != .began {
            if let nativeEvent,
               let planned = stepPlanner(nativeEvent), planned.plan.consumed {
                execute(
                    planned.plan,
                    restoringPlanner: planned.previousPlanner,
                    restoringDeadline: planned.previousDeadline
                )
            }
            return
        }

        if pinchOwner == nil {
            guard contactCoordinator?.setManualContacts(
                [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
                active: true
            ) ?? true else {
                reportManualContactAdmissionFailure(requestedAdditional: 2)
                return
            }
            pinchOwner = .manual
            pinchRadius = max(48, min(240, min(bounds.width, bounds.height) * 0.08))
            _ = pinchRadiusAccumulator.begin(
                configuredRadius: Double(pinchRadius / max(bounds.width, 1))
            )
        }
        // Two contacts keep Android's native gesture recognizers in the loop;
        // this is preferable to translating a trackpad pinch into a private
        // command that apps cannot observe.
        if let nextRadius = pinchRadiusAccumulator.update(signedMagnification: Double(event.magnification)) {
            pinchRadius = max(32, min(320, CGFloat(nextRadius) * max(bounds.width, 1)))
        }
        let scale = bridge.frameSize.width > 0 ? bounds.width / bridge.frameSize.width : 1
        let guestRadius = max(12, Int((pinchRadius / max(scale, 0.01)).rounded()))
        let left = TouchPoint(identifier: ControlContactID.pinchFirst, x: max(0, center.x - guestRadius), y: center.y, pressure: 1)
        let right = TouchPoint(identifier: ControlContactID.pinchSecond, x: min(Int(bridge.frameSize.width) - 1, center.x + guestRadius), y: center.y, pressure: 1)
        sendTouch(left)
        sendTouch(right)
        if phase == .ended || phase == .cancelled {
            let firstReleased = sendTouch(
                TouchPoint(identifier: ControlContactID.pinchFirst, x: left.x, y: left.y, pressure: 0)
            )
            let secondReleased = sendTouch(
                TouchPoint(identifier: ControlContactID.pinchSecond, x: right.x, y: right.y, pressure: 0)
            )
            // A failed release remains represented in activeTouches and in
            // the coordinator, so keep the gesture active until both physical
            // IDs have actually reached Android.
            if firstReleased && secondReleased {
                _ = pinchRadiusAccumulator.finish()
                pinchOwner = nil
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        guard keyboardCapture else {
            super.keyDown(with: event)
            return
        }
        if event.modifierFlags.contains(.command) { super.keyDown(with: event); return }
        let eventKey = profileKey(for: event)
        if let profile = controlProfile,
           profileAcceptsKey(profile, key: eventKey),
           let planned = stepPlanner(.keyDown(eventKey)) {
            if !event.isARepeat {
                profileKeyDowns[event.keyCode] = eventKey
            }
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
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
            let touch = TouchPoint(identifier: slot, x: point.x, y: point.y, pressure: 1)
            mappedKeys[event.keyCode] = (slot: slot, point: touch, owner: owner)
            sendTouch(touch)
            return
        }
        if event.keyCode == 53 {
            if hasMarkedText() { marked = NSAttributedString(string: ""); textKeys.insert(event.keyCode); return }
            bridge.systemKey("GoBack")
            textKeys.insert(event.keyCode)
            return
        }
        let printable = event.characters?.unicodeScalars.contains { $0.value >= 0x20 && $0.value < 0xf700 && $0.value != 0x7f } ?? false
        if !event.modifierFlags.contains(.control) && (printable || hasMarkedText()) {
            textKeys.insert(event.keyCode)
            interpretKeyEvents([event])
            return
        }
        bridge.key(code: Int(event.keyCode), type: .keydown, codeType: .mac)
        rawKeys.insert(event.keyCode)
    }

    override func keyUp(with event: NSEvent) {
        guard keyboardCapture else {
            super.keyUp(with: event)
            return
        }
        let heldProfileKey = profileKeyDowns.removeValue(forKey: event.keyCode)
        if heldProfileKey == nil,
           textKeys.remove(event.keyCode) != nil || event.modifierFlags.contains(.command) { return }
        let eventKey = heldProfileKey ?? profileKey(for: event)
        if let profile = controlProfile,
           profileAcceptsKey(profile, key: eventKey),
           let planned = stepPlanner(.keyUp(eventKey)) {
            execute(
                planned.plan,
                restoringPlanner: planned.previousPlanner,
                restoringDeadline: planned.previousDeadline
            )
            return
        }
        if let mapped = mappedKeys.removeValue(forKey: event.keyCode) {
            releaseMappingContact(owner: mapped.owner)
            sendTouch(
                TouchPoint(
                    identifier: mapped.slot,
                    x: mapped.point.x,
                    y: mapped.point.y,
                    pressure: 0
                )
            )
            return
        }
        if rawKeys.remove(event.keyCode) != nil {
            bridge.key(code: Int(event.keyCode), type: .keyup, codeType: .mac)
            return
        }
        bridge.key(code: Int(event.keyCode), type: .keyup, codeType: .mac)
    }

    override func flagsChanged(with event: NSEvent) {
        guard keyboardCapture else {
            super.flagsChanged(with: event)
            return
        }
        guard [56, 60, 59, 62, 58, 61].contains(event.keyCode) else { return }
        let down = !modifierKeys.contains(event.keyCode)
        if down { modifierKeys.insert(event.keyCode) } else { modifierKeys.remove(event.keyCode) }
        bridge.key(code: Int(event.keyCode), type: down ? .keydown : .keyup, codeType: .mac)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard keyboardCapture else { return super.performKeyEquivalent(with: event) }
        guard event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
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
        guard clipboardEnabled, let value = NSPasteboard.general.string(forType: .string) else { NSSound.beep(); return }
        bridge.setClipboard(value); bridge.text(value)
    }

    @objc func copy(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(copy(_:)), with: sender); return }
        guard clipboardEnabled else { NSSound.beep(); return }
        bridge.key(code: 59, type: .keydown)
        bridge.key(code: 8, type: .keypress)
        bridge.key(code: 59, type: .keyup)
        bridge.requestClipboard()
    }

    @objc func cut(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(cut(_:)), with: sender); return }
        guard clipboardEnabled else { NSSound.beep(); return }
        bridge.key(code: 59, type: .keydown); bridge.key(code: 7, type: .keypress); bridge.key(code: 59, type: .keyup)
        bridge.requestClipboard()
    }
    @objc override func selectAll(_ sender: Any?) {
        guard keyboardCapture else { super.selectAll(sender); return }
        bridge.key(code: 59, type: .keydown); bridge.key(code: 0, type: .keypress); bridge.key(code: 59, type: .keyup)
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        marked = NSAttributedString(string: "")
        guard keyboardCapture else { return }
        if !value.isEmpty { bridge.text(value) }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard keyboardCapture else {
            marked = NSAttributedString(string: "")
            return
        }
        marked = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
    }
    func unmarkText() {
        if keyboardCapture, marked.length > 0 { bridge.text(marked.string) }
        marked = NSAttributedString(string: "")
    }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { marked.length > 0 ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { 0 }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = convert(NSRect(x: bounds.midX, y: 24, width: 1, height: 20), to: nil)
        return window?.convertToScreen(rect) ?? .zero
    }
    override func doCommand(by selector: Selector) {
        guard keyboardCapture else {
            super.doCommand(by: selector)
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
        if let code { bridge.key(code: code) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver); self.windowObserver = nil }
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver); self.resizeObserver = nil }
        if let window {
            windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelAllInput() }
            }
            resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelAllInput() }
            }
            if keyboardCapture { window.makeFirstResponder(self) }
        } else {
            cancelAllInput()
        }
    }

    deinit {
        plannerDeadlineTask?.cancel()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        if let presentationChangeObserverToken {
            let bridge = self.bridge
            Task { @MainActor in
                bridge.removeGuestDisplayPresentationChangeObserver(presentationChangeObserverToken)
            }
        }
    }

    override func resignFirstResponder() -> Bool {
        cancelAllInput()
        return super.resignFirstResponder()
    }

    override func viewWillStartLiveResize() {
        cancelAllInput()
        super.viewWillStartLiveResize()
    }

    /// Called when the live controls editor takes ownership of the display.
    /// This is intentionally separate from `deinit`: the view can be removed
    /// from SwiftUI and later recreated during the same player session.
    func prepareForRemoval() {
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
        sendTouch(TouchPoint(identifier: id, x: point.x, y: point.y, pressure: 0))
        return true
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
        case touchFrames([[TouchPoint]])
        case direct(ControlCommand)
    }

    private func execute(
        _ plan: ControlPlan,
        restoringPlanner: ControlPlanner? = nil,
        restoringDeadline: TimeInterval? = nil,
        inputTransform: GuestDisplayPresentationTransform? = nil
    ) {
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
            return
        }

        let needsCoordinateInput = plan.commands.contains { command in
            switch command {
            case .touchFrame, .scroll: return true
            case .keyDown, .keyUp, .systemKey: return false
            }
        }
        guard !needsCoordinateInput || inputTransform != nil || presentationTransform != nil else {
            if let restoringPlanner {
                self.planner = restoringPlanner
                schedulePlannerDeadline(restoringDeadline)
            }
            return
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
                    return
                }
                guard let frames = AndroidTouchFrameAdmission.batches(
                    manual: manual,
                    planner: plannerPoints,
                    released: released.map {
                        touchPoint(for: $0, using: inputTransform)
                    }
                ) else {
                    if let restoringPlanner {
                        self.planner = restoringPlanner
                        schedulePlannerDeadline(restoringDeadline)
                    } else {
                        schedulePlannerDeadline(nil)
                    }
                    reportManualContactAdmissionFailure(requestedAdditional: 1)
                    return
                }
                prepared.append(.touchFrames(frames))
            default:
                prepared.append(.direct(command))
            }
        }

        if candidatePlannerContacts != plannerContacts {
            plannerContacts = candidatePlannerContacts
            contactCoordinator?.updatePlannerActiveContacts(Set(plannerContacts.keys))
        }

        for command in prepared {
            switch command {
            case .touchFrames(let frames):
                for frame in frames { _ = bridge.sendLogicalTouch(frame, using: inputTransform) }
            case .direct(.keyDown(let key)):
                sendGuestKey(key, type: .keydown)
            case .direct(.keyUp(let key)):
                sendGuestKey(key, type: .keyup)
            case .direct(.systemKey(let key)):
                bridge.systemKey(key.rawValue)
            case .direct(.scroll(let point, let deltaX, let deltaY)):
                let pixel = guestPixel(for: point, using: inputTransform)
                _ = bridge.sendLogicalScroll(
                    x: pixel.x,
                    y: pixel.y,
                    dx: Int(deltaX.rounded()),
                    dy: Int(deltaY.rounded()),
                    using: inputTransform
                )
            case .direct(.touchFrame):
                // Touch frames are converted to bounded batches above.
                assertionFailure("unprepared touch frame")
            }
        }
        schedulePlannerDeadline(plan.nextDeadline)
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
        return TouchPoint(identifier: contact.identifier, x: pixel.x, y: pixel.y, pressure: contact.pressure > 0 ? 1 : 0)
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

    private func sendGuestKey(_ key: String, type: KeyEventType) {
        let normalized = MeoControlKeyCodec.normalized(key)
        if let code = Int(normalized), (0...255).contains(code) {
            bridge.key(code: code, type: type, codeType: .evdev)
            return
        }
        if let code = Self.guestKeyCodes[normalized] {
            bridge.key(code: code, type: type, codeType: .mac)
            return
        }
        if type == .keydown, normalized.count == 1 {
            bridge.text(normalized)
        }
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
            guard binding.isEnabled, case .key(let trigger) = binding.trigger else { return nil }
            return MeoControlKeyCodec.normalized(trigger) == normalized ? MeoControlKeyCodec.normalized(trigger) : nil
        }.first ?? normalized
    }

    private func profileAcceptsKey(_ profile: ControlProfile, key: String) -> Bool {
        let normalized = MeoControlKeyCodec.normalized(key)
        guard !normalized.isEmpty else { return false }
        return profile.bindings.contains { binding in
            guard binding.isEnabled else { return false }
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
        }
    }

    @discardableResult
    private func sendTouch(
        id: Int,
        x: Int,
        y: Int,
        pressure: Int,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        guard transformOverride != nil || presentationTransform != nil else { return false }
        let point = TouchPoint(identifier: id, x: x, y: y, pressure: pressure)
        let isManualContact = (ControlContactID.manualPrimary...ControlContactID.pinchSecond).contains(id)
        let previousPoint = activeTouches[id]
        if isManualContact {
            let admitted = contactCoordinator?.setManualContact(id, active: pressure > 0) ?? true
            guard admitted else {
                if pressure > 0 { reportManualContactAdmissionFailure(requestedAdditional: 1) }
                return false
            }
        }
        if pressure > 0 {
            activeTouches[id] = point
        } else {
            activeTouches.removeValue(forKey: id)
        }

        // Include every live contact so a drag and a skill press can coexist,
        // while retaining the just-released contact long enough for Android to
        // close its slot. Release-only batches are split by the same helper as
        // planner frames, so a ten-contact active set can still release one
        // identifier without sending an eleven-point wire payload.
        let frames = AndroidTouchFrameAdmission.batches(
            manual: Array(activeTouches.values),
            planner: plannerContacts.values.map {
                touchPoint(for: $0, using: transformOverride)
            },
            released: pressure == 0 ? [point] : []
        )
        guard let frames else {
            if pressure > 0 {
                if let previousPoint {
                    activeTouches[id] = previousPoint
                } else {
                    activeTouches.removeValue(forKey: id)
                    if isManualContact {
                        _ = contactCoordinator?.setManualContact(id, active: false)
                    }
                }
            } else if let previousPoint {
                // Keep a failed release retryable. The local point and the
                // coordinator reservation must describe the same still-held
                // contact until a bounded release frame is accepted.
                activeTouches[id] = previousPoint
                if isManualContact {
                    _ = contactCoordinator?.setManualContact(id, active: true)
                }
            }
            reportManualContactAdmissionFailure(requestedAdditional: 1)
            return false
        }
        return frames.allSatisfy { bridge.sendLogicalTouch($0, using: transformOverride) }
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

    private func cancelAllInput(using transformOverride: GuestDisplayPresentationTransform? = nil) {
        plannerDeadlineTask?.cancel()
        plannerDeadlineTask = nil
        if var planner {
            let plan = planner.cancelAll()
            self.planner = planner
            execute(plan, inputTransform: transformOverride)
            plannerContacts.removeAll()
            contactCoordinator?.updatePlannerActiveContacts([])
        }
        for key in modifierKeys { bridge.key(code: Int(key), type: .keyup) }
        for key in rawKeys { bridge.key(code: Int(key), type: .keyup, codeType: .mac) }
        modifierKeys.removeAll(); rawKeys.removeAll(); textKeys.removeAll(); profileKeyDowns.removeAll(); marked = NSAttributedString(string: "")
        pinchOwner = nil
        _ = pinchRadiusAccumulator.finish()
        let active = activeTouches.values.sorted { $0.identifier < $1.identifier }
        let mapped = mappedKeys.values.map(\.point).sorted { $0.identifier < $1.identifier }
        for mappedKey in mappedKeys.values { releaseMappingContact(owner: mappedKey.owner) }
        activeTouches.removeAll()
        mappedKeys.removeAll()
        lastGuestPoints.removeAll(keepingCapacity: true)
        var released = Set<Int>()
        for point in active + mapped where released.insert(point.identifier).inserted {
            _ = sendTouch(
                id: point.identifier,
                x: point.x,
                y: point.y,
                pressure: 0,
                using: transformOverride
            )
        }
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

    private func guestPoint(for windowPoint: NSPoint) -> (x: Int, y: Int)? {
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
        guard topLeft.x >= origin.x,
              topLeft.y >= origin.y,
              topLeft.x < origin.x + contentWidth,
              topLeft.y < origin.y + contentHeight else { return nil }
        let x = (topLeft.x - origin.x) / scale
        let y = (topLeft.y - origin.y) / scale
        return (
            max(0, min(Int(guest.width) - 1, Int(x.rounded()))),
            max(0, min(Int(guest.height) - 1, Int(y.rounded())))
        )
    }

    private func normalizedGuestPoint(for windowPoint: NSPoint) -> ControlPoint? {
        guard let pixel = guestPoint(for: windowPoint), bridge.frameSize.width > 1, bridge.frameSize.height > 1 else { return nil }
        return try? ControlPoint(
            x: Double(pixel.x) / Double(max(1, Int(bridge.frameSize.width) - 1)),
            y: Double(pixel.y) / Double(max(1, Int(bridge.frameSize.height) - 1))
        )
    }

    private func vector(from start: ControlPoint, to end: ControlPoint) -> ControlVector {
        (try? ControlVector(x: end.x - start.x, y: end.y - start.y)) ?? .zero
    }
}
