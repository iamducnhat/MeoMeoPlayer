import CMeoMeoSurfaceTransport
import Darwin
import Foundation
import IOSurface

/// Metadata for one IOSurface-backed guest frame.  The surface itself is kept
/// alive by `IOSurfaceDisplayFrame` until its Metal command buffer has finished
/// sampling it.
public struct IOSurfaceDisplayFrameMetadata: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let pixelFormat: UInt32
    public let slot: UInt32
    public let generation: UInt64
    public let sequence: UInt64
    public let requestID: UInt64

    fileprivate init(_ metadata: mm_surface_metadata_t, requestID: UInt64) {
        width = Int(metadata.width)
        height = Int(metadata.height)
        bytesPerRow = Int(metadata.bytes_per_row)
        pixelFormat = metadata.pixel_format
        slot = metadata.slot
        generation = metadata.generation
        sequence = metadata.sequence
        self.requestID = requestID
    }

    /// Test-only metadata construction for a locally-created IOSurface. A
    /// live transport frame always comes from the authenticated C boundary
    /// above; this initializer keeps lease-state tests independent of Mach.
    internal init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        pixelFormat: UInt32,
        slot: UInt32 = 0,
        generation: UInt64 = 1,
        sequence: UInt64 = 1,
        requestID: UInt64 = 1
    ) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.pixelFormat = pixelFormat
        self.slot = slot
        self.generation = generation
        self.sequence = sequence
        self.requestID = requestID
    }
}

public enum IOSurfaceDisplayTransportError: LocalizedError, Sendable {
    case invalidServiceName
    case invalidServerPID
    case unavailable(String)
    case unsupported
    case notAuthorized
    case protocolError
    case disconnected
    case surfaceError
    case receiveError(String)
    case sendError(String)
    case stopped

    public var errorDescription: String? {
        switch self {
        case .invalidServiceName:
            return "The IOSurface display service name is invalid."
        case .invalidServerPID:
            return "The Android engine PID for the IOSurface display is invalid."
        case .unavailable(let message):
            return "The IOSurface display service is unavailable: \(message)"
        case .unsupported:
            return "The Android engine does not support an authenticated current-frame request."
        case .notAuthorized:
            return "The IOSurface display service rejected this engine identity."
        case .protocolError:
            return "The IOSurface display service returned an invalid frame."
        case .disconnected:
            return "The IOSurface display service disconnected."
        case .surfaceError:
            return "The IOSurface display service returned an unusable surface."
        case .receiveError(let message):
            return "The IOSurface display receive failed: \(message)"
        case .sendError(let message):
            return "The IOSurface display acknowledgement failed: \(message)"
        case .stopped:
            return "The IOSurface display transport has stopped."
        }
    }
}

/// A lease returned by the native per-instance IOSurface service.
///
/// The engine owns the producer slot until the last host reference to this
/// lease is released.  A submitted frame is therefore kept alive by the Metal
/// texture slot until the command buffer that sampled it has completed.  The
/// explicit `complete()` operation is reserved for a lease that was dropped
/// before submission; normal submitted frames are acknowledged by `deinit`.
///
/// A diagnostic reader can acquire a `ReadbackPin` before locking the
/// IOSurface.  The pin is a second, scoped fence: it prevents an asynchronous
/// `complete()` from ACKing the producer slot while the reader is copying
/// pixels, even if the display store or a Metal slot releases its reference at
/// the same time.  It does not create a pixel buffer or change the production
/// render path.
public final class IOSurfaceDisplayFrame: @unchecked Sendable {
    public let surface: IOSurfaceRef
    public let metadata: IOSurfaceDisplayFrameMetadata

    // Keep the authenticated client alive for the whole lease.  The bridge
    // can stop its request worker while Metal is still sampling the previous
    // surface; a weak reference here would leak the native frame without an
    // ACK when that happens.
    private let transport: IOSurfaceDisplayTransport?
    private var rawFrame: mm_surface_frame_t?
    private let lock = NSLock()
    private var completed = false
    private var leaseAvailable = true
    private var readbackPinCount = 0
    private var completionDeferred = false

    /// A scoped read-only lease for a diagnostic IOSurface copy.
    ///
    /// The object retains its frame until `release()`/`deinit`, while the
    /// frame's own lock-count fence keeps an explicit completion request from
    /// ACKing the producer slot early.  Readback callers should release the
    /// pin immediately after the bounded IOSurface byte copy; PNG encoding can
    /// then proceed from the owned `Data` without holding the producer slot.
    public final class ReadbackPin: @unchecked Sendable {
        private let lock = NSLock()
        private var frame: IOSurfaceDisplayFrame?

        fileprivate init(frame: IOSurfaceDisplayFrame) {
            self.frame = frame
        }

        public func release() {
            let frame: IOSurfaceDisplayFrame?
            lock.lock()
            frame = self.frame
            self.frame = nil
            lock.unlock()
            frame?.endReadback()
        }

        deinit {
            release()
        }
    }

    fileprivate init(
        rawFrame: mm_surface_frame_t,
        transport: IOSurfaceDisplayTransport
    ) {
        self.surface = rawFrame.surface!.takeUnretainedValue()
        self.metadata = IOSurfaceDisplayFrameMetadata(
            rawFrame.metadata,
            requestID: rawFrame.request_id
        )
        self.rawFrame = rawFrame
        self.transport = transport
    }

    /// Builds a local frame for lease-state tests without opening a Mach
    /// transport. This does not expose a production construction path: live
    /// frames remain created only by `IOSurfaceDisplayTransport.request`.
    internal init(
        testingSurface: IOSurfaceRef,
        metadata: IOSurfaceDisplayFrameMetadata
    ) {
        self.surface = testingSurface
        self.metadata = metadata
        self.rawFrame = nil
        self.transport = nil
    }

    /// Completes a lease that was never submitted to Metal.  Submitted leases
    /// must stay referenced until the GPU completion path releases them; an
    /// early ACK here would let the producer reuse the IOSurface while Metal
    /// is still reading it.
    public func complete() {
        let frame: mm_surface_frame_t?
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        guard readbackPinCount == 0 else {
            completionDeferred = true
            lock.unlock()
            return
        }
        completed = true
        frame = rawFrame
        rawFrame = nil
        leaseAvailable = false
        let transport = self.transport
        lock.unlock()

        guard let frame else { return }
        transport?.enqueueAcknowledgement(frame: frame)
    }

    /// Acquires a scoped read-only diagnostic fence. A completed lease cannot
    /// be read again; callers must treat `nil` as a stale cached frame. The
    /// bridge may use its separate diagnostic transport only when no cached
    /// production frame existed at selection time.
    public func beginReadback() -> ReadbackPin? {
        lock.lock()
        guard !completed, leaseAvailable else {
            lock.unlock()
            return nil
        }
        readbackPinCount += 1
        lock.unlock()
        return ReadbackPin(frame: self)
    }

    private func endReadback() {
        var shouldComplete = false
        lock.lock()
        if readbackPinCount > 0 { readbackPinCount -= 1 }
        if readbackPinCount == 0, completionDeferred, !completed {
            completionDeferred = false
            shouldComplete = true
        }
        lock.unlock()
        if shouldComplete { complete() }
    }

    public var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    deinit {
        complete()
    }
}

/// Native, per-instance IOSurface transport.
///
/// The engine and host exchange a Mach send right for each ready IOSurface.
/// This object owns the authenticated client endpoint and serializes requests
/// so a producer slot cannot be reused before the matching lease is completed.
/// The object deliberately does not expose an IOSurface ID across the process
/// boundary; the C transport receives the surface through a Mach port.
public final class IOSurfaceDisplayTransport: @unchecked Sendable {
    private let lock = NSLock()
    private let acknowledgementQueue = DispatchQueue(
        label: "dev.meomeoplayer.iosurface-ack",
        qos: .userInitiated
    )
    private let metricsWriteQueue = DispatchQueue(
        label: "dev.meomeoplayer.iosurface-metrics",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private var client: OpaquePointer?
    private var stopped = false
    private let serviceName: String
    private let expectedServerPID: Int32
    private let metricsURL: URL?
    /// Each transport run gets a token so a lease-retained, older transport
    /// cannot publish a late snapshot over the current run's metrics file.
    private let metricsGeneration: UUID?
    private let nativeRequestTelemetry: IOSurfaceRequestTelemetry?
    private var metricsWriteScheduled = false

    private var requests: UInt64 = 0
    private var frames: UInt64 = 0
    private var noFrame: UInt64 = 0
    private var timeouts: UInt64 = 0
    private var errors: UInt64 = 0
    private var acknowledgements: UInt64 = 0
    private var acknowledgementFailures: UInt64 = 0
    private var requestLatencyMilliseconds: [Double] = []

    private static let metricsSchema = 2
    private static let maxLatencySamples = 120
    private static let metricsWriteSerializationQueue = DispatchQueue(
        label: "dev.meomeoplayer.iosurface-metrics-generation"
    )
    private static var latestMetricsGenerationByPath: [String: UUID] = [:]

    public init(serviceName: String, expectedServerPID: Int32) throws {
        guard !serviceName.isEmpty,
              !serviceName.utf8.contains(0),
              serviceName.utf8.count < Int(MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME) else {
            throw IOSurfaceDisplayTransportError.invalidServiceName
        }
        guard expectedServerPID > 0 else {
            throw IOSurfaceDisplayTransportError.invalidServerPID
        }
        self.serviceName = serviceName
        self.expectedServerPID = expectedServerPID
        let resolvedMetricsURL: URL?
        if let path = ProcessInfo.processInfo.environment["MEOMEOPLAYER_SURFACE_METRICS_PATH"],
           path.hasPrefix("/"),
           !path.isEmpty {
            resolvedMetricsURL = URL(fileURLWithPath: path).standardizedFileURL
        } else {
            resolvedMetricsURL = nil
        }
        metricsURL = resolvedMetricsURL
        if let resolvedMetricsURL {
            let generation = UUID()
            metricsGeneration = generation
            Self.registerMetricsGeneration(generation, for: resolvedMetricsURL)
            nativeRequestTelemetry = IOSurfaceRequestTelemetry(
                metricsGeneration: generation.uuidString
            )
        } else {
            metricsGeneration = nil
            nativeRequestTelemetry = nil
        }

        var createdClient: OpaquePointer?
        var result: mm_surface_result_t = MM_SURFACE_RESULT_INTERNAL_ERROR
        serviceName.withCString { serviceCString in
            var config = mm_surface_client_config_t()
            config.service_name = serviceCString
            config.bootstrap_port = mach_port_t(MACH_PORT_NULL)
            config.expected_server_pid = expectedServerPID
            // Match the C (uid_t)-1 sentinel without a signed Swift literal.
            config.expected_server_euid = .max
            result = mm_surface_client_create(&config, &createdClient)
        }
        guard result == MM_SURFACE_RESULT_OK, let createdClient else {
            throw Self.map(result)
        }
        client = createdClient
    }

    deinit {
        lock.lock()
        let client = self.client
        self.client = nil
        stopped = true
        lock.unlock()
        if let client {
            mm_surface_client_destroy(client)
        }
    }

    /// Requests one ready IOSurface. No CPU pixel bytes cross this API.
    /// `nil` means the producer had no frame ready before the bounded timeout.
    public func request(timeoutMilliseconds: UInt32 = 100) throws -> IOSurfaceDisplayFrame? {
        let client: OpaquePointer
        lock.lock()
        guard !stopped, let currentClient = self.client else {
            lock.unlock()
            throw IOSurfaceDisplayTransportError.stopped
        }
        self.requests &+= 1
        client = currentClient
        lock.unlock()

        var rawFrame = mm_surface_frame_t()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = mm_surface_client_request(client, timeoutMilliseconds, &rawFrame)
        let latencyMilliseconds = max(
            0,
            (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        )
        lock.lock()
        switch result {
        case MM_SURFACE_RESULT_OK:
            frames &+= 1
        case MM_SURFACE_RESULT_NO_FRAME:
            noFrame &+= 1
        case MM_SURFACE_RESULT_TIMEOUT:
            timeouts &+= 1
        default:
            errors &+= 1
        }
        requestLatencyMilliseconds.append(latencyMilliseconds)
        if requestLatencyMilliseconds.count > Self.maxLatencySamples {
            requestLatencyMilliseconds.removeFirst(
                requestLatencyMilliseconds.count - Self.maxLatencySamples
            )
        }
        let isStopped = stopped
        lock.unlock()
        scheduleMetricsWrite()

        if result == MM_SURFACE_RESULT_NO_FRAME || result == MM_SURFACE_RESULT_TIMEOUT {
            return nil
        }
        guard result == MM_SURFACE_RESULT_OK else {
            if isStopped { throw IOSurfaceDisplayTransportError.stopped }
            throw Self.map(result)
        }
        guard Self.isValidFrame(rawFrame) else {
            mm_surface_frame_release(&rawFrame)
            throw IOSurfaceDisplayTransportError.protocolError
        }
        return IOSurfaceDisplayFrame(rawFrame: rawFrame, transport: self)
    }

    /// Requests one fresh producer repost through the negotiated native
    /// current-frame extension. This is a bounded, one-shot demand used only
    /// after a display reconnect/orientation invalidation; it never falls
    /// back to the ordinary frame cadence or to a CPU screenshot.
    public func requestCurrent(timeoutMilliseconds: UInt32 = 100) throws -> IOSurfaceDisplayFrame? {
        let client: OpaquePointer
        lock.lock()
        guard !stopped, let currentClient = self.client else {
            lock.unlock()
            throw IOSurfaceDisplayTransportError.stopped
        }
        self.requests &+= 1
        client = currentClient
        lock.unlock()

        var rawFrame = mm_surface_frame_t()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = mm_surface_client_request_current(client, timeoutMilliseconds, &rawFrame)
        let latencyMilliseconds = max(
            0,
            (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        )
        lock.lock()
        switch result {
        case MM_SURFACE_RESULT_OK:
            frames &+= 1
        case MM_SURFACE_RESULT_NO_FRAME:
            noFrame &+= 1
        case MM_SURFACE_RESULT_TIMEOUT:
            timeouts &+= 1
        case MM_SURFACE_RESULT_UNSUPPORTED:
            // The current-frame extension is optional for older or Vulkan
            // peers. DisplayBridge treats this as a bounded compatibility
            // result, so it must not inflate the fatal transport-error
            // counter. Disconnects and protocol/receive failures still use
            // the default branch below and remain visible as errors.
            break
        default:
            errors &+= 1
        }
        requestLatencyMilliseconds.append(latencyMilliseconds)
        if requestLatencyMilliseconds.count > Self.maxLatencySamples {
            requestLatencyMilliseconds.removeFirst(
                requestLatencyMilliseconds.count - Self.maxLatencySamples
            )
        }
        let isStopped = stopped
        lock.unlock()
        scheduleMetricsWrite()

        if result == MM_SURFACE_RESULT_NO_FRAME || result == MM_SURFACE_RESULT_TIMEOUT {
            return nil
        }
        guard result == MM_SURFACE_RESULT_OK else {
            if isStopped { throw IOSurfaceDisplayTransportError.stopped }
            throw Self.map(result)
        }
        guard Self.isValidFrame(rawFrame) else {
            mm_surface_frame_release(&rawFrame)
            throw IOSurfaceDisplayTransportError.protocolError
        }
        return IOSurfaceDisplayFrame(rawFrame: rawFrame, transport: self)
    }

    /// Set the current per-window native cadence for diagnostics. This is
    /// separate from RuntimeBridge's compatibility/MMAP `requested_fps` and
    /// has no effect on transport timing.
    func updateNativeRequestCadence(_ cadence: DisplayFrameRateSnapshot) {
        nativeRequestTelemetry?.updateCadence(cadence)
    }

    /// Record the actual start of one periodic native IOSurface request.
    /// Callers must invoke this immediately before `request()` so the
    /// resulting span measures request starts rather than scheduled deadlines.
    func recordNativeRequestStart(
        at uptimeSeconds: TimeInterval,
        cadence: DisplayFrameRateSnapshot
    ) {
        guard let nativeRequestTelemetry else { return }
        nativeRequestTelemetry.recordRequestStart(
            at: uptimeSeconds,
            cadence: cadence
        )
        scheduleMetricsWrite()
    }

    /// Record a periodic request that returned without a ready frame.
    func recordNativeEmptyResponse() {
        guard let nativeRequestTelemetry else { return }
        nativeRequestTelemetry.recordEmptyResponse()
        scheduleMetricsWrite()
    }

    /// Record a periodic request that returned a valid native frame lease.
    func recordNativeFrameResponse() {
        guard let nativeRequestTelemetry else { return }
        nativeRequestTelemetry.recordFrameResponse()
        scheduleMetricsWrite()
    }

    private static func isValidFrame(_ rawFrame: mm_surface_frame_t) -> Bool {
        guard let surfaceHandle = rawFrame.surface,
              rawFrame.metadata.width > 0,
              rawFrame.metadata.height > 0,
              rawFrame.metadata.generation > 0,
              rawFrame.metadata.sequence > 0,
              rawFrame.metadata.slot < 3 else {
            return false
        }
        let width = UInt64(rawFrame.metadata.width)
        let height = UInt64(rawFrame.metadata.height)
        guard width <= 8_192, height <= 8_192,
              width.multipliedReportingOverflow(by: 4).overflow == false else {
            return false
        }
        let minimumRowBytes = width * 4
        let rowBytes = UInt64(rawFrame.metadata.bytes_per_row)
        guard rowBytes >= minimumRowBytes,
              rowBytes.multipliedReportingOverflow(by: height).overflow == false,
              rowBytes * height <= 128 * 1024 * 1024 else {
            return false
        }
        let surface = surfaceHandle.takeUnretainedValue()
        let surfaceWidth = IOSurfaceGetWidth(surface)
        let surfaceHeight = IOSurfaceGetHeight(surface)
        let surfaceBytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let surfacePixelFormat = IOSurfaceGetPixelFormat(surface)
        return surfaceWidth == Int(rawFrame.metadata.width)
            && surfaceHeight == Int(rawFrame.metadata.height)
            && surfaceBytesPerRow == Int(rawFrame.metadata.bytes_per_row)
            && surfacePixelFormat == rawFrame.metadata.pixel_format
    }

    private final class AcknowledgementLease: @unchecked Sendable {
        var frame: mm_surface_frame_t

        init(frame: mm_surface_frame_t) {
            self.frame = frame
        }
    }

    fileprivate func enqueueAcknowledgement(frame: mm_surface_frame_t) {
        let lease = AcknowledgementLease(frame: frame)
        acknowledgementQueue.async { [self, lease] in
            defer { mm_surface_frame_release(&lease.frame) }
            var acknowledged = false
            for attempt in 0..<3 {
                lock.lock()
                let client = self.client
                let stopped = self.stopped
                lock.unlock()
                guard let client else { break }
                let result = mm_surface_client_ack(client, &lease.frame.metadata, 100)
                if result == MM_SURFACE_RESULT_OK {
                    acknowledged = true
                    lock.lock()
                    acknowledgements &+= 1
                    lock.unlock()
                    break
                }
                if attempt < 2 && !stopped {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            if !acknowledged {
                lock.lock()
                acknowledgementFailures &+= 1
                lock.unlock()
            }
            scheduleMetricsWrite()
        }
    }

    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    public struct Statistics: Codable, Equatable, Sendable {
        public let serviceName: String
        public let expectedServerPID: Int32
        public let requests: UInt64
        public let frames: UInt64
        public let noFrame: UInt64
        public let timeouts: UInt64
        public let errors: UInt64
        public let acknowledgements: UInt64
        public let acknowledgementFailures: UInt64
        public let requestLatencyP50Milliseconds: Double?
        public let requestLatencyP95Milliseconds: Double?
    }

    public var statistics: Statistics {
        lock.lock()
        defer { lock.unlock() }
        return Statistics(
            serviceName: serviceName,
            expectedServerPID: expectedServerPID,
            requests: requests,
            frames: frames,
            noFrame: noFrame,
            timeouts: timeouts,
            errors: errors,
            acknowledgements: acknowledgements,
            acknowledgementFailures: acknowledgementFailures,
            requestLatencyP50Milliseconds: Self.percentile(
                requestLatencyMilliseconds,
                fraction: 0.50
            ),
            requestLatencyP95Milliseconds: Self.percentile(
                requestLatencyMilliseconds,
                fraction: 0.95
            )
        )
    }

    private struct MetricsSnapshot: Codable {
        let schema: Int
        let generatedAt: Date
        let metricsGeneration: String?
        let serviceName: String
        let expectedServerPID: Int32
        let requests: UInt64
        let frames: UInt64
        let noFrame: UInt64
        let timeouts: UInt64
        let errors: UInt64
        let acknowledgements: UInt64
        let acknowledgementFailures: UInt64
        let requestLatencyP50Milliseconds: Double?
        let requestLatencyP95Milliseconds: Double?
        let recentRequestLatencyMilliseconds: [Double]
        let nativeRequestTelemetry: IOSurfaceRequestTelemetrySnapshot?
    }

    private static func registerMetricsGeneration(_ generation: UUID, for url: URL) {
        metricsWriteSerializationQueue.sync {
            latestMetricsGenerationByPath[url.path] = generation
        }
    }

    private func scheduleMetricsWrite() {
        guard metricsURL != nil else { return }
        lock.lock()
        guard !metricsWriteScheduled else {
            lock.unlock()
            return
        }
        metricsWriteScheduled = true
        lock.unlock()
        metricsWriteQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.writeMetricsSnapshot()
        }
    }

    private func writeMetricsSnapshot() {
        guard let metricsURL else { return }
        let snapshot: MetricsSnapshot
        lock.lock()
        let latencies = requestLatencyMilliseconds
        snapshot = MetricsSnapshot(
            schema: Self.metricsSchema,
            generatedAt: Date(),
            metricsGeneration: metricsGeneration?.uuidString,
            serviceName: serviceName,
            expectedServerPID: expectedServerPID,
            requests: requests,
            frames: frames,
            noFrame: noFrame,
            timeouts: timeouts,
            errors: errors,
            acknowledgements: acknowledgements,
            acknowledgementFailures: acknowledgementFailures,
            requestLatencyP50Milliseconds: Self.percentile(latencies, fraction: 0.50),
            requestLatencyP95Milliseconds: Self.percentile(latencies, fraction: 0.95),
            recentRequestLatencyMilliseconds: latencies,
            nativeRequestTelemetry: nativeRequestTelemetry?.snapshot()
        )
        metricsWriteScheduled = false
        lock.unlock()

        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        // Serialize the generation check and atomic replacement with every
        // other transport writing the same path. A previous transport may be
        // retained briefly by an outstanding frame lease; its late writer is
        // therefore rejected before it can replace the current run's file.
        Self.metricsWriteSerializationQueue.sync {
            guard let metricsGeneration,
                  Self.latestMetricsGenerationByPath[metricsURL.path]
                    == metricsGeneration else { return }
            do {
                let directory = metricsURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
                try data.write(to: metricsURL, options: [.atomic])
            } catch {
                // Metrics are diagnostic only. A non-writable path must never
                // affect frame transport or acknowledgement timing.
            }
        }
    }

    private static func percentile(_ samples: [Double], fraction: Double) -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let index = min(
            sorted.count - 1,
            max(0, Int((Double(sorted.count - 1) * fraction).rounded()))
        )
        return sorted[index]
    }

    private static func map(_ result: mm_surface_result_t) -> IOSurfaceDisplayTransportError {
        switch result {
        case MM_SURFACE_RESULT_INVALID_ARGUMENT:
            return .invalidServiceName
        case MM_SURFACE_RESULT_NOT_AUTHORIZED:
            return .notAuthorized
        case MM_SURFACE_RESULT_PROTOCOL_ERROR:
            return .protocolError
        case MM_SURFACE_RESULT_DISCONNECTED:
            return .disconnected
        case MM_SURFACE_RESULT_SERVICE_UNAVAILABLE:
            return .unavailable(String(cString: mm_surface_result_string(result)))
        case MM_SURFACE_RESULT_UNSUPPORTED:
            return .unsupported
        case MM_SURFACE_RESULT_SURFACE_ERROR:
            return .surfaceError
        case MM_SURFACE_RESULT_RECEIVE_ERROR:
            return .receiveError(String(cString: mm_surface_result_string(result)))
        case MM_SURFACE_RESULT_SEND_ERROR:
            return .sendError(String(cString: mm_surface_result_string(result)))
        default:
            return .unavailable(String(cString: mm_surface_result_string(result)))
        }
    }
}
