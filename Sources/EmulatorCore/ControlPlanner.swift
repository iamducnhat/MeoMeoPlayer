import Foundation

public enum ControlInputEvent: Equatable, Sendable {
    case keyDown(String)
    case keyUp(String)
    case pointerDown(button: ControlMouseButton, at: ControlPoint)
    /// Starts a pointer-bound mapping at its configured anchor. The host may
    /// emit this only after native relative pointer capture is active; unlike
    /// `pointerDown`, it deliberately carries no absolute host coordinate.
    case relativePointerDown(button: ControlMouseButton)
    /// A pointer delta normalized by the active guest display's short edge.
    /// The planner converts it back to independently normalized x/y
    /// coordinates, so the same physical motion has the same meaning in
    /// landscape and portrait.
    case pointerMove(delta: ControlVector)
    /// Continuous analog input for an already active joystick mapping. The
    /// vector is in short-edge units and is normalized by the planner before
    /// it is converted to guest coordinates. This is intentionally separate
    /// from the four-key directional trigger, so a gamepad or host analog
    /// source can update one existing contact without creating eight-way
    /// key events.
    case joystickVector(bindingID: UUID, vector: ControlVector)
    /// Activates an existing profile binding without pretending that the
    /// physical gamepad is a keyboard key. The optional direction is used by
    /// a gamepad mapping that targets a directional d-pad/joystick action.
    case bindingDown(bindingID: UUID, direction: ControlVector?)
    /// Releases an existing profile binding activated by a host input source.
    case bindingUp(bindingID: UUID)
    case pointerUp(button: ControlMouseButton, at: ControlPoint?)
    case scroll(at: ControlPoint, deltaX: Double, deltaY: Double)
    case pinch(center: ControlPoint, radius: Double, phase: ControlGesturePhase)
    /// A native magnification sample. `magnification` is the signed physical
    /// delta for this sample; the planner accumulates it for a native marker.
    case nativePinch(center: ControlPoint, magnification: Double, phase: ControlGesturePhase)
    case cancel
}

public struct ControlContact: Codable, Equatable, Hashable, Sendable {
    public let identifier: Int
    public let point: ControlPoint
    public let pressure: Double

    public init(identifier: Int, point: ControlPoint, pressure: Double) {
        self.identifier = identifier
        self.point = point
        self.pressure = pressure
    }
}

public enum ControlCommand: Equatable, Sendable {
    /// `active` contains every contact that must remain down after this
    /// command. `released` contains zero-pressure contacts for this frame.
    case touchFrame(active: [ControlContact], released: [ControlContact])
    case keyDown(String)
    case keyUp(String)
    /// A one-shot Android named-key command. A key-up event must not emit a
    /// second named command, so system keys are intentionally absent from the
    /// planner's held-key set.
    case systemKey(ControlSystemKey)
    case scroll(at: ControlPoint, deltaX: Double, deltaY: Double)
}

public enum ControlPlanFailure: Equatable, Sendable {
    case contactCapacityExceeded(requested: Int, maximum: Int)
    case contactSlotUnavailable(ControlContactOwner)
    case inputDeliveryFailed

    /// Short, user-facing text for the native host controls surface. Keep
    /// this here with the typed failure so every UI can present the same
    /// negotiated-capacity explanation instead of stringifying an enum.
    public var userMessage: String {
        switch self {
        case .contactCapacityExceeded(let requested, let maximum):
            return "This control needs \(requested) simultaneous contacts, but Android accepts at most \(maximum). Release another control or simplify the profile."
        case .contactSlotUnavailable(let owner):
            return "MeoMeoPlayer could not reserve a touch slot for \(owner.displayName). Release another control and try again."
        case .inputDeliveryFailed:
            return "Android did not accept this touch update. The gesture was stopped and retained for bounded recovery."
        }
    }
}

public struct ControlPlan: Equatable, Sendable {
    public let commands: [ControlCommand]
    /// The controller should wake the planner no earlier than this time to
    /// produce a repeat or complete a timed swipe. There is no Task or clock
    /// in EmulatorCore.
    public let nextDeadline: TimeInterval?
    public let failure: ControlPlanFailure?
    /// Native gesture handlers set this when an event belongs to a configured
    /// native trigger. A consumed failure must not fall through to raw input.
    public let consumed: Bool

    public init(
        commands: [ControlCommand] = [],
        nextDeadline: TimeInterval? = nil,
        failure: ControlPlanFailure? = nil,
        consumed: Bool = false
    ) {
        self.commands = commands
        self.nextDeadline = nextDeadline
        self.failure = failure
        self.consumed = consumed
    }
}

/// Deterministic, synchronous control state machine. It maps profile triggers
/// to bounded guest touch/key commands and is intentionally independent of
/// SwiftUI, AppKit, ADB, and wall-clock scheduling.
public struct ControlPlanner: Sendable {
    /// Profile-bound pinches are synthesized by the existing host deadline
    /// scheduler. Keeping the gesture short and its tick bounded gives the
    /// guest distinct move frames without creating a timer or an async task
    /// in the core state machine.
    private static let profilePinchDuration: TimeInterval = 0.18
    private static let profilePinchTick: TimeInterval = 0.03

    private enum PinchOwner: Equatable, Sendable {
        case native(UUID)
        case binding(UUID)
        case synthetic
    }

    private struct ActiveBinding: Sendable {
        let bindingID: UUID
        let action: ControlAction
        let contactID: Int?
        let trigger: ControlTrigger
        var currentPoint: ControlPoint?
        var nextDeadline: TimeInterval?
        var repeatCount: Int
        var directionKeys: Set<String>
        var pinchStartRadius: Double?
        var pinchTargetRadius: Double?
        var pinchStartedAt: TimeInterval?
        var pinchTickCount: Int = 0

        init(
            bindingID: UUID,
            action: ControlAction,
            contactID: Int?,
            trigger: ControlTrigger,
            currentPoint: ControlPoint?,
            nextDeadline: TimeInterval?,
            repeatCount: Int,
            directionKeys: Set<String> = [],
            pinchStartRadius: Double? = nil,
            pinchTargetRadius: Double? = nil,
            pinchStartedAt: TimeInterval? = nil
        ) {
            self.bindingID = bindingID
            self.action = action
            self.contactID = contactID
            self.trigger = trigger
            self.currentPoint = currentPoint
            self.nextDeadline = nextDeadline
            self.repeatCount = repeatCount
            self.directionKeys = directionKeys
            self.pinchStartRadius = pinchStartRadius
            self.pinchTargetRadius = pinchTargetRadius
            self.pinchStartedAt = pinchStartedAt
        }
    }

    private let profile: ControlProfile
    private let preferredContactIDs: [UUID: Int]
    private var contactIDs: [UUID: Int] = [:]
    private var contactAllocator: ControlContactAllocator
    private let maximumActiveContacts: Int
    private let displayMetrics: ControlDisplayMetrics
    private var activeBindings: [UUID: ActiveBinding] = [:]
    private var activeContacts: [Int: ControlContact] = [:]
    private var activeKeys: Set<String> = []
    private var pointerBindings: [ControlMouseButton: UUID] = [:]
    private var pinchOwner: PinchOwner?
    private var nativePinchRadius: Double?
    private var lastTime: TimeInterval = 0
    private var pendingFailure: ControlPlanFailure?

    public init(
        profile: ControlProfile,
        maximumActiveContacts: Int = ControlContactAllocator.defaultMaximumActiveContacts,
        guestDisplaySize: ControlDisplayMetrics = .normalized,
        assignedContactIDs: [UUID: Int] = [:]
    ) throws {
        let validatedProfile = try profile.validated()
        self.profile = validatedProfile
        let allocator = try ControlContactAllocator(
            validatingMaximumActiveContacts: maximumActiveContacts
        )
        self.maximumActiveContacts = allocator.maximumActiveContacts
        let mappingBindings = validatedProfile.bindings.filter {
            $0.isEnabled && $0.action.requiresMappingContact
        }
        let persistedContactIDs: [UUID: Int] = Dictionary(
            uniqueKeysWithValues: mappingBindings.compactMap { binding in
                guard let contactID = binding.contactID else { return nil }
                return (binding.id, contactID)
            }
        )
        // The host coordinator is the owner of physical slots when the
        // planner shares a device with manual input and macro playback.  Use
        // its complete assignment when supplied; falling back to the
        // persisted/profile preference remains correct for core-only callers
        // that do not have a host coordinator.
        self.preferredContactIDs = mappingBindings.reduce(into: persistedContactIDs) { result, binding in
            if let assigned = assignedContactIDs[binding.id] {
                result[binding.id] = assigned
            }
        }
        self.contactAllocator = allocator
        self.displayMetrics = guestDisplaySize
        self.pinchOwner = nil
        self.nativePinchRadius = nil
    }

    public var activeContactIDs: [Int] { activeContacts.keys.sorted() }
    public var activeGuestKeys: [String] { activeKeys.sorted() }
    public var isIdle: Bool { activeBindings.isEmpty && activeContacts.isEmpty && activeKeys.isEmpty && pinchOwner == nil }

    /// Returns the active physical slot for a binding. A slot is stable from
    /// activation until release; inactive mappings do not reserve all ten
    /// mapping IDs, so a macro can use a free slot while controls are idle.
    public func physicalContactID(for bindingID: UUID) -> Int? {
        contactIDs[bindingID]
    }

    public var contactAllocations: [ControlContactOwner: Int] {
        contactAllocator.owners
    }

    public var backendMaximumActiveContacts: Int {
        maximumActiveContacts
    }

    private struct StateSnapshot: Sendable {
        let activeBindings: [UUID: ActiveBinding]
        let activeContacts: [Int: ControlContact]
        let contactIDs: [UUID: Int]
        let activeKeys: Set<String>
        let pointerBindings: [ControlMouseButton: UUID]
        let contactAllocator: ControlContactAllocator
        let pinchOwner: PinchOwner?
        let nativePinchRadius: Double?
    }

    private func snapshot() -> StateSnapshot {
        StateSnapshot(
            activeBindings: activeBindings,
            activeContacts: activeContacts,
            contactIDs: contactIDs,
            activeKeys: activeKeys,
            pointerBindings: pointerBindings,
            contactAllocator: contactAllocator,
            pinchOwner: pinchOwner,
            nativePinchRadius: nativePinchRadius
        )
    }

    private mutating func restore(_ snapshot: StateSnapshot) {
        activeBindings = snapshot.activeBindings
        activeContacts = snapshot.activeContacts
        contactIDs = snapshot.contactIDs
        activeKeys = snapshot.activeKeys
        pointerBindings = snapshot.pointerBindings
        contactAllocator = snapshot.contactAllocator
        pinchOwner = snapshot.pinchOwner
        nativePinchRadius = snapshot.nativePinchRadius
        pendingFailure = nil
    }

    private mutating func setFailure(_ failure: ControlPlanFailure) {
        if pendingFailure == nil { pendingFailure = failure }
    }

    private mutating func acquireContact(for binding: ControlBinding) -> Int? {
        guard binding.action.requiresMappingContact else { return nil }
        if let existing = contactIDs[binding.id] { return existing }
        // A profile may contain more bindings than the guest can hold at one
        // time. Reject the activation as a negotiated backend-capacity
        // failure before allocating a physical slot; inactive mappings stay
        // valid and can be activated sequentially later.
        if activeContacts.count >= maximumActiveContacts {
            setFailure(
                .contactCapacityExceeded(
                    requested: activeContacts.count + 1,
                    maximum: maximumActiveContacts
                )
            )
            return nil
        }
        let owner = ControlContactOwner.mapping(binding.id)
        let preferredRange = preferredContactIDs[binding.id].map { $0...$0 }
            ?? ControlContactID.mappingRange
        guard let id = contactAllocator.acquire(owner: owner, preferredRange: preferredRange) else {
            setFailure(.contactSlotUnavailable(owner))
            return nil
        }
        contactIDs[binding.id] = id
        return id
    }

    private mutating func releaseContact(for bindingID: UUID) {
        contactAllocator.release(owner: .mapping(bindingID))
        contactIDs.removeValue(forKey: bindingID)
    }

    /// Reject a command batch atomically when it would exceed the negotiated
    /// backend capacity. No partial touch-down is sent and the planner stays
    /// ready for a later key-up or cancellation.
    private mutating func validated(_ plan: ControlPlan, restoring snapshot: StateSnapshot) -> ControlPlan {
        if let failure = plan.failure {
            restore(snapshot)
            // A failed event must not cancel a deadline owned by a binding
            // that was already active before the event.  Recompute it from
            // the restored state so host schedulers can keep the timed
            // action alive even though the failure plan has no commands.
            return ControlPlan(
                commands: plan.commands,
                nextDeadline: nextDeadline(),
                failure: failure,
                consumed: plan.consumed
            )
        }
        for command in plan.commands {
            guard case .touchFrame(let active, _) = command else { continue }
            let requested = Set(active.map(\.identifier)).count
            guard requested <= maximumActiveContacts else {
                restore(snapshot)
                return ControlPlan(
                    failure: .contactCapacityExceeded(
                        requested: requested,
                        maximum: maximumActiveContacts
                    ),
                    consumed: plan.consumed
                )
            }
        }
        return plan
    }

    public mutating func step(_ event: ControlInputEvent, at requestedTime: TimeInterval) -> ControlPlan {
        let state = snapshot()
        pendingFailure = nil
        let now = max(lastTime, requestedTime.isFinite ? requestedTime : lastTime)
        lastTime = now
        let plan: ControlPlan
        switch event {
        case .keyDown(let key):
            plan = handleKeyDown(normalizedKey(key), at: now)
        case .keyUp(let key):
            plan = handleKeyUp(normalizedKey(key), at: now)
        case .pointerDown(let button, let point):
            plan = handlePointerDown(button, at: point, now: now)
        case .relativePointerDown(let button):
            plan = handleRelativePointerDown(button, now: now)
        case .pointerMove(let delta):
            plan = handlePointerMove(delta, now: now)
        case .joystickVector(let bindingID, let vector):
            plan = handleJoystickVector(bindingID: bindingID, vector: vector, now: now)
        case .bindingDown(let bindingID, let direction):
            plan = handleBindingDown(bindingID: bindingID, direction: direction, now: now)
        case .bindingUp(let bindingID):
            plan = handleBindingUp(bindingID: bindingID, now: now)
        case .pointerUp(let button, let point):
            plan = handlePointerUp(button, at: point, now: now)
        case .scroll(let point, let deltaX, let deltaY):
            plan = handleScroll(at: point, deltaX: deltaX, deltaY: deltaY)
        case .pinch(let center, let radius, let phase):
            plan = handlePinch(center: center, radius: radius, phase: phase, now: now)
        case .nativePinch(let center, let magnification, let phase):
            plan = handleNativePinch(center: center, magnification: magnification, phase: phase, now: now)
        case .cancel:
            plan = cancelAll()
        }
        // A failed profile-owned event is still consumed.  In particular, a
        // mouse-bound pinch that collides with a native pair must not fall
        // through to Android's raw pointer path and replace IDs 2/3.  The
        // host can present the typed failure while keeping the input route
        // exclusive for this event.
        let result = pendingFailure.map { ControlPlan(failure: $0, consumed: true) } ?? plan
        pendingFailure = nil
        return validated(result, restoring: state)
    }

    /// Advances repeat and timed-swipe state without sampling a frame. The
    /// caller controls when this is invoked using `ControlPlan.nextDeadline`.
    public mutating func advance(to requestedTime: TimeInterval) -> ControlPlan {
        let state = snapshot()
        pendingFailure = nil
        let now = max(lastTime, requestedTime.isFinite ? requestedTime : lastTime)
        lastTime = now
        var commands: [ControlCommand] = []
        for binding in profile.bindings where binding.isEnabled {
            guard var active = activeBindings[binding.id], var deadline = active.nextDeadline else { continue }
            switch active.action {
            case .repeatTap(let point, let count, let interval):
                var emitted = 0
                while now >= deadline && active.repeatCount < count && emitted < count {
                    guard let id = acquireContact(for: binding) else { break }
                    commands.append(contentsOf: tapCommands(point: point, identifier: id))
                    releaseContact(for: binding.id)
                    active.repeatCount += 1
                    emitted += 1
                    deadline += interval
                }
                if active.repeatCount >= count {
                    active.nextDeadline = nil
                } else {
                    active.nextDeadline = deadline
                }
                activeBindings[binding.id] = active
            case .swipe(_, let to, _):
                guard now >= deadline else { continue }
                if let id = active.contactID {
                    commands.append(contentsOf: moveAndRelease(id: id, to: to))
                }
                activeBindings.removeValue(forKey: binding.id)
                releaseContact(for: binding.id)
            case .pinch(let center, _, _):
                guard now >= deadline,
                      let startRadius = active.pinchStartRadius,
                      let targetRadius = active.pinchTargetRadius,
                      let startedAt = active.pinchStartedAt else { continue }
                let end = startedAt + Self.profilePinchDuration
                let elapsed = max(0, now - startedAt)
                // Compare the same absolute endpoint used by the scheduler;
                // dividing subtracted uptime can round just below one.
                let completed = now >= end
                let progress = min(1, max(0, elapsed / Self.profilePinchDuration))
                let radius = completed
                    ? targetRadius
                    : startRadius + (targetRadius - startRadius) * progress
                let first = pinchPoint(center: center, radius: radius, side: -1)
                let second = pinchPoint(center: center, radius: radius, side: 1)
                activeContacts[ControlContactID.pinchFirst] = ControlContact(
                    identifier: ControlContactID.pinchFirst,
                    point: first,
                    pressure: 1
                )
                activeContacts[ControlContactID.pinchSecond] = ControlContact(
                    identifier: ControlContactID.pinchSecond,
                    point: second,
                    pressure: 1
                )
                commands.append(
                    .touchFrame(
                        active: activeContacts.values.sorted { $0.identifier < $1.identifier },
                        released: []
                    )
                )
                if completed {
                    active.nextDeadline = nil
                } else {
                    active.pinchTickCount += 1
                    let anchored = min(
                        end,
                        startedAt + Double(active.pinchTickCount + 1) * Self.profilePinchTick
                    )
                    // Anchor ordinary ticks to their start to avoid cumulative
                    // uptime rounding. A late callback skips missed samples.
                    let candidate = anchored > now
                        ? anchored
                        : min(end, now + Self.profilePinchTick)
                    active.nextDeadline = candidate > now ? candidate : end
                }
                activeBindings[binding.id] = active
            default:
                break
            }
        }
        let plan = pendingFailure.map { ControlPlan(failure: $0) }
            ?? ControlPlan(commands: commands, nextDeadline: nextDeadline())
        pendingFailure = nil
        return validated(
            plan,
            restoring: state
        )
    }

    public mutating func cancelAll() -> ControlPlan {
        let releases = activeContacts.values.sorted { $0.identifier < $1.identifier }.map {
            ControlContact(identifier: $0.identifier, point: $0.point, pressure: 0)
        }
        let commands = releases.isEmpty ? [] : [ControlCommand.touchFrame(active: [], released: releases)]
        let keyReleases = activeKeys.sorted().map(ControlCommand.keyUp)
        activeContacts.removeAll()
        activeBindings.removeAll()
        activeKeys.removeAll()
        pointerBindings.removeAll()
        pinchOwner = nil
        nativePinchRadius = nil
        contactIDs.removeAll()
        contactAllocator.reset()
        return ControlPlan(commands: commands + keyReleases, nextDeadline: nil)
    }

    private mutating func handleKeyDown(_ key: String, at now: TimeInterval) -> ControlPlan {
        guard !key.isEmpty else { return ControlPlan() }
        var commands: [ControlCommand] = []
        for binding in profile.bindings where binding.isEnabled {
            guard binding.inputSource == nil else { continue }
            switch binding.trigger {
            case .key(let trigger):
                guard normalizedKey(trigger) == key,
                      activeBindings[binding.id] == nil else { continue }
                commands.append(contentsOf: activate(binding, at: now))
            case .directionalKeys(let group):
                guard group.keys.contains(key) else { continue }
                if let active = activeBindings[binding.id] {
                    guard !active.directionKeys.contains(key) else { continue }
                    var keys = active.directionKeys
                    keys.insert(key)
                    commands.append(contentsOf: updateDirectionalContact(
                        binding,
                        active: active,
                        directionKeys: keys
                    ))
                } else {
                    commands.append(contentsOf: activate(
                        binding,
                        at: now,
                        directionKeys: [key]
                    ))
                }
            case .mouseButton:
                continue
            case .scroll, .pinch:
                continue
            }
        }
        return ControlPlan(commands: commands, nextDeadline: nextDeadline())
    }

    private mutating func handleKeyUp(_ key: String, at now: TimeInterval) -> ControlPlan {
        guard !key.isEmpty else { return ControlPlan() }
        var commands: [ControlCommand] = []
        for binding in profile.bindings where binding.isEnabled {
            guard binding.inputSource == nil else { continue }
            switch binding.trigger {
            case .key(let trigger):
                guard normalizedKey(trigger) == key,
                      let active = activeBindings[binding.id] else { continue }
                commands.append(contentsOf: deactivate(binding, active: active, now: now))
            case .directionalKeys(let group):
                guard group.keys.contains(key),
                      let active = activeBindings[binding.id],
                      active.directionKeys.contains(key) else { continue }
                var keys = active.directionKeys
                keys.remove(key)
                if keys.isEmpty {
                    commands.append(contentsOf: deactivate(binding, active: active, now: now))
                } else {
                    commands.append(contentsOf: updateDirectionalContact(
                        binding,
                        active: active,
                        directionKeys: keys
                    ))
                }
            case .mouseButton:
                continue
            case .scroll, .pinch:
                continue
            }
        }
        return ControlPlan(commands: commands, nextDeadline: nextDeadline())
    }

    private mutating func handlePointerDown(_ button: ControlMouseButton, at point: ControlPoint, now: TimeInterval) -> ControlPlan {
        var commands: [ControlCommand] = []
        for binding in profile.bindings where binding.isEnabled {
            guard case .mouseButton(let trigger) = binding.trigger,
                  trigger == button,
                  pointerBindings[button] == nil else { continue }
            let generated = activate(binding, at: now, pointer: point)
            if pendingFailure == nil {
                pointerBindings[button] = binding.id
            }
            commands.append(contentsOf: generated)
        }
        return ControlPlan(commands: commands, nextDeadline: nextDeadline())
    }

    private mutating func handleRelativePointerDown(_ button: ControlMouseButton, now: TimeInterval) -> ControlPlan {
        var commands: [ControlCommand] = []
        for binding in profile.bindings where binding.isEnabled {
            guard case .mouseButton(let trigger) = binding.trigger,
                  trigger == button,
                  pointerBindings[button] == nil else { continue }
            // No host point is available on this event by design. For Aim,
            // `activate` therefore selects the profile's configured center;
            // aimedSkill already has the same anchor semantics.
            let generated = activate(binding, at: now)
            if pendingFailure == nil {
                pointerBindings[button] = binding.id
            }
            commands.append(contentsOf: generated)
        }
        return ControlPlan(commands: commands, nextDeadline: nextDeadline())
    }

    private mutating func handlePointerMove(_ delta: ControlVector, now: TimeInterval) -> ControlPlan {
        var commands: [ControlCommand] = []
        for binding in profile.bindings where binding.isEnabled {
            guard let active = activeBindings[binding.id],
                  let id = active.contactID,
                  let current = active.currentPoint else { continue }
            let center: ControlPoint
            let radius: Double
            let sensitivity: Double
            switch binding.action {
            case .aim(let configuredCenter, let configuredRadius, let configuredSensitivity):
                center = configuredCenter
                radius = configuredRadius
                sensitivity = configuredSensitivity
            case .aimedSkill(let configuredCenter, let configuredRadius, let configuredSensitivity):
                center = configuredCenter
                radius = configuredRadius
                sensitivity = configuredSensitivity
            default:
                continue
            }
            let normalizedDelta = normalizedCoordinateDelta(delta)
            let next = clampedPoint(
                x: current.x + normalizedDelta.x * sensitivity,
                y: current.y + normalizedDelta.y * sensitivity,
                around: center,
                radius: radius
            )
            let contact = ControlContact(identifier: id, point: next, pressure: 1)
            activeContacts[id] = contact
            var updated = active
            updated.currentPoint = next
            activeBindings[binding.id] = updated
            commands.append(.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: []))
        }
        return ControlPlan(commands: commands, nextDeadline: nextDeadline())
    }

    private mutating func handleJoystickVector(
        bindingID: UUID,
        vector: ControlVector,
        now: TimeInterval
    ) -> ControlPlan {
        guard vector.x.isFinite, vector.y.isFinite,
              abs(vector.x) <= 1, abs(vector.y) <= 1,
              let binding = profile.bindings.first(where: { $0.id == bindingID && $0.isEnabled }),
              let active = activeBindings[bindingID],
              let id = active.contactID else {
            return ControlPlan()
        }
        let center: ControlPoint
        let radius: Double
        switch binding.action {
        case .dpad(let configuredCenter, let configuredRadius, _),
             .joystick(let configuredCenter, let configuredRadius, _),
             .directionalDpad(let configuredCenter, let configuredRadius),
             .directionalJoystick(let configuredCenter, let configuredRadius),
             .aim(let configuredCenter, let configuredRadius, _),
             .aimedSkill(let configuredCenter, let configuredRadius, _):
            center = configuredCenter
            radius = configuredRadius
        default:
            return ControlPlan()
        }
        let point = point(for: vector, center: center, radius: radius)
        let contact = ControlContact(identifier: id, point: point, pressure: 1)
        activeContacts[id] = contact
        var updated = active
        updated.currentPoint = point
        activeBindings[bindingID] = updated
        _ = now // Keep the event signature aligned with other time-aware handlers.
        return ControlPlan(
            commands: [
                .touchFrame(
                    active: activeContacts.values.sorted { $0.identifier < $1.identifier },
                    released: []
                )
            ],
            nextDeadline: nextDeadline()
        )
    }

    private mutating func handleBindingDown(
        bindingID: UUID,
        direction: ControlVector?,
        now: TimeInterval
    ) -> ControlPlan {
        guard let binding = profile.bindings.first(where: { $0.id == bindingID && $0.isEnabled }),
              activeBindings[bindingID] == nil else {
            return ControlPlan()
        }
        if let direction,
           (abs(direction.x) > 1 || abs(direction.y) > 1 || !direction.x.isFinite || !direction.y.isFinite) {
            return ControlPlan()
        }
        return ControlPlan(
            commands: activate(binding, at: now, directionOverride: direction),
            nextDeadline: nextDeadline()
        )
    }

    private mutating func handleBindingUp(bindingID: UUID, now: TimeInterval) -> ControlPlan {
        guard let binding = profile.bindings.first(where: { $0.id == bindingID }),
              let active = activeBindings[bindingID] else {
            return ControlPlan()
        }
        return ControlPlan(
            commands: deactivate(binding, active: active, now: now),
            nextDeadline: nextDeadline()
        )
    }

    private mutating func handlePointerUp(_ button: ControlMouseButton, at point: ControlPoint?, now: TimeInterval) -> ControlPlan {
        guard let bindingID = pointerBindings.removeValue(forKey: button),
              let binding = profile.bindings.first(where: { $0.id == bindingID }),
              let active = activeBindings[bindingID] else { return ControlPlan() }
        return ControlPlan(commands: deactivate(binding, active: active, now: now), nextDeadline: nextDeadline())
    }

    private func nativeScrollBinding() -> ControlBinding? {
        profile.bindings.first { binding in
            binding.isEnabled && binding.trigger == .scroll
        }
    }

    private mutating func handleScroll(
        at eventPoint: ControlPoint,
        deltaX: Double,
        deltaY: Double
    ) -> ControlPlan {
        guard let binding = nativeScrollBinding() else {
            guard deltaX.isFinite, deltaY.isFinite else { return ControlPlan() }
            // Keep the direct core gesture behavior for callers without a
            // native trigger. The host uses `consumed` to select its raw
            // fallback, so this command is intentionally not sent twice.
            return ControlPlan(commands: [.scroll(at: eventPoint, deltaX: deltaX, deltaY: deltaY)])
        }
        guard deltaX.isFinite, deltaY.isFinite,
              case .scroll(let anchor, _, _) = binding.action else {
            return ControlPlan(consumed: true)
        }
        // Native scroll input uses the marker configured in the profile. The
        // event's point remains useful only to the unbound raw fallback.
        return ControlPlan(
            commands: [.scroll(at: anchor, deltaX: deltaX, deltaY: deltaY)],
            consumed: true
        )
    }

    /// The two reserved pinch IDs are a single admission unit. A native,
    /// profile-bound, or synthetic pinch may own them, but no second path may
    /// replace either contact while the first gesture is live.
    private mutating func reservePinchContacts(for owner: PinchOwner) -> Bool {
        guard pinchOwner == nil,
              activeContacts[ControlContactID.pinchFirst] == nil,
              activeContacts[ControlContactID.pinchSecond] == nil else {
            setFailure(.contactSlotUnavailable(.pinchFirst))
            return false
        }
        let requested = activeContacts.count + 2
        guard requested <= maximumActiveContacts else {
            setFailure(.contactCapacityExceeded(requested: requested, maximum: maximumActiveContacts))
            return false
        }
        pinchOwner = owner
        return true
    }

    private mutating func handlePinch(center: ControlPoint, radius: Double, phase: ControlGesturePhase, now: TimeInterval) -> ControlPlan {
        let safeRadius = min(0.2, max(0.02, radius.isFinite ? radius : 0.08))
        let first = pinchPoint(center: center, radius: safeRadius, side: -1)
        let second = pinchPoint(center: center, radius: safeRadius, side: 1)
        _ = now
        switch phase {
        case .began:
            guard reservePinchContacts(for: .synthetic) else {
                return ControlPlan(consumed: true)
            }
            let firstContact = ControlContact(identifier: ControlContactID.pinchFirst, point: first, pressure: 1)
            let secondContact = ControlContact(identifier: ControlContactID.pinchSecond, point: second, pressure: 1)
            activeContacts[ControlContactID.pinchFirst] = firstContact
            activeContacts[ControlContactID.pinchSecond] = secondContact
            return ControlPlan(
                commands: [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [])],
                nextDeadline: nextDeadline(),
                consumed: true
            )
        case .changed:
            guard pinchOwner == .synthetic,
                  activeContacts[ControlContactID.pinchFirst] != nil,
                  activeContacts[ControlContactID.pinchSecond] != nil else {
                return ControlPlan(consumed: true)
            }
            activeContacts[ControlContactID.pinchFirst] = ControlContact(identifier: ControlContactID.pinchFirst, point: first, pressure: 1)
            activeContacts[ControlContactID.pinchSecond] = ControlContact(identifier: ControlContactID.pinchSecond, point: second, pressure: 1)
            return ControlPlan(
                commands: [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [])],
                nextDeadline: nextDeadline(),
                consumed: true
            )
        case .ended, .cancelled:
            guard pinchOwner == .synthetic else {
                return ControlPlan(consumed: true)
            }
            let released = [ControlContactID.pinchFirst, ControlContactID.pinchSecond].compactMap {
                activeContacts.removeValue(forKey: $0).map {
                    ControlContact(identifier: $0.identifier, point: $0.point, pressure: 0)
                }
            }
            pinchOwner = nil
            guard !released.isEmpty else { return ControlPlan(consumed: true) }
            return ControlPlan(
                commands: [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: released)],
                nextDeadline: nextDeadline(),
                consumed: true
            )
        }
    }

    private mutating func handleNativePinch(
        center eventCenter: ControlPoint,
        magnification: Double,
        phase: ControlGesturePhase,
        now: TimeInterval
    ) -> ControlPlan {
        guard let binding = profile.bindings.first(where: { binding in
            binding.isEnabled && binding.trigger == .pinch
        }), case .pinch(let configuredCenter, let configuredRadius, _) = binding.action else {
            return ControlPlan()
        }
        _ = eventCenter
        _ = now

        switch phase {
        case .began:
            guard reservePinchContacts(for: .native(binding.id)) else {
                return ControlPlan(consumed: true)
            }
            let safeRadius = min(0.25, max(0.01, configuredRadius))
            let first = pinchPoint(center: configuredCenter, radius: safeRadius, side: -1)
            let second = pinchPoint(center: configuredCenter, radius: safeRadius, side: 1)
            activeContacts[ControlContactID.pinchFirst] = ControlContact(identifier: ControlContactID.pinchFirst, point: first, pressure: 1)
            activeContacts[ControlContactID.pinchSecond] = ControlContact(identifier: ControlContactID.pinchSecond, point: second, pressure: 1)
            activeBindings[binding.id] = ActiveBinding(
                bindingID: binding.id,
                action: binding.action,
                contactID: nil,
                trigger: binding.trigger,
                currentPoint: nil,
                nextDeadline: nil,
                repeatCount: 0
            )
            nativePinchRadius = safeRadius
            return ControlPlan(
                commands: [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [])],
                consumed: true
            )

        case .changed:
            guard pinchOwner == .native(binding.id),
                  let currentRadius = nativePinchRadius else {
                return ControlPlan(consumed: true)
            }
            let delta = magnification.isFinite ? min(4, max(-0.9, magnification)) : 0
            let nextRadius = min(0.25, max(0.01, currentRadius * (1 + delta)))
            let first = pinchPoint(center: configuredCenter, radius: nextRadius, side: -1)
            let second = pinchPoint(center: configuredCenter, radius: nextRadius, side: 1)
            activeContacts[ControlContactID.pinchFirst] = ControlContact(identifier: ControlContactID.pinchFirst, point: first, pressure: 1)
            activeContacts[ControlContactID.pinchSecond] = ControlContact(identifier: ControlContactID.pinchSecond, point: second, pressure: 1)
            nativePinchRadius = nextRadius
            return ControlPlan(
                commands: [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [])],
                consumed: true
            )

        case .ended, .cancelled:
            guard pinchOwner == .native(binding.id) else {
                return ControlPlan(consumed: true)
            }
            let released = [ControlContactID.pinchFirst, ControlContactID.pinchSecond].compactMap {
                activeContacts.removeValue(forKey: $0).map {
                    ControlContact(identifier: $0.identifier, point: $0.point, pressure: 0)
                }
            }
            activeBindings.removeValue(forKey: binding.id)
            pinchOwner = nil
            nativePinchRadius = nil
            guard !released.isEmpty else { return ControlPlan(consumed: true) }
            return ControlPlan(
                commands: [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: released)],
                consumed: true
            )
        }
    }

    private func directionalVector(
        for binding: ControlBinding,
        activeKeys: Set<String>
    ) -> ControlVector? {
        guard case .directionalKeys(let group) = binding.trigger else { return nil }
        return group.vector(for: activeKeys)
    }

    private mutating func updateDirectionalContact(
        _ binding: ControlBinding,
        active: ActiveBinding,
        directionKeys: Set<String>
    ) -> [ControlCommand] {
        guard let id = active.contactID,
              let direction = directionalVector(for: binding, activeKeys: directionKeys) else {
            return []
        }
        let center: ControlPoint
        let radius: Double
        switch binding.action {
        case .dpad(let configuredCenter, let configuredRadius, _),
             .joystick(let configuredCenter, let configuredRadius, _),
             .directionalDpad(let configuredCenter, let configuredRadius),
             .directionalJoystick(let configuredCenter, let configuredRadius):
            center = configuredCenter
            radius = configuredRadius
        default:
            return []
        }
        let point = point(for: direction, center: center, radius: radius)
        activeContacts[id] = ControlContact(identifier: id, point: point, pressure: 1)
        var updated = active
        updated.currentPoint = point
        updated.directionKeys = directionKeys
        activeBindings[binding.id] = updated
        return [
            .touchFrame(
                active: activeContacts.values.sorted { $0.identifier < $1.identifier },
                released: []
            )
        ]
    }

    private mutating func activate(
        _ binding: ControlBinding,
        at now: TimeInterval,
        pointer: ControlPoint? = nil,
        directionKeys: Set<String> = [],
        directionOverride: ControlVector? = nil
    ) -> [ControlCommand] {
        switch binding.action {
        case .tap(let point):
            guard let id = acquireContact(for: binding) else { return [] }
            let commands = tapCommands(point: point, identifier: id)
            releaseContact(for: binding.id)
            return commands
        case .repeatTap(let point, let count, let interval):
            guard let id = acquireContact(for: binding) else { return [] }
            let commands = tapCommands(point: point, identifier: id)
            releaseContact(for: binding.id)
            activeBindings[binding.id] = ActiveBinding(bindingID: binding.id, action: binding.action, contactID: nil, trigger: binding.trigger, currentPoint: nil, nextDeadline: count > 1 ? now + interval : nil, repeatCount: 1)
            return commands
        case .swipe(let from, _, let duration):
            guard let id = acquireContact(for: binding) else { return [] }
            let contact = ControlContact(identifier: id, point: from, pressure: 1)
            activeContacts[id] = contact
            activeBindings[binding.id] = ActiveBinding(bindingID: binding.id, action: binding.action, contactID: id, trigger: binding.trigger, currentPoint: from, nextDeadline: now + duration, repeatCount: 0)
            return [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [])]
        case .hold(let point), .skill(let point):
            guard let id = acquireContact(for: binding) else { return [] }
            return activateContact(binding, id: id, point: point)
        case .dpad(let center, let radius, let direction), .joystick(let center, let radius, let direction):
            guard let id = acquireContact(for: binding) else { return [] }
            let activeDirection = directionOverride
                ?? directionalVector(for: binding, activeKeys: directionKeys)
                ?? direction
            let offset = normalizedCoordinateOffset(activeDirection, shortEdgeRadius: radius)
            let point = clampedPoint(x: center.x + offset.x, y: center.y + offset.y, around: center, radius: radius)
            return activateContact(binding, id: id, point: point, directionKeys: directionKeys)
        case .directionalDpad(let center, let radius), .directionalJoystick(let center, let radius):
            guard let id = acquireContact(for: binding),
                  let direction = directionOverride ?? directionalVector(for: binding, activeKeys: directionKeys) else {
                return []
            }
            let offset = normalizedCoordinateOffset(direction, shortEdgeRadius: radius)
            let point = clampedPoint(x: center.x + offset.x, y: center.y + offset.y, around: center, radius: radius)
            return activateContact(binding, id: id, point: point, directionKeys: directionKeys)
        case .aim(let center, let radius, _):
            guard let id = acquireContact(for: binding) else { return [] }
            let inputPoint = pointer ?? center
            let point = clampedPoint(x: inputPoint.x, y: inputPoint.y, around: center, radius: radius)
            return activateContact(binding, id: id, point: point)
        case .aimedSkill(let center, let radius, _):
            guard let id = acquireContact(for: binding) else { return [] }
            let point = clampedPoint(x: center.x, y: center.y, around: center, radius: radius)
            return activateContact(binding, id: id, point: point)
        case .scroll(let point, let deltaX, let deltaY):
            return [.scroll(at: point, deltaX: deltaX, deltaY: deltaY)]
        case .pinch(let center, let radius, let scale):
            guard reservePinchContacts(for: .binding(binding.id)) else { return [] }
            let startRadius = min(0.2, max(0.02, radius))
            let targetRadius = min(0.2, max(0.02, radius * scale))
            let first = pinchPoint(center: center, radius: startRadius, side: -1)
            let second = pinchPoint(center: center, radius: startRadius, side: 1)
            let firstContact = ControlContact(identifier: ControlContactID.pinchFirst, point: first, pressure: 1)
            let secondContact = ControlContact(identifier: ControlContactID.pinchSecond, point: second, pressure: 1)
            activeContacts[ControlContactID.pinchFirst] = firstContact
            activeContacts[ControlContactID.pinchSecond] = secondContact
            let needsProgression = abs(targetRadius - startRadius) > .ulpOfOne
            activeBindings[binding.id] = ActiveBinding(
                bindingID: binding.id,
                action: binding.action,
                contactID: nil,
                trigger: binding.trigger,
                currentPoint: nil,
                nextDeadline: needsProgression ? now + Self.profilePinchTick : nil,
                repeatCount: 0,
                pinchStartRadius: startRadius,
                pinchTargetRadius: targetRadius,
                pinchStartedAt: now
            )
            return [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [])]
        case .guestKey(let key):
            activeKeys.insert(key)
            activeBindings[binding.id] = ActiveBinding(
                bindingID: binding.id,
                action: binding.action,
                contactID: nil,
                trigger: binding.trigger,
                currentPoint: nil,
                nextDeadline: nil,
                repeatCount: 0
            )
            return [.keyDown(key)]
        case .systemKey(let key):
            activeBindings[binding.id] = ActiveBinding(
                bindingID: binding.id,
                action: binding.action,
                contactID: nil,
                trigger: binding.trigger,
                currentPoint: nil,
                nextDeadline: nil,
                repeatCount: 0
            )
            return [.systemKey(key)]
        }
    }

    private mutating func activateContact(
        _ binding: ControlBinding,
        id: Int,
        point: ControlPoint,
        directionKeys: Set<String> = []
    ) -> [ControlCommand] {
        let contact = ControlContact(identifier: id, point: point, pressure: 1)
        activeContacts[id] = contact
        activeBindings[binding.id] = ActiveBinding(
            bindingID: binding.id,
            action: binding.action,
            contactID: id,
            trigger: binding.trigger,
            currentPoint: point,
            nextDeadline: nil,
            repeatCount: 0,
            directionKeys: directionKeys
        )
        return [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [])]
    }

    private mutating func deactivate(_ binding: ControlBinding, active: ActiveBinding, now: TimeInterval) -> [ControlCommand] {
        activeBindings.removeValue(forKey: binding.id)
        defer { releaseContact(for: binding.id) }
        switch active.action {
        case .guestKey(let key):
            activeKeys.remove(key)
            return [.keyUp(key)]
        case .systemKey:
            return []
        case .pinch:
            let releases = [ControlContactID.pinchFirst, ControlContactID.pinchSecond].compactMap { id -> ControlContact? in
                guard let point = activeContacts.removeValue(forKey: id) else { return nil }
                return ControlContact(identifier: id, point: point.point, pressure: 0)
            }
            if case .binding(let ownerID) = pinchOwner, ownerID == binding.id {
                pinchOwner = nil
            }
            return releases.isEmpty ? [] : [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: releases)]
        case .repeatTap, .scroll:
            return []
        case .swipe(_, let to, _):
            guard let id = active.contactID else { return [] }
            return moveAndRelease(id: id, to: to)
        default:
            guard let id = active.contactID, let point = activeContacts.removeValue(forKey: id) else { return [] }
            let release = ControlContact(identifier: id, point: point.point, pressure: 0)
            return [.touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [release])]
        }
    }

    private mutating func moveAndRelease(id: Int, to point: ControlPoint) -> [ControlCommand] {
        activeContacts[id] = ControlContact(identifier: id, point: point, pressure: 1)
        let active = activeContacts.values.sorted { $0.identifier < $1.identifier }
        activeContacts.removeValue(forKey: id)
        return [
            .touchFrame(active: active, released: []),
            .touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [ControlContact(identifier: id, point: point, pressure: 0)])
        ]
    }

    private func tapCommands(point: ControlPoint, identifier: Int) -> [ControlCommand] {
        let contact = ControlContact(identifier: identifier, point: point, pressure: 1)
        return [
            .touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier } + [contact], released: []),
            .touchFrame(active: activeContacts.values.sorted { $0.identifier < $1.identifier }, released: [ControlContact(identifier: identifier, point: point, pressure: 0)])
        ]
    }

    private func nextDeadline() -> TimeInterval? {
        activeBindings.values.compactMap(\.nextDeadline).min()
    }

    private func pinchPoint(center: ControlPoint, radius: Double, side: Double) -> ControlPoint {
        let xOffset = side * radius * displayMetrics.shortEdge / displayMetrics.width
        let x = min(1, max(0, center.x + xOffset))
        return try! ControlPoint(x: x, y: center.y)
    }

    /// Converts a normalized pointer delta expressed in short-edge units into
    /// the independent normalized coordinate axes used by ControlPoint.
    private func normalizedCoordinateDelta(_ delta: ControlVector) -> (x: Double, y: Double) {
        (
            delta.x * displayMetrics.shortEdge / displayMetrics.width,
            delta.y * displayMetrics.shortEdge / displayMetrics.height
        )
    }

    /// Converts a direction and a radius expressed as a fraction of the
    /// display short edge into independently normalized coordinates.
    private func normalizedCoordinateOffset(_ direction: ControlVector, shortEdgeRadius: Double) -> (x: Double, y: Double) {
        (
            direction.x * shortEdgeRadius * displayMetrics.shortEdge / displayMetrics.width,
            direction.y * shortEdgeRadius * displayMetrics.shortEdge / displayMetrics.height
        )
    }

    private func point(
        for vector: ControlVector,
        center: ControlPoint,
        radius: Double
    ) -> ControlPoint {
        let length = hypot(vector.x, vector.y)
        let scale = length > 1 ? 1 / length : 1
        let normalized = try! ControlVector(x: vector.x * scale, y: vector.y * scale)
        let offset = normalizedCoordinateOffset(normalized, shortEdgeRadius: radius)
        return clampedPoint(
            x: center.x + offset.x,
            y: center.y + offset.y,
            around: center,
            radius: radius
        )
    }

    private func clampedPoint(x: Double, y: Double, around center: ControlPoint, radius: Double) -> ControlPoint {
        let dx = x - center.x
        let dy = y - center.y
        // ControlPoint is independently normalized, so a Euclidean distance
        // in x/y would describe an ellipse on a non-square guest. Measure
        // the candidate in physical coordinates normalized by the short edge
        // instead; the resulting bound is circular in guest pixels.
        let physicalDX = dx * displayMetrics.width / displayMetrics.shortEdge
        let physicalDY = dy * displayMetrics.height / displayMetrics.shortEdge
        let length = hypot(physicalDX, physicalDY)
        let factor = length > radius && length > 0 ? radius / length : 1
        return try! ControlPoint(
            x: min(1, max(0, center.x + dx * factor)),
            y: min(1, max(0, center.y + dy * factor))
        )
    }

    private func normalizedKey(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
