import Foundation

/// Explicit opt-in configuration for the native CAMetalDisplayLink pacing
/// diagnostic. The normal MTKView/event-driven path remains selected unless
/// this switch is present and the existing 120 FPS request is also active on
/// a screen that advertises at least 120 FPS.
struct AndroidMetalDisplayLinkConfiguration: Equatable, Sendable {
    static let environmentKey = "MEOMEOPLAYER_METAL_CAMETAL_DISPLAY_LINK"

    let enabled: Bool

    init(environment: [String: String]) {
        enabled = Self.enabled(from: environment)
    }

    static func enabled(from environment: [String: String]) -> Bool {
        switch environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }

    /// Return the pure timing values that will be passed to
    /// `CAMetalDisplayLink.preferredFrameRateRange`. The caller constructs
    /// the Core Animation value on the main thread. An absent/unsupported
    /// screen deliberately leaves the existing MTKView path untouched.
    func frameRateRange(
        requestedFramesPerSecond: Int?,
        screenMaximumFramesPerSecond: Int?
    ) -> AndroidMetalDisplayLinkFrameRateRange? {
        guard enabled,
              requestedFramesPerSecond == 120,
              let screenMaximumFramesPerSecond,
              screenMaximumFramesPerSecond >= 120 else {
            return nil
        }

        return AndroidMetalDisplayLinkFrameRateRange(
            minimum: Float(min(80, screenMaximumFramesPerSecond)),
            maximum: Float(screenMaximumFramesPerSecond),
            preferred: 120
        )
    }
}

/// Opt-in scheduler experiment for the native CAMetalDisplayLink path.
///
/// The default one-shot admission remains unchanged. When enabled, the link
/// may keep ticking while a normal IOSurface command is in flight; the
/// sequence admission below still rejects a second in-flight frame. Clear and
/// retained-redraw admissions continue to use their existing one-shot rules.
struct AndroidMetalDisplayLinkContinuousConfiguration: Equatable, Sendable {
    static let environmentKey = "MEOMEOPLAYER_METAL_DISPLAY_LINK_CONTINUOUS"

    let enabled: Bool

    init(environment: [String: String]) {
        enabled = Self.enabled(from: environment)
    }

    static func enabled(from environment: [String: String]) -> Bool {
        switch environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }
}

/// Pure pause/run policy for the display-link scheduler.
///
/// `normalAdmissionInFlight` is the only extra condition enabled by the
/// experiment. A pending sequence must still be armed explicitly, so a
/// failed callback that was paused for the bounded retry chain cannot turn
/// into a busy loop. Lifecycle clears and retained redraws remain excluded
/// while their command buffers are in flight.
struct AndroidMetalDisplayLinkSchedulerPolicy: Equatable, Sendable {
    let continuousEnabled: Bool

    init(continuousEnabled: Bool) {
        self.continuousEnabled = continuousEnabled
    }

    func shouldRun(
        callbackAllowed: Bool,
        visible: Bool,
        clearInFlight: Bool,
        retainedRedrawInFlight: Bool,
        clearArmed: Bool,
        surfaceMode: Bool,
        normalAdmissionArmed: Bool,
        normalAdmissionInFlight: Bool,
        retainedRedrawArmed: Bool
    ) -> Bool {
        guard callbackAllowed,
              visible,
              !clearInFlight,
              !retainedRedrawInFlight else {
            return false
        }

        if clearArmed {
            return true
        }

        guard surfaceMode else { return false }
        if normalAdmissionArmed || retainedRedrawArmed {
            return true
        }

        return continuousEnabled && normalAdmissionInFlight
    }
}

struct AndroidMetalDisplayLinkFrameRateRange: Equatable, Sendable {
    let minimum: Float
    let maximum: Float
    let preferred: Float
}

/// Sequence/generation admission for the opt-in display-link renderer.
///
/// The surface's existing IOSurface slots remain the ownership authority;
/// this value only prevents a display-link callback from presenting a stale
/// or already-submitted sequence. The caller protects the value with the
/// surface state lock and maps `isArmed` to the link's paused state on the
/// main run loop.
struct AndroidMetalDisplayLinkAdmission: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var visible = false
    private(set) var pendingSequence: UInt64?
    private(set) var inFlightSequence: UInt64?
    private(set) var lastSubmittedSequence: UInt64?
    private(set) var isArmed = false

    mutating func reset(generation: UInt64, visible: Bool) {
        self.generation = generation
        self.visible = visible
        pendingSequence = nil
        inFlightSequence = nil
        lastSubmittedSequence = nil
        isArmed = false
    }

    mutating func setVisible(_ visible: Bool) {
        self.visible = visible
        guard visible else {
            isArmed = false
            return
        }
        isArmed = inFlightSequence == nil && pendingSequence != nil
    }

    /// Offer the newest ready sequence. A newer sequence supersedes an older
    /// pending sequence, while equal/older sequences are rejected before any
    /// drawable or command buffer is acquired.
    @discardableResult
    mutating func offer(sequence: UInt64, generation: UInt64) -> Bool {
        guard self.generation == generation, visible else { return false }
        if let lastSubmittedSequence, sequence <= lastSubmittedSequence {
            return false
        }
        if let pendingSequence, sequence <= pendingSequence {
            return false
        }
        pendingSequence = sequence
        isArmed = inFlightSequence == nil
        return true
    }

    /// Admit exactly one new sequence for one display-link callback.
    mutating func admit(generation: UInt64) -> UInt64? {
        guard self.generation == generation,
              visible,
              inFlightSequence == nil,
              let pendingSequence else {
            return nil
        }
        self.pendingSequence = nil
        inFlightSequence = pendingSequence
        lastSubmittedSequence = pendingSequence
        isArmed = false
        return pendingSequence
    }

    /// Restore a slot when encoding failed before command-buffer submission.
    /// The caller returns the corresponding surface slot to `.ready`.
    @discardableResult
    mutating func restore(sequence: UInt64, generation: UInt64) -> Bool {
        guard self.generation == generation, inFlightSequence == sequence else {
            return false
        }
        inFlightSequence = nil
        if pendingSequence.map({ sequence > $0 }) ?? true {
            pendingSequence = sequence
        }
        if lastSubmittedSequence == sequence {
            lastSubmittedSequence = nil
        }
        isArmed = visible && pendingSequence != nil
        return true
    }

    /// Finish the command-buffer fence. A failed submitted command is removed
    /// from admission; the existing slot completion logic remains responsible
    /// for deciding whether that slot is retained or released.
    @discardableResult
    mutating func complete(
        sequence: UInt64,
        generation: UInt64,
        success: Bool
    ) -> Bool {
        guard self.generation == generation, inFlightSequence == sequence else {
            return false
        }
        inFlightSequence = nil
        if !success {
            if pendingSequence == sequence {
                pendingSequence = nil
            }
            if lastSubmittedSequence == sequence {
                lastSubmittedSequence = nil
            }
        }
        isArmed = visible && pendingSequence != nil
        return true
    }

    mutating func pauseCallbacks() {
        isArmed = false
    }

    /// Re-arm the callback source without creating a second pending offer.
    /// A bounded pre-submit retry can revisit the same restored sequence after
    /// the failed callback paused the link. `offer` must continue rejecting
    /// that duplicate sequence; this idempotent state recomputation resumes
    /// the link only when the current generation still has visible work.
    mutating func resumeCallbacks() {
        isArmed = visible && inFlightSequence == nil && pendingSequence != nil
    }

    mutating func invalidate() {
        visible = false
        pendingSequence = nil
        inFlightSequence = nil
        lastSubmittedSequence = nil
        isArmed = false
    }
}
