import AppKit
import Combine
import EmulatorPlatform
import IOSurface
import Metal
import MetalKit
import QuartzCore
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

/// Opt-in MTKView redraw preference for a bounded pacing A/B. The absent or
/// invalid environment value leaves MTKView's documented default untouched.
/// Only 60 and 120 are accepted as requests; an observed screen maximum can
/// lower the effective value when the view is attached to that screen.
struct AndroidMetalPreferredFramesPerSecondConfiguration: Equatable, Sendable {
    static let environmentKey = "MEOMEOPLAYER_METAL_PREFERRED_FPS"

    let requested: Int?

    init(environment: [String: String]) {
        requested = Self.requested(from: environment)
    }

    static func requested(from environment: [String: String]) -> Int? {
        guard let rawValue = environment[environmentKey] else { return nil }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let requested = Int(value), requested == 60 || requested == 120 else {
            return nil
        }
        return requested
    }

    func effective(screenMaximumFramesPerSecond: Int?) -> Int? {
        guard let requested else { return nil }
        guard let maximum = screenMaximumFramesPerSecond, maximum > 0 else {
            return requested
        }
        return min(requested, maximum)
    }
}

/// Opt-in timing capture for the CAMetalDisplayLink presentation path. The
/// sampler is deliberately separate from the renderer and has no effect when
/// the metrics output path or this switch is absent.
struct AndroidMetalDisplayLinkTimingConfiguration: Equatable, Sendable {
    static let environmentKey = "MEOMEOPLAYER_METAL_DISPLAY_LINK_TIMING"

    let enabled: Bool

    init(environment: [String: String]) {
        enabled = Self.enabled(from: environment)
    }

    static func enabled(from environment: [String: String]) -> Bool {
        switch environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }
}

/// One bounded display-link lifecycle sample. The timestamps use the SDK's
/// target timestamps for the callback deadline and process uptime for local
/// stages, so the report can compare scheduling and GPU completion without
/// retaining any pixel data. The Metal drawable's presentedTime is host time
/// in seconds; it remains in that external presentation clock and is not
/// converted to process uptime.
struct AndroidMetalDisplayLinkTimingSample: Codable, Equatable, Sendable {
    let id: UInt64
    let generation: UInt64
    let targetTimestamp: Double?
    let targetPresentationTimestamp: Double?
    let callbackAt: Double
    var sequence: UInt64?
    var admittedAt: Double?
    var submittedAt: Double?
    var gpuCompletedAt: Double?
    var mainRearmAt: Double?
    /// The `MTLDrawable.presentedTime` host-time value delivered by the
    /// drawable's presented handler. Zero is a real SDK result when the
    /// drawable was not displayed or its frame was dropped; nil means that no
    /// handler result was recorded before the snapshot or generation fence.
    var presentedTime: Double?
}

/// A pause/resume transition recorded alongside display-link samples. A nil
/// sequence denotes a lifecycle clear or a retained redraw admission.
struct AndroidMetalDisplayLinkTimingTransition: Codable, Equatable, Sendable {
    let generation: UInt64
    let sequence: UInt64?
    let paused: Bool
    let at: Double
}

/// A fixed-size, value-only ring for display-link timing diagnostics. The
/// metrics object owns this value under its lock; tests can exercise its
/// generation fence and eviction policy without Metal or AppKit.
struct AndroidMetalDisplayLinkTimingBuffer: Equatable, Sendable {
    static let capacity = 600

    private(set) var generation: UInt64 = 0
    private(set) var samples: [AndroidMetalDisplayLinkTimingSample] = []
    private(set) var transitions: [AndroidMetalDisplayLinkTimingTransition] = []
    private(set) var droppedSamples: UInt64 = 0
    private(set) var droppedTransitions: UInt64 = 0
    private var nextID: UInt64 = 0

    mutating func reset(generation: UInt64) {
        self.generation = generation
        samples.removeAll(keepingCapacity: true)
        transitions.removeAll(keepingCapacity: true)
        droppedSamples = 0
        droppedTransitions = 0
    }

    mutating func beginCallback(
        generation: UInt64,
        targetTimestamp: Double,
        targetPresentationTimestamp: Double,
        callbackAt: Double
    ) -> UInt64? {
        guard self.generation == generation, callbackAt.isFinite else {
            return nil
        }
        let id = nextID
        nextID &+= 1
        samples.append(
            AndroidMetalDisplayLinkTimingSample(
                id: id,
                generation: generation,
                targetTimestamp: Self.finiteOrNil(targetTimestamp),
                targetPresentationTimestamp: Self.finiteOrNil(targetPresentationTimestamp),
                callbackAt: callbackAt,
                sequence: nil,
                admittedAt: nil,
                submittedAt: nil,
                gpuCompletedAt: nil,
                mainRearmAt: nil,
                presentedTime: nil
            )
        )
        trimSamplesIfNeeded()
        return id
    }

    @discardableResult
    mutating func recordAdmission(
        id: UInt64?,
        sequence: UInt64,
        generation: UInt64,
        at: Double
    ) -> Bool {
        update(id: id, generation: generation, at: at) { sample, timestamp in
            sample.sequence = sequence
            sample.admittedAt = timestamp
        }
    }

    @discardableResult
    mutating func recordSubmission(
        id: UInt64?,
        generation: UInt64,
        at: Double
    ) -> Bool {
        update(id: id, generation: generation, at: at) { sample, timestamp in
            sample.submittedAt = timestamp
        }
    }

    @discardableResult
    mutating func recordGPUCompletion(
        id: UInt64?,
        generation: UInt64,
        at: Double
    ) -> Bool {
        update(id: id, generation: generation, at: at) { sample, timestamp in
            sample.gpuCompletedAt = timestamp
        }
    }

    @discardableResult
    mutating func recordMainRearm(
        id: UInt64?,
        generation: UInt64,
        at: Double
    ) -> Bool {
        update(id: id, generation: generation, at: at) { sample, timestamp in
            sample.mainRearmAt = timestamp
        }
    }

    @discardableResult
    mutating func recordPresentation(
        id: UInt64?,
        generation: UInt64,
        presentedTime: Double
    ) -> Bool {
        update(id: id, generation: generation, at: presentedTime) { sample, timestamp in
            sample.presentedTime = timestamp
        }
    }

    @discardableResult
    mutating func recordTransition(
        generation: UInt64,
        sequence: UInt64?,
        paused: Bool,
        at: Double
    ) -> Bool {
        guard self.generation == generation, at.isFinite else { return false }
        transitions.append(
            AndroidMetalDisplayLinkTimingTransition(
                generation: generation,
                sequence: sequence,
                paused: paused,
                at: at
            )
        )
        if transitions.count > Self.capacity {
            transitions.removeFirst(transitions.count - Self.capacity)
            droppedTransitions &+= 1
        }
        return true
    }

    private mutating func update(
        id: UInt64?,
        generation: UInt64,
        at: Double,
        _ body: (inout AndroidMetalDisplayLinkTimingSample, Double) -> Void
    ) -> Bool {
        guard let id, self.generation == generation, at.isFinite,
              let index = samples.firstIndex(where: {
                  $0.id == id && $0.generation == generation
              }) else {
            return false
        }
        body(&samples[index], at)
        return true
    }

    private mutating func trimSamplesIfNeeded() {
        guard samples.count > Self.capacity else { return }
        samples.removeFirst(samples.count - Self.capacity)
        droppedSamples &+= 1
    }

    private static func finiteOrNil(_ value: Double) -> Double? {
        value.isFinite ? value : nil
    }
}

/// Value-only Metal/display facts sampled at lifecycle and geometry boundaries.
/// These are diagnostics, not presentation controls: the surface does not
/// change any CAMetalLayer setting based on this record.
struct AndroidMetalPacingMetadata: Codable, Equatable, Sendable {
    let layerDisplaySyncEnabled: Bool?
    let layerMaximumDrawableCount: Int?
    let layerPresentsWithTransaction: Bool?
    let layerAllowsNextDrawableTimeout: Bool?
    let preferredFramesPerSecond: Int?
    let drawableSize: AndroidMetalDiagnosticSize?
    /// The maximum refresh advertised by the screen hosting the player
    /// window. This is a capability value, not a physical scan-out measure.
    let screenMaximumFramesPerSecond: Int?
    /// CAMetalDisplayLink is a diagnostic opt-in. These fields describe the
    /// current link/admission state and do not claim a physical refresh rate.
    let displayLinkEnabled: Bool?
    /// Whether the opt-in continuous scheduler policy was requested. This is
    /// a policy flag for A/B attribution, not evidence of a physical refresh
    /// rate or of an active display-link callback.
    let displayLinkContinuousEnabled: Bool?
    let displayLinkActive: Bool?
    let displayLinkPaused: Bool?
    let displayLinkPendingSequence: UInt64?
    let displayLinkInFlightSequence: UInt64?

    init(
        layerDisplaySyncEnabled: Bool? = nil,
        layerMaximumDrawableCount: Int? = nil,
        layerPresentsWithTransaction: Bool? = nil,
        layerAllowsNextDrawableTimeout: Bool? = nil,
        preferredFramesPerSecond: Int? = nil,
        drawableSize: AndroidMetalDiagnosticSize? = nil,
        screenMaximumFramesPerSecond: Int? = nil,
        displayLinkEnabled: Bool? = nil,
        displayLinkContinuousEnabled: Bool? = nil,
        displayLinkActive: Bool? = nil,
        displayLinkPaused: Bool? = nil,
        displayLinkPendingSequence: UInt64? = nil,
        displayLinkInFlightSequence: UInt64? = nil
    ) {
        self.layerDisplaySyncEnabled = layerDisplaySyncEnabled
        self.layerMaximumDrawableCount = layerMaximumDrawableCount
        self.layerPresentsWithTransaction = layerPresentsWithTransaction
        self.layerAllowsNextDrawableTimeout = layerAllowsNextDrawableTimeout
        self.preferredFramesPerSecond = preferredFramesPerSecond
        self.drawableSize = drawableSize
        self.screenMaximumFramesPerSecond = screenMaximumFramesPerSecond
        self.displayLinkEnabled = displayLinkEnabled
        self.displayLinkContinuousEnabled = displayLinkContinuousEnabled
        self.displayLinkActive = displayLinkActive
        self.displayLinkPaused = displayLinkPaused
        self.displayLinkPendingSequence = displayLinkPendingSequence
        self.displayLinkInFlightSequence = displayLinkInFlightSequence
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
/// the private texture and upload blit. By default it copies the typed frame
/// bytes into a bounded MTLBuffer ring; an explicit diagnostic switch may bind
/// a compatible bridge-owned allocation directly, but the MMAP ownership copy
/// remains required and this is never an end-to-end zero-copy transport.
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

/// Explicit experiment switch for binding bridge-owned, page-aligned frame
/// storage directly to a shared Metal buffer. The default remains off until a
/// visible A/B run demonstrates that per-frame Metal resource creation beats
/// the established persistent-copy ring. This path never changes the MMAP
/// ownership copy, ACK, or IOSurface admission contracts.
enum AndroidMetalOwnedFrameNoCopyConfiguration {
    static let environmentKey = "MEOMEOPLAYER_METAL_OWNED_FRAME_NOCOPY"

    static func enabled(from environment: [String: String]) -> Bool {
        switch environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }
}

/// Admission state for clearing a drawable supplied by CAMetalDisplayLink.
///
/// A clear is a lifecycle operation rather than a guest frame. It therefore
/// has its own one-item, generation-fenced admission so a stop/reconnect can
/// request one black presentation without asking MTKView for another
/// drawable. The caller protects this value with the surface state lock.
struct AndroidMetalDisplayLinkClearAdmission: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var visible = false
    private(set) var pendingGeneration: UInt64?
    private(set) var inFlightGeneration: UInt64?
    private(set) var isArmed = false

    static func requiresClear(presented: Bool, submitted: Bool) -> Bool {
        presented || submitted
    }

    mutating func reset(generation: UInt64, visible: Bool) {
        self.generation = generation
        self.visible = visible
        pendingGeneration = nil
        inFlightGeneration = nil
        isArmed = false
    }

    mutating func setVisible(_ visible: Bool) {
        self.visible = visible
        isArmed = visible
            && inFlightGeneration == nil
            && pendingGeneration != nil
    }

    /// Keep one clear request for this generation. A hidden surface retains
    /// the pending request and arms it when visibility returns.
    @discardableResult
    mutating func request(generation: UInt64) -> Bool {
        guard self.generation == generation,
              inFlightGeneration == nil,
              pendingGeneration == nil else {
            return false
        }
        pendingGeneration = generation
        isArmed = visible
        return true
    }

    /// Consume the pending request for exactly one display-link callback.
    @discardableResult
    mutating func admit(generation: UInt64) -> Bool {
        guard self.generation == generation,
              visible,
              inFlightGeneration == nil,
              pendingGeneration == generation else {
            return false
        }
        pendingGeneration = nil
        inFlightGeneration = generation
        isArmed = false
        return true
    }

    /// Restore a clear when command-buffer/encoder creation fails before
    /// submission. The existing bounded redraw retry decides when to try the
    /// same generation again.
    @discardableResult
    mutating func restore(generation: UInt64) -> Bool {
        guard self.generation == generation,
              inFlightGeneration == generation else {
            return false
        }
        inFlightGeneration = nil
        pendingGeneration = generation
        isArmed = visible
        return true
    }

    /// Complete the submitted clear. A failed submitted command is removed
    /// from admission; the caller may explicitly enqueue one bounded retry.
    @discardableResult
    mutating func complete(generation: UInt64, success: Bool) -> Bool {
        guard self.generation == generation,
              inFlightGeneration == generation else {
            return false
        }
        inFlightGeneration = nil
        if !success, pendingGeneration == generation {
            pendingGeneration = nil
        }
        isArmed = visible && pendingGeneration != nil
        return true
    }

    mutating func pauseCallbacks() {
        isArmed = false
    }

    /// Drop a pending request when a newer guest frame will use the next
    /// display-link drawable. An in-flight command remains fenced by its
    /// completion handler and cannot be cancelled here.
    @discardableResult
    mutating func cancelPending(generation: UInt64) -> Bool {
        guard self.generation == generation,
              inFlightGeneration == nil,
              pendingGeneration == generation else {
            return false
        }
        pendingGeneration = nil
        isArmed = false
        return true
    }

    /// Re-arm a restored request without creating another clear admission.
    mutating func resumeCallbacks() {
        isArmed = visible
            && inFlightGeneration == nil
            && pendingGeneration != nil
    }

    mutating func invalidate() {
        visible = false
        pendingGeneration = nil
        inFlightGeneration = nil
        isArmed = false
    }
}

/// A retained IOSurface redraw uses the same one-shot admission semantics as
/// a lifecycle clear, but its command encodes the presented IOSurface texture
/// instead of a black load action.
typealias AndroidMetalDisplayLinkRetainedRedrawAdmission = AndroidMetalDisplayLinkClearAdmission

enum AndroidMetalDisplayLinkDrawableOwnership {
    static func ownsDrawable(
        displayLinkInstalled: Bool,
        surfaceMode: Bool
    ) -> Bool {
        // The link is registered only while direct IOSurface mode is active;
        // raw MTKView ownership is released through the mode barrier first.
        displayLinkInstalled && surfaceMode
    }
}

/// Main-thread drawable ownership barrier for the optional display-link path.
///
/// A CAMetalDisplayLink remains registered with its layer until `invalidate()`
/// runs on the main thread. Changing `surfaceMode` alone therefore cannot
/// make `MTKView.currentDrawable` legal again: a queued callback may still own
/// a layer drawable. The surface advances this value under `stateLock`, fences
/// old callbacks by `generation`, and acknowledges a raw transition only
/// after the main-thread link retirement has completed.
struct AndroidMetalDisplayLinkModeBarrier: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case raw
        case iosurface
        case clearing
    }

    private(set) var generation: UInt64 = 0
    private(set) var mode: Mode = .raw
    private(set) var retirementPending = false

    mutating func advanceGeneration(_ generation: UInt64) {
        self.generation = generation
    }

    /// Enter raw mode. A registered display link must be retired before any
    /// MTKView drawable can be acquired, even when the link is paused.
    mutating func beginRawTransition(
        generation: UInt64,
        displayLinkInstalled: Bool
    ) {
        self.generation = generation
        mode = .raw
        retirementPending = displayLinkInstalled
    }

    /// Enter direct IOSurface mode only after any raw-mode link has retired.
    /// The caller may pass an unexpectedly still-registered link; in that
    /// case the same main-thread retirement fence remains active.
    mutating func beginIOSurfaceTransition(
        generation: UInt64,
        displayLinkInstalled: Bool
    ) {
        self.generation = generation
        mode = .iosurface
        retirementPending = displayLinkInstalled
    }

    /// Keep the registered link as the only drawable owner while a lifecycle
    /// black clear is being consumed. MTKView remains blocked in this mode.
    mutating func beginLifecycleClear(
        generation: UInt64,
        displayLinkInstalled: Bool
    ) {
        self.generation = generation
        mode = displayLinkInstalled ? .clearing : .raw
        retirementPending = false
    }

    /// A clear completion or a stale link invalidation returns the surface to
    /// raw mode and starts the same retirement protocol as a raw-frame switch.
    mutating func finishLifecycleClear(
        generation: UInt64,
        displayLinkInstalled: Bool
    ) {
        beginRawTransition(
            generation: generation,
            displayLinkInstalled: displayLinkInstalled
        )
    }

    @discardableResult
    mutating func acknowledgeRetirement(generation: UInt64) -> Bool {
        guard self.generation == generation, retirementPending else {
            return false
        }
        retirementPending = false
        return true
    }

    /// MTKView may acquire a drawable only after the link has been retired.
    /// Direct IOSurface mode without a supported/installed link still uses the
    /// existing event-driven MTKView fallback.
    func allowsMTKDraw(
        generation: UInt64,
        displayLinkInstalled: Bool
    ) -> Bool {
        guard self.generation == generation, !retirementPending else {
            return false
        }
        switch mode {
        case .raw, .iosurface:
            return !displayLinkInstalled
        case .clearing:
            return false
        }
    }

    /// A delegate callback is valid only for the generation that installed
    /// the link and only while IOSurface or lifecycle-clear ownership remains
    /// active. A raw transition therefore rejects an already-queued callback
    /// before it can encode or present into the old layer drawable.
    func allowsDisplayLinkCallback(
        generation: UInt64,
        displayLinkInstalled: Bool,
        clearPending: Bool
    ) -> Bool {
        guard self.generation == generation,
              displayLinkInstalled,
              !retirementPending else {
            return false
        }
        switch mode {
        case .iosurface:
            return true
        case .clearing:
            return clearPending
        case .raw:
            return false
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

    /// The persistent fallback texture, retained even when a frame temporarily
    /// installs an external owned allocation.
    let fallbackTexture: MTLTexture
    /// The texture currently selected by the draw path. It is the fallback
    /// texture unless the opt-in owned-frame no-copy experiment is bound.
    var texture: MTLTexture
    let stagingBuffer: MTLBuffer
    /// Tightly packed for the private staging buffer and padded to the device
    /// linear-texture alignment for a shared buffer-backed texture.
    let bytesPerRow: Int
    /// A no-copy resource is per-frame because the bridge pool owns the
    /// backing allocation. The buffer's Metal deallocator also retains the
    /// allocation descriptor through GPU completion and clearFrame teardown.
    var ownedFrameBuffer: MTLBuffer?
    var ownedFrameAllocation: OwnedDisplayFrameAllocation?
    var state: State = .free
    var sequence: UInt64 = 0

    init(texture: MTLTexture, stagingBuffer: MTLBuffer, bytesPerRow: Int) {
        self.fallbackTexture = texture
        self.texture = texture
        self.stagingBuffer = stagingBuffer
        self.bytesPerRow = bytesPerRow
    }

    func clearOwnedFrameResource() {
        ownedFrameBuffer = nil
        ownedFrameAllocation = nil
        texture = fallbackTexture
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
        let ownedFrameNoCopyEnabled: Bool
        let ownedFrameNoCopyEligible: UInt64
        let ownedFrameNoCopyBound: UInt64
        let ownedFrameNoCopyFallback: UInt64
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
        let pacing: AndroidMetalPacingMetadata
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
        let displayLinkTimingEnabled: Bool
        let displayLinkTimingDroppedSamples: UInt64
        let displayLinkTimingDroppedTransitions: UInt64
        let displayLinkTimingSamples: [AndroidMetalDisplayLinkTimingSample]
        let displayLinkTimingTransitions: [AndroidMetalDisplayLinkTimingTransition]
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
        /// Counts the bounded main-turn redraw admission separately from
        /// calls that were coalesced behind an already queued request.
        let displayRequestAdmissions: UInt64
        let displayRequestCoalesced: UInt64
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
    private let ownedFrameNoCopyEnabled: Bool
    private var actualUploadMode = "unconfigured"
    private var uploadModeFallback: String?
    private var ownedFrameNoCopyEligible: UInt64 = 0
    private var ownedFrameNoCopyBound: UInt64 = 0
    private var ownedFrameNoCopyFallback: UInt64 = 0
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
    private var pacingMetadata = AndroidMetalPacingMetadata()
    private let displayLinkTimingEnabled: Bool
    private var displayLinkTimingBuffer = AndroidMetalDisplayLinkTimingBuffer()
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
    private var displayRequestAdmissions: UInt64 = 0
    private var displayRequestCoalesced: UInt64 = 0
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
        requestedMode: AndroidMetalUploadMode? = nil,
        ownedFrameNoCopyEnabled: Bool? = nil
    ) {
        requestedUploadMode = (requestedMode ?? AndroidMetalUploadMode.requested(from: environment)).rawValue
        self.ownedFrameNoCopyEnabled = ownedFrameNoCopyEnabled
            ?? AndroidMetalOwnedFrameNoCopyConfiguration.enabled(from: environment)
        let resolvedOutputURL: URL?
        if let path = environment["MEOMEOPLAYER_METAL_METRICS_PATH"],
           path.hasPrefix("/"),
           !path.isEmpty {
            resolvedOutputURL = URL(fileURLWithPath: path).standardizedFileURL
        } else {
            resolvedOutputURL = nil
        }
        outputURL = resolvedOutputURL
        displayLinkTimingEnabled = resolvedOutputURL != nil
            && AndroidMetalDisplayLinkTimingConfiguration(environment: environment).enabled
    }

    var isEnabled: Bool { outputURL != nil }

    func beginDisplayLinkTimingCallback(
        targetTimestamp: Double,
        targetPresentationTimestamp: Double,
        generation: UInt64,
        at: Double
    ) -> UInt64? {
        guard displayLinkTimingEnabled else { return nil }
        lock.lock()
        let id = displayLinkTimingBuffer.beginCallback(
            generation: generation,
            targetTimestamp: targetTimestamp,
            targetPresentationTimestamp: targetPresentationTimestamp,
            callbackAt: at
        )
        lock.unlock()
        if id != nil { scheduleWrite() }
        return id
    }

    func recordDisplayLinkTimingAdmission(
        callbackID: UInt64?,
        sequence: UInt64,
        generation: UInt64,
        at: Double
    ) {
        guard displayLinkTimingEnabled, callbackID != nil else { return }
        lock.lock()
        let recorded = displayLinkTimingBuffer.recordAdmission(
            id: callbackID,
            sequence: sequence,
            generation: generation,
            at: at
        )
        lock.unlock()
        if recorded { scheduleWrite() }
    }

    func recordDisplayLinkTimingSubmission(
        callbackID: UInt64?,
        generation: UInt64,
        at: Double
    ) {
        guard displayLinkTimingEnabled, callbackID != nil else { return }
        lock.lock()
        let recorded = displayLinkTimingBuffer.recordSubmission(
            id: callbackID,
            generation: generation,
            at: at
        )
        lock.unlock()
        if recorded { scheduleWrite() }
    }

    func recordDisplayLinkTimingGPUCompletion(
        callbackID: UInt64?,
        generation: UInt64,
        at: Double
    ) {
        guard displayLinkTimingEnabled, callbackID != nil else { return }
        lock.lock()
        let recorded = displayLinkTimingBuffer.recordGPUCompletion(
            id: callbackID,
            generation: generation,
            at: at
        )
        lock.unlock()
        if recorded { scheduleWrite() }
    }

    func recordDisplayLinkTimingMainRearm(
        callbackID: UInt64?,
        generation: UInt64,
        at: Double
    ) {
        guard displayLinkTimingEnabled, callbackID != nil else { return }
        lock.lock()
        let recorded = displayLinkTimingBuffer.recordMainRearm(
            id: callbackID,
            generation: generation,
            at: at
        )
        lock.unlock()
        if recorded { scheduleWrite() }
    }

    /// Correlate the drawable's external presentation-clock result with the
    /// display-link callback that submitted it. A zero value is retained as a
    /// real `CAMetalDrawable.presentedTime` result; a missing value remains
    /// nil when no presented handler result was observed for that callback.
    func recordDisplayLinkTimingPresentation(
        callbackID: UInt64?,
        generation: UInt64,
        presentedTime: Double
    ) {
        guard displayLinkTimingEnabled, callbackID != nil else { return }
        lock.lock()
        let recorded = displayLinkTimingBuffer.recordPresentation(
            id: callbackID,
            generation: generation,
            presentedTime: presentedTime
        )
        lock.unlock()
        if recorded { scheduleWrite() }
    }

    func recordDisplayLinkTimingTransition(
        paused: Bool,
        sequence: UInt64?,
        generation: UInt64,
        at: Double
    ) {
        guard displayLinkTimingEnabled else { return }
        lock.lock()
        let recorded = displayLinkTimingBuffer.recordTransition(
            generation: generation,
            sequence: sequence,
            paused: paused,
            at: at
        )
        lock.unlock()
        if recorded { scheduleWrite() }
    }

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

    func recordDisplayRequest(coalesced: Bool, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        if coalesced {
            displayRequestCoalesced &+= 1
        } else {
            displayRequestAdmissions &+= 1
        }
        lock.unlock()
        scheduleWrite()
    }

    func recordOwnedFrameNoCopy(eligible: Bool, bound: Bool, generation: UInt64? = nil) {
        lock.lock()
        guard generation == nil || generation == self.generation else {
            lock.unlock()
            return
        }
        if eligible { ownedFrameNoCopyEligible &+= 1 }
        if bound {
            ownedFrameNoCopyBound &+= 1
        } else {
            ownedFrameNoCopyFallback &+= 1
        }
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

    func updatePacingMetadata(_ metadata: AndroidMetalPacingMetadata) {
        lock.lock()
        guard pacingMetadata != metadata else {
            lock.unlock()
            return
        }
        pacingMetadata = metadata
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
        ownedFrameNoCopyEligible = 0
        ownedFrameNoCopyBound = 0
        ownedFrameNoCopyFallback = 0
        allocationBytes = 0
        displayLinkTimingBuffer.reset(generation: nextGeneration)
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
            // Keep the existing metrics schema stable; these fields are
            // additive diagnostics for the AB run.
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
            ownedFrameNoCopyEnabled: ownedFrameNoCopyEnabled,
            ownedFrameNoCopyEligible: ownedFrameNoCopyEligible,
            ownedFrameNoCopyBound: ownedFrameNoCopyBound,
            ownedFrameNoCopyFallback: ownedFrameNoCopyFallback,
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
            pacing: pacingMetadata,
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
            displayLinkTimingEnabled: displayLinkTimingEnabled,
            displayLinkTimingDroppedSamples: displayLinkTimingBuffer.droppedSamples,
            displayLinkTimingDroppedTransitions: displayLinkTimingBuffer.droppedTransitions,
            displayLinkTimingSamples: displayLinkTimingBuffer.samples,
            displayLinkTimingTransitions: displayLinkTimingBuffer.transitions,
            drawAttempts: drawAttempts,
            drawableUnavailable: drawableUnavailable,
            renderPassDescriptorUnavailable: renderPassDescriptorUnavailable,
            drawSkippedForVisibility: drawSkippedForVisibility,
            drawRetryExhausted: drawRetryExhausted,
            presentedCallbackCount: presentedCallbackCount,
            presentedTimeZeroCount: presentedTimeZeroCount,
            displayRequestAdmissions: displayRequestAdmissions,
            displayRequestCoalesced: displayRequestCoalesced,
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

final class AndroidMetalSurface: MTKView, MTKViewDelegate, CAMetalDisplayLinkDelegate {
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
    private let ownedFrameNoCopyEnabled: Bool
    private let preferredFramesPerSecondConfiguration: AndroidMetalPreferredFramesPerSecondConfiguration
    private let displayLinkConfiguration: AndroidMetalDisplayLinkConfiguration
    private let displayLinkContinuousConfiguration: AndroidMetalDisplayLinkContinuousConfiguration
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
    private var metalDisplayLink: CAMetalDisplayLink?
    /// Value-only installation state for background upload/request workers.
    /// The CAMetalDisplayLink object itself is main-thread-only and must never
    /// be read from those workers while a window lifecycle callback replaces it.
    private var displayLinkInstalled = false
    /// The generation that installed the current main-thread display link.
    /// A callback from an old link is rejected even while AppKit is draining
    /// its run-loop queue after `invalidate()`.
    private var displayLinkInstallationGeneration: UInt64?
    /// `MTKView.currentDrawable` stays blocked until the main-thread
    /// invalidation acknowledgement clears this barrier. All access is under
    /// `stateLock`.
    private var displayLinkModeBarrier = AndroidMetalDisplayLinkModeBarrier()
    private var displayLinkRetirementScheduledGeneration: UInt64?
    /// A lifecycle clear that cannot use the display-link drawable waits for
    /// the raw MTK ownership barrier before acquiring `currentDrawable`.
    private var pendingMTKClearAfterDisplayLinkRetirement = false
    private var displayLinkAdmission = AndroidMetalDisplayLinkAdmission()
    /// Lifecycle clears use the drawable supplied by CAMetalDisplayLink. This
    /// admission is separate from guest-frame sequence admission because a
    /// stop/reconnect has no IOSurface sequence to offer.
    private var displayLinkClearAdmission = AndroidMetalDisplayLinkClearAdmission()
    /// A static presented IOSurface still needs a delegate-provided drawable
    /// after expose/resize; this admission keeps that redraw separate from a
    /// new guest sequence and from the lifecycle black clear.
    private var displayLinkRetainedRedrawAdmission = AndroidMetalDisplayLinkRetainedRedrawAdmission()
    /// Main-thread callback used by the display bridge to keep its native
    /// IOSurface request budget aligned with the screen containing this
    /// player window. The callback reports AppKit's advertised maximum only;
    /// it is not a physical scan-out measurement.
    var onWindowMaximumFramesPerSecondChange: ((Int?) -> Void)?
    /// Reports the AppKit presentation lifecycle to the owning display bridge.
    /// A non-visible surface must not be treated as a stalled guest transport;
    /// the bridge resumes its starvation watchdog when visibility returns.
    var onFrameConsumptionOcclusionChange: ((Bool) -> Void)?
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
    /// AppKit receives redraw requests from upload completion, visibility,
    /// drawable-size, and retry callbacks. Coalesce those admissions to one
    /// main-queue turn per presentation generation so a single frame cannot
    /// create several equivalent `needsDisplay` tasks. The gate is separate
    /// from the retry chain: a successful draw must not cancel a newer frame's
    /// already-queued display admission.
    private var displayRequestGate = AndroidMetalDisplayRequestGate()
    var onPresentationFailure: ((String?) -> Void)?
    private var hasReportedRecoverableFailure = false

    override init(frame frameRect: NSRect, device: MTLDevice?) {
        let resolvedDevice = device
        let resolvedEnvironment = ProcessInfo.processInfo.environment
        let resolvedRequestedUploadMode = AndroidMetalUploadMode.requested(
            from: resolvedEnvironment,
            hasUnifiedMemory: resolvedDevice?.hasUnifiedMemory ?? false
        )
        let resolvedOwnedFrameNoCopyEnabled = AndroidMetalOwnedFrameNoCopyConfiguration.enabled(from: resolvedEnvironment)
        metalDevice = resolvedDevice
        requestedUploadMode = resolvedRequestedUploadMode
        ownedFrameNoCopyEnabled = resolvedOwnedFrameNoCopyEnabled
        preferredFramesPerSecondConfiguration = AndroidMetalPreferredFramesPerSecondConfiguration(
            environment: resolvedEnvironment
        )
        displayLinkConfiguration = AndroidMetalDisplayLinkConfiguration(
            environment: resolvedEnvironment
        )
        displayLinkContinuousConfiguration = AndroidMetalDisplayLinkContinuousConfiguration(
            environment: resolvedEnvironment
        )
        metrics = AndroidMetalPresentationMetrics(
            environment: resolvedEnvironment,
            requestedMode: resolvedRequestedUploadMode,
            ownedFrameNoCopyEnabled: resolvedOwnedFrameNoCopyEnabled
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
        applyPreferredFramesPerSecond()
        capturePacingMetadata()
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
        invalidateMetalDisplayLink()
        invalidateDrawRetryChain()
        for observer in windowNotificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        onWindowMaximumFramesPerSecondChange = nil
        onFrameConsumptionOcclusionChange = nil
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

    /// Queue the only operation that may retire a CAMetalDisplayLink. The
    /// object and its Core Animation registration are main-thread-owned, so a
    /// background frame producer only records the generation under the lock.
    private func scheduleDisplayLinkRetirement(generation: UInt64) {
        stateLock.lock()
        guard displayLinkModeBarrier.generation == generation,
              displayLinkModeBarrier.retirementPending,
              displayLinkRetirementScheduledGeneration != generation else {
            if displayLinkModeBarrier.generation == generation,
               displayLinkModeBarrier.retirementPending {
                displayLinkRetirementScheduledGeneration = generation
            }
            stateLock.unlock()
            return
        }
        displayLinkRetirementScheduledGeneration = generation
        stateLock.unlock()

        let retire: () -> Void = { [weak self] in
            guard let self else { return }
            self.retireDisplayLinkIfNeeded(generation: generation)
        }
        if Thread.isMainThread {
            retire()
        } else {
            DispatchQueue.main.async(execute: retire)
        }
    }

    /// Invalidate the registered link and acknowledge the barrier on the same
    /// main-thread turn. A reverse raw-to-IOSurface transition configures a
    /// fresh link only after this acknowledgement has been observed.
    private func retireDisplayLinkIfNeeded(generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(.main))
        stateLock.lock()
        guard displayLinkModeBarrier.generation == generation,
              displayLinkModeBarrier.retirementPending else {
            if displayLinkRetirementScheduledGeneration == generation {
                displayLinkRetirementScheduledGeneration = nil
            }
            stateLock.unlock()
            return
        }
        let hasInstalledLink = displayLinkInstalled
        displayLinkRetirementScheduledGeneration = nil
        stateLock.unlock()

        if hasInstalledLink {
            invalidateMetalDisplayLink(
                acknowledgeBarrier: false,
                advanceGeneration: false
            )
        }

        stateLock.lock()
        let acknowledged = displayLinkModeBarrier.acknowledgeRetirement(
            generation: generation
        )
        let currentMode = displayLinkModeBarrier.mode
        stateLock.unlock()
        guard acknowledged else { return }

        switch currentMode {
        case .iosurface:
            configureMetalDisplayLinkIfNeeded()
            requestDisplay()
        case .raw:
            stateLock.lock()
            let shouldClearMTKDrawable = pendingMTKClearAfterDisplayLinkRetirement
            pendingMTKClearAfterDisplayLinkRetirement = false
            stateLock.unlock()
            if shouldClearMTKDrawable {
                clearDisplayedDrawable()
            }
            requestDisplay()
        case .clearing:
            // A lifecycle clear keeps the old link alive until its command
            // buffer completion changes the barrier to raw mode.
            break
        }
    }

    /// Begin the raw-frame mode transition. The generation/reset operation is
    /// lock-protected; drawable retirement itself is always main-thread-only.
    @discardableResult
    private func beginRawModeTransitionIfNeeded() -> UInt64? {
        stateLock.lock()
        let alreadyRaw = !surfaceMode
            && displayLinkModeBarrier.mode == .raw
            && !displayLinkModeBarrier.retirementPending
            && !displayLinkInstalled
        guard !alreadyRaw else {
            stateLock.unlock()
            return nil
        }

        presentationGeneration &+= 1
        let generation = presentationGeneration
        let visible = presentationVisibility.allowsPresentation
        displayLinkAdmission.reset(generation: generation, visible: visible)
        displayLinkClearAdmission.reset(generation: generation, visible: visible)
        displayLinkRetainedRedrawAdmission.reset(
            generation: generation,
            visible: visible
        )
        surfaceMode = false
        displayLinkModeBarrier.beginRawTransition(
            generation: generation,
            displayLinkInstalled: displayLinkInstalled
        )
        let retirementPending = displayLinkModeBarrier.retirementPending
        stateLock.unlock()

        if retirementPending {
            scheduleDisplayLinkRetirement(generation: generation)
        }
        return generation
    }

    /// Begin the reverse transition before a new IOSurface is admitted. Any
    /// old raw link is retired first; the new generation is then the only one
    /// permitted to install or arm a display-link callback.
    @discardableResult
    private func beginIOSurfaceModeTransitionIfNeeded() -> UInt64? {
        stateLock.lock()
        let alreadyIOSurface = surfaceMode
            && displayLinkModeBarrier.mode == .iosurface
            && !displayLinkModeBarrier.retirementPending
        guard !alreadyIOSurface else {
            stateLock.unlock()
            return nil
        }

        presentationGeneration &+= 1
        let generation = presentationGeneration
        let visible = presentationVisibility.allowsPresentation
        displayLinkAdmission.reset(generation: generation, visible: visible)
        displayLinkClearAdmission.reset(generation: generation, visible: visible)
        displayLinkRetainedRedrawAdmission.reset(
            generation: generation,
            visible: visible
        )
        surfaceMode = true
        displayLinkModeBarrier.beginIOSurfaceTransition(
            generation: generation,
            displayLinkInstalled: displayLinkInstalled
        )
        let retirementPending = displayLinkModeBarrier.retirementPending
        stateLock.unlock()

        if retirementPending {
            scheduleDisplayLinkRetirement(generation: generation)
        } else if Thread.isMainThread {
            configureMetalDisplayLinkIfNeeded()
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.configureMetalDisplayLinkIfNeeded()
            }
        }
        return generation
    }

    private func displayLinkCallbackIsCurrent(
        generation: UInt64,
        clearPending: Bool = false
    ) -> Bool {
        stateLock.lock()
        let isCurrent = displayLinkInstallationGeneration == generation
            && displayLinkModeBarrier.allowsDisplayLinkCallback(
                generation: generation,
                displayLinkInstalled: displayLinkInstalled,
                clearPending: clearPending
            )
        stateLock.unlock()
        return isCurrent
    }

    /// Install the display-link diagnostic only when the explicit 120 FPS
    /// request is valid for the screen containing this view. The link is
    /// initially paused; a ready IOSurface sequence arms it for one callback.
    /// This keeps a static guest from creating a timer-like callback stream.
    private func configureMetalDisplayLinkIfNeeded() {
        dispatchPrecondition(condition: .onQueue(.main))
        stateLock.lock()
        let mode = displayLinkModeBarrier.mode
        let retirementPending = displayLinkModeBarrier.retirementPending
        let activeSurfaceMode = surfaceMode
            && mode == .iosurface
            && !retirementPending
        let hasInstalledLink = displayLinkInstalled
        stateLock.unlock()

        // A paused link is still registered with CAMetalLayer. Raw MTKView
        // mode therefore cannot leave the old link installed merely because
        // it is not currently armed.
        guard activeSurfaceMode else {
            if hasInstalledLink, retirementPending {
                stateLock.lock()
                let generation = displayLinkModeBarrier.generation
                stateLock.unlock()
                scheduleDisplayLinkRetirement(generation: generation)
            } else if hasInstalledLink, mode == .raw {
                _ = beginRawModeTransitionIfNeeded()
            }
            return
        }
        let screenMaximum = window?.screen?.maximumFramesPerSecond
        guard let range = displayLinkConfiguration.frameRateRange(
            requestedFramesPerSecond: preferredFramesPerSecondConfiguration.requested,
            screenMaximumFramesPerSecond: screenMaximum
        ), let metalLayer = layer as? CAMetalLayer else {
            invalidateMetalDisplayLink()
            return
        }

        if let metalDisplayLink {
            metalDisplayLink.preferredFrameRateRange = CAFrameRateRange(
                minimum: range.minimum,
                maximum: range.maximum,
                preferred: range.preferred
            )
            return
        }

        let metalDisplayLink = CAMetalDisplayLink(metalLayer: metalLayer)
        metalDisplayLink.delegate = self
        metalDisplayLink.preferredFrameRateRange = CAFrameRateRange(
            minimum: range.minimum,
            maximum: range.maximum,
            preferred: range.preferred
        )
        metalDisplayLink.isPaused = true
        self.metalDisplayLink = metalDisplayLink
        stateLock.lock()
        displayLinkInstalled = true
        displayLinkInstallationGeneration = presentationGeneration
        displayLinkAdmission.reset(
            generation: presentationGeneration,
            visible: presentationVisibility.allowsPresentation
        )
        displayLinkClearAdmission.reset(
            generation: presentationGeneration,
            visible: presentationVisibility.allowsPresentation
        )
        displayLinkRetainedRedrawAdmission.reset(
            generation: presentationGeneration,
            visible: presentationVisibility.allowsPresentation
        )
        displayLinkModeBarrier.advanceGeneration(presentationGeneration)
        stateLock.unlock()
        metalDisplayLink.add(to: .main, forMode: .common)
        capturePacingMetadata()
    }

    /// CAMetalDisplayLink owns the drawable supplied to its delegate callback.
    /// Invalidate before replacing the window/layer so an old callback cannot
    /// present into a detached generation.
    private func invalidateMetalDisplayLink(
        acknowledgeBarrier: Bool = true,
        advanceGeneration: Bool = true
    ) {
        stateLock.lock()
        if advanceGeneration {
            presentationGeneration &+= 1
            displayLinkModeBarrier.advanceGeneration(presentationGeneration)
        }
        displayLinkInstalled = false
        displayLinkInstallationGeneration = nil
        displayLinkAdmission.invalidate()
        displayLinkClearAdmission.invalidate()
        displayLinkRetainedRedrawAdmission.invalidate()
        if acknowledgeBarrier {
            let barrierGeneration = displayLinkModeBarrier.generation
            _ = displayLinkModeBarrier.acknowledgeRetirement(
                generation: barrierGeneration
            )
        }
        displayLinkRetirementScheduledGeneration = nil
        stateLock.unlock()
        metalDisplayLink?.delegate = nil
        metalDisplayLink?.invalidate()
        metalDisplayLink = nil
    }

    /// Synchronize the Core Animation notification state from the cached
    /// visibility and sequence admission. The link never runs solely because
    /// the window is visible; it needs an armed admission, or the opt-in
    /// continuous policy must observe a normal IOSurface command still in
    /// flight. Clear and retained-redraw fences always pause the link while
    /// their command buffers are active.
    private func synchronizeMetalDisplayLink(captureMetadata: Bool = true) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let metalDisplayLink else {
            if captureMetadata { capturePacingMetadata() }
            return
        }
        stateLock.lock()
        let clearInFlight = displayLinkClearAdmission.inFlightGeneration != nil
        let retainedRedrawInFlight = displayLinkRetainedRedrawAdmission.inFlightGeneration != nil
        let generation = presentationGeneration
        let metricGeneration = metricsGeneration
        let transitionSequence = displayLinkAdmission.inFlightSequence
            ?? displayLinkAdmission.pendingSequence
        let clearPending = displayLinkClearAdmission.pendingGeneration == generation
        let callbackAllowed = displayLinkInstallationGeneration == generation
            && displayLinkModeBarrier.allowsDisplayLinkCallback(
                generation: generation,
                displayLinkInstalled: displayLinkInstalled,
                clearPending: clearPending
            )
        let shouldRun = AndroidMetalDisplayLinkSchedulerPolicy(
            continuousEnabled: displayLinkContinuousConfiguration.enabled
        ).shouldRun(
            callbackAllowed: callbackAllowed,
            visible: presentationVisibility.allowsPresentation,
            clearInFlight: clearInFlight,
            retainedRedrawInFlight: retainedRedrawInFlight,
            clearArmed: displayLinkClearAdmission.isArmed,
            surfaceMode: surfaceMode,
            normalAdmissionArmed: displayLinkAdmission.isArmed,
            normalAdmissionInFlight: displayLinkAdmission.inFlightSequence != nil,
            retainedRedrawArmed: displayLinkRetainedRedrawAdmission.isArmed
        )
        stateLock.unlock()
        let nextPaused = !shouldRun
        let wasPaused = metalDisplayLink.isPaused
        metalDisplayLink.isPaused = nextPaused
        if wasPaused != nextPaused {
            metrics.recordDisplayLinkTimingTransition(
                paused: nextPaused,
                sequence: transitionSequence,
                generation: metricGeneration,
                at: ProcessInfo.processInfo.systemUptime
            )
        }
        if captureMetadata { capturePacingMetadata() }
    }

    /// Offer the newest ready sequence to the display-link admission gate.
    /// No drawable is acquired here; the display-link callback receives the
    /// drawable that is synchronized to the target presentation deadline.
    private func armMetalDisplayLinkIfNeeded(
        expectedGeneration: UInt64? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard metalDisplayLink != nil else { return }
        stateLock.lock()
        guard presentationVisibility.allowsPresentation,
              displayLinkInstallationGeneration == presentationGeneration,
              displayLinkModeBarrier.allowsDisplayLinkCallback(
                  generation: presentationGeneration,
                  displayLinkInstalled: displayLinkInstalled,
                  clearPending: displayLinkClearAdmission.pendingGeneration == presentationGeneration
              ),
              expectedGeneration == nil || expectedGeneration == presentationGeneration else {
            stateLock.unlock()
            synchronizeMetalDisplayLink(captureMetadata: false)
            return
        }
        let generation = presentationGeneration
        if surfaceMode {
            let hasWatermark = hasPresentedSurfaceSequence || hasSubmittedSurfaceSequence
            let watermark = max(lastPresentedSurfaceSequence, lastSubmittedSurfaceSequence)
            let newestReady = surfaceSlots
                .filter {
                    guard $0.state == .ready else { return false }
                    return !hasWatermark || $0.sequence > watermark
                }
                .max { $0.sequence < $1.sequence }
            if let newestReady {
                _ = displayLinkAdmission.offer(
                    sequence: newestReady.sequence,
                    generation: generation
                )
                _ = displayLinkRetainedRedrawAdmission.cancelPending(
                    generation: generation
                )
            } else if latestPendingSurface == nil,
                      displayLinkAdmission.pendingSequence == nil,
                      displayLinkAdmission.inFlightSequence == nil,
                      displayLinkClearAdmission.pendingGeneration == nil,
                      displayLinkClearAdmission.inFlightGeneration == nil,
                      let presented = surfacePresentedSlot,
                      presented.state == .presented {
                _ = displayLinkRetainedRedrawAdmission.request(
                    generation: generation
                )
            }
        }
        displayLinkAdmission.resumeCallbacks()
        displayLinkClearAdmission.resumeCallbacks()
        displayLinkRetainedRedrawAdmission.resumeCallbacks()
        stateLock.unlock()
        synchronizeMetalDisplayLink()
    }

    /// Schedule one redraw admission for the current surface generation. This
    /// helper may be called by the background upload worker; only the queued
    /// closure touches the AppKit `needsDisplay` property.
    private func requestDisplay() {
        stateLock.lock()
        guard presentationVisibility.allowsPresentation else {
            stateLock.unlock()
            return
        }
        let generation = presentationGeneration
        let metricGeneration = metricsGeneration
        let hasInstalledDisplayLink = displayLinkInstalled
        let hasPendingDisplayLinkClear = displayLinkClearAdmission.pendingGeneration == generation
        let hasPendingRetainedRedraw = displayLinkRetainedRedrawAdmission.pendingGeneration == generation
        let canRequestMTKDrawable = displayLinkModeBarrier.allowsMTKDraw(
            generation: generation,
            displayLinkInstalled: hasInstalledDisplayLink
        )
        let hasWatermark = hasPresentedSurfaceSequence || hasSubmittedSurfaceSequence
        let watermark = max(lastPresentedSurfaceSequence, lastSubmittedSurfaceSequence)
        let hasNewReadySurface = surfaceSlots.contains {
            guard $0.state == .ready else { return false }
            return !hasWatermark || $0.sequence > watermark
        }
        let hasPresentedSurface = surfacePresentedSlot?.state == .presented
        let shouldRequestRetainedRedraw = surfaceMode
            && (hasPendingRetainedRedraw
                || (!hasNewReadySurface
                    && latestPendingSurface == nil
                    && hasPresentedSurface))
        let shouldUseDisplayLink = hasInstalledDisplayLink
            && (hasPendingDisplayLinkClear
                || (surfaceMode
                    && (latestPendingSurface != nil
                        || hasNewReadySurface
                        || shouldRequestRetainedRedraw)))
        guard canRequestMTKDrawable || shouldUseDisplayLink else {
            stateLock.unlock()
            return
        }
        let token = shouldUseDisplayLink
            ? nil
            : displayRequestGate.request(generation: generation)
        stateLock.unlock()

        if shouldUseDisplayLink {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.armMetalDisplayLinkIfNeeded(expectedGeneration: generation)
            }
            return
        }

        metrics.recordDisplayRequest(
            coalesced: token == nil,
            generation: metricGeneration
        )
        guard let token else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shouldRequest = self.displayRequestGate.consume(
                generation: generation,
                token: token
            ) && self.presentationGeneration == generation
                && self.presentationVisibility.allowsPresentation
            self.stateLock.unlock()
            guard shouldRequest else { return }
            self.needsDisplay = true
        }
    }

    /// Cancel a queued redraw admission when the surface is detached, hidden,
    /// or replaced. A newer lifecycle event may immediately schedule a fresh
    /// request for the new visibility/generation.
    private func invalidateDisplayRequest() {
        stateLock.lock()
        displayRequestGate.invalidate()
        stateLock.unlock()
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
            requestDisplay()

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
                requestDisplay()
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
        // A paused CAMetalDisplayLink remains registered with the layer. Start
        // and acknowledge the main-thread retirement before the raw MTKView
        // path can request `currentDrawable`.
        _ = beginRawModeTransitionIfNeeded()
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
        // Reset all display-link admissions before installing or reusing the
        // native IOSurface callback path. This is the reverse half of the raw
        // transition fence and gives stale raw callbacks no valid generation.
        _ = beginIOSurfaceModeTransitionIfNeeded()
        stateLock.lock()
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
            requestDisplay()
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
            requestDisplay()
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
        invalidateDisplayRequest()
        invalidateDrawRetryChain()
        stateLock.lock()
        let displayLinkOwnsDrawable = AndroidMetalDisplayLinkDrawableOwnership.ownsDrawable(
            displayLinkInstalled: displayLinkInstalled,
            surfaceMode: surfaceMode
        )
        let hadPresentedDrawable = AndroidMetalDisplayLinkClearAdmission.requiresClear(
            presented: hasPresentedSurfaceSequence || hasPresentedSequence,
            submitted: hasSubmittedSurfaceSequence || hasSubmittedSequence
        )
        presentationGeneration &+= 1
        let nextPresentationGeneration = presentationGeneration
        displayLinkAdmission.reset(
            generation: nextPresentationGeneration,
            visible: presentationVisibility.allowsPresentation
        )
        displayLinkClearAdmission.reset(
            generation: nextPresentationGeneration,
            visible: presentationVisibility.allowsPresentation
        )
        displayLinkRetainedRedrawAdmission.reset(
            generation: nextPresentationGeneration,
            visible: presentationVisibility.allowsPresentation
        )
        displayLinkModeBarrier.advanceGeneration(nextPresentationGeneration)
        if displayLinkInstalled {
            displayLinkInstallationGeneration = nextPresentationGeneration
        }
        if displayLinkOwnsDrawable, hadPresentedDrawable {
            _ = displayLinkClearAdmission.request(
                generation: nextPresentationGeneration
            )
            displayLinkModeBarrier.beginLifecycleClear(
                generation: nextPresentationGeneration,
                displayLinkInstalled: displayLinkInstalled
            )
            pendingMTKClearAfterDisplayLinkRetirement = false
        } else {
            displayLinkModeBarrier.beginRawTransition(
                generation: nextPresentationGeneration,
                displayLinkInstalled: displayLinkInstalled
            )
            pendingMTKClearAfterDisplayLinkRetirement = !displayLinkOwnsDrawable
                && hadPresentedDrawable
                && displayLinkInstalled
        }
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
        if !displayLinkOwnsDrawable, hadPresentedDrawable {
            clearDisplayedDrawable()
        }
        stateLock.lock()
        let shouldRetireDisplayLink = displayLinkModeBarrier.retirementPending
            && displayLinkModeBarrier.mode == .raw
        let retirementGeneration = displayLinkModeBarrier.generation
        stateLock.unlock()
        if shouldRetireDisplayLink {
            scheduleDisplayLinkRetirement(generation: retirementGeneration)
        }
        synchronizeMetalDisplayLink()
        requestDisplay()
    }

    /// Update the logical presentation mapping without touching the raw
    /// texture ring. This is the native rotation path: the next draw samples
    /// the same IOSurface/Metal texture through a different UV affine.
    func updatePresentationTransform(_ transform: GuestDisplayPresentationTransform?) {
        stateLock.lock()
        presentationTransform = transform
        stateLock.unlock()
        requestDisplay()
    }

    /// Explicitly paint the drawable black when a session is cleared. MTKView
    /// can retain its last drawable contents across a stop/reconnect, and the
    /// normal `draw(in:)` path intentionally returns when there is no guest
    /// texture to present.
    private func clearDisplayedDrawable() {
        stateLock.lock()
        let barrierGeneration = presentationGeneration
        let canDrawWithMTK = displayLinkModeBarrier.allowsMTKDraw(
            generation: barrierGeneration,
            displayLinkInstalled: displayLinkInstalled
        )
        stateLock.unlock()
        guard canDrawWithMTK else { return }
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
        invalidateMetalDisplayLink()
        invalidateDisplayRequest()
        invalidateDrawRetryChain()
        removeWindowNotificationObservers()
        if let window {
            installWindowNotificationObservers(for: window)
            applyPreferredFramesPerSecond()
            configureMetalDisplayLinkIfNeeded()
            refreshPresentationVisibility()
            requestDisplay()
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
        // This is a lifecycle/screen notification boundary. The surface is
        // manually redrawn with `isPaused == true`, so this preference is an
        // opt-in request to MTKView and cannot by itself prove a frame-rate
        // limiter; the paired runtime metrics must establish any effect.
        applyPreferredFramesPerSecond()
        configureMetalDisplayLinkIfNeeded()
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

    private func applyPreferredFramesPerSecond() {
        guard let effective = preferredFramesPerSecondConfiguration.effective(
            screenMaximumFramesPerSecond: window?.screen?.maximumFramesPerSecond
        ), preferredFramesPerSecond != effective else {
            return
        }
        preferredFramesPerSecond = effective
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
        capturePacingMetadata(drawableSize: sampledDrawableSize)
        metrics.recordGeometry(
            drawableSize: sampledDrawableSize ?? drawableSize,
            viewBounds: bounds,
            windowFrame: windowFrame,
            contentRect: contentRect,
            inLiveResize: attachedWindow?.inLiveResize ?? false,
            generation: metricsGeneration
        )
    }

    /// Sample the current CAMetalLayer and MTKView values at existing main
    /// thread lifecycle/geometry boundaries. This is intentionally outside
    /// draw/present callbacks and performs no filesystem I/O itself.
    private func capturePacingMetadata(drawableSize sampledDrawableSize: CGSize? = nil) {
        guard metrics.isEnabled else { return }
        let metalLayer = layer as? CAMetalLayer
        stateLock.lock()
        let admission = displayLinkAdmission
        stateLock.unlock()
        metrics.updatePacingMetadata(
            AndroidMetalPacingMetadata(
                layerDisplaySyncEnabled: metalLayer?.displaySyncEnabled,
                layerMaximumDrawableCount: metalLayer?.maximumDrawableCount,
                layerPresentsWithTransaction: metalLayer?.presentsWithTransaction,
                layerAllowsNextDrawableTimeout: metalLayer?.allowsNextDrawableTimeout,
                preferredFramesPerSecond: preferredFramesPerSecond,
                drawableSize: AndroidMetalDiagnosticSize(sampledDrawableSize ?? drawableSize),
                screenMaximumFramesPerSecond: window?.screen?.maximumFramesPerSecond,
                displayLinkEnabled: displayLinkConfiguration.enabled,
                displayLinkContinuousEnabled: displayLinkContinuousConfiguration.enabled,
                displayLinkActive: metalDisplayLink.map { !$0.isPaused },
                displayLinkPaused: metalDisplayLink?.isPaused,
                displayLinkPendingSequence: admission.pendingSequence,
                displayLinkInFlightSequence: admission.inFlightSequence
            )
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
        displayLinkAdmission.setVisible(next.allowsPresentation)
        displayLinkClearAdmission.setVisible(next.allowsPresentation)
        displayLinkRetainedRedrawAdmission.setVisible(next.allowsPresentation)
        stateLock.unlock()
        synchronizeMetalDisplayLink()
        if wasVisible != next.allowsPresentation {
            onFrameConsumptionOcclusionChange?(!next.allowsPresentation)
        }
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
            invalidateDisplayRequest()
            invalidateDrawRetryChain()
            return
        }
        // Expose/resize can recover a temporarily unavailable drawable while
        // the window remains visible. Re-arm those lifecycle opportunities
        // even after a bounded retry chain has exhausted.
        requestDisplay()
        if !wasVisible {
            scheduleUploadIfNeeded()
            scheduleSurfaceUploadIfNeeded()
        }
        armMetalDisplayLinkIfNeeded()
        schedulePendingAllocationRetryIfNeeded()
    }

    /// Replays the cached visibility when SwiftUI installs or replaces the
    /// bridge callback after AppKit has already delivered a lifecycle event.
    /// This is a value-only main-thread boundary; it does not resample an
    /// NSWindow from a worker.
    func refreshFrameConsumptionOcclusion() {
        stateLock.lock()
        let occluded = !presentationVisibility.allowsPresentation
        stateLock.unlock()
        onFrameConsumptionOcclusionChange?(occluded)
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
        let nextPresentationGeneration = presentationGeneration
        let visible = presentationVisibility.allowsPresentation
        displayLinkAdmission.reset(
            generation: nextPresentationGeneration,
            visible: visible
        )
        displayLinkClearAdmission.reset(
            generation: nextPresentationGeneration,
            visible: visible
        )
        displayLinkRetainedRedrawAdmission.reset(
            generation: nextPresentationGeneration,
            visible: visible
        )
        displayLinkModeBarrier.advanceGeneration(nextPresentationGeneration)
        if displayLinkInstalled {
            displayLinkInstallationGeneration = nextPresentationGeneration
        }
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
            let noCopyEligible = ownedFrameNoCopyIsEligible(
                frame: frame,
                slot: slot,
                sourceBytesPerRow: sourceBytesPerRow
            )
            if ownedFrameNoCopyEnabled,
               noCopyEligible,
               bindOwnedFrameNoCopy(
                   frame: frame,
                   slot: slot,
                   sourceBytesPerRow: sourceBytesPerRow
               ) {
                metrics.recordOwnedFrameNoCopy(
                    eligible: true,
                    bound: true,
                    generation: metricGeneration
                )
                return true
            }
            if ownedFrameNoCopyEnabled {
                metrics.recordOwnedFrameNoCopy(
                    eligible: noCopyEligible,
                    bound: false,
                    generation: metricGeneration
                )
            }
            // An ineligible descriptor, a row-stride mismatch, a discrete
            // device, or any Metal resource failure returns to the established
            // persistent shared-buffer copy path.
            slot.clearOwnedFrameResource()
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

    private func ownedFrameNoCopyIsEligible(
        frame: DisplayRawFrame,
        slot: AndroidMetalFrameSlot,
        sourceBytesPerRow: Int
    ) -> Bool {
        guard ownedFrameNoCopyEnabled,
              let device = metalDevice,
              device.hasUnifiedMemory,
              let allocation = frame.ownedAllocation,
              allocation.isPageAligned,
              allocation.length == frame.rgba.count,
              slot.bytesPerRow == sourceBytesPerRow else {
            return false
        }
        let alignment = device.minimumLinearTextureAlignment(for: .rgba8Unorm)
        guard alignment > 0, sourceBytesPerRow % alignment == 0 else { return false }
        let spanResult = sourceBytesPerRow.multipliedReportingOverflow(by: frame.height)
        guard !spanResult.overflow else { return false }
        return allocation.capacity >= spanResult.partialValue
    }

    private func bindOwnedFrameNoCopy(
        frame: DisplayRawFrame,
        slot: AndroidMetalFrameSlot,
        sourceBytesPerRow: Int
    ) -> Bool {
        guard let device = metalDevice,
              let allocation = frame.ownedAllocation else {
            return false
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: frame.width,
            height: frame.height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared

        // The descriptor owns the pool lease. Capturing it in Metal's
        // deallocator extends that lease past Data/frame release and past
        // clearFrame's slot-array teardown until Metal releases the resource.
        guard let buffer = device.makeBuffer(
            bytesNoCopy: allocation.pointer,
            length: allocation.capacity,
            options: .storageModeShared,
            deallocator: { [allocation] _, _ in
                // The explicit capture is the ownership contract: Metal's
                // resource keeps the allocation descriptor alive until its
                // bytesNoCopy storage is released.
                withExtendedLifetime(allocation) {}
            }
        ),
              let texture = buffer.makeTexture(
                  descriptor: descriptor,
                  offset: 0,
                  bytesPerRow: sourceBytesPerRow
              ) else {
            return false
        }

        // The slot is free before uploadLoop calls this method, so releasing
        // an older no-copy resource cannot race an in-flight render command.
        slot.clearOwnedFrameResource()
        slot.ownedFrameBuffer = buffer
        slot.ownedFrameAllocation = allocation
        slot.texture = texture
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
            requestDisplay()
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
        guard presentationVisibility.allowsPresentation,
              surfaceMode else {
            stateLock.unlock()
            metrics.recordDrawSkippedForVisibility()
            return
        }
        // CAMetalDisplayLink owns the drawable while active for IOSurface
        // mode. A registered or retiring link keeps MTKView blocked until the
        // main-thread ownership barrier has acknowledged invalidation.
        let barrierGeneration = presentationGeneration
        let canDrawWithMTK = displayLinkModeBarrier.allowsMTKDraw(
            generation: barrierGeneration,
            displayLinkInstalled: displayLinkInstalled
        )
        if !canDrawWithMTK {
            stateLock.unlock()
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
        commandBuffer.addCompletedHandler { [weak self] commandBuffer in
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
                self.requestDisplay()
            }
        }
        commandBuffer.present(drawable)
        metrics.submittedFrame(generation: metricGeneration)
        commandBuffer.commit()
        invalidateDrawRetryChain()
        clearRecoveredPresentationFailure()
    }

    /// Clear the last displayed guest image using the drawable synchronized by
    /// CAMetalDisplayLink. This path is deliberately independent of pipeline
    /// state and guest dimensions: clearFrame has already torn those down, and
    /// the only legal drawable here is `update.drawable`.
    private func presentPendingDisplayLinkClear(
        update: CAMetalDisplayLink.Update,
        generation: UInt64,
        metricGeneration: UInt64,
        callbackID: UInt64?
    ) {
        stateLock.lock()
        guard presentationVisibility.allowsPresentation,
              displayLinkClearAdmission.admit(generation: generation) else {
            stateLock.unlock()
            synchronizeMetalDisplayLink(captureMetadata: false)
            return
        }
        stateLock.unlock()
        guard displayLinkCallbackIsCurrent(
            generation: generation,
            clearPending: true
        ) else {
            stateLock.lock()
            _ = displayLinkClearAdmission.complete(
                generation: generation,
                success: false
            )
            stateLock.unlock()
            return
        }
        // The clear is one-shot too. Do not allow a second callback to acquire
        // another drawable while this command buffer owns the supplied one.
        synchronizeMetalDisplayLink(captureMetadata: false)

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = update.drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = clearColor

        guard let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            stateLock.lock()
            _ = displayLinkClearAdmission.restore(generation: generation)
            displayLinkClearAdmission.pauseCallbacks()
            stateLock.unlock()
            metrics.presentationError(generation: metricGeneration)
            synchronizeMetalDisplayLink()
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not create the Android display clear encoder after bounded retries."
            )
            return
        }

        encoder.endEncoding()
        update.drawable.addPresentedHandler { [weak self] drawable in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.recordDisplayLinkTimingPresentation(
                callbackID: callbackID,
                generation: metricGeneration,
                presentedTime: drawable.presentedTime
            )
        }
        commandBuffer.addCompletedHandler { [weak self] commandBuffer in
            guard let self else { return }
            let success = commandBuffer.status == .completed
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            _ = self.displayLinkClearAdmission.complete(
                generation: generation,
                success: success
            )
            let shouldRetireAfterClear = isCurrentGeneration
                && success
                && self.displayLinkModeBarrier.mode == .clearing
            if shouldRetireAfterClear {
                self.displayLinkModeBarrier.finishLifecycleClear(
                    generation: generation,
                    displayLinkInstalled: self.displayLinkInstalled
                )
            }
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.completedFrame(success: success, generation: metricGeneration)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if success {
                    if shouldRetireAfterClear {
                        self.stateLock.lock()
                        let retirementPending = self.displayLinkModeBarrier.retirementPending
                        self.stateLock.unlock()
                        if retirementPending {
                            self.scheduleDisplayLinkRetirement(generation: generation)
                        } else {
                            self.requestDisplay()
                        }
                    } else {
                        self.armMetalDisplayLinkIfNeeded(expectedGeneration: generation)
                    }
                    // A raw frame may have arrived while the lifecycle clear
                    // was in flight. Once the link has consumed the clear,
                    // let the MTKView path receive its own redraw admission.
                    self.requestDisplay()
                    return
                }
                // A submitted clear failed after its fence was installed. Put
                // exactly one request back and let the existing bounded retry
                // chain decide when the next delegate callback may try it.
                self.stateLock.lock()
                let requeued = self.displayLinkClearAdmission.request(
                    generation: generation
                )
                self.displayLinkClearAdmission.pauseCallbacks()
                self.stateLock.unlock()
                guard requeued else {
                    self.synchronizeMetalDisplayLink()
                    return
                }
                self.scheduleDrawRetry(
                    operation: .redraw,
                    presentationGeneration: generation,
                    metricsGeneration: metricGeneration,
                    failureMessage: "Metal could not complete the Android display clear after bounded retries."
                )
            }
        }
        guard displayLinkCallbackIsCurrent(
            generation: generation,
            clearPending: true
        ) else {
            commandBuffer.commit()
            return
        }
        commandBuffer.present(update.drawable)
        metrics.submittedFrame(generation: metricGeneration)
        commandBuffer.commit()
        invalidateDrawRetryChain()
        clearRecoveredPresentationFailure()
    }

    /// Redraw the last completed IOSurface after exposure or resize. The
    /// retained slot remains `.presented`; only the drawable is refreshed, so
    /// no guest sequence is re-ACKed and no CPU copy is introduced.
    private func presentPendingDisplayLinkRetainedRedraw(
        update: CAMetalDisplayLink.Update,
        generation: UInt64,
        metricGeneration: UInt64,
        callbackID: UInt64?
    ) {
        stateLock.lock()
        guard presentationVisibility.allowsPresentation,
              surfaceMode,
              let selected = surfacePresentedSlot,
              selected.state == .presented,
              displayLinkRetainedRedrawAdmission.admit(generation: generation) else {
            if presentationVisibility.allowsPresentation, surfaceMode {
                _ = displayLinkRetainedRedrawAdmission.cancelPending(
                    generation: generation
                )
            }
            stateLock.unlock()
            synchronizeMetalDisplayLink(captureMetadata: false)
            return
        }
        let transform = presentationTransform
        let sourceWidth = transform?.logicalSize.width ?? displayWidth
        let sourceHeight = transform?.logicalSize.height ?? displayHeight
        stateLock.unlock()
        guard displayLinkCallbackIsCurrent(generation: generation) else {
            stateLock.lock()
            _ = displayLinkRetainedRedrawAdmission.complete(
                generation: generation,
                success: false
            )
            stateLock.unlock()
            return
        }
        synchronizeMetalDisplayLink(captureMetadata: false)

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = update.drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = clearColor

        guard let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor),
              let pipelineState,
              let samplerState,
              let vertexBuffer else {
            stateLock.lock()
            _ = displayLinkRetainedRedrawAdmission.restore(generation: generation)
            displayLinkRetainedRedrawAdmission.pauseCallbacks()
            stateLock.unlock()
            metrics.presentationError(generation: metricGeneration)
            synchronizeMetalDisplayLink()
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not create the retained Android display redraw encoder after bounded retries."
            )
            return
        }

        let drawableWidth = max(update.drawable.texture.width, 1)
        let drawableHeight = max(update.drawable.texture.height, 1)
        let drawableAspect = CGFloat(drawableWidth) / CGFloat(drawableHeight)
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
        encoder.setVertexBytes(
            &uniforms,
            length: MemoryLayout<AndroidMetalUniforms>.stride,
            index: 1
        )
        encoder.setFragmentTexture(selected.binding.texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()

        let sequence = selected.sequence
        update.drawable.addPresentedHandler { [weak self] drawable in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.recordDisplayLinkTimingPresentation(
                callbackID: callbackID,
                generation: metricGeneration,
                presentedTime: drawable.presentedTime
            )
            self.metrics.presentedFrame(
                at: drawable.presentedTime,
                sequence: sequence,
                generation: metricGeneration
            )
        }
        commandBuffer.addCompletedHandler { [weak self] commandBuffer in
            guard let self else { return }
            let success = commandBuffer.status == .completed
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            _ = self.displayLinkRetainedRedrawAdmission.complete(
                generation: generation,
                success: success
            )
            let shouldPresentNewFrame = isCurrentGeneration
                && (self.latestPendingSurface != nil
                    || self.surfaceSlots.contains(where: { $0.state == .ready }))
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.completedFrame(success: success, generation: metricGeneration)
            self.scheduleSurfaceUploadIfNeeded()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if success, shouldPresentNewFrame {
                    self.armMetalDisplayLinkIfNeeded(expectedGeneration: generation)
                    return
                }
                if success {
                    self.synchronizeMetalDisplayLink()
                    return
                }
                self.stateLock.lock()
                let requeued = self.displayLinkRetainedRedrawAdmission.request(
                    generation: generation
                )
                self.displayLinkRetainedRedrawAdmission.pauseCallbacks()
                self.stateLock.unlock()
                guard requeued else {
                    self.synchronizeMetalDisplayLink()
                    return
                }
                self.scheduleDrawRetry(
                    operation: .redraw,
                    presentationGeneration: generation,
                    metricsGeneration: metricGeneration,
                    failureMessage: "Metal could not complete the retained Android display redraw after bounded retries."
                )
            }
        }
        guard displayLinkCallbackIsCurrent(generation: generation) else {
            commandBuffer.commit()
            return
        }
        commandBuffer.present(update.drawable)
        metrics.submittedFrame(generation: metricGeneration)
        commandBuffer.commit()
        invalidateDrawRetryChain()
        clearRecoveredPresentationFailure()
    }

    /// Present one producer-owned IOSurface using the drawable synchronized by
    /// CAMetalDisplayLink. The callback supplies the presentation deadline's
    /// drawable, so this path never asks MTKView for a second drawable and
    /// never creates a CPU staging buffer. A slot is kept alive by the command
    /// buffer completion fence exactly as in the event-driven path above.
    func metalDisplayLink(
        _ link: CAMetalDisplayLink,
        needsUpdate update: CAMetalDisplayLink.Update
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard link === metalDisplayLink else { return }
        metrics.drawAttempt()
        stateLock.lock()
        let generation = presentationGeneration
        let metricGeneration = metricsGeneration
        let hasPendingClear = displayLinkClearAdmission.pendingGeneration == generation
        let callbackAllowed = displayLinkInstallationGeneration == generation
            && displayLinkModeBarrier.allowsDisplayLinkCallback(
                generation: generation,
                displayLinkInstalled: displayLinkInstalled,
                clearPending: hasPendingClear
            )
        stateLock.unlock()
        guard callbackAllowed else { return }
        let timingID = metrics.beginDisplayLinkTimingCallback(
            targetTimestamp: update.targetTimestamp,
            targetPresentationTimestamp: update.targetPresentationTimestamp,
            generation: metricGeneration,
            at: ProcessInfo.processInfo.systemUptime
        )
        if hasPendingClear {
            presentPendingDisplayLinkClear(
                update: update,
                generation: generation,
                metricGeneration: metricGeneration,
                callbackID: timingID
            )
            return
        }
        guard let pipelineState,
              let samplerState,
              let vertexBuffer,
              displayWidth > 0,
              displayHeight > 0 else {
            stateLock.lock()
            displayLinkAdmission.pauseCallbacks()
            stateLock.unlock()
            synchronizeMetalDisplayLink(captureMetadata: false)
            return
        }

        stateLock.lock()
        guard presentationVisibility.allowsPresentation, surfaceMode else {
            stateLock.unlock()
            synchronizeMetalDisplayLink(captureMetadata: false)
            return
        }
        let hasWatermark = hasPresentedSurfaceSequence || hasSubmittedSurfaceSequence
        let watermark = max(lastPresentedSurfaceSequence, lastSubmittedSurfaceSequence)
        let newestReady = surfaceSlots
            .filter {
                guard $0.state == .ready else { return false }
                return !hasWatermark || $0.sequence > watermark
            }
            .max { $0.sequence < $1.sequence }
        if let newestReady {
            _ = displayLinkAdmission.offer(
                sequence: newestReady.sequence,
                generation: generation
            )
            _ = displayLinkRetainedRedrawAdmission.cancelPending(
                generation: generation
            )
        }
        if displayLinkAdmission.pendingSequence == nil,
           displayLinkRetainedRedrawAdmission.pendingGeneration == generation {
            stateLock.unlock()
            presentPendingDisplayLinkRetainedRedraw(
                update: update,
                generation: generation,
                metricGeneration: metricGeneration,
                callbackID: timingID
            )
            return
        }
        guard let sequence = displayLinkAdmission.admit(generation: generation) else {
            stateLock.unlock()
            synchronizeMetalDisplayLink(captureMetadata: false)
            return
        }
        metrics.recordDisplayLinkTimingAdmission(
            callbackID: timingID,
            sequence: sequence,
            generation: metricGeneration,
            at: ProcessInfo.processInfo.systemUptime
        )
        guard let selected = surfaceSlots.first(where: {
            $0.state == .ready && $0.sequence == sequence
        }) else {
            _ = displayLinkAdmission.complete(
                sequence: sequence,
                generation: generation,
                success: false
            )
            stateLock.unlock()
            synchronizeMetalDisplayLink()
            return
        }
        for slot in surfaceSlots
            where slot !== selected && slot.state == .ready && slot.sequence < sequence {
            slot.state = .free
            slot.frame = nil
        }
        selected.state = .rendering
        stateLock.unlock()
        guard displayLinkCallbackIsCurrent(generation: generation) else {
            stateLock.lock()
            if self.presentationGeneration == generation,
               surfaceSlots.contains(where: { $0 === selected }) {
                selected.state = .ready
                _ = displayLinkAdmission.restore(
                    sequence: sequence,
                    generation: generation
                )
            }
            stateLock.unlock()
            return
        }
        // Baseline mode is one-shot: no second display-link callback is armed
        // until this command buffer completes or a pre-submit failure restores
        // the sequence to `.ready`. Continuous mode may leave the link
        // running while this command is in flight, but admission still
        // rejects another normal sequence until the GPU fence completes.
        synchronizeMetalDisplayLink(captureMetadata: false)

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = update.drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = clearColor

        guard let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            stateLock.lock()
            if surfaceSlots.contains(where: { $0 === selected }) {
                selected.state = .ready
            }
            _ = displayLinkAdmission.restore(
                sequence: sequence,
                generation: generation
            )
            displayLinkAdmission.pauseCallbacks()
            stateLock.unlock()
            metrics.presentationError(generation: metricGeneration)
            synchronizeMetalDisplayLink()
            scheduleDrawRetry(
                operation: .redraw,
                presentationGeneration: generation,
                metricsGeneration: metricGeneration,
                failureMessage: "Metal could not create the Android display encoder after bounded display retries."
            )
            return
        }

        stateLock.lock()
        lastSubmittedSurfaceSequence = sequence
        hasSubmittedSurfaceSequence = true
        let transform = presentationTransform
        stateLock.unlock()

        let drawableWidth = max(update.drawable.texture.width, 1)
        let drawableHeight = max(update.drawable.texture.height, 1)
        let drawableAspect = CGFloat(drawableWidth) / CGFloat(drawableHeight)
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
        encoder.setVertexBytes(
            &uniforms,
            length: MemoryLayout<AndroidMetalUniforms>.stride,
            index: 1
        )
        encoder.setFragmentTexture(selected.binding.texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()

        update.drawable.addPresentedHandler { [weak self] drawable in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrentGeneration = self.presentationGeneration == generation
            self.stateLock.unlock()
            guard isCurrentGeneration else { return }
            self.metrics.recordDisplayLinkTimingPresentation(
                callbackID: timingID,
                generation: metricGeneration,
                presentedTime: drawable.presentedTime
            )
            self.metrics.presentedFrame(
                at: drawable.presentedTime,
                sequence: sequence,
                generation: metricGeneration
            )
        }
        commandBuffer.addCompletedHandler { [weak self, selected] commandBuffer in
            guard let self else { return }
            let success = commandBuffer.status == .completed
            let completionAt = ProcessInfo.processInfo.systemUptime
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
                selected.frame = nil
            }
            _ = self.displayLinkAdmission.complete(
                sequence: sequence,
                generation: generation,
                success: success
            )
            self.stateLock.unlock()
            self.metrics.recordDisplayLinkTimingGPUCompletion(
                callbackID: timingID,
                generation: metricGeneration,
                at: completionAt
            )
            guard isCurrentGeneration else { return }
            self.metrics.completedFrame(success: success, generation: metricGeneration)
            self.scheduleSurfaceUploadIfNeeded()
            self.stateLock.lock()
            let shouldRedraw = self.latestPendingSurface != nil
                || self.surfaceSlots.contains(where: { $0.state == .ready })
            self.stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if shouldRedraw {
                    self.metrics.recordDisplayLinkTimingMainRearm(
                        callbackID: timingID,
                        generation: metricGeneration,
                        at: ProcessInfo.processInfo.systemUptime
                    )
                    self.armMetalDisplayLinkIfNeeded(expectedGeneration: generation)
                } else {
                    self.synchronizeMetalDisplayLink()
                }
            }
        }
        guard displayLinkCallbackIsCurrent(generation: generation) else {
            let submittedAt = ProcessInfo.processInfo.systemUptime
            commandBuffer.commit()
            metrics.recordDisplayLinkTimingSubmission(
                callbackID: timingID,
                generation: metricGeneration,
                at: submittedAt
            )
            return
        }
        commandBuffer.present(update.drawable)
        metrics.submittedFrame(generation: metricGeneration)
        let submittedAt = ProcessInfo.processInfo.systemUptime
        commandBuffer.commit()
        metrics.recordDisplayLinkTimingSubmission(
            callbackID: timingID,
            generation: metricGeneration,
            at: submittedAt
        )
        invalidateDrawRetryChain()
        clearRecoveredPresentationFailure()
    }

    func draw(in view: MTKView) {
        metrics.drawAttempt()
        stateLock.lock()
        let barrierGeneration = presentationGeneration
        let canDrawWithMTK = displayLinkModeBarrier.allowsMTKDraw(
            generation: barrierGeneration,
            displayLinkInstalled: displayLinkInstalled
        )
        let shouldDrawSurface = surfaceMode
        stateLock.unlock()
        guard canDrawWithMTK else { return }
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
        // Keep the bridge lease alive independently of the slot array. A
        // clearFrame() can remove the slot while this command buffer is still
        // in flight; the completion closure is the explicit host-side fence
        // for the descriptor in that case.
        let selectedOwnedFrameAllocation = selected.ownedFrameAllocation
        commandBuffer.addCompletedHandler { [weak self, weak selected, selectedOwnedFrameAllocation] commandBuffer in
            // Keep the bridge descriptor alive through the GPU completion
            // fence even if clearFrame() removed the slot first.
            withExtendedLifetime(selectedOwnedFrameAllocation) {}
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
        requestDisplay()
    }
}

/// SwiftUI's only connection to the Metal display surface. The coordinator
/// subscribes to the typed raw frame publisher, so no guest frame becomes a
/// SwiftUI `Image` or invalidates the surrounding player view.
struct AndroidMetalFrameView: View {
    let store: DisplayFrameStore
    let presentationTransform: GuestDisplayPresentationTransform?
    var onWindowMaximumFramesPerSecondChange: ((Int?) -> Void)? = nil
    var onFrameConsumptionOcclusionChange: ((Bool) -> Void)? = nil
    @State private var initializationError: String?

    var body: some View {
        ZStack {
            AndroidMetalCanvasRepresentable(
                store: store,
                onWindowMaximumFramesPerSecondChange: onWindowMaximumFramesPerSecondChange,
                onFrameConsumptionOcclusionChange: onFrameConsumptionOcclusionChange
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
    let onFrameConsumptionOcclusionChange: ((Bool) -> Void)?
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
        surface.onFrameConsumptionOcclusionChange = onFrameConsumptionOcclusionChange
        context.coordinator.attach(surface)
        surface.refreshFrameConsumptionOcclusion()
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
        nsView.onFrameConsumptionOcclusionChange = onFrameConsumptionOcclusionChange
        // SwiftUI may install the callback after AppKit has already delivered
        // the first window lifecycle notification. Re-sample here so the
        // bridge receives the current screen capability without a restart.
        nsView.refreshWindowMaximumFramesPerSecond()
        nsView.refreshFrameConsumptionOcclusion()
    }

    static func dismantleNSView(_ nsView: AndroidMetalSurface, coordinator: Coordinator) {
        coordinator.detach()
        nsView.onPresentationFailure = nil
        nsView.onWindowMaximumFramesPerSecondChange = nil
        nsView.onFrameConsumptionOcclusionChange?(true)
        nsView.onFrameConsumptionOcclusionChange = nil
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
