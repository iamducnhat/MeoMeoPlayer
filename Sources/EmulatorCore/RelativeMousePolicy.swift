import Foundation

/// The host-side mouse mode. Relative capture is an opt-in input path; the
/// other modes deliberately leave the normal AppKit pointer path untouched.
public enum RelativeMouseCaptureMode: String, Codable, Equatable, Hashable, Sendable {
    case absolute
    case relativeLocked = "relative_locked"
    case passThrough = "pass_through"

    public var capturesPointer: Bool {
        self == .relativeLocked
    }
}

/// Rotation from host content axes into guest logical axes.
/// RelativeMouseDelta uses +x to the right and +y down, matching the
/// top-left origin used by the guest control points. When the display bridge
/// has already rotated its frame into the host content axes, callers use
/// `.portrait` here and still treat an orientation change as a generation
/// boundary.
public enum RelativeMouseOrientation: String, Codable, Equatable, Hashable, Sendable {
    case portrait
    case landscapeLeft = "landscape_left"
    case portraitUpsideDown = "portrait_upside_down"
    case landscapeRight = "landscape_right"

    fileprivate func rotated(_ delta: RelativeMouseDelta) -> RelativeMouseDelta {
        switch self {
        case .portrait:
            return delta
        case .landscapeLeft:
            // A clockwise quarter turn in guest space.
            return try! RelativeMouseDelta(x: delta.y, y: -delta.x)
        case .portraitUpsideDown:
            return try! RelativeMouseDelta(x: -delta.x, y: -delta.y)
        case .landscapeRight:
            return try! RelativeMouseDelta(x: -delta.y, y: delta.x)
        }
    }
}

/// Why a capture ended. These reasons are part of the host/input contract so
/// callers can distinguish an intentional stop from a focus or geometry
/// boundary and can synthesize the matching planner cancellation.
public enum RelativeMouseReleaseReason: String, Codable, Equatable, Hashable, Sendable {
    case escape
    case focusLost = "focus_lost"
    case windowClosed = "window_closed"
    case stopped
    case editorActivated = "editor_activated"
    case orientationChanged = "orientation_changed"
    case geometryChanged = "geometry_changed"
    case disabled
    case associationFailed = "association_failed"
}

public enum RelativeMouseIgnoreReason: String, Codable, Equatable, Hashable, Sendable {
    case userOptInRequired = "user_opt_in_required"
    case notFocused = "not_focused"
    case unsupportedMode = "unsupported_mode"
    case alreadyCaptured = "already_captured"
    case notCaptured = "not_captured"
    case staleEpoch = "stale_epoch"
    case deadzone
    case invalidDelta = "invalid_delta"
}

public enum RelativeMouseValidationError: LocalizedError, Equatable, Sendable {
    case invalidGeometry(width: Double, height: Double, backingScale: Double)
    case invalidPolicy(sensitivity: Double, deadzone: Double)
    case invalidDelta(x: Double, y: Double)

    public var errorDescription: String? {
        switch self {
        case .invalidGeometry(let width, let height, let backingScale):
            return "Relative mouse geometry must have finite positive width, height, and backing scale (received \(width) × \(height) at \(backingScale))."
        case .invalidPolicy(let sensitivity, let deadzone):
            return "Relative mouse sensitivity must be 0.01…8 and deadzone must be 0…1 (received sensitivity \(sensitivity), deadzone \(deadzone))."
        case .invalidDelta(let x, let y):
            return "Relative mouse deltas must be finite (received \(x), \(y))."
        }
    }
}

/// A physical mouse movement in host content points. The geometry converts it
/// to backing pixels before applying orientation and sensitivity. Keeping this
/// type separate from ControlVector prevents raw AppKit deltas from being
/// mistaken for already-normalized guest input.
public struct RelativeMouseDelta: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite else {
            throw RelativeMouseValidationError.invalidDelta(x: x, y: y)
        }
        self.x = x
        self.y = y
    }

    public static let zero = try! RelativeMouseDelta(x: 0, y: 0)

    public var magnitude: Double { hypot(x, y) }
}

/// Runtime geometry for relative input. Width and height are the content
/// surface's AppKit points; backingScale converts the incoming NSEvent delta
/// into backing pixels. The policy then normalizes by the content short edge,
/// matching ControlPlanner's short-edge delta contract.
public struct RelativeMouseGeometry: Codable, Equatable, Hashable, Sendable {
    public let width: Double
    public let height: Double
    public let backingScale: Double
    public let orientation: RelativeMouseOrientation

    public init(
        width: Double,
        height: Double,
        backingScale: Double = 1,
        orientation: RelativeMouseOrientation = .portrait
    ) throws {
        guard width.isFinite, height.isFinite, backingScale.isFinite,
              width > 0, height > 0, backingScale > 0,
              (width * backingScale).isFinite,
              (height * backingScale).isFinite else {
            throw RelativeMouseValidationError.invalidGeometry(
                width: width,
                height: height,
                backingScale: backingScale
            )
        }
        self.width = width
        self.height = height
        self.backingScale = backingScale
        self.orientation = orientation
    }

    public var backingWidth: Double { width * backingScale }
    public var backingHeight: Double { height * backingScale }
    public var shortEdge: Double { min(backingWidth, backingHeight) }

    fileprivate func backingDelta(for delta: RelativeMouseDelta) -> RelativeMouseDelta? {
        try? RelativeMouseDelta(
            x: delta.x * backingScale,
            y: delta.y * backingScale
        )
    }
}

/// Pure mapping policy for a relative pointer sample. The output is a
/// short-edge-normalized ControlVector, exactly the input representation used
/// by ControlPlanner's `.pointerMove(delta:)` event.
public struct RelativeMousePolicy: Codable, Equatable, Hashable, Sendable {
    public let mode: RelativeMouseCaptureMode
    public let sensitivity: Double
    /// Radial deadzone as a fraction of the geometry's backing short edge.
    public let deadzone: Double

    public init(
        mode: RelativeMouseCaptureMode = .relativeLocked,
        sensitivity: Double = 1,
        deadzone: Double = 0
    ) throws {
        guard sensitivity.isFinite, (0.01...8).contains(sensitivity),
              deadzone.isFinite, (0...1).contains(deadzone) else {
            throw RelativeMouseValidationError.invalidPolicy(
                sensitivity: sensitivity,
                deadzone: deadzone
            )
        }
        self.mode = mode
        self.sensitivity = sensitivity
        self.deadzone = deadzone
    }

    public static let `default` = try! RelativeMousePolicy()

    /// Converts one host sample to the typed, short-edge-normalized vector
    /// consumed by the existing aim/aimed-skill planner path. Returning nil
    /// means that the sample was filtered by the deadzone or was zero.
    public func vector(
        for delta: RelativeMouseDelta,
        geometry: RelativeMouseGeometry
    ) -> ControlVector? {
        guard mode.capturesPointer else { return nil }
        guard let backing = geometry.backingDelta(for: delta) else { return nil }
        let oriented = geometry.orientation.rotated(backing)
        let magnitude = oriented.magnitude
        let deadzonePixels = geometry.shortEdge * deadzone
        guard magnitude.isFinite, magnitude > deadzonePixels, magnitude > 0 else {
            return nil
        }

        // Remove the radial deadzone while preserving direction, then scale
        // by the user policy. ControlVector bounds are a transport guard; a
        // large single event remains a bounded planner sample.
        let adjustedMagnitude = (magnitude - deadzonePixels) * sensitivity
        let scale = adjustedMagnitude / magnitude / geometry.shortEdge
        let x = max(-1, min(1, oriented.x * scale))
        let y = max(-1, min(1, oriented.y * scale))
        guard x != 0 || y != 0 else { return nil }
        return try! ControlVector(x: x, y: y)
    }
}

public enum RelativeMouseTransition: Equatable, Sendable {
    case began(epoch: UInt64)
    case delta(epoch: UInt64, vector: ControlVector)
    case released(reason: RelativeMouseReleaseReason, epoch: UInt64)
    case ignored(RelativeMouseIgnoreReason)
}

/// Capture lifecycle state independent of AppKit. It owns the generation
/// fence and geometry reset semantics so a delayed event cannot cross a
/// focus, orientation, or editor boundary into the next capture session.
public struct RelativeMouseState: Equatable, Sendable {
    public private(set) var isCaptured = false
    public private(set) var epoch: UInt64 = 0
    public private(set) var geometry: RelativeMouseGeometry?
    /// Backing-pixel total for the current capture epoch. This is diagnostic
    /// state only; aim position accumulation remains owned by ControlPlanner.
    public private(set) var accumulatedDelta = RelativeMouseDelta.zero

    public init() {}

    public mutating func begin(
        geometry: RelativeMouseGeometry,
        policy: RelativeMousePolicy,
        userOptIn: Bool,
        focused: Bool
    ) -> RelativeMouseTransition {
        guard userOptIn else { return .ignored(.userOptInRequired) }
        guard focused else { return .ignored(.notFocused) }
        guard policy.mode.capturesPointer else { return .ignored(.unsupportedMode) }
        guard !isCaptured else { return .ignored(.alreadyCaptured) }

        self.geometry = geometry
        isCaptured = true
        epoch &+= 1
        accumulatedDelta = .zero
        return .began(epoch: epoch)
    }

    public mutating func receive(
        _ delta: RelativeMouseDelta,
        policy: RelativeMousePolicy,
        expectedEpoch: UInt64? = nil
    ) -> RelativeMouseTransition {
        guard isCaptured else { return .ignored(.notCaptured) }
        guard expectedEpoch == nil || expectedEpoch == epoch else {
            return .ignored(.staleEpoch)
        }
        guard policy.mode.capturesPointer, let geometry else {
            return .ignored(.unsupportedMode)
        }
        guard let vector = policy.vector(for: delta, geometry: geometry) else {
            return .ignored(.deadzone)
        }

        if let backing = geometry.backingDelta(for: delta) {
            let oriented = geometry.orientation.rotated(backing)
            if let total = try? RelativeMouseDelta(
                x: accumulatedDelta.x + oriented.x,
                y: accumulatedDelta.y + oriented.y
            ) {
                accumulatedDelta = total
            }
        }
        return .delta(epoch: epoch, vector: vector)
    }

    /// Geometry changes invalidate the current capture. The caller must begin
    /// a fresh capture after rebuilding the display transform.
    public mutating func updateGeometry(_ geometry: RelativeMouseGeometry) -> RelativeMouseTransition {
        let previousGeometry = self.geometry
        let changed = previousGeometry != geometry
        self.geometry = geometry
        guard changed, isCaptured else { return .ignored(.notCaptured) }
        let reason: RelativeMouseReleaseReason = previousGeometry?.orientation != geometry.orientation
            ? .orientationChanged
            : .geometryChanged
        return release(reason: reason)
    }

    @discardableResult
    public mutating func release(reason: RelativeMouseReleaseReason) -> RelativeMouseTransition {
        guard isCaptured else { return .ignored(.notCaptured) }
        isCaptured = false
        accumulatedDelta = .zero
        return .released(reason: reason, epoch: epoch)
    }

    /// Clears the runtime geometry and invalidates the current generation.
    /// This is used when the player/editor tears down the input surface.
    @discardableResult
    public mutating func reset(
        reason: RelativeMouseReleaseReason = .stopped
    ) -> RelativeMouseTransition {
        let transition = release(reason: reason)
        geometry = nil
        accumulatedDelta = .zero
        epoch &+= 1
        return transition
    }
}
