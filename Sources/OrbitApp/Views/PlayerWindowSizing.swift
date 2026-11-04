import AppKit
import SwiftUI
import EmulatorCore
import EmulatorPlatform

/// The player has two kinds of chrome. AppKit owns the title bar and toolbar,
/// while SwiftUI owns the error banner and the status strip around the guest
/// canvas. Keeping this measurement outside the guest view means the Android
/// aspect ratio is applied to the canvas only.
struct PlayerWindowChromeMeasurement: Equatable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

struct PlayerWindowChromeMeasurementKey: PreferenceKey {
    static let defaultValue = PlayerWindowChromeMeasurement()

    static func reduce(
        value: inout PlayerWindowChromeMeasurement,
        nextValue: () -> PlayerWindowChromeMeasurement
    ) {
        let next = nextValue()
        value.top = max(value.top, next.top)
        value.bottom = max(value.bottom, next.bottom)
    }
}

/// A bounded, opt-in snapshot of the native/player geometry contract.
///
/// The writer replaces one JSON file instead of appending a stream. This
/// keeps diagnostics useful during a host run without making window resize
/// callbacks an unbounded log or a per-frame CPU readback path.
struct PlayerWindowGeometryDiagnosticRect: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(_ rect: NSRect) {
        x = Double(rect.minX)
        y = Double(rect.minY)
        width = Double(rect.width)
        height = Double(rect.height)
    }
}

struct PlayerWindowGeometryDiagnosticSize: Codable, Equatable {
    let width: Double
    let height: Double

    init(_ size: PlayerWindowSize) {
        width = size.width
        height = size.height
    }

    init(_ size: NSSize) {
        width = Double(size.width)
        height = Double(size.height)
    }
}

struct PlayerWindowGeometryDiagnosticChrome: Codable, Equatable {
    let top: Double
    let bottom: Double
    let leading: Double
    let trailing: Double

    init(_ chrome: PlayerWindowChrome) {
        top = chrome.top
        bottom = chrome.bottom
        leading = chrome.leading
        trailing = chrome.trailing
    }
}

struct PlayerWindowGeometryDiagnosticPayload: Codable, Equatable {
    let schemaVersion: Int
    let actualFrameScreen: PlayerWindowGeometryDiagnosticRect
    let contentRectScreen: PlayerWindowGeometryDiagnosticRect
    let contentRectWindow: PlayerWindowGeometryDiagnosticRect
    let contentLayoutRectWindow: PlayerWindowGeometryDiagnosticRect
    let nativeInsets: PlayerWindowGeometryDiagnosticChrome
    let swiftUIChrome: PlayerWindowGeometryDiagnosticChrome
    let combinedChrome: PlayerWindowGeometryDiagnosticChrome
    let guestSize: PlayerWindowGeometryDiagnosticSize
    let actualContentSize: PlayerWindowGeometryDiagnosticSize
    let fittedCanvasSize: PlayerWindowGeometryDiagnosticSize
    let desiredContentSize: PlayerWindowGeometryDiagnosticSize
    let desiredFrameSize: PlayerWindowGeometryDiagnosticSize
    let minimumContentSize: PlayerWindowGeometryDiagnosticSize
    let actualContentMinSize: PlayerWindowGeometryDiagnosticSize
    let maximumCanvasSize: PlayerWindowGeometryDiagnosticSize?
    /// Additive aliases with names that make the runtime benchmark contract
    /// explicit. The older fields above remain for existing receipts.
    let windowFrame: PlayerWindowGeometryDiagnosticRect
    let contentRect: PlayerWindowGeometryDiagnosticRect
    let viewBounds: PlayerWindowGeometryDiagnosticRect
    let liveResizeBeginCount: UInt64
    let liveResizeEndCount: UInt64
    let geometryChangeCount: UInt64
    /// Bounded proposal telemetry for diagnosing a native resize that does
    /// not produce a corresponding frame change. These are counters plus the
    /// latest proposal, never an unbounded per-drag trace.
    let windowWillResizeProposalCount: UInt64
    let upstreamWindowWillResizeAdjustmentCount: UInt64
    let policyWindowWillResizeAdjustmentCount: UInt64
    let lastWindowWillResizeIncomingFrameSize: PlayerWindowGeometryDiagnosticSize?
    let lastWindowWillResizeUpstreamFrameSize: PlayerWindowGeometryDiagnosticSize?
    let lastWindowWillResizeAdjustedFrameSize: PlayerWindowGeometryDiagnosticSize?

    init(
        schemaVersion: Int,
        actualFrameScreen: PlayerWindowGeometryDiagnosticRect,
        contentRectScreen: PlayerWindowGeometryDiagnosticRect,
        contentRectWindow: PlayerWindowGeometryDiagnosticRect,
        contentLayoutRectWindow: PlayerWindowGeometryDiagnosticRect,
        nativeInsets: PlayerWindowGeometryDiagnosticChrome,
        swiftUIChrome: PlayerWindowGeometryDiagnosticChrome,
        combinedChrome: PlayerWindowGeometryDiagnosticChrome,
        guestSize: PlayerWindowGeometryDiagnosticSize,
        actualContentSize: PlayerWindowGeometryDiagnosticSize,
        fittedCanvasSize: PlayerWindowGeometryDiagnosticSize,
        desiredContentSize: PlayerWindowGeometryDiagnosticSize,
        desiredFrameSize: PlayerWindowGeometryDiagnosticSize,
        minimumContentSize: PlayerWindowGeometryDiagnosticSize,
        actualContentMinSize: PlayerWindowGeometryDiagnosticSize,
        maximumCanvasSize: PlayerWindowGeometryDiagnosticSize?,
        windowFrame: PlayerWindowGeometryDiagnosticRect = PlayerWindowGeometryDiagnosticRect(NSRect.zero),
        contentRect: PlayerWindowGeometryDiagnosticRect = PlayerWindowGeometryDiagnosticRect(NSRect.zero),
        viewBounds: PlayerWindowGeometryDiagnosticRect = PlayerWindowGeometryDiagnosticRect(NSRect.zero),
        liveResizeBeginCount: UInt64 = 0,
        liveResizeEndCount: UInt64 = 0,
        geometryChangeCount: UInt64 = 0,
        windowWillResizeProposalCount: UInt64 = 0,
        upstreamWindowWillResizeAdjustmentCount: UInt64 = 0,
        policyWindowWillResizeAdjustmentCount: UInt64 = 0,
        lastWindowWillResizeIncomingFrameSize: PlayerWindowGeometryDiagnosticSize? = nil,
        lastWindowWillResizeUpstreamFrameSize: PlayerWindowGeometryDiagnosticSize? = nil,
        lastWindowWillResizeAdjustedFrameSize: PlayerWindowGeometryDiagnosticSize? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.actualFrameScreen = actualFrameScreen
        self.contentRectScreen = contentRectScreen
        self.contentRectWindow = contentRectWindow
        self.contentLayoutRectWindow = contentLayoutRectWindow
        self.nativeInsets = nativeInsets
        self.swiftUIChrome = swiftUIChrome
        self.combinedChrome = combinedChrome
        self.guestSize = guestSize
        self.actualContentSize = actualContentSize
        self.fittedCanvasSize = fittedCanvasSize
        self.desiredContentSize = desiredContentSize
        self.desiredFrameSize = desiredFrameSize
        self.minimumContentSize = minimumContentSize
        self.actualContentMinSize = actualContentMinSize
        self.maximumCanvasSize = maximumCanvasSize
        self.windowFrame = windowFrame
        self.contentRect = contentRect
        self.viewBounds = viewBounds
        self.liveResizeBeginCount = liveResizeBeginCount
        self.liveResizeEndCount = liveResizeEndCount
        self.geometryChangeCount = geometryChangeCount
        self.windowWillResizeProposalCount = windowWillResizeProposalCount
        self.upstreamWindowWillResizeAdjustmentCount = upstreamWindowWillResizeAdjustmentCount
        self.policyWindowWillResizeAdjustmentCount = policyWindowWillResizeAdjustmentCount
        self.lastWindowWillResizeIncomingFrameSize = lastWindowWillResizeIncomingFrameSize
        self.lastWindowWillResizeUpstreamFrameSize = lastWindowWillResizeUpstreamFrameSize
        self.lastWindowWillResizeAdjustedFrameSize = lastWindowWillResizeAdjustedFrameSize
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case actualFrameScreen
        case contentRectScreen
        case contentRectWindow
        case contentLayoutRectWindow
        case nativeInsets
        case swiftUIChrome
        case combinedChrome
        case guestSize
        case actualContentSize
        case fittedCanvasSize
        case desiredContentSize
        case desiredFrameSize
        case minimumContentSize
        case actualContentMinSize
        case maximumCanvasSize
        case windowFrame
        case contentRect
        case viewBounds
        case liveResizeBeginCount
        case liveResizeEndCount
        case geometryChangeCount
        case windowWillResizeProposalCount
        case upstreamWindowWillResizeAdjustmentCount
        case policyWindowWillResizeAdjustmentCount
        case lastWindowWillResizeIncomingFrameSize
        case lastWindowWillResizeUpstreamFrameSize
        case lastWindowWillResizeAdjustedFrameSize
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let actualFrameScreen = try container.decode(
            PlayerWindowGeometryDiagnosticRect.self,
            forKey: .actualFrameScreen
        )
        let contentRectScreen = try container.decode(
            PlayerWindowGeometryDiagnosticRect.self,
            forKey: .contentRectScreen
        )
        self.init(
            schemaVersion: try container.decode(Int.self, forKey: .schemaVersion),
            actualFrameScreen: actualFrameScreen,
            contentRectScreen: contentRectScreen,
            contentRectWindow: try container.decode(
                PlayerWindowGeometryDiagnosticRect.self,
                forKey: .contentRectWindow
            ),
            contentLayoutRectWindow: try container.decode(
                PlayerWindowGeometryDiagnosticRect.self,
                forKey: .contentLayoutRectWindow
            ),
            nativeInsets: try container.decode(
                PlayerWindowGeometryDiagnosticChrome.self,
                forKey: .nativeInsets
            ),
            swiftUIChrome: try container.decode(
                PlayerWindowGeometryDiagnosticChrome.self,
                forKey: .swiftUIChrome
            ),
            combinedChrome: try container.decode(
                PlayerWindowGeometryDiagnosticChrome.self,
                forKey: .combinedChrome
            ),
            guestSize: try container.decode(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .guestSize
            ),
            actualContentSize: try container.decode(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .actualContentSize
            ),
            fittedCanvasSize: try container.decode(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .fittedCanvasSize
            ),
            desiredContentSize: try container.decode(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .desiredContentSize
            ),
            desiredFrameSize: try container.decode(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .desiredFrameSize
            ),
            minimumContentSize: try container.decode(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .minimumContentSize
            ),
            actualContentMinSize: try container.decode(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .actualContentMinSize
            ),
            maximumCanvasSize: try container.decodeIfPresent(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .maximumCanvasSize
            ),
            windowFrame: try container.decodeIfPresent(
                PlayerWindowGeometryDiagnosticRect.self,
                forKey: .windowFrame
            ) ?? actualFrameScreen,
            contentRect: try container.decodeIfPresent(
                PlayerWindowGeometryDiagnosticRect.self,
                forKey: .contentRect
            ) ?? contentRectScreen,
            viewBounds: try container.decodeIfPresent(
                PlayerWindowGeometryDiagnosticRect.self,
                forKey: .viewBounds
            ) ?? PlayerWindowGeometryDiagnosticRect(NSRect.zero),
            liveResizeBeginCount: try container.decodeIfPresent(
                UInt64.self,
                forKey: .liveResizeBeginCount
            ) ?? 0,
            liveResizeEndCount: try container.decodeIfPresent(
                UInt64.self,
                forKey: .liveResizeEndCount
            ) ?? 0,
            geometryChangeCount: try container.decodeIfPresent(
                UInt64.self,
                forKey: .geometryChangeCount
            ) ?? 0,
            windowWillResizeProposalCount: try container.decodeIfPresent(
                UInt64.self,
                forKey: .windowWillResizeProposalCount
            ) ?? 0,
            upstreamWindowWillResizeAdjustmentCount: try container.decodeIfPresent(
                UInt64.self,
                forKey: .upstreamWindowWillResizeAdjustmentCount
            ) ?? 0,
            policyWindowWillResizeAdjustmentCount: try container.decodeIfPresent(
                UInt64.self,
                forKey: .policyWindowWillResizeAdjustmentCount
            ) ?? 0,
            lastWindowWillResizeIncomingFrameSize: try container.decodeIfPresent(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .lastWindowWillResizeIncomingFrameSize
            ),
            lastWindowWillResizeUpstreamFrameSize: try container.decodeIfPresent(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .lastWindowWillResizeUpstreamFrameSize
            ),
            lastWindowWillResizeAdjustedFrameSize: try container.decodeIfPresent(
                PlayerWindowGeometryDiagnosticSize.self,
                forKey: .lastWindowWillResizeAdjustedFrameSize
            )
        )
    }
}

/// Writes the latest geometry payload only when the payload changes.
///
/// `ORBIT_PLAYER_GEOMETRY_LOG_PATH` is intentionally read from the process
/// environment at construction time. The production path is therefore
/// inert unless the parent explicitly injects this child-only helper env.
///
/// The coordinator calls `write` from AppKit's main-thread geometry callbacks.
/// That call only captures an immutable value under a lock and schedules the
/// bounded serial writer. JSON encoding, directory creation, and atomic file
/// replacement all happen on the utility queue, never in a resize callback.
final class PlayerWindowGeometryDiagnosticWriter {
    private static let environmentKey = "ORBIT_PLAYER_GEOMETRY_LOG_PATH"
    private static let coalescingInterval: TimeInterval = 0.1
    private let url: URL?
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(
        label: "dev.meomeoplayer.player-geometry-metrics",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private var pendingPayload: PlayerWindowGeometryDiagnosticPayload?
    private var lastWrittenPayload: PlayerWindowGeometryDiagnosticPayload?
    private var writeScheduled = false

    var isEnabled: Bool { url != nil }

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let rawPath = environment[Self.environmentKey], !rawPath.isEmpty else {
            url = nil
            return
        }
        url = URL(fileURLWithPath: rawPath)
    }

    func write(_ payload: PlayerWindowGeometryDiagnosticPayload) {
        guard url != nil else { return }

        lock.lock()
        guard payload != pendingPayload, payload != lastWrittenPayload else {
            lock.unlock()
            return
        }
        pendingPayload = payload
        let shouldSchedule = !writeScheduled
        writeScheduled = true
        lock.unlock()

        guard shouldSchedule else { return }
        writeQueue.asyncAfter(deadline: .now() + Self.coalescingInterval) { [weak self] in
            self?.writePendingSnapshot()
        }
    }

    /// Test-only synchronization for the asynchronous writer. Production
    /// callers must never wait for diagnostics from a resize or render path.
    func waitForIdleForTesting() {
        // `asyncAfter` does not enqueue its block until the deadline is due,
        // so a plain `writeQueue.sync {}` can return before the delayed write
        // has even entered the serial queue. That made tests observe the
        // previous snapshot (or remove a file before its first write). Wait
        // for the coalescing state to become idle, then drain any work already
        // enqueued. This method is test-only and is never called by the
        // resize/render path.
        while true {
            lock.lock()
            let idle = pendingPayload == nil && !writeScheduled
            lock.unlock()
            if idle {
                writeQueue.sync {}
                return
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func writePendingSnapshot() {
        guard let url else { return }

        lock.lock()
        guard let payload = pendingPayload else {
            writeScheduled = false
            lock.unlock()
            return
        }
        pendingPayload = nil
        lock.unlock()

        var didWrite = false
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: [.atomic])
            didWrite = true
        } catch {
            // Diagnostics must never affect window sizing or app startup.
        }

        lock.lock()
        if didWrite {
            lastWrittenPayload = payload
        }
        let hasPendingPayload = pendingPayload != nil
        if !hasPendingPayload {
            writeScheduled = false
        }
        lock.unlock()

        // A callback that arrived while the previous atomic replacement was
        // in progress is already the newest coalesced snapshot. Keep the
        // queue serial and bounded without dropping that final state.
        if hasPendingPayload {
            writeQueue.asyncAfter(deadline: .now() + Self.coalescingInterval) { [weak self] in
                self?.writePendingSnapshot()
            }
        }
    }
}

/// A zero-sized SwiftUI bridge that installs the player-specific window
/// resize policy. The bridge is deliberately separate from the Metal/input
/// bridge: it only adapts native window geometry and never touches guest
/// pixels or input events.
struct PlayerWindowSizingView: NSViewRepresentable {
    let guestSize: PlayerWindowSize
    let chrome: PlayerWindowChrome

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView(coordinator: context.coordinator)
        context.coordinator.update(view: view, guestSize: guestSize, chrome: chrome)
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        context.coordinator.update(view: nsView, guestSize: guestSize, chrome: chrome)
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
        nsView.coordinator = nil
    }

    final class AnchorView: NSView {
        var coordinator: Coordinator?

        init(coordinator: Coordinator) {
            self.coordinator = coordinator
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.windowDidChange(for: self)
        }
    }

    final class Coordinator {
        private weak var view: AnchorView?
        private weak var window: NSWindow?
        private weak var launchFrameWindow: NSWindow?
        private var proxy: PlayerWindowDelegateProxy?
        private var originalContentMinSize: NSSize?
        private var guestSize = PlayerWindowSize(width: 0, height: 0)
        private var orientationSizeMemory = PlayerWindowOrientationSizeMemory()
        private var chrome = PlayerWindowChrome()
        private var isApplyingFrame = false
        private var liveResizeAxis: PlayerWindowGeometryPolicy.ResizeAxis?
        private var geometryReconciliationPending = false
        private var geometryRefreshScheduled = false
        private var geometryRefreshGeneration: UInt = 0
        private var fullScreenRefreshGeneration: UInt = 0
        private var launchFrameEvaluationPending = true
        private var launchFrameRestoredFrame: PlayerWindowRect?
        private var launchFrameRepairTarget: NSRect?
        private var launchFrameVerificationScheduled = false
        private var launchFrameVerificationUsed = false
        private var launchFrameRepairGeneration: UInt = 0
        private let geometryDiagnosticWriter: PlayerWindowGeometryDiagnosticWriter
        private var liveResizeBeginCount: UInt64 = 0
        private var liveResizeEndCount: UInt64 = 0
        private var geometryChangeCount: UInt64 = 0
        private var windowWillResizeProposalCount: UInt64 = 0
        private var upstreamWindowWillResizeAdjustmentCount: UInt64 = 0
        private var policyWindowWillResizeAdjustmentCount: UInt64 = 0
        private var lastWindowWillResizeIncomingFrameSize: PlayerWindowGeometryDiagnosticSize?
        private var lastWindowWillResizeUpstreamFrameSize: PlayerWindowGeometryDiagnosticSize?
        private var lastWindowWillResizeAdjustedFrameSize: PlayerWindowGeometryDiagnosticSize?
        private var lastDiagnosticGeometry: DiagnosticGeometry?

        private struct DiagnosticGeometry: Equatable {
            let windowFrame: PlayerWindowGeometryDiagnosticRect
            let contentRect: PlayerWindowGeometryDiagnosticRect
            let viewBounds: PlayerWindowGeometryDiagnosticRect
        }

        private enum LaunchFrameRepairOutcome: Equatable {
            case deferred
            case notNeeded
            case preserved
            case repaired
        }

        init(environment: [String: String] = ProcessInfo.processInfo.environment) {
            geometryDiagnosticWriter = PlayerWindowGeometryDiagnosticWriter(environment: environment)
        }

        func update(view: AnchorView, guestSize: PlayerWindowSize, chrome: PlayerWindowChrome) {
            let previousWindow = window
            let guestSizeChanged = self.guestSize != guestSize
            let chromeChanged = self.chrome != chrome

            self.view = view
            // Capture the completed presentation before replacing the logical
            // guest size. The next orientation must not overwrite the cached
            // width for the orientation that is about to disappear.
            if guestSizeChanged {
                rememberCurrentCanvasWidth(on: window)
            }
            self.guestSize = guestSize
            self.chrome = chrome

            let nextWindow = view.window
            let attachmentChanged = previousWindow !== nextWindow
                || nextWindow.map { $0.delegate !== proxy } == true
            if attachmentChanged {
                windowDidChange(for: view)
                return
            }

            guard let nextWindow, guestSizeChanged || chromeChanged else { return }
            applyMinimumSize(on: nextWindow)
            // SwiftUI can attach the bridge before its first real guest size
            // is available. Retry the bounded launch decision when the first
            // configured size arrives; later unchanged updates are inert.
            _ = repairLaunchFrameIfNeeded(on: nextWindow)
            // A late SwiftUI chrome measurement changes only the amount of
            // window surrounding the Android canvas. Keep the canvas width
            // selected by the restored frame instead of fitting the frame
            // again as if it were a new guest-size/orientation update.
            reconcileFrameIfNeeded(preservingCanvasWidth: chromeChanged && !guestSizeChanged)
        }

        func windowDidChange(for view: AnchorView) {
            self.view = view
            let nextWindow = view.window
            if let window, window !== nextWindow {
                detach(from: window)
            }
            guard let nextWindow else { return }
            let attachedNewWindow = window !== nextWindow
            if window !== nextWindow {
                window = nextWindow
                resetLaunchFrameRepairState(for: nextWindow)
                install(on: nextWindow)
            } else if nextWindow.delegate !== proxy {
                // SwiftUI or AppKit may replace a delegate while the view is
                // being reparented. Re-capture that delegate before installing
                // our forwarding proxy so its lifecycle callbacks survive.
                install(on: nextWindow)
            }
            applyMinimumSize(on: nextWindow)
            if attachedNewWindow {
                _ = repairLaunchFrameIfNeeded(on: nextWindow)
            }
            // A valid restoration keeps its saved scale and origin, then the
            // first configured guest update fits the canvas once to the guest
            // aspect and measured chrome. A zero-sized pre-layout attachment
            // is intentionally deferred until that guest update arrives.
            reconcileFrameIfNeeded()
        }

        func detach() {
            invalidateGeometryRefresh()
            if let window { detach(from: window) }
            view = nil
        }

        private func install(on window: NSWindow) {
            if let proxy, window.delegate === proxy {
                return
            }
            // Retain the first native minimum for the lifetime of this
            // attachment. If SwiftUI replaces the delegate while the same
            // window remains attached, recapturing here would make our own
            // minimum the value restored during teardown.
            if originalContentMinSize == nil {
                originalContentMinSize = window.contentMinSize
            }
            let upstream = window.delegate
            let newProxy = PlayerWindowDelegateProxy(owner: self, upstream: upstream)
            proxy = newProxy
            window.delegate = newProxy
        }

        private func detach(from window: NSWindow) {
            invalidateGeometryRefresh()
            if let proxy, window.delegate === proxy {
                window.delegate = proxy.upstream
                if let originalContentMinSize {
                    window.contentMinSize = originalContentMinSize
                }
            }
            if self.window === window {
                self.window = nil
                self.proxy = nil
                self.originalContentMinSize = nil
                orientationSizeMemory.reset()
                liveResizeAxis = nil
                geometryReconciliationPending = false
                launchFrameWindow = nil
                launchFrameRepairGeneration &+= 1
                launchFrameEvaluationPending = true
                launchFrameRestoredFrame = nil
                launchFrameRepairTarget = nil
                launchFrameVerificationScheduled = false
                launchFrameVerificationUsed = false
                liveResizeBeginCount = 0
                liveResizeEndCount = 0
                geometryChangeCount = 0
                windowWillResizeProposalCount = 0
                upstreamWindowWillResizeAdjustmentCount = 0
                policyWindowWillResizeAdjustmentCount = 0
                lastWindowWillResizeIncomingFrameSize = nil
                lastWindowWillResizeUpstreamFrameSize = nil
                lastWindowWillResizeAdjustedFrameSize = nil
                lastDiagnosticGeometry = nil
            }
        }

        private func resetLaunchFrameRepairState(for window: NSWindow) {
            launchFrameRepairGeneration &+= 1
            launchFrameWindow = window
            launchFrameEvaluationPending = true
            launchFrameRestoredFrame = PlayerWindowRect(
                minX: Double(window.frame.minX),
                minY: Double(window.frame.minY),
                width: Double(window.frame.width),
                height: Double(window.frame.height)
            )
            launchFrameRepairTarget = nil
            launchFrameVerificationScheduled = false
            launchFrameVerificationUsed = false
        }

        private func applyMinimumSize(on window: NSWindow) {
            guard guestSize.isFinite, guestSize.isPositive else { return }
            guard !window.inLiveResize else {
                geometryReconciliationPending = true
                return
            }
            let policy = makePolicy(for: window, recordDiagnostic: false)
            let policyMinimum = policy.minimumContentSize
            let nativeMinimum = originalContentMinSize ?? window.contentMinSize
            var minimum = NSSize(
                width: max(nativeMinimum.width, policyMinimum.width),
                height: max(nativeMinimum.height, policyMinimum.height)
            )

            // A restored/native minimum can be larger than the usable screen
            // (the old player used a fixed 640pt minimum). Cap it against the
            // same screen-aware maximum used by resize callbacks so portrait
            // guests can shrink to their aspect-aware minimum instead of
            // forcing the content below the visible frame.
            if let maximumCanvas = policy.maximumCanvasSize {
                let maximumContent = policy.windowFrameSize(forCanvasSize: maximumCanvas)
                minimum.width = min(minimum.width, maximumContent.width)
                minimum.height = min(minimum.height, maximumContent.height)
            }
            if window.contentMinSize != minimum {
                window.contentMinSize = minimum
            }
            // Record after the setter so the diagnostic describes the minimum
            // AppKit will enforce, rather than the SwiftUI/native value that
            // was present before this coordinator applied its policy.
            recordGeometryDiagnostic(
                for: window,
                nativeGeometry: nativeGeometry(for: window),
                policy: policy
            )
        }

        /// Repairs the one bad state that scene restoration can produce: an
        /// invalid or native-minimum frame on a newly attached normal window.
        /// This is deliberately separate from ordinary aspect reconciliation
        /// so a valid restored user frame is left alone.
        private func repairLaunchFrameIfNeeded(on window: NSWindow) -> LaunchFrameRepairOutcome {
            guard launchFrameEvaluationPending,
                  launchFrameWindow === window
            else { return .notNeeded }
            guard !window.inLiveResize,
                  !window.styleMask.contains(.fullScreen),
                  guestSize.isFinite,
                  guestSize.isPositive
            else { return .deferred }

            let geometry = makePolicy(for: window, recordDiagnostic: false)
            let minimumFrameRect = window.frameRect(
                forContentRect: NSRect(origin: .zero, size: window.contentMinSize)
            )
            let minimumFrameSize = PlayerWindowSize(
                width: Double(minimumFrameRect.width),
                height: Double(minimumFrameRect.height)
            )
            guard minimumFrameSize.isFinite, minimumFrameSize.isPositive else {
                return .notNeeded
            }
            launchFrameEvaluationPending = false
            let launchPolicy = PlayerWindowLaunchFramePolicy(
                preferredFrameSize: PlayerWindowLaunchFramePolicy.defaultPreferredFrameSize,
                minimumFrameSize: minimumFrameSize
            )
            let restoredFrame = launchFrameRestoredFrame ?? PlayerWindowRect(
                minX: Double(window.frame.minX),
                minY: Double(window.frame.minY),
                width: Double(window.frame.width),
                height: Double(window.frame.height)
            )
            guard launchPolicy.disposition(for: restoredFrame) == .repair else {
                return .preserved
            }

            let targetSize = launchPolicy.targetFrameSize(using: geometry)
            let visibleFrame = window.screen.map {
                PlayerWindowRect(
                    minX: Double($0.visibleFrame.minX),
                    minY: Double($0.visibleFrame.minY),
                    width: Double($0.visibleFrame.width),
                    height: Double($0.visibleFrame.height)
                )
            }
            guard let repaired = launchPolicy.repairedFrame(
                from: restoredFrame,
                targetFrameSize: targetSize,
                visibleFrame: visibleFrame
            ) else { return .notNeeded }

            let target = NSRect(
                x: repaired.minX,
                y: repaired.minY,
                width: repaired.width,
                height: repaired.height
            )
            launchFrameRepairTarget = target
            let applied = applyLaunchFrameIfNeeded(target, on: window)
            if applied {
                scheduleLaunchFrameVerification(for: window)
            }
            return .repaired
        }

        @discardableResult
        private func applyLaunchFrameIfNeeded(_ target: NSRect, on window: NSWindow) -> Bool {
            guard !window.inLiveResize,
                  !window.styleMask.contains(.fullScreen),
                  abs(window.frame.minX - target.minX) > 0.5
                    || abs(window.frame.minY - target.minY) > 0.5
                    || abs(window.frame.width - target.width) > 0.5
                    || abs(window.frame.height - target.height) > 0.5
            else { return false }

            isApplyingFrame = true
            window.setFrame(target, display: true, animate: false)
            isApplyingFrame = false
            return true
        }

        /// SwiftUI may restore its scene transaction after the first native
        /// setter. One queued verification is enough to win that race without
        /// introducing a continuous frame feedback loop.
        private func scheduleLaunchFrameVerification(for window: NSWindow) {
            guard launchFrameWindow === window,
                  launchFrameRepairTarget != nil,
                  !launchFrameVerificationScheduled,
                  !launchFrameVerificationUsed
            else { return }

            launchFrameVerificationScheduled = true
            let generation = launchFrameRepairGeneration
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self,
                      self.launchFrameVerificationScheduled,
                      self.launchFrameRepairGeneration == generation,
                      let window,
                      self.window === window
                else { return }
                self.launchFrameVerificationScheduled = false
                guard !window.inLiveResize,
                      !window.styleMask.contains(.fullScreen)
                else {
                    self.geometryReconciliationPending = true
                    return
                }

                self.launchFrameVerificationUsed = true
                guard let target = self.launchFrameRepairTarget else { return }
                let minimumFrameRect = window.frameRect(
                    forContentRect: NSRect(origin: .zero, size: window.contentMinSize)
                )
                let minimumFrameSize = PlayerWindowSize(
                    width: Double(minimumFrameRect.width),
                    height: Double(minimumFrameRect.height)
                )
                guard minimumFrameSize.isFinite, minimumFrameSize.isPositive else { return }
                let launchPolicy = PlayerWindowLaunchFramePolicy(
                    preferredFrameSize: PlayerWindowLaunchFramePolicy.defaultPreferredFrameSize,
                    minimumFrameSize: minimumFrameSize
                )
                let currentFrame = PlayerWindowRect(
                    minX: Double(window.frame.minX),
                    minY: Double(window.frame.minY),
                    width: Double(window.frame.width),
                    height: Double(window.frame.height)
                )
                guard launchPolicy.disposition(for: currentFrame) == .repair else { return }
                // Reuse the original target so this bounded pass cannot
                // drift with a late frame measurement or alternate axis.
                _ = self.applyLaunchFrameIfNeeded(target, on: window)
            }
        }

        private func makePolicy(
            for window: NSWindow? = nil,
            recordDiagnostic: Bool = true
        ) -> PlayerWindowGeometryPolicy {
            let nativeGeometry = nativeGeometry(for: window)
            let measuredChrome = chrome.adding(nativeGeometry?.insets ?? PlayerWindowChrome())
            let policy = PlayerWindowGeometryPolicy(
                guestSize: guestSize,
                chrome: measuredChrome,
                minimumCanvasSize: PlayerWindowSize(width: 320, height: 180),
                maximumCanvasSize: maximumCanvasSize(for: window, chrome: measuredChrome)
            )
            if recordDiagnostic {
                recordGeometryDiagnostic(
                    for: window,
                    nativeGeometry: nativeGeometry,
                    policy: policy
                )
            }
            return policy
        }

        func windowDidResize(_ notification: Notification) {
            guard let window,
                  let notificationWindow = notification.object as? NSWindow,
                  notificationWindow === window
            else { return }
            recordCurrentGeometryDiagnostic(for: window)
            guard !window.inLiveResize else { return }
            scheduleGeometryRefresh(for: window)
        }

        func windowWillStartLiveResize(_ notification: Notification) {
            guard let window,
                  let notificationWindow = notification.object as? NSWindow,
                  notificationWindow === window
            else { return }
            cancelGeometryRefresh()
            liveResizeAxis = nil
            geometryReconciliationPending = false
            liveResizeBeginCount &+= 1
            recordCurrentGeometryDiagnostic(for: window)
        }

        func windowDidEndLiveResize(_ notification: Notification) {
            guard let window,
                  let notificationWindow = notification.object as? NSWindow,
                  notificationWindow === window
            else { return }
            liveResizeAxis = nil
            liveResizeEndCount &+= 1
            // A live resize is the unambiguous native signal that the user
            // chose a new scale. Store it only after the drag has ended; the
            // intermediate proposals are transient and must not become the
            // remembered orientation size.
            rememberCurrentCanvasWidth(on: window)
            geometryReconciliationPending = true
            recordCurrentGeometryDiagnostic(for: window)
            scheduleGeometryRefresh(for: window)
            scheduleLaunchFrameVerification(for: window)
        }

        private func rememberCurrentCanvasWidth(on window: NSWindow?) {
            guard let window,
                  !window.inLiveResize,
                  !window.styleMask.contains(.fullScreen),
                  guestSize.isFinite,
                  guestSize.isPositive
            else { return }

            let policy = makePolicy(for: window, recordDiagnostic: false)
            let contentRect = window.contentRect(forFrameRect: window.frame)
            guard contentRect.width > 0, contentRect.height > 0 else { return }

            let canvas = policy.canvasSize(
                forWindowFrameSize: PlayerWindowSize(
                    width: contentRect.width,
                    height: contentRect.height
                )
            )
            guard canvas.width.isFinite, canvas.width > 0 else { return }
            orientationSizeMemory.remember(
                guestSize: guestSize,
                canvasWidth: canvas.width
            )
        }

        private func scheduleGeometryRefresh(for window: NSWindow) {
            guard !geometryRefreshScheduled else { return }
            geometryRefreshScheduled = true
            let generation = geometryRefreshGeneration
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self,
                      self.geometryRefreshScheduled,
                      self.geometryRefreshGeneration == generation
                else { return }
                self.geometryRefreshScheduled = false
                guard let window, self.window === window else { return }
                let shouldReconcile = self.geometryReconciliationPending
                self.geometryReconciliationPending = false
                self.applyMinimumSize(on: window)
                if shouldReconcile {
                    self.reconcileFrameIfNeeded()
                }
            }
        }

        private func invalidateGeometryRefresh() {
            cancelGeometryRefresh()
            geometryReconciliationPending = false
            liveResizeAxis = nil
            fullScreenRefreshGeneration &+= 1
        }

        private func cancelGeometryRefresh() {
            geometryRefreshGeneration &+= 1
            geometryRefreshScheduled = false
        }

        private struct NativeGeometry {
            let contentRectScreen: NSRect
            let contentRectWindow: NSRect
            let contentLayoutRectWindow: NSRect
            let insets: PlayerWindowChrome
        }

        private func nativeGeometry(for window: NSWindow?) -> NativeGeometry? {
            guard let window else { return nil }
            // `contentRect(forFrameRect:)` returns a screen-space rectangle,
            // while `contentLayoutRect` is in window coordinates. Normalize
            // the former before comparing their edges; otherwise the window's
            // screen placement is incorrectly counted as chrome.
            let contentRectScreen = window.contentRect(forFrameRect: window.frame)
            let contentRectWindow = window.convertFromScreen(contentRectScreen)
            let contentLayoutRectWindow = window.contentLayoutRect
            let insets = PlayerWindowChrome.measured(
                contentRect: PlayerWindowRect(
                    minX: contentRectWindow.minX,
                    minY: contentRectWindow.minY,
                    width: contentRectWindow.width,
                    height: contentRectWindow.height
                ),
                layoutRect: PlayerWindowRect(
                    minX: contentLayoutRectWindow.minX,
                    minY: contentLayoutRectWindow.minY,
                    width: contentLayoutRectWindow.width,
                    height: contentLayoutRectWindow.height
                )
            )
            return NativeGeometry(
                contentRectScreen: contentRectScreen,
                contentRectWindow: contentRectWindow,
                contentLayoutRectWindow: contentLayoutRectWindow,
                insets: insets
            )
        }

        private func recordGeometryDiagnostic(
            for window: NSWindow?,
            nativeGeometry: NativeGeometry?,
            policy: PlayerWindowGeometryPolicy
        ) {
            guard geometryDiagnosticWriter.isEnabled,
                  let window,
                  let nativeGeometry
            else { return }

            let actualContentSize = PlayerWindowSize(
                width: nativeGeometry.contentRectScreen.width,
                height: nativeGeometry.contentRectScreen.height
            )
            let windowFrame = PlayerWindowGeometryDiagnosticRect(window.frame)
            let contentRect = PlayerWindowGeometryDiagnosticRect(nativeGeometry.contentRectScreen)
            let viewBounds = PlayerWindowGeometryDiagnosticRect(view?.bounds ?? .zero)
            let diagnosticGeometry = DiagnosticGeometry(
                windowFrame: windowFrame,
                contentRect: contentRect,
                viewBounds: viewBounds
            )
            if diagnosticGeometry != lastDiagnosticGeometry {
                geometryChangeCount &+= 1
                lastDiagnosticGeometry = diagnosticGeometry
            }
            let fittedCanvasSize = policy.fittedCanvasSize(
                policy.canvasSize(forWindowFrameSize: actualContentSize)
            )
            let desiredContentSize = policy.frameSizeFittingCanvas(actualContentSize)
            let desiredFrameSize = window.frameRect(
                forContentRect: NSRect(
                    origin: .zero,
                    size: NSSize(
                        width: desiredContentSize.width,
                        height: desiredContentSize.height
                    )
                )
            ).size
            let payload = PlayerWindowGeometryDiagnosticPayload(
                schemaVersion: 1,
                actualFrameScreen: PlayerWindowGeometryDiagnosticRect(window.frame),
                contentRectScreen: PlayerWindowGeometryDiagnosticRect(nativeGeometry.contentRectScreen),
                contentRectWindow: PlayerWindowGeometryDiagnosticRect(nativeGeometry.contentRectWindow),
                contentLayoutRectWindow: PlayerWindowGeometryDiagnosticRect(nativeGeometry.contentLayoutRectWindow),
                nativeInsets: PlayerWindowGeometryDiagnosticChrome(nativeGeometry.insets),
                swiftUIChrome: PlayerWindowGeometryDiagnosticChrome(chrome),
                combinedChrome: PlayerWindowGeometryDiagnosticChrome(policy.chrome),
                guestSize: PlayerWindowGeometryDiagnosticSize(guestSize),
                actualContentSize: PlayerWindowGeometryDiagnosticSize(actualContentSize),
                fittedCanvasSize: PlayerWindowGeometryDiagnosticSize(fittedCanvasSize),
                desiredContentSize: PlayerWindowGeometryDiagnosticSize(desiredContentSize),
                desiredFrameSize: PlayerWindowGeometryDiagnosticSize(desiredFrameSize),
                minimumContentSize: PlayerWindowGeometryDiagnosticSize(policy.minimumContentSize),
                actualContentMinSize: PlayerWindowGeometryDiagnosticSize(window.contentMinSize),
                maximumCanvasSize: policy.maximumCanvasSize.map { PlayerWindowGeometryDiagnosticSize($0) },
                windowFrame: windowFrame,
                contentRect: contentRect,
                viewBounds: viewBounds,
                liveResizeBeginCount: liveResizeBeginCount,
                liveResizeEndCount: liveResizeEndCount,
                geometryChangeCount: geometryChangeCount,
                windowWillResizeProposalCount: windowWillResizeProposalCount,
                upstreamWindowWillResizeAdjustmentCount: upstreamWindowWillResizeAdjustmentCount,
                policyWindowWillResizeAdjustmentCount: policyWindowWillResizeAdjustmentCount,
                lastWindowWillResizeIncomingFrameSize: lastWindowWillResizeIncomingFrameSize,
                lastWindowWillResizeUpstreamFrameSize: lastWindowWillResizeUpstreamFrameSize,
                lastWindowWillResizeAdjustedFrameSize: lastWindowWillResizeAdjustedFrameSize
            )
            geometryDiagnosticWriter.write(payload)
        }

        private func recordCurrentGeometryDiagnostic(for window: NSWindow) {
            let policy = makePolicy(for: window, recordDiagnostic: false)
            recordGeometryDiagnostic(
                for: window,
                nativeGeometry: nativeGeometry(for: window),
                policy: policy
            )
        }

        /// Lets focused tests drain the opt-in utility writer without making
        /// production resize code wait for filesystem work.
        func waitForGeometryDiagnosticsIdleForTesting() {
            geometryDiagnosticWriter.waitForIdleForTesting()
        }

        /// Bounds the guest canvas by the screen's usable frame while keeping
        /// the title/toolbar and SwiftUI chrome outside the Android aspect
        /// ratio. `visibleFrame` is a complete window-frame budget, so first
        /// convert it to this window's content budget before subtracting the
        /// measured native and SwiftUI chrome.
        private func maximumCanvasSize(
            for window: NSWindow?,
            chrome: PlayerWindowChrome
        ) -> PlayerWindowSize? {
            guard let window,
                  let screen = window.screen,
                  screen.visibleFrame.width > 0,
                  screen.visibleFrame.height > 0
            else { return nil }

            let maximumContentRect = window.contentRect(
                forFrameRect: NSRect(origin: .zero, size: screen.visibleFrame.size)
            )
            let availableWidth = maximumContentRect.width - chrome.horizontal
            let availableHeight = maximumContentRect.height - chrome.vertical
            guard availableWidth > 0, availableHeight > 0 else { return nil }

            let ratio = guestSize.width / guestSize.height
            let width = min(availableWidth, availableHeight * ratio)
            guard width > 0, width.isFinite else { return nil }
            return PlayerWindowSize(width: width, height: width / ratio)
        }

        fileprivate func adjustedFrameSize(window: NSWindow, proposedFrameSize: NSSize) -> NSSize {
            guard !isApplyingFrame,
                  !window.styleMask.contains(.fullScreen),
                  guestSize.isFinite,
                  guestSize.isPositive
            else { return proposedFrameSize }

            let policy = makePolicy(for: window, recordDiagnostic: false)
            let proposedContentRect = window.contentRect(
                forFrameRect: NSRect(origin: .zero, size: proposedFrameSize)
            )
            let currentContentRect = window.contentRect(forFrameRect: window.frame)
            let proposedContentSize = PlayerWindowSize(
                width: proposedContentRect.width,
                height: proposedContentRect.height
            )
            let currentContentSize = PlayerWindowSize(
                width: currentContentRect.width,
                height: currentContentRect.height
            )
            let resizeAxis: PlayerWindowGeometryPolicy.ResizeAxis?
            if window.inLiveResize {
                if let liveResizeAxis {
                    resizeAxis = liveResizeAxis
                } else {
                    let selectedAxis = policy.resizeAxisIfMeaningful(
                        proposedFrameSize: proposedContentSize,
                        currentFrameSize: currentContentSize,
                        minimumDelta: 0.5
                    )
                    liveResizeAxis = selectedAxis
                    resizeAxis = selectedAxis
                }
            } else {
                liveResizeAxis = nil
                resizeAxis = nil
            }
            let adjustedContent = policy.resizedFrameSize(
                proposedFrameSize: proposedContentSize,
                currentFrameSize: currentContentSize,
                drivenBy: resizeAxis
            )
            return window.frameRect(
                forContentRect: NSRect(
                    origin: .zero,
                    size: NSSize(width: adjustedContent.width, height: adjustedContent.height)
                )
            ).size
        }

        /// Captures only bounded proposal evidence for an opt-in geometry
        /// diagnostic. The current window frame is recorded alongside the
        /// proposal so a runtime receipt can distinguish a delegate call with
        /// no committed geometry change from a harness that never reached the
        /// delegate. No file I/O occurs here; the writer remains deferred.
        fileprivate func recordWindowWillResizeProposal(
            window: NSWindow,
            incomingFrameSize: NSSize,
            upstreamFrameSize: NSSize,
            adjustedFrameSize: NSSize
        ) {
            guard geometryDiagnosticWriter.isEnabled else { return }
            windowWillResizeProposalCount &+= 1
            if incomingFrameSize != upstreamFrameSize {
                upstreamWindowWillResizeAdjustmentCount &+= 1
            }
            if upstreamFrameSize != adjustedFrameSize {
                policyWindowWillResizeAdjustmentCount &+= 1
            }
            lastWindowWillResizeIncomingFrameSize = PlayerWindowGeometryDiagnosticSize(incomingFrameSize)
            lastWindowWillResizeUpstreamFrameSize = PlayerWindowGeometryDiagnosticSize(upstreamFrameSize)
            lastWindowWillResizeAdjustedFrameSize = PlayerWindowGeometryDiagnosticSize(adjustedFrameSize)
            recordCurrentGeometryDiagnostic(for: window)
        }

        private func reconcileFrameIfNeeded(preservingCanvasWidth: Bool = false) {
            guard let window else { return }
            guard !window.styleMask.contains(.fullScreen),
                  !isApplyingFrame,
                  guestSize.isFinite,
                  guestSize.isPositive
            else { return }
            guard !window.inLiveResize else {
                geometryReconciliationPending = true
                return
            }

            // Geometry preferences arrive after the first SwiftUI layout. Do
            // one native reconciliation so a restored/default frame cannot
            // leave the guest letterboxed when the status strip is measured.
            let policy = makePolicy(for: window)
            let currentContentRect = window.contentRect(forFrameRect: window.frame)
            guard currentContentRect.width > 0, currentContentRect.height > 0 else { return }
            let currentContentSize = PlayerWindowSize(
                width: currentContentRect.width,
                height: currentContentRect.height
            )
            let desiredContent: PlayerWindowSize
            if preservingCanvasWidth {
                desiredContent = policy.frameSizePreservingCanvasWidth(currentContentSize)
            } else {
                // A restored window can be wider than the aspect-preserving
                // guest canvas. Fit both axes before rebuilding the content
                // rectangle; preserving the raw width here leaves the SwiftUI
                // display view to center a narrower canvas and produces black
                // side gutters.
                desiredContent = orientationSizeMemory
                    .rememberedCanvasSize(for: guestSize, constrainedBy: policy)
                    .map { policy.windowFrameSize(forCanvasSize: $0) }
                    ?? policy.frameSizeFittingCanvas(currentContentSize)
            }
            let desiredFrameSize = window.frameRect(
                forContentRect: NSRect(
                    origin: .zero,
                    size: NSSize(width: desiredContent.width, height: desiredContent.height)
                )
            ).size
            guard abs(desiredFrameSize.width - window.frame.width) > 0.5
                    || abs(desiredFrameSize.height - window.frame.height) > 0.5
            else { return }

            var frame = window.frame
            frame.origin.y += frame.height - desiredFrameSize.height
            frame.size = desiredFrameSize
            isApplyingFrame = true
            window.setFrame(frame, display: true, animate: false)
            isApplyingFrame = false
        }

        fileprivate func adjustedFrame(window: NSWindow, proposedFrame: NSRect) -> NSRect {
            let adjustedSize = adjustedFrameSize(window: window, proposedFrameSize: proposedFrame.size)
            guard adjustedSize != proposedFrame.size else { return proposedFrame }

            var frame = proposedFrame
            // Keep the top edge stable while the measured chrome or aspect
            // policy changes the content height.
            frame.origin.y += frame.height - adjustedSize.height
            frame.size = adjustedSize
            return frame
        }

        func reconcileAfterFullScreenExit() {
            // AppKit can deliver the delegate callback before SwiftUI has
            // restored the normal-window layout. Use two bounded main-queue
            // turns: reconcile the restored frame first, then reapply the
            // minimum after SwiftUI's late contentMinSize write. The fence
            // prevents a detached/replaced window from being touched.
            fullScreenRefreshGeneration &+= 1
            let generation = fullScreenRefreshGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.fullScreenRefreshGeneration == generation,
                      let window = self.window,
                      !window.styleMask.contains(.fullScreen)
                else { return }
                _ = self.repairLaunchFrameIfNeeded(on: window)
                self.reconcileFrameIfNeeded()
                self.scheduleLaunchFrameVerification(for: window)
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self,
                          self.fullScreenRefreshGeneration == generation,
                          let window,
                          self.window === window,
                          !window.styleMask.contains(.fullScreen)
                    else { return }
                    self.applyMinimumSize(on: window)
                }
            }
        }
    }
}

/// Observes the bridge's published frame dimensions so a runtime rotation or
/// display-size change updates the window policy at the same time as the
/// rendered Android surface. Before the first frame, the saved device
/// configuration remains the stable fallback.
struct PlayerWindowSizingSource: View {
    @ObservedObject var bridge: DisplayBridge
    let fallbackGuestSize: PlayerWindowSize
    let chrome: PlayerWindowChrome

    private var guestSize: PlayerWindowSize {
        let frameSize = bridge.frameSize
        guard frameSize.width > 1, frameSize.height > 1 else { return fallbackGuestSize }
        return PlayerWindowSize(width: frameSize.width, height: frameSize.height)
    }

    var body: some View {
        PlayerWindowSizingView(guestSize: guestSize, chrome: chrome)
    }
}

/// A forwarding delegate is necessary because SwiftUI/AppKit may already own
/// the window delegate. It handles only the resize callback and forwards every
/// other Objective-C delegate message to the original object.
private final class PlayerWindowDelegateProxy: NSObject, NSWindowDelegate {
    weak var owner: PlayerWindowSizingView.Coordinator?
    let upstream: NSWindowDelegate?

    init(owner: PlayerWindowSizingView.Coordinator, upstream: NSWindowDelegate?) {
        self.owner = owner
        self.upstream = upstream
        super.init()
    }

    func windowWillResize(_ window: NSWindow, to frameSize: NSSize) -> NSSize {
        let upstreamFrameSize = upstream?.windowWillResize?(window, to: frameSize) ?? frameSize
        let adjustedFrameSize = owner?.adjustedFrameSize(
            window: window,
            proposedFrameSize: upstreamFrameSize
        ) ?? upstreamFrameSize
        owner?.recordWindowWillResizeProposal(
            window: window,
            incomingFrameSize: frameSize,
            upstreamFrameSize: upstreamFrameSize,
            adjustedFrameSize: adjustedFrameSize
        )
        return adjustedFrameSize
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame: NSRect) -> NSRect {
        let upstreamFrame = upstream?.windowWillUseStandardFrame?(window, defaultFrame: defaultFrame) ?? defaultFrame
        return owner?.adjustedFrame(window: window, proposedFrame: upstreamFrame) ?? upstreamFrame
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        upstream?.windowDidExitFullScreen?(notification)
        owner?.reconcileAfterFullScreenExit()
    }

    func windowDidResize(_ notification: Notification) {
        upstream?.windowDidResize?(notification)
        owner?.windowDidResize(notification)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        upstream?.windowWillStartLiveResize?(notification)
        owner?.windowWillStartLiveResize(notification)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        upstream?.windowDidEndLiveResize?(notification)
        owner?.windowDidEndLiveResize(notification)
    }

    override func responds(to selector: Selector!) -> Bool {
        if selector == Self.windowWillResizeSelector
            || selector == Self.windowWillUseStandardFrameSelector
            || selector == Self.windowDidExitFullScreenSelector
            || selector == Self.windowDidResizeSelector
            || selector == Self.windowWillStartLiveResizeSelector
            || selector == Self.windowDidEndLiveResizeSelector {
            return true
        }
        return upstream?.responds(to: selector) == true || super.responds(to: selector)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if selector == Self.windowWillResizeSelector
            || selector == Self.windowWillUseStandardFrameSelector
            || selector == Self.windowDidExitFullScreenSelector
            || selector == Self.windowDidResizeSelector
            || selector == Self.windowWillStartLiveResizeSelector
            || selector == Self.windowDidEndLiveResizeSelector {
            return nil
        }
        return upstream
    }

    private static let windowWillResizeSelector = #selector(NSWindowDelegate.windowWillResize(_:to:))
    private static let windowWillUseStandardFrameSelector = #selector(NSWindowDelegate.windowWillUseStandardFrame(_:defaultFrame:))
    private static let windowDidExitFullScreenSelector = #selector(NSWindowDelegate.windowDidExitFullScreen(_:))
    private static let windowDidResizeSelector = #selector(NSWindowDelegate.windowDidResize(_:))
    private static let windowWillStartLiveResizeSelector = #selector(NSWindowDelegate.windowWillStartLiveResize(_:))
    private static let windowDidEndLiveResizeSelector = #selector(NSWindowDelegate.windowDidEndLiveResize(_:))
}
