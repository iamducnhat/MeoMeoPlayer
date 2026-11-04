import Foundation

/// Coalesces redraw admissions while preserving the presentation generation
/// that made the request valid. The caller protects this value with the
/// surface state lock; this type deliberately has no AppKit or Metal access so
/// its lifecycle behavior can be tested without a live drawable.
struct AndroidMetalDisplayRequestGate: Equatable, Sendable {
    private(set) var scheduledGeneration: UInt64?
    private(set) var token: UInt64 = 0

    /// Returns a token only when a main-turn redraw admission is needed.
    /// Requests for the same generation share one pending admission.
    mutating func request(generation: UInt64) -> UInt64? {
        guard scheduledGeneration != generation else { return nil }
        token &+= 1
        scheduledGeneration = generation
        return token
    }

    /// Consumes the matching admission. A stale generation or invalidated
    /// token is rejected and cannot clear a newer request.
    mutating func consume(generation: UInt64, token: UInt64) -> Bool {
        guard scheduledGeneration == generation, self.token == token else {
            return false
        }
        scheduledGeneration = nil
        return true
    }

    /// Invalidates a queued main-turn closure, including one already captured
    /// by a detached/replaced surface lifecycle.
    mutating func invalidate() {
        token &+= 1
        scheduledGeneration = nil
    }
}
