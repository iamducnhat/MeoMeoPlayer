import AppKit
import Combine
import EmulatorPlatform
import IOSurface
import Metal
import MetalKit
import SwiftUI

/// Cached, main-thread-owned visibility state for the native guest surface.
///
/// The upload worker reads only the cached enum under `stateLock`; it never
/// touches an `NSView` or `NSWindow` off the main thread.  A fully occluded
/// window keeps the newest pending guest frame but does not spend Metal/CPU
/// work producing drawables that AppKit cannot show.
enum AndroidMetalPresentationVisibility: String, Equatable, Sendable {
    case detached
    case visible
    case occluded
    case hidden
    case minimized

    static func resolve(
        attached: Bool,
        applicationVisible: Bool,
        windowVisible: Bool,
        windowOcclusionVisible: Bool,
        windowMiniaturized: Bool,
        viewHidden: Bool
    ) -> Self {
        guard attached else { return .detached }
        if windowMiniaturized { return .minimized }
        if !applicationVisible || !windowVisible || viewHidden { return .hidden }
        if !windowOcclusionVisible { return .occluded }
        return .visible
    }

    var allowsPresentation: Bool { self == .visible }
}

/// Finite, value-only geometry used by the opt-in resize benchmark. Keeping
/// AppKit objects out of this record makes snapshots safe to move from the
/// main-thread lifecycle callback to the metrics writer without retaining a
/// window or view.
struct AndroidMetalDiagnosticRect: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init?(_ rect: CGRect) {
        let values = [
            Double(rect.minX),
            Double(rect.minY),
            Double(rect.width),
            Double(rect.height)
        ]
        guard values.allSatisfy(\.isFinite), rect.width >= 0, rect.height >= 0 else {
            return nil
        }
        x = values[0]
        y = values[1]
        width = values[2]
        height = values[3]
    }
}

struct AndroidMetalDiagnosticSize: Codable, Equatable, Sendable {
    let width: Double
    let height: Double

    init?(_ size: CGSize) {
        let values = [Double(size.width), Double(size.height)]
        guard values.allSatisfy(\.isFinite), size.width >= 0, size.height >= 0 else {
            return nil
        }
        width = values[0]
        height = values[1]
    }
}

struct AndroidMetalGeometryMetricsSnapshot: Equatable, Sendable {
    let generation: UInt64
    let drawableSize: AndroidMetalDiagnosticSize?
    let viewBounds: AndroidMetalDiagnosticRect?
    let windowFrame: AndroidMetalDiagnosticRect?
    let contentRect: AndroidMetalDiagnosticRect?
    let liveResizeBeginCount: UInt64
    let liveResizeEndCount: UInt64
    let geometryChangeCount: UInt64
}

/// Bounded state for the resize benchmark. It fences callbacks by the same
/// surface generation as presentation metrics and accepts only finite,
/// non-negative sizes. A new geometry value increments the change counter;
/// repeated AppKit notifications for the same value do not.
struct AndroidMetalGeometryMetricsState: Equatable, Sendable {
    private struct Geometry: Equatable, Sendable {
        let drawableSize: AndroidMetalDiagnosticSize
        let viewBounds: AndroidMetalDiagnosticRect
        let windowFrame: AndroidMetalDiagnosticRect?
        let contentRect: AndroidMetalDiagnosticRect?
    }

    private(set) var generation: UInt64 = 0
    private(set) var drawableSize: AndroidMetalDiagnosticSize?
    private(set) var viewBounds: AndroidMetalDiagnosticRect?
    private(set) var windowFrame: AndroidMetalDiagnosticRect?
    private(set) var contentRect: AndroidMetalDiagnosticRect?
    private(set) var liveResizeBeginCount: UInt64 = 0
    private(set) var liveResizeEndCount: UInt64 = 0
    private(set) var geometryChangeCount: UInt64 = 0
    private var lastGeometry: Geometry?
    private var lastLiveResize = false

    mutating func beginGeneration(_ generation: UInt64) {
        self.generation = generation
        drawableSize = nil
        viewBounds = nil
        windowFrame = nil
        contentRect = nil
        liveResizeBeginCount = 0
        liveResizeEndCount = 0
        geometryChangeCount = 0
        lastGeometry = nil
        lastLiveResize = false
    }

    @discardableResult
    mutating func record(
        drawableSize: CGSize,
        viewBounds: CGRect,
        windowFrame: CGRect?,
        contentRect: CGRect?,
        inLiveResize: Bool,
        generation: UInt64? = nil
    ) -> Bool {
        guard generation == nil || generation == self.generation,
              let drawableSize = AndroidMetalDiagnosticSize(drawableSize),
              let viewBounds = AndroidMetalDiagnosticRect(viewBounds)
        else { return false }
        // A supplied non-finite optional rectangle is invalid input, rather
        // than an absent window. Preserve a nil rectangle only when the
        // caller genuinely has no attached window/content rect.
        let normalizedWindowFrame: AndroidMetalDiagnosticRect?
        if let windowFrame {
            guard let value = AndroidMetalDiagnosticRect(windowFrame) else { return false }
            normalizedWindowFrame = value
        } else {
            normalizedWindowFrame = nil
        }
        let normalizedContentRect: AndroidMetalDiagnosticRect?
        if let contentRect {
            guard let value = AndroidMetalDiagnosticRect(contentRect) else { return false }
            normalizedContentRect = value
        } else {
            normalizedContentRect = nil
        }

        let nextGeometry = Geometry(
            drawableSize: drawableSize,
            viewBounds: viewBounds,
            windowFrame: normalizedWindowFrame,
            contentRect: normalizedContentRect
        )
        if nextGeometry != lastGeometry {
            geometryChangeCount &+= 1
            lastGeometry = nextGeometry
        }
        if inLiveResize && !lastLiveResize {
            liveResizeBeginCount &+= 1
        } else if !inLiveResize && lastLiveResize {
            liveResizeEndCount &+= 1
        }
        lastLiveResize = inLiveResize
        self.drawableSize = drawableSize
        self.viewBounds = viewBounds
        self.windowFrame = normalizedWindowFrame
        self.contentRect = normalizedContentRect
        return true
    }

    var snapshot: AndroidMetalGeometryMetricsSnapshot {
        AndroidMetalGeometryMetricsSnapshot(
            generation: generation,
            drawableSize: drawableSize,
            viewBounds: viewBounds,
            windowFrame: windowFrame,
            contentRect: contentRect,
            liveResizeBeginCount: liveResizeBeginCount,
            liveResizeEndCount: liveResizeEndCount,
            geometryChangeCount: geometryChangeCount
        )
    }
}

/// A bounded native presentation surface for the Android guest.
///
/// RuntimeBridge still owns the MMAP copy and ACK protocol. This view only
/// consumes the resulting typed RGBA frame and keeps the guest presentation
/// out of SwiftUI's image/layout pipeline. The private path uses three
/// persistent staging buffers and textures; unified-memory devices request
/// three buffer-backed linear textures by default. Both remain bounded and
/// avoid retaining an unbounded queue of 1600x900 frames.
private struct AndroidMetalVertex {
    var position: SIMD2<Float>
    var texCoord: SIMD2<Float>
}

private struct AndroidMetalUniforms {
    var scale: SIMD2<Float>
    var uvOrigin: SIMD2<Float>
    var uvAxisU: SIMD2<Float>
    var uvAxisV: SIMD2<Float>
}

/// The upload path is intentionally process-local. The shared path removes
/// the private texture and upload blit, but it still copies the typed frame
/// bytes into a bounded MTLBuffer ring; it is not an end-to-end zero-copy
/// transport.
enum AndroidMetalUploadMode: String, Equatable, Sendable {
    case privateGPU = "private"
    case shared
    /// The guest producer hands the host an IOSurface Mach right.  Metal
    /// samples the imported surface directly; there is no CPU pixel buffer or
    /// upload command in this mode.
    case iosurface

    static func requested(
        from environment: [String: String],
        hasUnifiedMemory: Bool = false
    ) -> Self {
        switch environment["MEOMEOPLAYER_METAL_UPLOAD_MODE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case Self.privateGPU.rawValue:
            return .privateGPU
        case Self.shared.rawValue:
            return .shared
        default:
            return hasUnifiedMemory ? .shared : .privateGPU
        }
    }
}

/// Layout contract for a linear rgba8 texture backed by a shared MTLBuffer.
/// Keeping the arithmetic separate from Metal allocation makes the alignment
/// and bounded-ring byte accounting deterministic and independently testable.
struct AndroidMetalSharedTextureLayout: Equatable, Sendable {
    let width: Int
    let height: Int
    let sourceBytesPerRow: Int
    let bytesPerRow: Int
    let alignment: Int
    let bytesPerSlot: Int
    let requestedAllocationBytes: Int

    static func make(
        width: Int,
        height: Int,
        alignment: Int,
        slotCount: Int
    ) -> Self? {
        guard width > 0, height > 0, alignment > 0, slotCount > 0 else {
            return nil
        }
        let sourceRowResult = width.multipliedReportingOverflow(by: 4)
        guard !sourceRowResult.overflow else { return nil }
        let sourceBytesPerRow = sourceRowResult.partialValue
        let remainder = sourceBytesPerRow % alignment
        let padding = remainder == 0 ? 0 : alignment - remainder
        let paddedRowResult = sourceBytesPerRow.addingReportingOverflow(padding)
        guard !paddedRowResult.overflow else { return nil }
        let bytesPerRow = paddedRowResult.partialValue
        let slotBytesResult = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !slotBytesResult.overflow else { return nil }
        let bytesPerSlot = slotBytesResult.partialValue
        let allocationResult = bytesPerSlot.multipliedReportingOverflow(by: slotCount)
        guard !allocationResult.overflow else { return nil }
        return Self(
            width: width,
            height: height,
            sourceBytesPerRow: sourceBytesPerRow,
            bytesPerRow: bytesPerRow,
            alignment: alignment,
            bytesPerSlot: bytesPerSlot,
            requestedAllocationBytes: allocationResult.partialValue
        )
    }
}

private final class AndroidMetalFrameSlot: @unchecked Sendable {
    enum State {
        case free
        case uploading
        case ready
        case rendering
        /// The most recently completed presentation. Keep this slot alive so
        /// drawable-size changes and AppKit exposure can redraw without
        /// requiring another guest frame. A slot returns to `.free` only from
        /// the render command-buffer completion handler, which is the GPU
        /// reuse fence for both upload modes.
        case presented
    }

    let texture: MTLTexture
    let stagingBuffer: MTLBuffer
    /// Tightly packed for the private staging buffer and padded to the device
    /// linear-texture alignment for a shared buffer-backed texture.
    let bytesPerRow: Int
    var state: State = .free
    var sequence: UInt64 = 0

    init(texture: MTLTexture, stagingBuffer: MTLBuffer, bytesPerRow: Int) {
        self.texture = texture
        self.stagingBuffer = stagingBuffer
        self.bytesPerRow = bytesPerRow
    }
}

/// A cached Metal view of one IOSurface identity.  The cache deliberately
/// retains only the MTLTexture binding; the producer lease is owned by the
/// presentation slot below and is released after the GPU is finished.
private final class AndroidMetalIOSurfaceBinding: @unchecked Sendable {
    let surfaceID: UInt32
    let slot: UInt32
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let pixelFormat: UInt32
    /// Diagnostic size of the producer-owned IOSurface represented by this
    /// Metal view. The binding does not own that storage; the corresponding
    /// frame lease does.
    let allocationBytes: Int
    let texture: MTLTexture

    init(
        surfaceID: UInt32,
        slot: UInt32,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        pixelFormat: UInt32,
        allocationBytes: Int,
        texture: MTLTexture
    ) {
        self.surfaceID = surfaceID
        self.slot = slot
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.pixelFormat = pixelFormat
        self.allocationBytes = allocationBytes
        self.texture = texture
    }
}

private final class AndroidMetalIOSurfaceSlot: @unchecked Sendable {
    enum State {
        case free
        case importing
        case ready
        case rendering
        case presented
    }

    let binding: AndroidMetalIOSurfaceBinding
    var frame: IOSurfaceDisplayFrame?
    var state: State = .free
    var sequence: UInt64 = 0

    init(binding: AndroidMetalIOSurfaceBinding, frame: IOSurfaceDisplayFrame) {
        self.binding = binding
        self.frame = frame
    }
}

/// Optional, low-rate diagnostics for an actual player AB run. It is
/// disabled unless the process receives `MEOMEOPLAYER_METAL_METRICS_PATH`.
/// No RGBA bytes are retained in the report and writes are coalesced to at
/// most approximately once per second.
private final class AndroidMetalPresentationMetrics: @unchecked Sendable {
    private struct Snapshot: Codable {
        let schema: Int
        let generatedAt: Date
        let received: UInt64
        let uploaded: UInt64
        /// Includes private-texture upload blit command buffers and drawable
        /// render command buffers. Shared-buffer uploads are CPU copies and
        /// therefore contribute only their drawable render command buffers.
        let submitted: UInt64
        /// Completion count for the same upload and render command buffers;
        /// shared-buffer uploads have no upload command buffer to complete.
        let completed: UInt64
        let presented: UInt64
        /// Unique typed transport sequences presented. A new sequence can
        /// still contain identical guest pixels; this is not a game/content
        /// FPS measurement.
        let uniqueContentPresented: UInt64
        let droppedOrCoalesced: UInt64
        let errors: UInt64
        let generation: UInt64
        let requestedUploadMode: String
        let actualUploadMode: String
        let uploadModeFallback: String?
        let textureSlots: Int
        let textureBytes: Int
        let stagingBytes: Int
        let allocationBytes: Int
        let requestedAllocationBytes: Int
        /// Bytes in the host's bounded IOSurface texture-binding cache. This
        /// is a Metal view of producer-owned storage, not a CPU pixel copy.
        let iosurfaceBindingBytes: Int
        let cpuPixelBytesCopied: UInt64
        let displayUploadBytes: UInt64
        let width: Int
        let height: Int
        let drawableSize: AndroidMetalDiagnosticSize?
        let viewBounds: AndroidMetalDiagnosticRect?
        let windowFrame: AndroidMetalDiagnosticRect?
        let contentRect: AndroidMetalDiagnosticRect?
        let liveResizeBeginCount: UInt64
        let liveResizeEndCount: UInt64
        let geometryChangeCount: UInt64
        let presentedWindowFPS: Double?
        let uniqueContentPresentedWindowFPS: Double?
        let presentedIntervalP50Milliseconds: Double?
        let presentedIntervalP95Milliseconds: Double?
        let lastPresentedTime: Double?
        let recentPresentedTimes: [Double]
        let recentUniqueContentPresentedTimes: [Double]
        let recentPresentedIntervalsMilliseconds: [Double]
        /// Presentation-path diagnostics.  These counters distinguish a
        /// drawable that was never acquired from a drawable whose command
        /// buffer completed but was skipped by the window server.
        let drawAttempts: UInt64
        let drawableUnavailable: UInt64
        let renderPassDescriptorUnavailable: UInt64
        let drawSkippedForVisibility: UInt64
        let drawRetryExhausted: UInt64
        let presentedCallbackCount: UInt64
        let presentedTimeZeroCount: UInt64
        let visibilityTransitions: UInt64
        let presentationVisibility: String
        let applicationVisible: Bool
        let windowVisible: Bool
        let windowOcclusionVisible: Bool
        let windowMiniaturized: Bool
        let windowInLiveResize: Bool
        let viewHidden: Bool
        let visibleRectEmpty: Bool
    }

    private let outputURL: URL?
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "dev.meomeoplayer.metal-metrics", qos: .utility, autoreleaseFrequency: .workItem)
    private var writeScheduled = false
    private var received: UInt64 = 0
    private var uploaded: UInt64 = 0
    private var submitted: UInt64 = 0
    private var completed: UInt64 = 0
    private var presented: UInt64 = 0
    private var droppedOrCoalesced: UInt64 = 0
    private var errors: UInt64 = 0
    private var generation: UInt64 = 0
    private let requestedUploadMode: String
    private var actualUploadMode = "unconfigured"
    private var uploadModeFallback: String?
    private var textureSlots = 0
    private var textureBytes = 0
    private var stagingBytes = 0
    private var allocationBytes = 0
    private var requestedAllocationBytes = 0
    private var iosurfaceBindingBytes = 0
    private var cpuPixelBytesCopied: UInt64 = 0
    private var displayUploadBytes: UInt64 = 0
    private var width = 0
    private var height = 0
    private var geometryMetrics = AndroidMetalGeometryMetricsState()
    private var lastPresentedTime: CFTimeInterval?
    private var presentedIntervals: [Double] = []
    private var presentedTimes: [Double] = []
    private var uniqueContentPresented: UInt64 = 0
    private var lastPresentedContentSequence: UInt64?
    private var uniqueContentPresentedTimes: [Double] = []
    private var drawAttempts: UInt64 = 0
    private var drawableUnavailable: UInt64 = 0
    private var renderPassDescriptorUnavailable: UInt64 = 0
    private var drawSkippedForVisibility: UInt64 = 0
    private var drawRetryExhausted: UInt64 = 0
    private var presentedCallbackCount: UInt64 = 0
    private var presentedTimeZeroCount: UInt64 = 0
    private var visibilityTransitions: UInt64 = 0
    private var presentationVisibility = AndroidMetalPresentationVisibility.detached.rawValue
    private var applicationVisible = false
    private var windowVisible = false
    private var windowOcclusionVisible = false
    private var windowMiniaturized = false
    private var windowInLiveResize = false
    private var viewHidden = false
    private var visibleRectEmpty = true

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        requestedMode: AndroidMetalUploadMode? = nil
    ) {
        requestedUploadMode = (requestedMode ?? AndroidMetalUploadMode.requested(from: environment)).rawValue
        if let path = environment["MEOMEOPLAYER_METAL_METRICS_PATH"],
           path.hasPrefix("/"),
           !path.isEmpty {
            outputURL = URL(fileURLWithPath: path).standardizedFileURL
        } else {
            outputURL = nil
        }
    }

    var isEnabled: Bool { outputURL != nil }

    func configure(
        slotCount: Int,
        width: Int,
        height: Int,
        textureBytes: Int,
        stagingBytes: Int,
        requestedAllocationBytes: Int,
        actualUploadMode: AndroidMetalUploadMode,
        uploadModeFallback: String? = nil,
        actualAllocationBytes: Int? = nil,
        generation: UInt64? = nil
    ) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        textureSlots = slotCount
        self.width = width
        self.height = height
        self.textureBytes = textureBytes
        self.stagingBytes = stagingBytes
        allocationBytes = actualAllocationBytes ?? slotCount * (textureBytes + stagingBytes)
        self.requestedAllocationBytes = requestedAllocationBytes
        self.actualUploadMode = actualUploadMode.rawValue
        self.uploadModeFallback = uploadModeFallback
        lock.unlock()
        scheduleWrite()
    }

    func setIOSurfaceBindingBytes(_ bytes: Int, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        iosurfaceBindingBytes = max(0, bytes)
        allocationBytes = iosurfaceBindingBytes
        lock.unlock()
        scheduleWrite()
    }

    func recordCPUCopy(bytes: Int, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        cpuPixelBytesCopied &+= UInt64(max(0, bytes))
        lock.unlock()
        scheduleWrite()
    }

    func recordDisplayUpload(bytes: Int, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        displayUploadBytes &+= UInt64(max(0, bytes))
        lock.unlock()
        scheduleWrite()
    }

    func receivedFrame(coalesced: Bool, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        received &+= 1
        if coalesced { droppedOrCoalesced &+= 1 }
        lock.unlock()
        scheduleWrite()
    }

    func uploadedFrame(generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        uploaded &+= 1
        lock.unlock()
        scheduleWrite()
    }

    func submittedFrame(generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        submitted &+= 1
        lock.unlock()
        scheduleWrite()
    }

    func completedFrame(success: Bool, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        completed &+= 1
        if !success { errors &+= 1 }
        lock.unlock()
        scheduleWrite()
    }

    func drawAttempt() {
        lock.lock()
        drawAttempts &+= 1
        lock.unlock()
        scheduleWrite()
    }

    func recordDrawableUnavailable(generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        drawableUnavailable &+= 1
        lock.unlock()
        scheduleWrite()
    }

    func recordRenderPassDescriptorUnavailable(generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        renderPassDescriptorUnavailable &+= 1
        lock.unlock()
        scheduleWrite()
    }

    func recordDrawSkippedForVisibility() {
        lock.lock()
        drawSkippedForVisibility &+= 1
        lock.unlock()
        scheduleWrite()
    }

    func recordDrawRetryExhausted(generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        drawRetryExhausted &+= 1
        lock.unlock()
        scheduleWrite()
    }

    func updateVisibility(
        _ visibility: AndroidMetalPresentationVisibility,
        applicationVisible: Bool,
        windowVisible: Bool,
        windowOcclusionVisible: Bool,
        windowMiniaturized: Bool,
        windowInLiveResize: Bool,
        viewHidden: Bool,
        visibleRectEmpty: Bool
    ) {
        lock.lock()
        if presentationVisibility != visibility.rawValue {
            visibilityTransitions &+= 1
        }
        presentationVisibility = visibility.rawValue
        self.applicationVisible = applicationVisible
        self.windowVisible = windowVisible
        self.windowOcclusionVisible = windowOcclusionVisible
        self.windowMiniaturized = windowMiniaturized
        self.windowInLiveResize = windowInLiveResize
        self.viewHidden = viewHidden
        self.visibleRectEmpty = visibleRectEmpty
        lock.unlock()
        scheduleWrite()
    }

    /// Capture only value types from the main-thread/AppKit lifecycle. The
    /// call is inert when metrics are disabled and never touches the file
    /// writer from a drawable or resize callback.
    func recordGeometry(
        drawableSize: CGSize,
        viewBounds: CGRect,
        windowFrame: CGRect?,
        contentRect: CGRect?,
        inLiveResize: Bool,
        generation: UInt64? = nil
    ) {
        guard outputURL != nil else { return }
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        _ = geometryMetrics.record(
            drawableSize: drawableSize,
            viewBounds: viewBounds,
            windowFrame: windowFrame,
            contentRect: contentRect,
            inLiveResize: inLiveResize,
            generation: generation
        )
        lock.unlock()
        scheduleWrite()
    }

    func presentationError(generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        errors &+= 1
        lock.unlock()
        scheduleWrite()
    }

    /// Start a new surface generation while preserving process counters. Old
    /// drawable callbacks are fenced by the surface generation and do not
    /// contaminate the new interval/FPS windows.
    @discardableResult
    func beginPresentationGeneration() -> UInt64 {
        lock.lock()
        generation &+= 1
        let nextGeneration = generation
        geometryMetrics.beginGeneration(nextGeneration)
        iosurfaceBindingBytes = 0
        cpuPixelBytesCopied = 0
        displayUploadBytes = 0
        allocationBytes = 0
        lastPresentedContentSequence = nil
        lastPresentedTime = nil
        presentedIntervals.removeAll(keepingCapacity: true)
        presentedTimes.removeAll(keepingCapacity: true)
        uniqueContentPresentedTimes.removeAll(keepingCapacity: true)
        lock.unlock()
        scheduleWrite()
        return nextGeneration
    }

    func presentedFrame(at time: CFTimeInterval, sequence: UInt64, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        // The presented handler is still meaningful when Metal reports a
        // zero timestamp: the SDK uses zero for a drawable that was skipped
        // or never reached the screen. Keep that callback visible in the
        // diagnostics instead of silently turning it into a flat counter.
        presentedCallbackCount &+= 1
        guard time > 0, time.isFinite else {
            presentedTimeZeroCount &+= 1
            lock.unlock()
            scheduleWrite()
            return
        }
        // CAMetalLayer may deliver a handler more than once for a drawable,
        // and a display can report an out-of-order timestamp during a
        // resize. Neither is a new presentation. Keep the timestamp stream
        // monotonic so FPS and interval statistics cannot move backwards.
        if let lastPresentedTime, time <= lastPresentedTime {
            lock.unlock()
            scheduleWrite()
            return
        }
        presented &+= 1
        if let lastPresentedTime, time > lastPresentedTime {
            presentedIntervals.append((time - lastPresentedTime) * 1_000)
            if presentedIntervals.count > 600 {
                presentedIntervals.removeFirst(presentedIntervals.count - 600)
            }
        }
        presentedTimes.append(time)
        if presentedTimes.count > 600 {
            presentedTimes.removeFirst(presentedTimes.count - 600)
        }
        if lastPresentedContentSequence.map({ sequence > $0 }) ?? true {
            uniqueContentPresented &+= 1
            uniqueContentPresentedTimes.append(time)
            if uniqueContentPresentedTimes.count > 600 {
                uniqueContentPresentedTimes.removeFirst(uniqueContentPresentedTimes.count - 600)
            }
            lastPresentedContentSequence = sequence
        }
        self.lastPresentedTime = time
        lock.unlock()
        scheduleWrite()
    }

    private func scheduleWrite() {
        guard outputURL != nil else { return }
        lock.lock()
        guard !writeScheduled else {
            lock.unlock()
            return
        }
        writeScheduled = true
        lock.unlock()
        writeQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.writeSnapshot()
        }
    }

    private func writeSnapshot() {
        guard let outputURL else { return }
        let snapshot: Snapshot
        lock.lock()
        let intervals = presentedIntervals.sorted()
        let windowFPS: Double?
        if presentedTimes.count >= 2,
           let first = presentedTimes.first,
           let last = presentedTimes.last,
           last > first {
            windowFPS = Double(presentedTimes.count - 1) / (last - first)
        } else {
            windowFPS = nil
        }
        let uniqueWindowFPS: Double?
        if uniqueContentPresentedTimes.count >= 2,
           let first = uniqueContentPresentedTimes.first,
           let last = uniqueContentPresentedTimes.last,
           last > first {
            uniqueWindowFPS = Double(uniqueContentPresentedTimes.count - 1) / (last - first)
        } else {
            uniqueWindowFPS = nil
        }
        let geometry = geometryMetrics.snapshot
        snapshot = Snapshot(
            // Keep the existing metrics schema stable; the mode and
            // allocation fields are additive diagnostics for the AB run.
            schema: 1,
            generatedAt: Date(),
            received: received,
            uploaded: uploaded,
            submitted: submitted,
            completed: completed,
            presented: presented,
            uniqueContentPresented: uniqueContentPresented,
            droppedOrCoalesced: droppedOrCoalesced,
            errors: errors,
            generation: generation,
            requestedUploadMode: requestedUploadMode,
            actualUploadMode: actualUploadMode,
            uploadModeFallback: uploadModeFallback,
            textureSlots: textureSlots,
            textureBytes: textureBytes,
            stagingBytes: stagingBytes,
            allocationBytes: allocationBytes,
            requestedAllocationBytes: requestedAllocationBytes,
            iosurfaceBindingBytes: iosurfaceBindingBytes,
            cpuPixelBytesCopied: cpuPixelBytesCopied,
            displayUploadBytes: displayUploadBytes,
            width: width,
            height: height,
            drawableSize: geometry.drawableSize,
            viewBounds: geometry.viewBounds,
            windowFrame: geometry.windowFrame,
            contentRect: geometry.contentRect,
            liveResizeBeginCount: geometry.liveResizeBeginCount,
            liveResizeEndCount: geometry.liveResizeEndCount,
            geometryChangeCount: geometry.geometryChangeCount,
            presentedWindowFPS: windowFPS,
            uniqueContentPresentedWindowFPS: uniqueWindowFPS,
            presentedIntervalP50Milliseconds: Self.percentile(intervals, fraction: 0.50),
            presentedIntervalP95Milliseconds: Self.percentile(intervals, fraction: 0.95),
            lastPresentedTime: lastPresentedTime.map { Double($0) },
            recentPresentedTimes: presentedTimes,
            recentUniqueContentPresentedTimes: uniqueContentPresentedTimes,
            recentPresentedIntervalsMilliseconds: presentedIntervals,
            drawAttempts: drawAttempts,
            drawableUnavailable: drawableUnavailable,
            renderPassDescriptorUnavailable: renderPassDescriptorUnavailable,
            drawSkippedForVisibility: drawSkippedForVisibility,
            drawRetryExhausted: drawRetryExhausted,
            presentedCallbackCount: presentedCallbackCount,
            presentedTimeZeroCount: presentedTimeZeroCount,
            visibilityTransitions: visibilityTransitions,
            presentationVisibility: presentationVisibility,
            applicationVisible: applicationVisible,
            windowVisible: windowVisible,
            windowOcclusionVisible: windowOcclusionVisible,
            windowMiniaturized: windowMiniaturized,
            windowInLiveResize: windowInLiveResize,
            viewHidden: viewHidden,
            visibleRectEmpty: visibleRectEmpty
        )
        writeScheduled = false
        lock.unlock()

        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        do {
            let directory = outputURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: outputURL, options: [.atomic])
        } catch {
            // Metrics are diagnostic only. A non-writable path must never
            // affect guest presentation or input.
        }
    }

    private static func percentile(_ sortedValues: [Double], fraction: Double) -> Double? {
        guard !sortedValues.isEmpty else { return nil }
        let index = min(sortedValues.count - 1, max(0, Int((Double(sortedValues.count - 1) * fraction).rounded())))
        return sortedValues[index]
    }
}

final class AndroidMetalSurface: MTKView, MTKViewDelegate {
    private static let frameSlotCount = 3
    private static let iosurfaceSlotCount = 3

    private static let shaderSource = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct OrbitVertex {
        float2 position;
        float2 texCoord;
    };

    struct OrbitUniforms {
        float2 scale;
        float2 uvOrigin;
        float2 uvAxisU;
        float2 uvAxisV;
    };

    struct OrbitVertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex OrbitVertexOut orbit_vertex(
        uint vertexID [[vertex_id]],
        constant OrbitVertex *vertices [[buffer(0)]],
        constant OrbitUniforms &uniforms [[buffer(1)]]) {
        OrbitVertexOut out;
        OrbitVertex inputVertex = vertices[vertexID];
        out.position = float4(inputVertex.position * uniforms.scale, 0.0, 1.0);
        out.texCoord = uniforms.uvOrigin
            + inputVertex.texCoord.x * uniforms.uvAxisU
            + inputVertex.texCoord.y * uniforms.uvAxisV;
        return out;
    }

    fragment float4 orbit_fragment(
        OrbitVertexOut in [[stage_in]],
        texture2d<float, access::sample> source [[texture(0)]],
        sampler sourceSampler [[sampler(0)]]) {
        float4 color = source.sample(sourceSampler, in.texCoord);
        return float4(color.rgb, 1.0);
    }
    """#

    /// Keep the production quad in one place so the bounded GPU readback
    /// harness below exercises the same vertex layout and shader source as the
    /// live MTKView path. The harness is diagnostic only; production frames
    /// still remain IOSurface-backed and never pass through CPU readback.
    private static let quadVertices = [
        AndroidMetalVertex(position: SIMD2(-1, 1), texCoord: SIMD2(0, 0)),
        AndroidMetalVertex(position: SIMD2(-1, -1), texCoord: SIMD2(0, 1)),
        AndroidMetalVertex(position: SIMD2(1, -1), texCoord: SIMD2(1, 1)),
        AndroidMetalVertex(position: SIMD2(-1, 1), texCoord: SIMD2(0, 0)),
        AndroidMetalVertex(position: SIMD2(1, -1), texCoord: SIMD2(1, 1)),
        AndroidMetalVertex(position: SIMD2(1, 1), texCoord: SIMD2(1, 0)),
    ]

    enum ProductionShaderReadbackError: Error, LocalizedError {
        case invalidSource
        case unavailableDevice
        case missingMetalResource(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidSource:
                return "The production shader readback source does not match the raw guest dimensions."
            case .unavailableDevice:
                return "No hardware Metal device is available for the production shader readback."
            case let .missingMetalResource(resource):
                return "The production shader readback could not create \(resource)."
            case let .commandFailed(status):
                return "The production shader readback command failed: \(status)."
            }
        }
    }

    /// Execute the exact production vertex/fragment shader against a small
    /// shared-memory texture and read the rendered target back for a bounded
    /// rotation assertion. This is intentionally test/diagnostic support;
    /// the live path samples IOSurface textures directly and never calls it.
    static func renderProductionShaderReadback(
        sourceData: Data,
        sourceWidth: Int,
        sourceHeight: Int,
        transform: GuestDisplayPresentationTransform,
        device suppliedDevice: MTLDevice? = nil
    ) throws -> (data: Data, width: Int, height: Int) {
        guard sourceWidth == transform.rawSize.width,
              sourceHeight == transform.rawSize.height,
              sourceWidth > 0,
              sourceHeight > 0,
              sourceData.count == sourceWidth * sourceHeight * 4 else {
            throw ProductionShaderReadbackError.invalidSource
        }
        guard let device = suppliedDevice ?? MTLCreateSystemDefaultDevice() else {
            throw ProductionShaderReadbackError.unavailableDevice
        }
        guard let commandQueue = device.makeCommandQueue() else {
            throw ProductionShaderReadbackError.missingMetalResource("command queue")
        }
        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vertex = library.makeFunction(name: "orbit_vertex"),
              let fragment = library.makeFunction(name: "orbit_fragment") else {
            throw ProductionShaderReadbackError.missingMetalResource("production shader library")
        }
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = vertex
        pipelineDescriptor.fragmentFunction = fragment
        pipelineDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: pipelineDescriptor) else {
            throw ProductionShaderReadbackError.missingMetalResource("production render pipeline")
        }

        let sourceDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: sourceWidth,
            height: sourceHeight,
            mipmapped: false
        )
        sourceDescriptor.usage = [.shaderRead]
        sourceDescriptor.storageMode = .shared
        guard let source = device.makeTexture(descriptor: sourceDescriptor) else {
            throw ProductionShaderReadbackError.missingMetalResource("source texture")
        }
        sourceData.withUnsafeBytes { bytes in
            source.replace(
                region: MTLRegionMake2D(0, 0, sourceWidth, sourceHeight),
                mipmapLevel: 0,
                withBytes: bytes.baseAddress!,
                bytesPerRow: sourceWidth * 4
            )
        }

        let logicalWidth = transform.logicalSize.width
        let logicalHeight = transform.logicalSize.height
        let targetDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: logicalWidth,
            height: logicalHeight,
            mipmapped: false
        )
        targetDescriptor.usage = [.renderTarget, .shaderRead]
        targetDescriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: targetDescriptor) else {
            throw ProductionShaderReadbackError.missingMetalResource("readback target texture")
        }
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .notMipmapped
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor),
              let vertexBuffer = device.makeBuffer(
                  bytes: Self.quadVertices,
                  length: MemoryLayout<AndroidMetalVertex>.stride * Self.quadVertices.count,
                  options: .storageModeShared
              ),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw ProductionShaderReadbackError.missingMetalResource("readback command resources")
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw ProductionShaderReadbackError.missingMetalResource("readback render encoder")
        }
        let affine = transform.uvAffine
        var uniforms = AndroidMetalUniforms(
            scale: SIMD2(1, 1),
            uvOrigin: affine.origin,
            uvAxisU: affine.axisU,
            uvAxisV: affine.axisV
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(
            &uniforms,
            length: MemoryLayout<AndroidMetalUniforms>.stride,
            index: 1
        )
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Self.quadVertices.count)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else {
            throw ProductionShaderReadbackError.commandFailed(String(describing: commandBuffer.status))
        }

        var output = Data(count: logicalWidth * logicalHeight * 4)
        output.withUnsafeMutableBytes { bytes in
            target.getBytes(
                bytes.baseAddress!,
                bytesPerRow: logicalWidth * 4,
                from: MTLRegionMake2D(0, 0, logicalWidth, logicalHeight),
                mipmapLevel: 0
            )
        }
        return (output, logicalWidth, logicalHeight)
    }

    private let metalDevice: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let samplerState: MTLSamplerState?
    private let vertexBuffer: MTLBuffer?
    private let uploadQueue = DispatchQueue(label: "dev.meomeoplayer.android-metal-upload", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let stateLock = NSLock()
    private let requestedUploadMode: AndroidMetalUploadMode
    private let metrics: AndroidMetalPresentationMetrics
    /// Non-nil when the hardware Metal surface could not be initialized. The
    /// SwiftUI wrapper renders this message over the guest canvas instead of
    /// leaving an indistinguishable black rectangle.
    let initializationError: String?
    private enum DrawRetryOperation {
        case redraw
        case allocate(width: Int, height: Int)
    }

    /// A failed drawable acquisition is usually a short AppKit/Metal
    /// transition (exposure, resize, or layer reconfiguration). Keep this
    /// retry bounded so a hidden or broken surface cannot create a per-frame
    /// task stream.
    private static let drawRetryDelays: [TimeInterval] = [0.016, 0.050, 0.150]
    private var slots: [AndroidMetalFrameSlot] = []
    private var latestPending: DisplayRawFrame?
    private var uploadWorkScheduled = false
    private var surfaceBindings: [AndroidMetalIOSurfaceBinding] = []
    private var surfaceSlots: [AndroidMetalIOSurfaceSlot] = []
    private var latestPendingSurface: IOSurfaceDisplayFrame?
    private var surfaceUploadWorkScheduled = false
    private var surfacePresentedSlot: AndroidMetalIOSurfaceSlot?
    private var surfaceMode = false
    private var lastPresentedSurfaceSequence: UInt64 = 0
    private var hasPresentedSurfaceSequence = false
    private var lastSubmittedSurfaceSequence: UInt64 = 0
    private var hasSubmittedSurfaceSequence = false
    private var displayWidth = 0
    private var displayHeight = 0
    /// Shared with the bridge's validated orientation state. The transform
    /// changes only shader UVs; IOSurface/texture storage stays raw.
    private var presentationTransform: GuestDisplayPresentationTransform?
    /// All slots in a generation use one allocation strategy. Access is
    /// protected by stateLock because an old upload task can overlap resize.
    private var activeUploadMode: AndroidMetalUploadMode = .privateGPU
    /// The slot that supplied the last completed presentation. It remains in
    /// the bounded ring in `.presented` state until a newer frame completes.
    private var presentedSlot: AndroidMetalFrameSlot?
    private var lastPresentedSequence: UInt64 = 0
    private var hasPresentedSequence = false
    private var lastSubmittedSequence: UInt64 = 0
    private var hasSubmittedSequence = false
    /// In-flight upload/render callbacks from a stopped or resized surface
    /// must not mutate the next frame generation or its diagnostics.
    private var presentationGeneration: UInt64 = 0
    private var metricsGeneration: UInt64 = 0
    /// AppKit visibility is sampled on the main thread and cached here. The
    /// upload worker consults only this value under `stateLock`; it never
    /// reaches back into `NSView`/`NSWindow` from a background queue.
    private var presentationVisibility: AndroidMetalPresentationVisibility = .detached
    private var windowNotificationObservers: [NSObjectProtocol] = []
    /// Main-thread callback used by the display bridge to keep its native
    /// IOSurface request budget aligned with the screen containing this
    /// player window. The callback reports AppKit's advertised maximum only;
    /// it is not a physical scan-out measurement.
    var onWindowMaximumFramesPerSecondChange: ((Int?) -> Void)?
    private var hasReportedWindowMaximumFramesPerSecond = false
    private var lastReportedWindowMaximumFramesPerSecond: Int?
    /// These values are main-thread lifecycle state. The work item is also
    /// scheduled on the main queue; `drawRetryToken` invalidates a queued
    /// item even when DispatchWorkItem.cancel() cannot remove it from the
    /// queue. The captured generation/metric generation fence old surfaces.
    private var drawRetryWorkItem: DispatchWorkItem?
    private var drawRetryToken: UInt64 = 0
    private var drawRetryAttempt = 0
    private var drawRetryGeneration: UInt64 = 0
    private var drawRetryMetricGeneration: UInt64 = 0
    private var drawRetryOperation: DrawRetryOperation?
    private var drawRetryFailureMessage: String?
    var onPresentationFailure: ((String?) -> Void)?
    private var hasReportedRecoverableFailure = false

    override init(frame frameRect: NSRect, device: MTLDevice?) {
        let resolvedDevice = device
        let resolvedEnvironment = ProcessInfo.processInfo.environment
        let resolvedRequestedUploadMode = AndroidMetalUploadMode.requested(
            from: resolvedEnvironment,
            hasUnifiedMemory: resolvedDevice?.hasUnifiedMemory ?? false
        )
        metalDevice = resolvedDevice
        requestedUploadMode = resolvedRequestedUploadMode
        metrics = AndroidMetalPresentationMetrics(
            environment: resolvedEnvironment,
            requestedMode: resolvedRequestedUploadMode
        )
        let resolvedCommandQueue = resolvedDevice?.makeCommandQueue()
        commandQueue = resolvedCommandQueue

        var failure: String?
        if resolvedDevice == nil {
            failure = "Metal device unavailable; the Android display requires hardware Metal."
        } else if resolvedCommandQueue == nil {
            failure = "Metal command queue could not be created."
        }

        var resolvedPipelineState: MTLRenderPipelineState?
        if let resolvedDevice,
           let library: MTLLibrary = {
               do {
                   return try resolvedDevice.makeLibrary(source: Self.shaderSource, options: nil)
               } catch {
                   failure = "Metal display shaders could not be compiled: \(error.localizedDescription)"
                   return nil
               }
           }(),
           let vertex = library.makeFunction(name: "orbit_vertex"),
           let fragment = library.makeFunction(name: "orbit_fragment") {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            do {
                resolvedPipelineState = try resolvedDevice.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                failure = "Metal display pipeline could not be created: \(error.localizedDescription)"
            }
        } else {
            if failure == nil {
                failure = "Metal display shader functions are unavailable."
            }
        }
        pipelineState = resolvedPipelineState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .notMipmapped
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        let resolvedSamplerState = resolvedDevice?.makeSamplerState(descriptor: samplerDescriptor)
        samplerState = resolvedSamplerState

        // Two triangles cover the complete aspect-fitted rectangle. The
        // former three-vertex triangle only rendered its lower-left half.
        let vertices = Self.quadVertices
        let resolvedVertexBuffer = resolvedDevice?.makeBuffer(
            bytes: vertices,
            length: MemoryLayout<AndroidMetalVertex>.stride * vertices.count,
            options: .storageModeShared
        )
        vertexBuffer = resolvedVertexBuffer
        if failure == nil, resolvedSamplerState == nil {
            failure = "Metal display sampler could not be created."
        }
        if failure == nil, resolvedVertexBuffer == nil {
            failure = "Metal display vertex buffer could not be allocated."
        }
        initializationError = failure

        super.init(frame: frameRect, device: resolvedDevice)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        delegate = self
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        if let initializationError {
            metrics.presentationError()
            toolTip = initializationError
            setAccessibilityLabel("Android display unavailable: \(initializationError)")
        }
    }

    required init(coder: NSCoder) {
        fatalError("AndroidMetalSurface does not support storyboard construction")
    }

    deinit {
        invalidateDrawRetryChain()
        for observer in windowNotificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        onWindowMaximumFramesPerSecondChange = nil
    }

    /// Invalidate every queued display retry. DispatchWorkItem cancellation
    /// is not sufficient once an item has entered the main queue, so the
    /// token is the authoritative fence for queued closures.
    private func invalidateDrawRetryChain() {
        drawRetryToken &+= 1
        drawRetryWorkItem?.cancel()
        drawRetryWorkItem = nil
        drawRetryAttempt = 0
        drawRetryGeneration = 0
        drawRetryMetricGeneration = 0
        drawRetryOperation = nil
        drawRetryFailureMessage = nil
    }

    private func currentPresentationGenerations() -> (presentation: UInt64, metrics: UInt64) {
        stateLock.lock()
        let generations = (presentationGeneration, metricsGeneration)
        stateLock.unlock()
        return generations
    }

    private func drawRetryContextIsCurrent(
        token: UInt64,
        presentationGeneration: UInt64,
        metricsGeneration: UInt64
    ) -> Bool {
        guard token == drawRetryToken, drawRetryOperation != nil else { return false }
        stateLock.lock()
        let isCurrent = self.presentationGeneration == presentationGeneration
            && self.metricsGeneration == metricsGeneration
            && self.presentationVisibility.allowsPresentation
        stateLock.unlock()
        return isCurrent
    }

    private func scheduleDrawRetry(
        operation: DrawRetryOperation,
        presentationGeneration: UInt64,
        metricsGeneration: UInt64,
        failureMessage: String
    ) {
        guard drawRetryOperation == nil, drawRetryWorkItem == nil else { return }
        stateLock.lock()
        let isVisible = self.presentationVisibility.allowsPresentation
            && self.presentationGeneration == presentationGeneration
            && self.metricsGeneration == metricsGeneration
        stateLock.unlock()
        guard isVisible else { return }

        drawRetryToken &+= 1
        let token = drawRetryToken
        drawRetryAttempt = 0
        drawRetryGeneration = presentationGeneration
        drawRetryMetricGeneration = metricsGeneration
        drawRetryOperation = operation
        drawRetryFailureMessage = failureMessage
        armDrawRetry(token: token, attempt: 0)
    }

    private func armDrawRetry(token: UInt64, attempt: Int) {
        guard token == drawRetryToken,
              drawRetryOperation != nil,
              attempt < Self.drawRetryDelays.count else { return }

        drawRetryAttempt = attempt
        let delay = Self.drawRetryDelays[attempt]
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.drawRetryToken == token else { return }
            self.drawRetryWorkItem = nil
            self.runDrawRetry(token: token, attempt: attempt)
        }
        drawRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func runDrawRetry(token: UInt64, attempt: Int) {
        guard token == drawRetryToken,
              let operation = drawRetryOperation,
              drawRetryContextIsCurrent(
                  token: token,
                  presentationGeneration: drawRetryGeneration,
                  metricsGeneration: drawRetryMetricGeneration
              ) else {
            if token == drawRetryToken { invalidateDrawRetryChain() }
            return
        }

        switch operation {
        case .redraw:
            // MTKView is paused/event-driven. Re-arm the display request;
            // merely restoring the slot to `.ready` does not cause another
            // delegate draw after a transient nil drawable.
            needsDisplay = true

        case let .allocate(width, height):
            // This executes on the main queue, so allocation never reaches
            // back into AppKit from the upload worker. Preserve the pending
            // frame while retrying the same dimensions.
            if configureDimensionsIfNeeded(
                width: width,
                height: height,
                preservePendingFrame: true,
                invalidatesRetryChain: false
            ) {
                needsDisplay = true
                scheduleUploadIfNeeded()
                invalidateDrawRetryChain()
                return
            }
            let generations = currentPresentationGenerations()
            drawRetryGeneration = generations.presentation
            drawRetryMetricGeneration = generations.metrics
        }

        guard attempt + 1 < Self.drawRetryDelays.count else {
            scheduleFinalDrawRetryFailureCheck(token: token)
            return
        }

        armDrawRetry(token: token, attempt: attempt + 1)
    }

    private func scheduleFinalDrawRetryFailureCheck(token: UInt64) {
        guard token == drawRetryToken else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.drawRetryToken == token,
                  self.drawRetryContextIsCurrent(
                      token: token,
                      presentationGeneration: self.drawRetryGeneration,
                      metricsGeneration: self.drawRetryMetricGeneration
                  ) else { return }
            let operation = self.drawRetryOperation
            let metricGeneration = self.drawRetryMetricGeneration
            let message = self.drawRetryFailureMessage
                ?? "Metal could not present the Android display after bounded retries."
            self.invalidateDrawRetryChain()
            if let operation, case .allocate(width: _, height: _) = operation {
                // Allocation failure keeps the existing actionable error
                // semantics because no display texture ring exists.
                self.reportPresentationFailure(message)
            } else {
                // A drawable/render-pass transition can recover on a later
                // frame or visibility change. Do not poison the sticky
                // initialization overlay with a transient presentation gap.
                self.metrics.recordDrawRetryExhausted(generation: metricGeneration)
            }
        }
        drawRetryWorkItem = workItem
        // Give AppKit one turn to deliver the final needsDisplay request
        // before surfacing the existing actionable presentation failure.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016, execute: workItem)
    }

    func enqueue(_ frame: DisplayRawFrame) {
        let (pixelCount, pixelOverflow) = frame.width.multipliedReportingOverflow(by: frame.height)
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard frame.width > 0, frame.height > 0,
              !pixelOverflow, !byteOverflow,
              frame.rgba.count == byteCount else {
            reportPresentationFailure("The Android frame has invalid RGBA dimensions or byte count.")
            return
        }
        let dimensionsReady = configureDimensionsIfNeeded(width: frame.width, height: frame.height)
        stateLock.lock()
        let hadPending = latestPending != nil
        latestPending = frame
        let shouldSchedule = presentationVisibility.allowsPresentation && !uploadWorkScheduled
        let currentPresentationGeneration = presentationGeneration
        let currentMetricsGeneration = metricsGeneration
        if shouldSchedule { uploadWorkScheduled = true }
        stateLock.unlock()
        metrics.receivedFrame(coalesced: hadPending, generation: currentMetricsGeneration)
        if shouldSchedule { uploadQueue.async { [weak self] in self?.uploadLoop() } }
        if !dimensionsReady {
            scheduleDrawRetry(
                operation: .allocate(width: frame.width, height: frame.height),
                presentationGeneration: currentPresentationGeneration,
                metricsGeneration: currentMetricsGeneration,
                failureMessage: "Metal could not allocate the Android display texture ring for \(frame.width)×\(frame.height) after bounded retries."
            )
        }
    }

    private static let iosurfaceRGBA8PixelFormat: UInt32 = 0x5247_4241 // RGBA
    private static let iosurfaceBGRA8PixelFormat: UInt32 = 0x4247_5241 // BGRA

    /// Enqueue an IOSurface lease for direct Metal sampling. The lease is
    /// retained by a bounded surface slot, while the texture object itself is
    /// cached by IOSurface identity and producer slot without retaining the lease.
    func enqueue(_ frame: IOSurfaceDisplayFrame) {
        let metadata = frame.metadata
        let expectedRowBytes = metadata.width.multipliedReportingOverflow(by: 4)
        guard metadata.width > 0,
              metadata.height > 0,
              metadata.width <= 8_192,
              metadata.height <= 8_192,
              !expectedRowBytes.overflow,
              metadata.bytesPerRow >= expectedRowBytes.partialValue,
              metadata.pixelFormat == Self.iosurfaceRGBA8PixelFormat
                || metadata.pixelFormat == Self.iosurfaceBGRA8PixelFormat else {
            frame.complete()
            reportPresentationFailure("The Android IOSurface has unsupported dimensions, stride, or pixel format.")
            return
        }

        let allocationBytes = Int(IOSurfaceGetAllocSize(frame.surface))
        let dimensionsChanged = displayWidth != metadata.width || displayHeight != metadata.height
        displayWidth = metadata.width
        displayHeight = metadata.height
        stateLock.lock()
        surfaceMode = true
        let replaced = latestPendingSurface
        latestPendingSurface = frame
        let shouldSchedule = presentationVisibility.allowsPresentation && !surfaceUploadWorkScheduled
        let currentMetricsGeneration = metricsGeneration
        if shouldSchedule { surfaceUploadWorkScheduled = true }
        stateLock.unlock()
        replaced?.complete()

        metrics.receivedFrame(coalesced: replaced != nil, generation: currentMetricsGeneration)
        stateLock.lock()
        let hasSurfaceBindings = !surfaceBindings.isEmpty
        stateLock.unlock()
        if dimensionsChanged || !hasSurfaceBindings {
            stateLock.lock()
            let existingBindingBytes = surfaceBindings.reduce(into: 0) {
                $0 += $1.allocationBytes
            }
            stateLock.unlock()
            metrics.configure(
                slotCount: Self.iosurfaceSlotCount,
                width: metadata.width,
                height: metadata.height,
                textureBytes: allocationBytes,
                stagingBytes: 0,
                requestedAllocationBytes: allocationBytes * Self.iosurfaceSlotCount,
                actualUploadMode: .iosurface,
                // The IOSurface storage is producer-owned and is not a host
                // allocation.  `setIOSurfaceBindingBytes` replaces this with
                // the bounded imported-surface footprint once an import exists.
                actualAllocationBytes: existingBindingBytes,
                generation: currentMetricsGeneration
            )
        }
        if shouldSchedule {
            uploadQueue.async { [weak self] in self?.surfaceUploadLoop() }
        }
        if dimensionsChanged {
            invalidateDrawRetryChain()
        } else {
            needsDisplay = true
        }
    }

    private func iosurfaceTexturePixelFormat(_ pixelFormat: UInt32) -> MTLPixelFormat? {
        switch pixelFormat {
        case Self.iosurfaceRGBA8PixelFormat:
            return .rgba8Unorm
        case Self.iosurfaceBGRA8PixelFormat:
            return .bgra8Unorm
        default:
            return nil
        }
    }

    /// Return a cached IOSurface texture binding, creating at most three
    /// bindings. No frame lease is stored in this cache; slots own leases
    /// separately and release them when the GPU fence permits reuse.
    private func makeIOSurfaceBinding(
        for frame: IOSurfaceDisplayFrame,
        presentationGeneration expectedPresentationGeneration: UInt64
    ) -> AndroidMetalIOSurfaceBinding? {
        let metadata = frame.metadata
        let surfaceID = IOSurfaceGetID(frame.surface)
        stateLock.lock()
        guard surfaceMode,
              presentationGeneration == expectedPresentationGeneration,
              latestPendingSurface === frame else {
            stateLock.unlock()
            return nil
        }
        if let cached = surfaceBindings.first(where: {
            $0.surfaceID == surfaceID
                && $0.slot == metadata.slot
                && $0.width == metadata.width
                && $0.height == metadata.height
                && $0.bytesPerRow == metadata.bytesPerRow
                && $0.pixelFormat == metadata.pixelFormat
        }) {
            stateLock.unlock()
            return cached
        }
        stateLock.unlock()

        guard let device = metalDevice,
              let texturePixelFormat = iosurfaceTexturePixelFormat(metadata.pixelFormat) else {
            return nil
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: texturePixelFormat,
            width: metadata.width,
            height: metadata.height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(
            descriptor: descriptor,
            iosurface: frame.surface,
            plane: 0
        ) else {
            return nil
        }
        let binding = AndroidMetalIOSurfaceBinding(
            surfaceID: surfaceID,
            slot: metadata.slot,
            width: metadata.width,
            height: metadata.height,
            bytesPerRow: metadata.bytesPerRow,
            pixelFormat: metadata.pixelFormat,
            allocationBytes: Int(IOSurfaceGetAllocSize(frame.surface)),
            texture: texture
        )
        stateLock.lock()
        guard surfaceMode,
              presentationGeneration == expectedPresentationGeneration,
              latestPendingSurface === frame else {
            stateLock.unlock()
            return nil
        }
        if let cached = surfaceBindings.first(where: {
            $0.surfaceID == surfaceID
                && $0.slot == metadata.slot
                && $0.width == metadata.width
                && $0.height == metadata.height
                && $0.bytesPerRow == metadata.bytesPerRow
                && $0.pixelFormat == metadata.pixelFormat
        }) {
            stateLock.unlock()
            return cached
        }
        if surfaceBindings.count >= Self.iosurfaceSlotCount {
            let activeBindings = Set(
                surfaceSlots
                    .filter { $0.frame != nil && $0.state != .free }
                    .map { ObjectIdentifier($0.binding) }
            )
            if let index = surfaceBindings.firstIndex(where: {
                !activeBindings.contains(ObjectIdentifier($0))
            }) {
                surfaceBindings.remove(at: index)
            } else {
                stateLock.unlock()
                return nil
            }
        }
        surfaceBindings.append(binding)
        let actualBindingBytes = surfaceBindings.reduce(into: 0) {
            $0 += $1.allocationBytes
        }
        let bindingMetricsGeneration = metricsGeneration
        stateLock.unlock()
        metrics.setIOSurfaceBindingBytes(
            actualBindingBytes,
            generation: bindingMetricsGeneration
        )
        return binding
    }

    private func surfaceUploadLoop() {
        while true {
            stateLock.lock()
            guard presentationVisibility.allowsPresentation,
                  surfaceMode,
                  let frame = latestPendingSurface else {
                surfaceUploadWorkScheduled = false
                stateLock.unlock()
                return
            }
            let currentPresentationGeneration = presentationGeneration
            stateLock.unlock()

            guard let binding = makeIOSurfaceBinding(
                for: frame,
                presentationGeneration: currentPresentationGeneration
            ) else {
                stateLock.lock()
                let isCurrent = surfaceMode
                    && presentationGeneration == currentPresentationGeneration
                    && latestPendingSurface === frame
                if isCurrent { latestPendingSurface = nil }
                stateLock.unlock()
                if isCurrent {
                    frame.complete()
                    reportPresentationFailure("Metal could not import the Android IOSurface as a texture.")
                }
                continue
            }

            stateLock.lock()
            guard surfaceMode,
                  presentationVisibility.allowsPresentation,
                  latestPendingSurface === frame else {
                stateLock.unlock()
                continue
            }
            guard let freeIndex = surfaceSlots.firstIndex(where: { $0.state == .free })
                    ?? (surfaceSlots.count < Self.iosurfaceSlotCount ? surfaceSlots.count : nil) else {
                // Keep the newest lease pending until a GPU completion frees a
                // slot. This avoids acknowledging a frame merely because a
                // drawable is briefly back-pressured.
                surfaceUploadWorkScheduled = false
                stateLock.unlock()
                return
            }
            latestPendingSurface = nil
            let slot: AndroidMetalIOSurfaceSlot
            if freeIndex < surfaceSlots.count,
               surfaceSlots[freeIndex].binding === binding {
                slot = surfaceSlots[freeIndex]
                slot.frame = frame
            } else if freeIndex < surfaceSlots.count {
                surfaceSlots.remove(at: freeIndex)
                slot = AndroidMetalIOSurfaceSlot(binding: binding, frame: frame)
                surfaceSlots.append(slot)
            } else {
                slot = AndroidMetalIOSurfaceSlot(binding: binding, frame: frame)
                surfaceSlots.append(slot)
            }
            slot.state = .ready
            slot.sequence = frame.metadata.sequence
            let metricGeneration = metricsGeneration
            stateLock.unlock()

            metrics.uploadedFrame(generation: metricGeneration)
            DispatchQueue.main.async { [weak self] in
                self?.needsDisplay = true
            }
        }
    }

    private func scheduleSurfaceUploadIfNeeded() {
        stateLock.lock()
        guard presentationVisibility.allowsPresentation,
              surfaceMode,
              latestPendingSurface != nil,
              !surfaceUploadWorkScheduled else {
            stateLock.unlock()
            return
        }
        surfaceUploadWorkScheduled = true
        stateLock.unlock()
        uploadQueue.async { [weak self] in self?.surfaceUploadLoop() }
    }

    func clearFrame() {
        invalidateDrawRetryChain()
        stateLock.lock()
        presentationGeneration &+= 1
        latestPending = nil
        latestPendingSurface = nil
        presentedSlot = nil
        surfacePresentedSlot = nil
        lastPresentedSequence = 0
        hasPresentedSequence = false
        lastSubmittedSequence = 0
        hasSubmittedSequence = false
        lastPresentedSurfaceSequence = 0
        hasPresentedSurfaceSequence = false
        lastSubmittedSurfaceSequence = 0
        hasSubmittedSurfaceSequence = false
        surfaceMode = false
        // Drop the current slot generation as well. In-flight Metal command
        // buffers retain their old resources until completion, but their
        // callbacks will see an empty current slot set and cannot resurrect a
        // stale guest frame after a stop/reconnect.
        slots.removeAll(keepingCapacity: false)
        surfaceSlots.removeAll(keepingCapacity: false)
        surfaceBindings.removeAll(keepingCapacity: false)
        surfaceUploadWorkScheduled = false
        presentationTransform = nil
        stateLock.unlock()
        let nextMetricsGeneration = metrics.beginPresentationGeneration()
        stateLock.lock()
        metricsGeneration = nextMetricsGeneration
        stateLock.unlock()
        displayWidth = 0
        displayHeight = 0
        clearDisplayedDrawable()
        needsDisplay = true
    }

    /// Update the logical presentation mapping without touching the raw
    /// texture ring. This is the native rotation path: the next draw samples
    /// the same IOSurface/Metal texture through a different UV affine.
    func updatePresentationTransform(_ transform: GuestDisplayPresentationTransform?) {
        stateLock.lock()
        presentationTransform = transform
        stateLock.unlock()
        needsDisplay = true
    }

    /// Explicitly paint the drawable black when a session is cleared. MTKView
    /// can retain its last drawable contents across a stop/reconnect, and the
    /// normal `draw(in:)` path intentionally returns when there is no guest
    /// texture to present.
    private func clearDisplayedDrawable() {
        guard let descriptor = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }
        // Configure the attachment before creating the encoder. The render
        // pass descriptor is consumed at encoder creation; changing it after
        // that point does not reliably clear the drawable on reconnect.
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = clearColor
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            return
        }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateDrawRetryChain()
        removeWindowNotificationObservers()
        if let window {
            installWindowNotificationObservers(for: window)
            refreshPresentationVisibility()
            needsDisplay = true
            scheduleUploadIfNeeded()
            scheduleSurfaceUploadIfNeeded()
        } else {
            reportWindowMaximumFramesPerSecond(nil)
            updatePresentationVisibility(
                .detached,
                applicationVisible: false,
                windowVisible: false,
                windowOcclusionVisible: false,
                windowMiniaturized: false,
                windowInLiveResize: false,
                viewHidden: true,
                visibleRectEmpty: true
            )
            clearFrame()
            recordGeometryMetrics()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        refreshPresentationVisibility()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshPresentationVisibility()
    }

    private func installWindowNotificationObservers(for window: NSWindow) {
        let notificationCenter = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didExposeNotification,
            NSWindow.didResizeNotification,
            NSWindow.willStartLiveResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didChangeScreenNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
            NSApplication.didChangeScreenParametersNotification,
            NSScreen.colorSpaceDidChangeNotification
        ]
        windowNotificationObservers = names.map { name in
            let object: AnyObject?
            switch name {
            case NSApplication.didHideNotification,
                 NSApplication.didUnhideNotification,
                 NSApplication.didChangeScreenParametersNotification,
                 NSScreen.colorSpaceDidChangeNotification:
                object = name == NSScreen.colorSpaceDidChangeNotification ? nil : NSApp
            default:
                object = window
            }
            return notificationCenter.addObserver(
                forName: name,
                object: object,
                queue: .main
            ) { [weak self] _ in
                self?.refreshPresentationVisibility()
            }
        }
    }

    private func removeWindowNotificationObservers() {
        let notificationCenter = NotificationCenter.default
        for observer in windowNotificationObservers {
            notificationCenter.removeObserver(observer)
        }
        windowNotificationObservers.removeAll(keepingCapacity: true)
    }

    /// This method is called only by AppKit/main-thread lifecycle callbacks.
    /// The resulting enum is the only visibility state consumed by the upload
    /// worker and is read there under `stateLock`.
    private func refreshPresentationVisibility() {
        reportWindowMaximumFramesPerSecond(window?.screen?.maximumFramesPerSecond)
        let attachedWindow = window
        let applicationVisible = !NSApp.isHidden
        let windowVisible = attachedWindow?.isVisible ?? false
        let windowOcclusionVisible = attachedWindow?.occlusionState.contains(.visible) ?? false
        let windowMiniaturized = attachedWindow?.isMiniaturized ?? false
        let windowInLiveResize = attachedWindow?.inLiveResize ?? false
        let viewHidden = isHiddenOrHasHiddenAncestor
        let visibleRectEmpty = visibleRect.isEmpty
        recordGeometryMetrics()
        let next = AndroidMetalPresentationVisibility.resolve(
            attached: attachedWindow != nil,
            applicationVisible: applicationVisible,
            windowVisible: windowVisible,
            windowOcclusionVisible: windowOcclusionVisible,
            windowMiniaturized: windowMiniaturized,
            viewHidden: viewHidden
        )
        updatePresentationVisibility(
            next,
            applicationVisible: applicationVisible,
            windowVisible: windowVisible,
            windowOcclusionVisible: windowOcclusionVisible,
            windowMiniaturized: windowMiniaturized,
            windowInLiveResize: windowInLiveResize,
            viewHidden: viewHidden,
            visibleRectEmpty: visibleRectEmpty
        )
    }

    /// Sample only finite value types on the main-thread AppKit boundary. The
    /// metrics object is opt-in and drops this call immediately when its
    /// output path is disabled, so no filesystem work enters the lifecycle or
    /// Metal callbacks.
    private func recordGeometryMetrics(drawableSize sampledDrawableSize: CGSize? = nil) {
        guard metrics.isEnabled else { return }
        let attachedWindow = window
        let windowFrame = attachedWindow?.frame
        let contentRect = attachedWindow.map { $0.contentRect(forFrameRect: $0.frame) }
        metrics.recordGeometry(
            drawableSize: sampledDrawableSize ?? drawableSize,
            viewBounds: bounds,
            windowFrame: windowFrame,
            contentRect: contentRect,
            inLiveResize: attachedWindow?.inLiveResize ?? false,
            generation: metricsGeneration
        )
    }

    private func updatePresentationVisibility(
        _ next: AndroidMetalPresentationVisibility,
        applicationVisible: Bool,
        windowVisible: Bool,
        windowOcclusionVisible: Bool,
        windowMiniaturized: Bool,
        windowInLiveResize: Bool,
        viewHidden: Bool,
        visibleRectEmpty: Bool
    ) {
        stateLock.lock()
        let wasVisible = presentationVisibility.allowsPresentation
        presentationVisibility = next
        stateLock.unlock()
        metrics.updateVisibility(
            next,
            applicationVisible: applicationVisible,
            windowVisible: windowVisible,
            windowOcclusionVisible: windowOcclusionVisible,
            windowMiniaturized: windowMiniaturized,
            windowInLiveResize: windowInLiveResize,
            viewHidden: viewHidden,
            visibleRectEmpty: visibleRectEmpty
        )
        guard next.allowsPresentation else {
            invalidateDrawRetryChain()
            return
        }
        // Expose/resize can recover a temporarily unavailable drawable while
        // the window remains visible. Re-arm those lifecycle opportunities
        // even after a bounded retry chain has exhausted.
        needsDisplay = true
        if !wasVisible {
            scheduleUploadIfNeeded()
            scheduleSurfaceUploadIfNeeded()
        }
        schedulePendingAllocationRetryIfNeeded()
    }

    /// Publish the screen maximum only when it changes. AppKit emits several
    /// overlapping notifications while a window moves between displays and
    /// when display parameters change; the bridge holder performs a second
    /// normalization/deduplication boundary, but keeping this callback quiet
    /// avoids needless MainActor work as well.
    func refreshWindowMaximumFramesPerSecond() {
        reportWindowMaximumFramesPerSecond(window?.screen?.maximumFramesPerSecond)
    }

    private func reportWindowMaximumFramesPerSecond(_ value: Int?) {
        guard !hasReportedWindowMaximumFramesPerSecond
                || lastReportedWindowMaximumFramesPerSecond != value else {
            return
        }
        hasReportedWindowMaximumFramesPerSecond = true
        lastReportedWindowMaximumFramesPerSecond = value
        onWindowMaximumFramesPerSecondChange?(value)
    }

    private func schedulePendingAllocationRetryIfNeeded() {
        stateLock.lock()
        let pending = latestPending
        let needsAllocation = pending != nil && slots.isEmpty
        let generations = (presentationGeneration, metricsGeneration)
        stateLock.unlock()
        guard let pending, needsAllocation else { return }
        scheduleDrawRetry(
            operation: .allocate(width: pending.width, height: pending.height),
            presentationGeneration: generations.0,
            metricsGeneration: generations.1,
            failureMessage: "Metal could not allocate the Android display texture ring for \(pending.width)×\(pending.height) after bounded retries."
        )
    }

    @discardableResult
    private func configureDimensionsIfNeeded(
        width: Int,
        height: Int,
        preservePendingFrame: Bool = false,
        invalidatesRetryChain: Bool = true
    ) -> Bool {
        guard width != displayWidth || height != displayHeight else {
            stateLock.lock()
            let ready = !slots.isEmpty
            stateLock.unlock()
            return ready
        }
        if invalidatesRetryChain {
            invalidateDrawRetryChain()
        }
        displayWidth = width
        displayHeight = height
        stateLock.lock()
        presentationGeneration &+= 1
        stateLock.unlock()
        let nextMetricsGeneration = metrics.beginPresentationGeneration()
        stateLock.lock()
        metricsGeneration = nextMetricsGeneration
        stateLock.unlock()
        recordGeometryMetrics()
        guard let metalDevice else {
            displayWidth = 0
            displayHeight = 0
            return false
        }
        let byteCount = width * height * 4
        let privateAllocationResult = byteCount.multipliedReportingOverflow(by: Self.frameSlotCount * 2)
        let privateRequestedAllocationBytes = privateAllocationResult.overflow
            ? 0
            : privateAllocationResult.partialValue

        let nextSlots: [AndroidMetalFrameSlot]?
        let actualMode: AndroidMetalUploadMode
        let actualTextureBytes: Int
        let actualStagingBytes: Int
        let requestedAllocationBytes: Int
        let fallbackReason: String?

        switch requestedUploadMode {
        case .privateGPU, .iosurface:
            requestedAllocationBytes = privateRequestedAllocationBytes
            if !privateAllocationResult.overflow {
                nextSlots = makePrivateSlots(
                    device: metalDevice,
                    width: width,
                    height: height,
                    byteCount: byteCount
                )
            } else {
                nextSlots = nil
            }
            actualMode = .privateGPU
            actualTextureBytes = byteCount
            actualStagingBytes = byteCount
            fallbackReason = nil

        case .shared:
            let alignment = metalDevice.minimumLinearTextureAlignment(for: .rgba8Unorm)
            let sharedLayout = AndroidMetalSharedTextureLayout.make(
                width: width,
                height: height,
                alignment: alignment,
                slotCount: Self.frameSlotCount
            )
            requestedAllocationBytes = sharedLayout?.requestedAllocationBytes ?? 0
            if let sharedLayout,
               let sharedSlots = makeSharedSlots(device: metalDevice, layout: sharedLayout) {
                nextSlots = sharedSlots
                actualMode = .shared
                actualTextureBytes = 0
                actualStagingBytes = sharedLayout.bytesPerSlot
                fallbackReason = nil
            } else if !privateAllocationResult.overflow,
                      let privateSlots = makePrivateSlots(
                          device: metalDevice,
                          width: width,
                          height: height,
                          byteCount: byteCount
                      ) {
                // A shared linear texture is an optimization, not a reason
                // to claim a false shared mode or to lose the GPU display.
                // Keep the established private GPU path as an explicit,
                // observable fallback when the device cannot create the
                // requested buffer-backed texture ring.
                nextSlots = privateSlots
                actualMode = .privateGPU
                actualTextureBytes = byteCount
                actualStagingBytes = byteCount
                fallbackReason = "shared_unavailable_private_gpu"
            } else {
                nextSlots = nil
                actualMode = .privateGPU
                actualTextureBytes = byteCount
                actualStagingBytes = byteCount
                fallbackReason = "shared_and_private_unavailable"
            }
        }

        guard let nextSlots else {
            stateLock.lock()
            slots = []
            presentedSlot = nil
            lastPresentedSequence = 0
            hasPresentedSequence = false
            lastSubmittedSequence = 0
            hasSubmittedSequence = false
            stateLock.unlock()
            // Allow the next frame to retry allocation. Leaving the failed
            // dimensions cached would make every later frame with the same
            // size skip this path and remain black forever.
            displayWidth = 0
            displayHeight = 0
            return false
        }

        stateLock.lock()
        slots = nextSlots
        activeUploadMode = actualMode
        if !preservePendingFrame {
            latestPending = nil
        }
        presentedSlot = nil
        lastPresentedSequence = 0
        hasPresentedSequence = false
        lastSubmittedSequence = 0
        hasSubmittedSequence = false
        stateLock.unlock()
        // Private mode reports one private texture plus one shared staging
        // buffer per slot. Shared mode reports the one shared buffer that is
        // also exposed as the GPU-sampled linear texture.
        metrics.configure(
            slotCount: nextSlots.count,
            width: width,
            height: height,
            textureBytes: actualTextureBytes,
            stagingBytes: actualStagingBytes,
            requestedAllocationBytes: requestedAllocationBytes,
            actualUploadMode: actualMode,
            uploadModeFallback: fallbackReason,
            generation: nextMetricsGeneration
        )
        clearRecoveredPresentationFailure()
        return true
    }

    private func makePrivateSlots(
        device: MTLDevice,
        width: Int,
        height: Int,
        byteCount: Int
    ) -> [AndroidMetalFrameSlot]? {
        var nextSlots: [AndroidMetalFrameSlot] = []
        nextSlots.reserveCapacity(Self.frameSlotCount)
        for _ in 0..<Self.frameSlotCount {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor),
                  let stagingBuffer = device.makeBuffer(length: byteCount, options: .storageModeShared)
            else {
                return nil
            }
            nextSlots.append(
                AndroidMetalFrameSlot(
                    texture: texture,
                    stagingBuffer: stagingBuffer,
                    bytesPerRow: width * 4
                )
            )
        }
        return nextSlots
    }

    private func makeSharedSlots(
        device: MTLDevice,
        layout: AndroidMetalSharedTextureLayout
    ) -> [AndroidMetalFrameSlot]? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: layout.width,
            height: layout.height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        var nextSlots: [AndroidMetalFrameSlot] = []
        nextSlots.reserveCapacity(Self.frameSlotCount)
        for _ in 0..<Self.frameSlotCount {
            guard let sharedBuffer = device.makeBuffer(
                length: layout.bytesPerSlot,
                options: .storageModeShared
            ),
                  // Offset zero satisfies the device's linear-texture
                  // alignment; bytesPerRow is padded by the pure layout
                  // contract above.
                  let texture = sharedBuffer.makeTexture(
                      descriptor: descriptor,
                      offset: 0,
                      bytesPerRow: layout.bytesPerRow
                  )
            else {
                return nil
            }
            nextSlots.append(
                AndroidMetalFrameSlot(
                    texture: texture,
                    stagingBuffer: sharedBuffer,
                    bytesPerRow: layout.bytesPerRow
                )
            )
        }
        return nextSlots
    }

    private func reportPresentationFailure(_ message: String) {
        metrics.presentationError()
        let generations = currentPresentationGenerations()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let current = self.currentPresentationGenerations()
            guard current == generations else { return }
            self.hasReportedRecoverableFailure = true
            self.onPresentationFailure?(message)
        }
    }

    /// A transient allocation failure must not leave an error overlay over a
    /// successfully recovered surface. Permanent device/pipeline failures
    /// remain represented by the immutable initialization error.
    private func clearRecoveredPresentationFailure() {
        guard initializationError == nil, hasReportedRecoverableFailure else { return }
        hasReportedRecoverableFailure = false
        onPresentationFailure?(nil)
    }

    private func uploadLoop() {
        while true {
            stateLock.lock()
            guard presentationVisibility.allowsPresentation,
                  let frame = latestPending,
                  let slot = slots.first(where: { $0.state == .free }) else {
                uploadWorkScheduled = false
                stateLock.unlock()
                return
            }
            latestPending = nil
            slot.state = .uploading
            slot.sequence = frame.sequence
            let generation = presentationGeneration
            let metricGeneration = metricsGeneration
            let mode = activeUploadMode
            stateLock.unlock()

            let succeeded = upload(
                frame: frame,
                into: slot,
                mode: mode,
                generation: generation,
                metricGeneration: metricGeneration
            )
            if mode == .shared {
                // Shared uploads have no upload command buffer. The copy is
                // complete before this transition, while the slot remains
                // unavailable for CPU reuse until the render command buffer
                // completes and marks it free/presented below.
                markUploadCompleted(
                    slot: slot,
                    sequence: frame.sequence,
                    generation: generation,
                    metricGeneration: metricGeneration,
                    success: succeeded,
                    recordsCommandBufferCompletion: false
                )
            } else if !succeeded {
                markUploadCompleted(
                    slot: slot,
                    sequence: frame.sequence,
                    generation: generation,
                    metricGeneration: metricGeneration,
                    success: false
                )
                continue
            }
            // Continue immediately when another free slot exists. If all
            // slots are busy, completion callbacks reschedule this loop.
        }
    }

    private func upload(
        frame: DisplayRawFrame,
        into slot: AndroidMetalFrameSlot,
        mode: AndroidMetalUploadMode,
        generation: UInt64,
        metricGeneration: UInt64
    ) -> Bool {
        if mode == .shared {
            let sourceBytesPerRow = frame.width * 4
            guard slot.bytesPerRow >= sourceBytesPerRow else { return false }
            let copied = frame.rgba.withUnsafeBytes { bytes -> Bool in
                guard let sourceBaseAddress = bytes.baseAddress else { return false }
                let destinationBaseAddress = slot.stagingBuffer.contents()
                if slot.bytesPerRow == sourceBytesPerRow {
                    memcpy(destinationBaseAddress, sourceBaseAddress, frame.rgba.count)
                    return true
                }
                for row in 0..<frame.height {
                    memcpy(
                        destinationBaseAddress.advanced(by: row * slot.bytesPerRow),
                        sourceBaseAddress.advanced(by: row * sourceBytesPerRow),
                        sourceBytesPerRow
                    )
                }
                return true
            }
            if copied { metrics.recordCPUCopy(bytes: frame.rgba.count, generation: metricGeneration) }
            return copied
        }

        guard let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            // The caller records the failed upload completion exactly once;
            // counting an additional presentation error here would inflate
            // the bounded diagnostic error counter.
            return false
        }
        let copied = frame.rgba.withUnsafeBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress else { return false }
            memcpy(slot.stagingBuffer.contents(), baseAddress, frame.rgba.count)
            return true
        }
        guard copied else { return false }
        metrics.recordCPUCopy(bytes: frame.rgba.count, generation: metricGeneration)
        blit.copy(
            from: slot.stagingBuffer,
            sourceOffset: 0,
            sourceBytesPerRow: frame.width * 4,
            sourceBytesPerImage: frame.rgba.count,
            sourceSize: MTLSize(width: frame.width, height: frame.height, depth: 1),
            to: slot.texture,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        metrics.recordDisplayUpload(bytes: frame.rgba.count, generation: metricGeneration)
        blit.endEncoding()
        let sequence = frame.sequence
        commandBuffer.addCompletedHandler { [weak self, weak slot] commandBuffer in
            guard let self, let slot else { return }
            self.markUploadCompleted(
                slot: slot,
                sequence: sequence,
                generation: generation,
                metricGeneration: metricGeneration,
                success: commandBuffer.status == .completed
            )
        }
        metrics.submittedFrame(generation: metricGeneration)
        commandBuffer.commit()
        return true
    }

    private func markUploadCompleted(
        slot: AndroidMetalFrameSlot,
        sequence: UInt64,
        generation: UInt64,
        metricGeneration: UInt64,
        success: Bool,
        recordsCommandBufferCompletion: Bool = true
    ) {
        stateLock.lock()
        let isCurrentGeneration = presentationGeneration == generation
        let isCurrentSlot = isCurrentGeneration && slots.contains { $0 === slot }
        if isCurrentSlot {
            if success, !hasPresentedSequence || sequence > lastPresentedSequence {
                slot.state = .ready
            } else {
                // A late upload completion must never reintroduce a frame
                // older than the one already on screen.
                slot.state = .free
            }
        }
        stateLock.unlock()
        guard isCurrentGeneration else { return }
        if recordsCommandBufferCompletion {
            metrics.completedFrame(success: success, generation: metricGeneration)
        } else if !success {
            metrics.presentationError(generation: metricGeneration)
        }
        if success { metrics.uploadedFrame(generation: metricGeneration) }
        if success {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.needsDisplay = true
            }
        }
        scheduleUploadIfNeeded()
    }

    private func scheduleUploadIfNeeded() {
        stateLock.lock()
        guard presentationVisibility.allowsPresentation,
              latestPending != nil,
              !uploadWorkScheduled else {
            stateLock.unlock()
            return
        }
        uploadWorkScheduled = true
        stateLock.unlock()
        uploadQueue.async { [weak self] in self?.uploadLoop() }
    }

    /// Draw the current IOSurface texture directly. The producer lease stays
    /// in `selected` until this command buffer completes; no CPU buffer or
    /// blit encoder is involved.
    private func drawSurface(in view: MTKView) {
        guard let pipelineState,
              let samplerState,
              let vertexBuffer,
              displayWidth > 0,
              displayHeight > 0 else { return }

        stateLock.lock()
        guard presentationVisibility.allowsPresentation else {
            stateLock.unlock()
            metrics.recordDrawSkippedForVisibility()
            return
        }
        let watermark = max(lastPresentedSurfaceSequence, lastSubmittedSurfaceSequence)
        let hasWatermark = hasPresentedSurfaceSequence || hasSubmittedSurfaceSequence
        let newestReady = surfaceSlots
            .filter {
                $0.state == .ready
                    && (!hasWatermark || $0.sequence > watermark)
            }
            .max { $0.sequence < $1.sequence }
        let selected: AndroidMetalIOSurfaceSlot?
        let selectedWasRetained: Bool
        if let newestReady {
            for slot in surfaceSlots where slot !== newestReady && slot.state == .ready {
                slot.state = .free
                slot.frame = nil
            }
            newestReady.state = .rendering
            selected = newestReady
            selectedWasRetained = false
        } else if let retained = surfacePresentedSlot,
                  retained.state == .presented {
            retained.state = .rendering
            selected = retained
            selectedWasRetained = true
        } else {
            for slot in surfaceSlots where slot.state == .ready && hasWatermark && slot.sequence <= watermark {
                slot.state = .free
                slot.frame = nil
            }
            selected = nil
            selectedWasRetained = false
        }
        stateLock.unlock()
        guard let selected else {
            scheduleSurfaceUploadIfNeeded()
            return
        }
        let submittedSequence = selected.sequence
        stateLock.lock()
        let generation = presentationGeneration
        let metricGeneration = metricsGeneration
        stateLock.unlock()

        guard let descriptor = currentRenderPassDescriptor else {
            stateLock.lock()
            if surfaceSlots.contains(where: { $0 === selected }) {
                selected.state = surfacePresentedSlot === selected ? .presented : .ready
            }
            stateLock.unlock()
            metrics.recordRenderPassDescriptorUnavailable(generation: metricGeneration)
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not acquire a render pass descriptor after bounded display retries."
            )
            return
        }
        guard let drawable = currentDrawable else {
            stateLock.lock()
            if surfaceSlots.contains(where: { $0 === selected }) {
                selected.state = surfacePresentedSlot === selected ? .presented : .ready
            }
            stateLock.unlock()
            metrics.recordDrawableUnavailable(generation: metricGeneration)
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not acquire a drawable after bounded display retries."
            )
            return
        }
        guard let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            stateLock.lock()
            if surfaceSlots.contains(where: { $0 === selected }) {
                selected.state = surfacePresentedSlot === selected ? .presented : .ready
            }
            stateLock.unlock()
            metrics.presentationError(generation: metricGeneration)
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not create the Android display encoder after bounded retries."
            )
            scheduleSurfaceUploadIfNeeded()
            return
        }

        if !selectedWasRetained {
            stateLock.lock()
            lastSubmittedSurfaceSequence = selected.sequence
            hasSubmittedSurfaceSequence = true
            stateLock.unlock()
        }
        stateLock.lock()
        let transform = presentationTransform
        stateLock.unlock()
        let drawableAspect = max(0.001, drawableSize.width / max(drawableSize.height, 1))
        let sourceWidth = transform?.logicalSize.width ?? displayWidth
        let sourceHeight = transform?.logicalSize.height ?? displayHeight
        let sourceAspect = Float(sourceWidth) / Float(max(sourceHeight, 1))
        let viewAspect = Float(drawableAspect)
        let scale: SIMD2<Float> = sourceAspect > viewAspect
            ? SIMD2(1, viewAspect / sourceAspect)
            : SIMD2(sourceAspect / viewAspect, 1)
        let affine = transform?.uvAffine ?? .identity
        var uniforms = AndroidMetalUniforms(
            scale: scale,
            uvOrigin: affine.origin,
            uvAxisU: affine.axisU,
            uvAxisV: affine.axisV
        )
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<AndroidMetalUniforms>.stride, index: 1)
        encoder.setFragmentTexture(selected.binding.texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()

        drawable.addPresentedHandler { [weak self] drawable in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.presentedFrame(
                at: drawable.presentedTime,
                sequence: submittedSequence,
                generation: metricGeneration
            )
        }
        commandBuffer.addCompletedHandler { [weak self, selected] commandBuffer in
            guard let self else { return }
            let success = commandBuffer.status == .completed
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            if isCurrentGeneration, self.surfaceSlots.contains(where: { $0 === selected }) {
                if success,
                   !self.hasPresentedSurfaceSequence || selected.sequence >= self.lastPresentedSurfaceSequence {
                    if let previous = self.surfacePresentedSlot, previous !== selected {
                        previous.state = .free
                        previous.frame = nil
                    }
                    self.surfacePresentedSlot = selected
                    self.lastPresentedSurfaceSequence = selected.sequence
                    self.hasPresentedSurfaceSequence = true
                    selected.state = .presented
                } else {
                    selected.state = self.surfacePresentedSlot === selected ? .presented : .free
                    if selected.state == .free { selected.frame = nil }
                }
            } else if !isCurrentGeneration {
                // The closure's strong `selected` reference keeps the lease
                // alive until this GPU completion even after clearFrame drops
                // the current slot array.
                selected.frame = nil
            }
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.completedFrame(success: success, generation: metricGeneration)
            self.scheduleSurfaceUploadIfNeeded()
            self.stateLock.lock()
            let shouldRedraw = self.latestPendingSurface != nil
                || self.surfaceSlots.contains(where: { $0.state == .ready })
            self.stateLock.unlock()
            if shouldRedraw {
                DispatchQueue.main.async { [weak self] in self?.needsDisplay = true }
            }
        }
        commandBuffer.present(drawable)
        metrics.submittedFrame(generation: metricGeneration)
        commandBuffer.commit()
        invalidateDrawRetryChain()
        clearRecoveredPresentationFailure()
    }

    func draw(in view: MTKView) {
        metrics.drawAttempt()
        stateLock.lock()
        let shouldDrawSurface = surfaceMode
        stateLock.unlock()
        if shouldDrawSurface {
            drawSurface(in: view)
            return
        }
        guard let pipelineState,
              let samplerState,
              let vertexBuffer,
              displayWidth > 0,
              displayHeight > 0 else { return }

        stateLock.lock()
        guard presentationVisibility.allowsPresentation else {
            stateLock.unlock()
            metrics.recordDrawSkippedForVisibility()
            return
        }
        let watermark = max(lastPresentedSequence, lastSubmittedSequence)
        let hasWatermark = hasPresentedSequence || hasSubmittedSequence
        let newestReady = slots
            .filter {
                $0.state == .ready
                    && (!hasWatermark || $0.sequence > watermark)
            }
            .max { $0.sequence < $1.sequence }
        let selected: AndroidMetalFrameSlot?
        let selectedWasRetained: Bool
        if let newestReady {
            // A bounded ring can contain several completed uploads. Keep the
            // newest one and release older ready slots before they consume a
            // slot that a later frame needs.
            for slot in slots where slot !== newestReady && slot.state == .ready {
                slot.state = .free
            }
            newestReady.state = .rendering
            selected = newestReady
            selectedWasRetained = false
        } else if let retained = presentedSlot, retained.state == .presented {
            // Redraw the last completed texture during exposure/resize even
            // when the guest has not produced another frame.
            retained.state = .rendering
            selected = retained
            selectedWasRetained = true
        } else {
            // Discard uploads that arrived after their content was already
            // submitted. They cannot be presented without regressing the
            // visible guest state.
            for slot in slots where slot.state == .ready && hasWatermark && slot.sequence <= watermark {
                slot.state = .free
            }
            selected = nil
            selectedWasRetained = false
        }
        stateLock.unlock()
        guard let selected else { return }
        let submittedSequence = selected.sequence
        stateLock.lock()
        let generation = presentationGeneration
        let metricGeneration = metricsGeneration
        stateLock.unlock()

        // Do not ask MTKView for a drawable until a valid texture has been
        // selected. With no guest content, nextDrawable can block while the
        // window is hidden or its surface is being resized.
        guard let descriptor = currentRenderPassDescriptor else {
            stateLock.lock()
            if slots.contains(where: { $0 === selected }) {
                selected.state = presentedSlot === selected ? .presented : .ready
            }
            stateLock.unlock()
            metrics.recordRenderPassDescriptorUnavailable(generation: metricGeneration)
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not acquire a render pass descriptor after bounded display retries."
            )
            return
        }
        guard let drawable = currentDrawable else {
            stateLock.lock()
            if slots.contains(where: { $0 === selected }) {
                selected.state = presentedSlot === selected ? .presented : .ready
            }
            stateLock.unlock()
            metrics.recordDrawableUnavailable(generation: metricGeneration)
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not acquire a drawable after bounded display retries."
            )
            return
        }

        guard let commandQueue, let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            stateLock.lock()
            if slots.contains(where: { $0 === selected }) {
                // Keep the selected ready texture. A transient command
                // encoder/command-buffer failure must not discard the only
                // frame that can redraw a static guest.
                selected.state = presentedSlot === selected ? .presented : .ready
            }
            stateLock.unlock()
            metrics.presentationError(generation: metricGeneration)
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not create the Android display encoder after bounded retries."
            )
            scheduleUploadIfNeeded()
            return
        }

        if !selectedWasRetained {
            stateLock.lock()
            lastSubmittedSequence = selected.sequence
            hasSubmittedSequence = true
            stateLock.unlock()
        }

        stateLock.lock()
        let transform = presentationTransform
        stateLock.unlock()
        let drawableAspect = max(0.001, drawableSize.width / max(drawableSize.height, 1))
        let sourceWidth = transform?.logicalSize.width ?? displayWidth
        let sourceHeight = transform?.logicalSize.height ?? displayHeight
        let sourceAspect = Float(sourceWidth) / Float(max(sourceHeight, 1))
        let viewAspect = Float(drawableAspect)
        let scale: SIMD2<Float> = sourceAspect > viewAspect
            ? SIMD2(1, viewAspect / sourceAspect)
            : SIMD2(sourceAspect / viewAspect, 1)
        let affine = transform?.uvAffine ?? .identity
        var uniforms = AndroidMetalUniforms(
            scale: scale,
            uvOrigin: affine.origin,
            uvAxisU: affine.axisU,
            uvAxisV: affine.axisV
        )
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<AndroidMetalUniforms>.stride, index: 1)
        encoder.setFragmentTexture(selected.texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()

        drawable.addPresentedHandler { [weak self] drawable in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.presentedFrame(
                at: drawable.presentedTime,
                sequence: submittedSequence,
                generation: metricGeneration
            )
        }
        commandBuffer.addCompletedHandler { [weak self, weak selected] commandBuffer in
            guard let self, let selected else { return }
            let success = commandBuffer.status == .completed
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            if isCurrentGeneration, self.slots.contains(where: { $0 === selected }) {
                if success,
                   !self.hasPresentedSequence || selected.sequence >= self.lastPresentedSequence {
                    if let previous = self.presentedSlot, previous !== selected {
                        previous.state = .free
                    }
                    self.presentedSlot = selected
                    self.lastPresentedSequence = selected.sequence
                    self.hasPresentedSequence = true
                    selected.state = .presented
                } else {
                    // A command buffer that completed after a newer frame
                    // must not replace the newer retained texture.
                    selected.state = self.presentedSlot === selected ? .presented : .free
                }
            }
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.completedFrame(success: success, generation: metricGeneration)
            self.scheduleUploadIfNeeded()
        }
        commandBuffer.present(drawable)
        metrics.submittedFrame(generation: metricGeneration)
        commandBuffer.commit()
        invalidateDrawRetryChain()
        clearRecoveredPresentationFailure()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // The source frame remains pixel-perfect; the shader recalculates its
        // aspect-fit scale from the drawable size on the next presentation.
        recordGeometryMetrics(drawableSize: size)
        invalidateDrawRetryChain()
        needsDisplay = true
    }
}

/// SwiftUI's only connection to the Metal display surface. The coordinator
/// subscribes to the typed raw frame publisher, so no guest frame becomes a
/// SwiftUI `Image` or invalidates the surrounding player view.
struct AndroidMetalFrameView: View {
    let store: DisplayFrameStore
    let presentationTransform: GuestDisplayPresentationTransform?
    var onWindowMaximumFramesPerSecondChange: ((Int?) -> Void)? = nil
    @State private var initializationError: String?

    var body: some View {
        ZStack {
            AndroidMetalCanvasRepresentable(
                store: store,
                onWindowMaximumFramesPerSecondChange: onWindowMaximumFramesPerSecondChange
            ) { message in
                initializationError = message
            }
            if let initializationError {
                VStack(spacing: 8) {
                    Text("Metal display unavailable")
                        .font(.headline)
                    Text(initializationError)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(maxWidth: 460)
                .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Metal display unavailable. \(initializationError)")
            }
        }
    }
}

private struct AndroidMetalCanvasRepresentable: NSViewRepresentable {
    let store: DisplayFrameStore
    let onWindowMaximumFramesPerSecondChange: ((Int?) -> Void)?
    let onSurfaceError: (String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeNSView(context: Context) -> AndroidMetalSurface {
        // Pass the hardware device explicitly. MTKView also exposes an
        // inherited init(frame:) convenience initializer which forwards nil;
        // a default argument on init(frame:device:) does not replace it.
        let surface = AndroidMetalSurface(frame: .zero, device: MTLCreateSystemDefaultDevice())
        surface.onPresentationFailure = { message in
            onSurfaceError(message)
        }
        surface.onWindowMaximumFramesPerSecondChange = onWindowMaximumFramesPerSecondChange
        context.coordinator.attach(surface)
        if let initializationError = surface.initializationError {
            DispatchQueue.main.async {
                onSurfaceError(initializationError)
            }
        }
        return surface
    }

    func updateNSView(_ nsView: AndroidMetalSurface, context: Context) {
        context.coordinator.attach(nsView)
        nsView.onWindowMaximumFramesPerSecondChange = onWindowMaximumFramesPerSecondChange
        // SwiftUI may install the callback after AppKit has already delivered
        // the first window lifecycle notification. Re-sample here so the
        // bridge receives the current screen capability without a restart.
        nsView.refreshWindowMaximumFramesPerSecond()
    }

    static func dismantleNSView(_ nsView: AndroidMetalSurface, coordinator: Coordinator) {
        coordinator.detach()
        nsView.onPresentationFailure = nil
        nsView.onWindowMaximumFramesPerSecondChange = nil
        nsView.clearFrame()
    }

    @MainActor
    final class Coordinator {
        private let store: DisplayFrameStore
        private weak var surface: AndroidMetalSurface?
        private var rawCancellable: AnyCancellable?
        private var surfaceCancellable: AnyCancellable?
        private var presentationCancellable: AnyCancellable?
        private var appliedPresentationTransform: GuestDisplayPresentationTransform?
        private var lastEnqueuedSequence: UInt64?
        private var lastEnqueuedSurfaceSequence: UInt64?

        init(store: DisplayFrameStore) {
            self.store = store
            rawCancellable = store.$rawFrame
                .sink { [weak self] frame in
                    guard let self, let surface = self.surface else { return }
                    if let frame {
                        guard self.lastEnqueuedSequence != frame.sequence else { return }
                        self.lastEnqueuedSequence = frame.sequence
                        surface.enqueue(frame)
                    } else if self.store.surfaceFrame == nil {
                        self.lastEnqueuedSequence = nil
                        surface.clearFrame()
                    }
                }
            surfaceCancellable = store.$surfaceFrame
                .sink { [weak self] frame in
                    guard let self, let surface = self.surface else { return }
                    if let frame {
                        guard self.lastEnqueuedSurfaceSequence != frame.metadata.sequence else { return }
                        self.lastEnqueuedSurfaceSequence = frame.metadata.sequence
                        surface.enqueue(frame)
                    } else if self.store.rawFrame == nil {
                        self.lastEnqueuedSurfaceSequence = nil
                        surface.clearFrame()
                    }
                }
            presentationCancellable = store.$nativePresentationTransform
                .sink { [weak self] transform in
                    self?.applyPresentationTransform(transform)
                }
        }

        func attach(_ surface: AndroidMetalSurface) {
            if self.surface !== surface {
                lastEnqueuedSequence = nil
                lastEnqueuedSurfaceSequence = nil
                appliedPresentationTransform = nil
            }
            self.surface = surface
            applyPresentationTransform(store.nativePresentationTransform)
            if let frame = store.rawFrame, lastEnqueuedSequence != frame.sequence {
                lastEnqueuedSequence = frame.sequence
                surface.enqueue(frame)
            }
            if let frame = store.surfaceFrame,
               lastEnqueuedSurfaceSequence != frame.metadata.sequence {
                lastEnqueuedSurfaceSequence = frame.metadata.sequence
                surface.enqueue(frame)
            }
        }

        func detach() {
            rawCancellable?.cancel()
            rawCancellable = nil
            surfaceCancellable?.cancel()
            surfaceCancellable = nil
            presentationCancellable?.cancel()
            presentationCancellable = nil
            surface = nil
            appliedPresentationTransform = nil
            lastEnqueuedSequence = nil
            lastEnqueuedSurfaceSequence = nil
        }

        /// The frame store is the renderer's authoritative publication
        /// boundary. A transform change invalidates every pending/in-flight
        /// native slot before the new UV affine is applied, so a SwiftUI
        /// update arriving later cannot pair the wrong mapping with a lease.
        private func applyPresentationTransform(_ transform: GuestDisplayPresentationTransform?) {
            guard let surface else { return }
            if appliedPresentationTransform != transform {
                surface.clearFrame()
                appliedPresentationTransform = transform
            }
            surface.updatePresentationTransform(transform)
        }
    }
}
