import Foundation

/// Bounded diagnostics for the native IOSurface request loop.
///
/// The compatibility capture helper has its own `requested_fps` metadata,
/// which describes a RuntimeBridge/MMAP request ceiling. This type records the
/// native host request starts separately so a report can calculate the rate
/// observed at the IOSurface request boundary without treating that helper
/// metadata as proof of native cadence.
public struct IOSurfaceRequestTelemetrySnapshot: Codable, Equatable, Sendable {
    public let metricsGeneration: String
    public let guestTargetFPS: Int
    public let windowMaximumFPS: Int?
    public let nativeRequestTargetFPS: Int
    public let compatCaptureFPS: Int
    public let nativeRequestCount: UInt64
    public let nativeEmptyResponseCount: UInt64
    public let nativeFrameResponseCount: UInt64
    public let firstNativeRequestStartUptimeSeconds: TimeInterval?
    public let latestNativeRequestStartUptimeSeconds: TimeInterval?
    public let nativeRequestStartSpanSeconds: TimeInterval?
    public let nativeRequestStartSpanCount: UInt64
    public let nativeRequestHz: Double?
}

/// Thread-safe, O(1) native request telemetry state.
///
/// This holder deliberately keeps no per-request timestamps or pixel data. It
/// is owned by one IOSurface transport and is written by the existing bounded
/// metrics writer at most once per second.
final class IOSurfaceRequestTelemetry: @unchecked Sendable {
    private let lock = NSLock()
    private let metricsGeneration: String

    private var cadence: DisplayFrameRateSnapshot
    private var nativeRequestCount: UInt64 = 0
    private var nativeEmptyResponseCount: UInt64 = 0
    private var nativeFrameResponseCount: UInt64 = 0
    private var firstNativeRequestStartUptimeSeconds: TimeInterval?
    private var latestNativeRequestStartUptimeSeconds: TimeInterval?

    init(
        metricsGeneration: String = UUID().uuidString,
        initialCadence: DisplayFrameRateSnapshot = DisplayFrameRateSnapshot(
            guestTargetFPS: DisplayFrameRatePolicy.conservativeFallback,
            windowMaximumFPS: nil
        )
    ) {
        self.metricsGeneration = metricsGeneration
        cadence = initialCadence
    }

    func updateCadence(_ value: DisplayFrameRateSnapshot) {
        lock.lock()
        cadence = value
        lock.unlock()
    }

    func recordRequestStart(
        at uptimeSeconds: TimeInterval,
        cadence: DisplayFrameRateSnapshot
    ) {
        lock.lock()
        self.cadence = cadence
        nativeRequestCount &+= 1
        if uptimeSeconds.isFinite, uptimeSeconds >= 0 {
            if firstNativeRequestStartUptimeSeconds == nil {
                firstNativeRequestStartUptimeSeconds = uptimeSeconds
            }
            latestNativeRequestStartUptimeSeconds = uptimeSeconds
        }
        lock.unlock()
    }

    func recordEmptyResponse() {
        lock.lock()
        nativeEmptyResponseCount &+= 1
        lock.unlock()
    }

    func recordFrameResponse() {
        lock.lock()
        nativeFrameResponseCount &+= 1
        lock.unlock()
    }

    func snapshot() -> IOSurfaceRequestTelemetrySnapshot {
        lock.lock()
        let cadence = self.cadence
        let requestCount = nativeRequestCount
        let emptyCount = nativeEmptyResponseCount
        let frameCount = nativeFrameResponseCount
        let first = firstNativeRequestStartUptimeSeconds
        let latest = latestNativeRequestStartUptimeSeconds
        lock.unlock()

        let span: TimeInterval?
        if let first, let latest, latest >= first {
            span = latest - first
        } else {
            span = nil
        }
        let spanCount = span != nil && requestCount > 1 ? requestCount - 1 : 0
        let requestHz: Double?
        if let span, span > 0, spanCount > 0 {
            requestHz = Double(spanCount) / span
        } else {
            requestHz = nil
        }

        return IOSurfaceRequestTelemetrySnapshot(
            metricsGeneration: metricsGeneration,
            guestTargetFPS: cadence.guestTargetFPS,
            windowMaximumFPS: cadence.windowMaximumFPS,
            nativeRequestTargetFPS: cadence.nativeRequestFPS,
            compatCaptureFPS: cadence.compatCaptureFPS,
            nativeRequestCount: requestCount,
            nativeEmptyResponseCount: emptyCount,
            nativeFrameResponseCount: frameCount,
            firstNativeRequestStartUptimeSeconds: first,
            latestNativeRequestStartUptimeSeconds: latest,
            nativeRequestStartSpanSeconds: span,
            nativeRequestStartSpanCount: spanCount,
            nativeRequestHz: requestHz
        )
    }
}
