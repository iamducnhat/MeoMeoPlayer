import Foundation

/// The RuntimeBridge wheel wire format is integer based, while AppKit can
/// deliver fractional deltas for a precise trackpad. Keep that fraction
/// between events instead of throwing it away or turning every sample into a
/// separate coarse wheel click.
internal struct NativeScrollDelta: Equatable, Sendable {
    let x: Int
    let y: Int
}

/// The phase values needed by the input bridge. This small AppKit-independent
/// type keeps the stream lifecycle testable without manufacturing NSEvents.
internal enum NativeScrollPhase: Equatable, Sendable {
    case none
    case mayBegin
    case began
    case changed
    case ended
    case cancelled

    var beginsStream: Bool {
        self == .mayBegin || self == .began
    }

    var endsStream: Bool {
        self == .ended || self == .cancelled
    }
}

/// Converts AppKit scroll samples to the Android `WheelEvent` units used by
/// RuntimeBridge.
///
/// Android's controller protocol documents 120 units as one coarse wheel
/// click. AppKit's precise trackpad values are much smaller logical deltas;
/// the existing host calibration uses two wire units per precise AppKit unit.
/// The accumulator makes that calibration continuous: horizontal and vertical
/// fractions are kept independently until an integer wire delta is available.
internal struct NativeScrollDeltaAccumulator: Equatable, Sendable {
    /// RuntimeBridge's `WheelEvent` protocol uses 120 for one non-precise
    /// wheel click. These constants are kept here so the AppKit adapter cannot
    /// silently drift from the wire contract.
    static let preciseWireUnitsPerAppKitUnit = 2.0
    static let coarseWireUnitsPerAppKitUnit = 120.0
    static let maximumWireDelta = 2_048.0

    private(set) var remainderX: Double = 0
    private(set) var remainderY: Double = 0

    mutating func reset() {
        remainderX = 0
        remainderY = 0
    }

    /// Begin a new physical stream. A momentum stream is deliberately a new
    /// stream: any sub-unit remainder from the finger phase must not leak into
    /// the inertial phase.
    mutating func beginIfNeeded(
        phase: NativeScrollPhase,
        momentumPhase: NativeScrollPhase
    ) {
        if phase.beginsStream || momentumPhase.beginsStream {
            reset()
        }
    }

    /// Drop an unrepresentable tail after the final sample, and always discard
    /// it on cancellation/focus loss so the next gesture starts cleanly.
    mutating func finishIfNeeded(
        phase: NativeScrollPhase,
        momentumPhase: NativeScrollPhase
    ) {
        if phase.endsStream || momentumPhase.endsStream {
            reset()
        }
    }

    mutating func consume(
        deltaX: Double,
        deltaY: Double,
        sensitivity: Double,
        inverted: Bool,
        precise: Bool
    ) -> NativeScrollDelta {
        guard deltaX.isFinite, deltaY.isFinite, sensitivity.isFinite else {
            return NativeScrollDelta(x: 0, y: 0)
        }

        let direction = inverted ? -1.0 : 1.0
        let boundedSensitivity = max(0.1, min(8, sensitivity))
        let wireScale = precise
            ? Self.preciseWireUnitsPerAppKitUnit
            : Self.coarseWireUnitsPerAppKitUnit

        // Bound the pending value before converting to Int. This is only a
        // safety bound for malformed/abnormally large NSEvent values; normal
        // samples remain lossless up to the RuntimeBridge wire limit.
        remainderX = Self.boundedRemainder(
            remainderX + deltaX * wireScale * boundedSensitivity * direction
        )
        remainderY = Self.boundedRemainder(
            remainderY + deltaY * wireScale * boundedSensitivity * direction
        )

        let wholeX = Self.wholeWireDelta(from: remainderX)
        let wholeY = Self.wholeWireDelta(from: remainderY)
        remainderX -= Double(wholeX)
        remainderY -= Double(wholeY)
        return NativeScrollDelta(x: wholeX, y: wholeY)
    }

    private static func boundedRemainder(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(-maximumWireDelta - 1, min(maximumWireDelta + 1, value))
    }

    private static func wholeWireDelta(from remainder: Double) -> Int {
        Int(max(-maximumWireDelta, min(maximumWireDelta, remainder.rounded(.towardZero))))
    }
}

/// Accumulates signed trackpad magnification for the manual fallback path.
/// The planner has the same bounded math for a native pinch binding; keeping
/// this helper shared makes the unbound path easy to test without AppKit.
struct NativePinchRadiusAccumulator: Equatable, Sendable {
    private(set) var radius: Double?

    mutating func begin(configuredRadius: Double) -> Double {
        let value = Self.clamp(configuredRadius)
        radius = value
        return value
    }

    mutating func update(signedMagnification: Double) -> Double? {
        guard let current = radius else { return nil }
        let delta = signedMagnification.isFinite
            ? min(4, max(-0.9, signedMagnification))
            : 0
        let next = Self.clamp(current * (1 + delta))
        radius = next
        return next
    }

    mutating func finish() -> Double? {
        defer { radius = nil }
        return radius
    }

    private static func clamp(_ value: Double) -> Double {
        min(0.25, max(0.01, value.isFinite ? value : 0.08))
    }
}
