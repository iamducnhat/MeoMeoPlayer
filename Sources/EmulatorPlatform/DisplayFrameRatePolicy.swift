import AppKit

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

    /// Normalize the requested Android rendering target without consulting
    /// host display limits. This value is used for the emulator's engine
    /// vsync target and Android's peak-refresh preference.
    public static func normalizedAndroidTargetFPS(requested: Int) -> Int {
        min(max(requested, supportedRange.lowerBound), supportedRange.upperBound)
    }

    /// Return the host-bounded capture cadence for a requested Android target.
    /// Non-positive host values mean that macOS did not report a usable limit.
    /// A multi-display setup uses its lowest positive limit. The Android
    /// target itself remains unchanged for engine and guest configuration.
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

    /// Snapshot all connected displays once at launch for the host capture
    /// path. Hot-plug and pause reconfiguration are intentionally outside this
    /// policy's scope.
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
    /// code should use `normalizedAndroidLaunchFPS` for the guest and
    /// `effectiveCaptureLaunchFPS` for the bridge.
    @MainActor
    public static func effectiveLaunchFPS(requested: Int) -> Int {
        effectiveCaptureLaunchFPS(requested: requested)
    }
}
