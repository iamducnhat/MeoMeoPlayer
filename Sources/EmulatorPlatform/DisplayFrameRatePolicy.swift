import AppKit

/// The frame-rate values used at the Android/host display boundary.
///
/// These values intentionally describe different layers of the pipeline:
/// `guestTargetFPS` is the Android rendering target, `windowMaximumFPS` is
/// the maximum refresh rate advertised by the screen containing the player,
/// `nativeRequestFPS` is the cadence requested from the IOSurface worker, and
/// `compatCaptureFPS` is the independent legacy screenshot/capture ceiling.
/// None of these values is a physical scan-out measurement.
public struct DisplayFrameRateSnapshot: Equatable, Sendable {
    public let guestTargetFPS: Int
    public let windowMaximumFPS: Int?
    public let nativeRequestFPS: Int
    public let compatCaptureFPS: Int

    public init(guestTargetFPS: Int, windowMaximumFPS: Int?) {
        let normalizedGuestTarget = DisplayFrameRatePolicy.normalizedAndroidTargetFPS(
            requested: guestTargetFPS
        )
        self.guestTargetFPS = normalizedGuestTarget
        self.windowMaximumFPS = DisplayFrameRatePolicy.normalizedWindowMaximumFPS(
            windowMaximumFPS
        )
        self.nativeRequestFPS = DisplayFrameRatePolicy.nativeRequestFPS(
            guestTargetFPS: normalizedGuestTarget,
            windowMaximumFPS: self.windowMaximumFPS
        )
        self.compatCaptureFPS = DisplayFrameRatePolicy.compatCaptureFPS(
            guestTargetFPS: normalizedGuestTarget
        )
    }
}

/// Keeps the Android rendering target separate from the host display/capture
/// cadence. The policy is pure when callers provide display limits, which
/// keeps launch behavior testable without a live AppKit display session.
public enum DisplayFrameRatePolicy {
    /// The Android-side target accepted by the runtime configuration. This is
    /// deliberately independent of the displays currently connected to macOS:
    /// the guest engine may target 240 Hz even when the host can only
    /// capture/present at a lower rate.
    public static let supportedRange = 1...240
    public static let conservativeFallback = 60

    /// Normalize the maximum refresh rate advertised by the screen containing
    /// the player. A missing, zero, or negative AppKit value means that the
    /// host did not provide a usable screen limit; callers retain that fact as
    /// `nil` in `DisplayFrameRateSnapshot` and use the conservative fallback
    /// only when deriving a request cadence. Keep a positive value intact in
    /// the snapshot: AppKit's advertised maximum is capability metadata and
    /// must not be rewritten to the guest's current 240 FPS ceiling.
    public static func normalizedWindowMaximumFPS(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    /// Normalize the requested Android rendering target without consulting
    /// host display limits. This value is used for the emulator's engine
    /// vsync target and Android's peak-refresh preference.
    public static func normalizedAndroidTargetFPS(requested: Int) -> Int {
        min(max(requested, supportedRange.lowerBound), supportedRange.upperBound)
    }

    /// Derive the native IOSurface request cadence for the window's screen.
    /// This reads one screen limit, rather than the lowest limit of every
    /// connected screen, so a player on a 120 Hz display is not reduced by an
    /// unrelated 60 Hz display.
    public static func nativeRequestFPS(
        guestTargetFPS: Int,
        windowMaximumFPS: Int?
    ) -> Int {
        let guestTarget = normalizedAndroidTargetFPS(requested: guestTargetFPS)
        let windowMaximum = min(
            max(
                normalizedWindowMaximumFPS(windowMaximumFPS)
                    ?? conservativeFallback,
                supportedRange.lowerBound
            ),
            supportedRange.upperBound
        )
        return min(guestTarget, windowMaximum)
    }

    /// Return the independent compatibility screenshot/capture ceiling. The
    /// compatibility path is deliberately bounded and must not be confused
    /// with native IOSurface polling or drawable presentation telemetry.
    public static func compatCaptureFPS(guestTargetFPS: Int) -> Int {
        min(
            normalizedAndroidTargetFPS(requested: guestTargetFPS),
            conservativeFallback
        )
    }

    /// Build the complete cadence snapshot for a single player window.
    public static func snapshot(
        guestTargetFPS: Int,
        windowMaximumFPS: Int?
    ) -> DisplayFrameRateSnapshot {
        DisplayFrameRateSnapshot(
            guestTargetFPS: guestTargetFPS,
            windowMaximumFPS: windowMaximumFPS
        )
    }

    /// Return the legacy compatibility capture cadence for a requested
    /// Android target and a collection of connected-display limits.
    ///
    /// This keeps the historical helper available to compatibility/MMAP
    /// callers and tests. The native IOSurface path must use
    /// `nativeRequestFPS(guestTargetFPS:windowMaximumFPS:)` with the screen
    /// containing the player instead of this multi-display minimum.
    /// Non-positive host values mean that macOS did not report a usable limit.
    public static func effectiveCaptureFPS(requested: Int, screenMaximums: [Int]) -> Int {
        let boundedRequest = normalizedAndroidTargetFPS(requested: requested)
        let hostMaximum = screenMaximums
            .filter { $0 > 0 }
            .min()
            .map { min(max($0, supportedRange.lowerBound), supportedRange.upperBound) }
            ?? conservativeFallback
        return min(boundedRequest, hostMaximum)
    }

    /// Compatibility spelling for callers that historically asked for the
    /// effective display rate. It remains host-bounded; new code should name
    /// the capture/display boundary explicitly with `effectiveCaptureFPS`.
    public static func effectiveFPS(requested: Int, screenMaximums: [Int]) -> Int {
        effectiveCaptureFPS(requested: requested, screenMaximums: screenMaximums)
    }

    /// Snapshot all connected displays once for the legacy compatibility
    /// capture path. Native IOSurface cadence is per-window and must be
    /// supplied by `DisplayCaptureCadence`; this global snapshot is retained
    /// only for existing compatibility callers.
    @MainActor
    public static func effectiveCaptureLaunchFPS(requested: Int) -> Int {
        effectiveCaptureFPS(
            requested: requested,
            screenMaximums: NSScreen.screens.map(\.maximumFramesPerSecond)
        )
    }

    /// Snapshot-independent Android target helper for launch call sites. The
    /// target is intentionally not reduced to the connected screen maximum.
    public static func normalizedAndroidLaunchFPS(requested: Int) -> Int {
        normalizedAndroidTargetFPS(requested: requested)
    }

    /// Compatibility spelling for the former launch policy API. Existing
    /// callers/tests retain its host-bounded behavior; new runtime launch
    /// code should use `normalizedAndroidLaunchFPS` for the guest and a
    /// `DisplayCaptureCadence` snapshot for the native bridge.
    @MainActor
    public static func effectiveLaunchFPS(requested: Int) -> Int {
        effectiveCaptureLaunchFPS(requested: requested)
    }
}
