import Foundation

/// The integer scroll wire format cannot represent every precise trackpad
/// sample. Keep the fractional remainder between events so sensitivity and
/// inversion are applied once before truncation, rather than once in each
/// fallback or planner path.
struct NativeScrollDelta: Equatable, Sendable {
    let x: Int
    let y: Int
}

struct NativeScrollDeltaAccumulator: Equatable, Sendable {
    private(set) var remainderX: Double = 0
    private(set) var remainderY: Double = 0

    mutating func consume(
        deltaX: Double,
        deltaY: Double,
        sensitivity: Double,
        inverted: Bool
    ) -> NativeScrollDelta {
        guard deltaX.isFinite, deltaY.isFinite, sensitivity.isFinite else {
            return NativeScrollDelta(x: 0, y: 0)
        }
        let direction = inverted ? -1.0 : 1.0
        let scale = max(0.1, min(8, sensitivity)) * direction
        remainderX += deltaX * scale
        remainderY += deltaY * scale
        let wholeX = Int(remainderX.rounded(.towardZero))
        let wholeY = Int(remainderY.rounded(.towardZero))
        remainderX -= Double(wholeX)
        remainderY -= Double(wholeY)
        return NativeScrollDelta(x: wholeX, y: wholeY)
    }

    mutating func reset() {
        remainderX = 0
        remainderY = 0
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
