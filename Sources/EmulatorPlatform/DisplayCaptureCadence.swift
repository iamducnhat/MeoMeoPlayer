import Foundation

/// A thread-safe live cadence snapshot shared by the MainActor window
/// lifecycle and the background IOSurface request worker.
///
/// The holder owns no transport, Metal, IOSurface, or guest state. Updating
/// the screen limit therefore changes only the worker's next request budget;
/// it never restarts the transport or invalidates an in-flight lease.
public final class DisplayCaptureCadence: @unchecked Sendable {
    private let lock = NSLock()
    private var current: DisplayFrameRateSnapshot

    public init(guestTargetFPS: Int, windowMaximumFPS: Int? = nil) {
        current = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: guestTargetFPS,
            windowMaximumFPS: windowMaximumFPS
        )
    }

    public func snapshot() -> DisplayFrameRateSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Update the screen limit used by the native request cadence.
    ///
    /// Returns `true` only when the normalized snapshot changed. The method is
    /// safe to call repeatedly from AppKit notifications, including duplicate
    /// `windowDidChangeScreen`/screen-parameter notifications.
    @discardableResult
    public func update(windowMaximumFPS: Int?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let next = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: current.guestTargetFPS,
            windowMaximumFPS: windowMaximumFPS
        )
        guard next != current else { return false }
        current = next
        return true
    }

    /// Update the Android target for a new device configuration while keeping
    /// the current window limit. This is normally used before a new bridge
    /// session starts; it is also safe for a live holder and does not mutate
    /// any transport on its own.
    @discardableResult
    public func update(guestTargetFPS: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let next = DisplayFrameRatePolicy.snapshot(
            guestTargetFPS: guestTargetFPS,
            windowMaximumFPS: current.windowMaximumFPS
        )
        guard next != current else { return false }
        current = next
        return true
    }
}
