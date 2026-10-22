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
        private var proxy: PlayerWindowDelegateProxy?
        private var originalContentMinSize: NSSize?
        private var guestSize = PlayerWindowSize(width: 1, height: 1)
        private var chrome = PlayerWindowChrome()
        private var isApplyingFrame = false

        func update(view: AnchorView, guestSize: PlayerWindowSize, chrome: PlayerWindowChrome) {
            self.view = view
            self.guestSize = guestSize
            self.chrome = chrome
            windowDidChange(for: view)
            reconcileFrameIfNeeded()
        }

        func windowDidChange(for view: AnchorView) {
            self.view = view
            let nextWindow = view.window
            if let window, window !== nextWindow {
                detach(from: window)
            }
            guard let nextWindow else { return }
            if window !== nextWindow {
                window = nextWindow
                install(on: nextWindow)
            } else if nextWindow.delegate !== proxy {
                // SwiftUI or AppKit may replace a delegate while the view is
                // being reparented. Re-capture that delegate before installing
                // our forwarding proxy so its lifecycle callbacks survive.
                install(on: nextWindow)
            }
            applyMinimumSize(on: nextWindow)
            reconcileFrameIfNeeded()
        }

        func detach() {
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
            }
        }

        private func applyMinimumSize(on window: NSWindow) {
            guard guestSize.isFinite, guestSize.isPositive else { return }
            let policy = makePolicy(for: window)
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
            window.contentMinSize = minimum
        }

        private func makePolicy(for window: NSWindow? = nil) -> PlayerWindowGeometryPolicy {
            let measuredChrome = chrome.adding(nativeChrome(for: window))
            return PlayerWindowGeometryPolicy(
                guestSize: guestSize,
                chrome: measuredChrome,
                minimumCanvasSize: PlayerWindowSize(width: 320, height: 180),
                maximumCanvasSize: maximumCanvasSize(for: window, chrome: measuredChrome)
            )
        }

        /// Returns the portion of the AppKit content rectangle covered by the
        /// native title-bar/toolbar area. A full-size content window lets its
        /// content view extend underneath that area, while SwiftUI lays out
        /// the player inside `contentLayoutRect`. Measuring the two AppKit
        /// rectangles keeps native chrome separate from the SwiftUI status and
        /// error regions without baking in a toolbar height.
        private func nativeChrome(for window: NSWindow?) -> PlayerWindowChrome {
            guard let window else { return PlayerWindowChrome() }
            // `contentRect(forFrameRect:)` returns a screen-space rectangle,
            // while `contentLayoutRect` is in window coordinates. Normalize
            // the former before comparing their edges; otherwise the window's
            // screen placement is incorrectly counted as chrome.
            let contentRect = window.convertFromScreen(
                window.contentRect(forFrameRect: window.frame)
            )
            let layoutRect = window.contentLayoutRect
            return PlayerWindowChrome.measured(
                contentRect: PlayerWindowRect(
                    minX: contentRect.minX,
                    minY: contentRect.minY,
                    width: contentRect.width,
                    height: contentRect.height
                ),
                layoutRect: PlayerWindowRect(
                    minX: layoutRect.minX,
                    minY: layoutRect.minY,
                    width: layoutRect.width,
                    height: layoutRect.height
                )
            )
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

            let policy = makePolicy(for: window)
            let proposedContentRect = window.contentRect(
                forFrameRect: NSRect(origin: .zero, size: proposedFrameSize)
            )
            let currentContentRect = window.contentRect(forFrameRect: window.frame)
            let adjustedContent = policy.resizedFrameSize(
                proposedFrameSize: PlayerWindowSize(
                    width: proposedContentRect.width,
                    height: proposedContentRect.height
                ),
                currentFrameSize: PlayerWindowSize(
                    width: currentContentRect.width,
                    height: currentContentRect.height
                )
            )
            return window.frameRect(
                forContentRect: NSRect(
                    origin: .zero,
                    size: NSSize(width: adjustedContent.width, height: adjustedContent.height)
                )
            ).size
        }

        private func reconcileFrameIfNeeded() {
            guard let window,
                  !window.styleMask.contains(.fullScreen),
                  !isApplyingFrame,
                  guestSize.isFinite,
                  guestSize.isPositive
            else { return }

            // Geometry preferences arrive after the first SwiftUI layout. Do
            // one native reconciliation so a restored/default frame cannot
            // leave the guest letterboxed when the status strip is measured.
            let policy = makePolicy(for: window)
            let currentContentRect = window.contentRect(forFrameRect: window.frame)
            guard currentContentRect.width > 0, currentContentRect.height > 0 else { return }
            // A restored window can be wider than the aspect-preserving guest
            // canvas. Fit both axes before rebuilding the content rectangle;
            // preserving the raw width here leaves the SwiftUI display view
            // to center a narrower canvas and produces black side gutters.
            let desiredContent = policy.frameSizeFittingCanvas(
                PlayerWindowSize(width: currentContentRect.width, height: currentContentRect.height)
            )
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

        fileprivate func reconcileAfterFullScreenExit() {
            // AppKit can deliver the delegate callback before the restored
            // frame/style mask is observable. Defer one main-queue turn so
            // the normal-window geometry is measured against the restored
            // screen and chrome.
            DispatchQueue.main.async { [weak self] in
                self?.reconcileFrameIfNeeded()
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
        return owner?.adjustedFrameSize(window: window, proposedFrameSize: upstreamFrameSize) ?? upstreamFrameSize
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame: NSRect) -> NSRect {
        let upstreamFrame = upstream?.windowWillUseStandardFrame?(window, defaultFrame: defaultFrame) ?? defaultFrame
        return owner?.adjustedFrame(window: window, proposedFrame: upstreamFrame) ?? upstreamFrame
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        upstream?.windowDidExitFullScreen?(notification)
        owner?.reconcileAfterFullScreenExit()
    }

    override func responds(to selector: Selector!) -> Bool {
        if selector == Self.windowWillResizeSelector
            || selector == Self.windowWillUseStandardFrameSelector
            || selector == Self.windowDidExitFullScreenSelector {
            return true
        }
        return upstream?.responds(to: selector) == true || super.responds(to: selector)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if selector == Self.windowWillResizeSelector
            || selector == Self.windowWillUseStandardFrameSelector
            || selector == Self.windowDidExitFullScreenSelector {
            return nil
        }
        return upstream
    }

    private static let windowWillResizeSelector = #selector(NSWindowDelegate.windowWillResize(_:to:))
    private static let windowWillUseStandardFrameSelector = #selector(NSWindowDelegate.windowWillUseStandardFrame(_:defaultFrame:))
    private static let windowDidExitFullScreenSelector = #selector(NSWindowDelegate.windowDidExitFullScreen(_:))
}
