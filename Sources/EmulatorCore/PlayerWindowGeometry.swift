import Foundation

/// A platform-neutral size used by the player-window geometry policy.
///
/// Keeping the policy independent of AppKit makes the resize contract
/// deterministic and lets the host adapter use the same calculations for a
/// normal window, a restored window, and a display-size change.
public struct PlayerWindowSize: Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public var isFinite: Bool { width.isFinite && height.isFinite }
    public var isPositive: Bool { width > 0 && height > 0 }
}

/// Remembers a small number of user-selected Android canvas widths by aspect.
///
/// The host window can change between landscape and portrait when Android
/// publishes a new logical display size. Keeping only the canvas width lets
/// the current geometry policy recompute the height, chrome, and screen bound
/// for the new presentation. Aspect keys are quantized so a density change
/// that keeps the same display shape does not discard the user's scale.
///
/// This is deliberately an instance-owned value type. It is not shared
/// between windows or persisted as frame pixels, so detaching a player can
/// clear it without affecting another instance.
public struct PlayerWindowOrientationSizeMemory: Equatable, Sendable {
    public static let defaultCapacity = 4

    private struct Entry: Equatable, Sendable {
        let aspectKey: Int64
        let canvasWidth: Double
    }

    private static let aspectScale = 1_000_000.0
    private let capacity: Int
    private var entries: [Entry] = []

    public init(capacity: Int = Self.defaultCapacity) {
        precondition(capacity > 0, "Orientation memory capacity must be positive.")
        self.capacity = capacity
    }

    /// Stores the width of the guest canvas for this aspect. Replacing an
    /// existing key is intentional: the latest completed user resize wins.
    public mutating func remember(guestSize: PlayerWindowSize, canvasWidth: Double) {
        guard let aspectKey = Self.aspectKey(for: guestSize),
              canvasWidth.isFinite,
              canvasWidth > 0
        else { return }

        entries.removeAll { $0.aspectKey == aspectKey }
        entries.insert(Entry(aspectKey: aspectKey, canvasWidth: canvasWidth), at: 0)
        if entries.count > capacity {
            entries.removeLast(entries.count - capacity)
        }
    }

    public func rememberedCanvasWidth(for guestSize: PlayerWindowSize) -> Double? {
        guard let aspectKey = Self.aspectKey(for: guestSize) else { return nil }
        return entries.first(where: { $0.aspectKey == aspectKey })?.canvasWidth
    }

    /// Rebuilds the remembered canvas through the current policy. This keeps
    /// the guest aspect, minimum, and visible-screen maximum authoritative when
    /// the display changes or the window moves to a smaller screen.
    public func rememberedCanvasSize(
        for guestSize: PlayerWindowSize,
        constrainedBy policy: PlayerWindowGeometryPolicy
    ) -> PlayerWindowSize? {
        guard let width = rememberedCanvasWidth(for: guestSize) else { return nil }
        return policy.fittedCanvasSize(
            PlayerWindowSize(width: width, height: width / policy.guestAspectRatio)
        )
    }

    public mutating func reset() {
        entries.removeAll(keepingCapacity: true)
    }

    private static func aspectKey(for guestSize: PlayerWindowSize) -> Int64? {
        guard guestSize.isFinite, guestSize.isPositive else { return nil }
        let ratio = guestSize.width / guestSize.height
        let scaled = ratio * aspectScale
        guard ratio.isFinite,
              scaled.isFinite,
              scaled < Double(Int64.max),
              scaled > Double(Int64.min)
        else { return nil }
        return Int64(scaled.rounded())
    }
}

/// A platform-neutral rectangle used when the host adapts AppKit geometry.
///
/// The rectangle's origin is meaningful: callers must put both rectangles in
/// the same coordinate system before measuring the chrome between them.
public struct PlayerWindowRect: Equatable, Sendable {
    public var minX: Double
    public var minY: Double
    public var width: Double
    public var height: Double

    public init(minX: Double, minY: Double, width: Double, height: Double) {
        self.minX = minX
        self.minY = minY
        self.width = width
        self.height = height
    }

    public var maxX: Double { minX + width }
    public var maxY: Double { minY + height }
    public var isFinite: Bool {
        minX.isFinite && minY.isFinite && width.isFinite && height.isFinite
    }
    public var isPositive: Bool { width > 0 && height > 0 }
}

/// Decides whether a restored player frame is usable at launch.
///
/// SwiftUI's scene default size is a preference for a new window. AppKit can
/// still restore a previously persisted minimum frame, including a frame that
/// is technically valid but too small to be a useful player window. This
/// policy keeps that recovery decision independent from AppKit and makes the
/// one-shot nature explicit: a valid restored frame keeps its saved scale
/// and origin as the starting point, while an invalid or near-minimum frame
/// may be promoted to the preferred launch budget. The host adapter may still
/// fit a valid restoration once to the guest aspect and measured chrome so the
/// Android canvas has no letterbox gutter.
public struct PlayerWindowLaunchFramePolicy: Equatable, Sendable {
    public static let defaultPreferredFrameSize = PlayerWindowSize(width: 1160, height: 800)

    public enum RestoredFrameDisposition: Equatable, Sendable {
        case preserve
        case repair
    }

    public let preferredFrameSize: PlayerWindowSize
    public let minimumFrameSize: PlayerWindowSize
    public let nearMinimumTolerance: Double

    public init(
        preferredFrameSize: PlayerWindowSize = Self.defaultPreferredFrameSize,
        minimumFrameSize: PlayerWindowSize,
        nearMinimumTolerance: Double = 4
    ) {
        precondition(
            preferredFrameSize.isFinite && preferredFrameSize.isPositive,
            "The preferred player frame must be finite and positive."
        )
        precondition(
            minimumFrameSize.isFinite && minimumFrameSize.isPositive,
            "The minimum player frame must be finite and positive."
        )
        precondition(
            nearMinimumTolerance.isFinite && nearMinimumTolerance >= 0,
            "The near-minimum tolerance must be finite and non-negative."
        )
        self.preferredFrameSize = preferredFrameSize
        self.minimumFrameSize = minimumFrameSize
        self.nearMinimumTolerance = nearMinimumTolerance
    }

    /// Returns the repair outcome for invalid/zero frames or a frame that
    /// has been restored to the native minimum on either axis. AppKit can add
    /// title-bar and toolbar chrome while restoring a minimum content frame,
    /// so checking both outer-frame axes would miss that state. The one-axis
    /// rule is a bounded launch heuristic; it does not run after a user resize.
    public func disposition(for restoredFrame: PlayerWindowRect) -> RestoredFrameDisposition {
        guard restoredFrame.isFinite, restoredFrame.isPositive else { return .repair }

        let nearMinimumWidth = restoredFrame.width <= minimumFrameSize.width + nearMinimumTolerance
        let nearMinimumHeight = restoredFrame.height <= minimumFrameSize.height + nearMinimumTolerance
        return nearMinimumWidth || nearMinimumHeight ? .repair : .preserve
    }

    /// Produces the aspect- and screen-aware launch target.
    ///
    /// `preferredFrameSize` is the scene's 1160×800 launch budget. The
    /// geometry policy removes measured host chrome, restores the guest aspect
    /// ratio, and applies its maximum canvas (derived from the visible screen)
    /// before putting the chrome back. The result can therefore be shorter
    /// than 800 points when the native/SwiftUI chrome does not fit the guest
    /// aspect ratio exactly.
    public func targetFrameSize(using geometry: PlayerWindowGeometryPolicy) -> PlayerWindowSize {
        geometry.frameSizeFittingCanvas(preferredFrameSize)
    }

    /// Returns a repaired frame while preserving the restored top edge when
    /// the target fits the visible screen. Screen clamping is only used when
    /// the target would otherwise be inaccessible; it does not run for a
    /// valid restored frame.
    public func repairedFrame(
        from restoredFrame: PlayerWindowRect,
        targetFrameSize: PlayerWindowSize,
        visibleFrame: PlayerWindowRect? = nil
    ) -> PlayerWindowRect? {
        guard disposition(for: restoredFrame) == .repair,
              targetFrameSize.isFinite,
              targetFrameSize.isPositive
        else { return nil }

        let fallbackTop = visibleFrame?.maxY ?? targetFrameSize.height
        let top = restoredFrame.minY.isFinite && restoredFrame.height.isFinite
            ? restoredFrame.maxY
            : fallbackTop
        let fallbackX = visibleFrame?.minX ?? 0
        var repaired = PlayerWindowRect(
            minX: restoredFrame.minX.isFinite ? restoredFrame.minX : fallbackX,
            minY: top - targetFrameSize.height,
            width: targetFrameSize.width,
            height: targetFrameSize.height
        )

        guard let visibleFrame,
              visibleFrame.isFinite,
              visibleFrame.isPositive
        else { return repaired }

        let maximumX = visibleFrame.maxX - repaired.width
        if maximumX >= visibleFrame.minX {
            repaired.minX = min(max(repaired.minX, visibleFrame.minX), maximumX)
        } else {
            repaired.minX = visibleFrame.minX
        }

        let maximumY = visibleFrame.maxY - repaired.height
        if maximumY >= visibleFrame.minY {
            repaired.minY = min(max(repaired.minY, visibleFrame.minY), maximumY)
        } else {
            repaired.minY = visibleFrame.minY
        }
        return repaired
    }
}

/// Host-owned vertical and horizontal space outside the Android canvas.
///
/// `top` and `bottom` are deliberately separate. The title/toolbar area is
/// measured by the AppKit adapter, while the player status strip and any
/// transient error banner are measured by SwiftUI. The guest aspect ratio is
/// therefore never applied to the whole window frame.
public struct PlayerWindowChrome: Equatable, Sendable {
    public var top: Double
    public var bottom: Double
    public var leading: Double
    public var trailing: Double

    public init(
        top: Double = 0,
        bottom: Double = 0,
        leading: Double = 0,
        trailing: Double = 0
    ) {
        self.top = max(0, top)
        self.bottom = max(0, bottom)
        self.leading = max(0, leading)
        self.trailing = max(0, trailing)
    }

    public var horizontal: Double { leading + trailing }
    public var vertical: Double { top + bottom }

    /// Measures the area of `contentRect` outside `layoutRect`.
    ///
    /// Both rectangles must already be expressed in the same coordinate
    /// system. The AppKit adapter converts its screen-space content rectangle
    /// to window coordinates before calling this method.
    public static func measured(
        contentRect: PlayerWindowRect,
        layoutRect: PlayerWindowRect
    ) -> PlayerWindowChrome {
        guard contentRect.isFinite, contentRect.isPositive,
              layoutRect.isFinite, layoutRect.isPositive
        else { return PlayerWindowChrome() }

        return PlayerWindowChrome(
            top: max(0, contentRect.maxY - layoutRect.maxY),
            bottom: max(0, layoutRect.minY - contentRect.minY),
            leading: max(0, layoutRect.minX - contentRect.minX),
            trailing: max(0, contentRect.maxX - layoutRect.maxX)
        )
    }

    /// Combines independently measured host-owned chrome regions.
    ///
    /// The AppKit adapter measures the native title-bar/toolbar safe area and
    /// SwiftUI measures the player status/error regions. They occupy the same
    /// complete content rectangle, so the aspect policy must account for the
    /// sum before choosing a canvas size.
    public func adding(_ other: PlayerWindowChrome) -> PlayerWindowChrome {
        PlayerWindowChrome(
            top: top + other.top,
            bottom: bottom + other.bottom,
            leading: leading + other.leading,
            trailing: trailing + other.trailing
        )
    }
}

/// Keeps the Android display rectangular while allowing the surrounding
/// macOS chrome to have its own measured height.
///
/// The policy does not know about `NSWindow`, title bars, or SwiftUI. The
/// AppKit adapter converts frame sizes to this value type, calls
/// `resizedFrameSize`, and converts the result back. This avoids putting an
/// AppKit delegate in the guest display or locking the total window to the
/// guest's aspect ratio.
public struct PlayerWindowGeometryPolicy: Equatable, Sendable {
    public enum ResizeAxis: Equatable, Sendable {
        case width
        case height
    }

    public let guestSize: PlayerWindowSize
    public let chrome: PlayerWindowChrome
    public let minimumCanvasSize: PlayerWindowSize
    public let maximumCanvasSize: PlayerWindowSize?

    public init(
        guestSize: PlayerWindowSize,
        chrome: PlayerWindowChrome = .init(),
        minimumCanvasSize: PlayerWindowSize = .init(width: 320, height: 180),
        maximumCanvasSize: PlayerWindowSize? = nil
    ) {
        precondition(guestSize.isPositive && guestSize.isFinite, "The Android display size must be finite and positive.")
        precondition(minimumCanvasSize.isPositive && minimumCanvasSize.isFinite, "The minimum Android canvas size must be finite and positive.")
        if let maximumCanvasSize {
            precondition(maximumCanvasSize.isPositive && maximumCanvasSize.isFinite, "The maximum Android canvas size must be finite and positive.")
        }
        self.guestSize = guestSize
        self.chrome = chrome
        let ratio = guestSize.width / guestSize.height
        let requestedMinimumWidth = max(minimumCanvasSize.width, minimumCanvasSize.height * ratio)
        if let maximumCanvasSize {
            let maximumWidth = max(0, min(maximumCanvasSize.width, maximumCanvasSize.height * ratio))
            self.maximumCanvasSize = Self.aspectSize(width: maximumWidth, ratio: ratio)
            // A very short or narrow usable screen may be smaller than the
            // normal minimum. In that case the screen bound is authoritative:
            // keep the window usable and preserve the guest aspect instead of
            // creating an impossible min > max pair.
            self.minimumCanvasSize = Self.aspectSize(
                width: min(requestedMinimumWidth, maximumWidth),
                ratio: ratio
            )
        } else {
            self.minimumCanvasSize = Self.aspectSize(width: requestedMinimumWidth, ratio: ratio)
            self.maximumCanvasSize = nil
        }
    }

    public var guestAspectRatio: Double { guestSize.width / guestSize.height }

    /// The smallest complete AppKit content rectangle accepted by this policy.
    /// The adapter passes both native and SwiftUI chrome in `chrome`, so the
    /// title-bar/toolbar safe area is included whenever the window uses
    /// full-size content. Keeping this value on the same aspect-aware policy
    /// prevents a landscape fallback minimum from forcing portrait guests off
    /// the usable screen.
    public var minimumContentSize: PlayerWindowSize {
        windowFrameSize(forCanvasSize: minimumCanvasSize)
    }

    /// Returns the canvas rectangle available inside a complete window frame.
    /// A negative result is clamped to zero while a window is temporarily too
    /// small for its measured chrome.
    public func canvasSize(forWindowFrameSize frameSize: PlayerWindowSize) -> PlayerWindowSize {
        PlayerWindowSize(
            width: max(0, frameSize.width - chrome.horizontal),
            height: max(0, frameSize.height - chrome.vertical)
        )
    }

    public func windowFrameSize(forCanvasSize canvasSize: PlayerWindowSize) -> PlayerWindowSize {
        let fitted = fittedCanvasSize(canvasSize)
        return PlayerWindowSize(
            width: fitted.width + chrome.horizontal,
            height: fitted.height + chrome.vertical
        )
    }

    /// Fits a requested canvas to the guest aspect ratio and policy bounds.
    /// Width is used as the stable axis, which keeps a width-driven window
    /// resize predictable and avoids accumulating rounding drift.
    public func fittedCanvasSize(_ requested: PlayerWindowSize) -> PlayerWindowSize {
        guard requested.isFinite else { return minimumCanvasSize }
        let width = max(0, requested.width)
        let height = max(0, requested.height)
        let widthFromHeight = height * guestAspectRatio
        var fittedWidth = min(width, widthFromHeight)
        if width == 0 { fittedWidth = widthFromHeight }
        if height == 0 { fittedWidth = width }
        return boundedCanvasSize(Self.aspectSize(width: fittedWidth, ratio: guestAspectRatio))
    }

    /// Constrains a proposed complete window frame while preserving the guest
    /// aspect. The dominant changed axis is treated as the user's resize
    /// intent; this makes edge drags width-driven or height-driven and makes a
    /// corner drag choose the dimension that changed farther.
    public func resizedFrameSize(
        proposedFrameSize: PlayerWindowSize,
        currentFrameSize: PlayerWindowSize,
        drivenBy axis: ResizeAxis? = nil
    ) -> PlayerWindowSize {
        let proposedCanvas = canvasSize(forWindowFrameSize: proposedFrameSize)
        let resizeAxis = axis ?? resizeAxis(
            proposedFrameSize: proposedFrameSize,
            currentFrameSize: currentFrameSize
        )

        let requestedWidth: Double = switch resizeAxis {
        case .width:
            proposedCanvas.width
        case .height:
            proposedCanvas.height * guestAspectRatio
        }
        return windowFrameSize(forCanvasSize: boundedCanvasSize(Self.aspectSize(
            width: requestedWidth,
            ratio: guestAspectRatio
        )))
    }

    /// Selects the axis represented by the first live-resize proposal.
    ///
    /// The result is intentionally independent of any later proposal. A
    /// caller can retain it for the duration of a drag so a diagonal resize
    /// does not change behavior as the pointer crosses the aspect-ratio line.
    public func resizeAxis(
        proposedFrameSize: PlayerWindowSize,
        currentFrameSize: PlayerWindowSize
    ) -> ResizeAxis {
        resizeAxisIfMeaningful(
            proposedFrameSize: proposedFrameSize,
            currentFrameSize: currentFrameSize,
            minimumDelta: 0
        ) ?? .width
    }

    /// Returns the initial live-resize axis only after the proposal has moved
    /// far enough to represent user intent. AppKit can send a first callback
    /// with an unchanged or sub-point frame; locking that callback would make
    /// the eventual drag direction depend on event ordering.
    public func resizeAxisIfMeaningful(
        proposedFrameSize: PlayerWindowSize,
        currentFrameSize: PlayerWindowSize,
        minimumDelta: Double = 0.5
    ) -> ResizeAxis? {
        guard minimumDelta.isFinite, minimumDelta >= 0 else { return nil }
        let proposedCanvas = canvasSize(forWindowFrameSize: proposedFrameSize)
        let currentCanvas = canvasSize(forWindowFrameSize: currentFrameSize)
        let widthDelta = abs(proposedCanvas.width - currentCanvas.width)
        let heightDelta = abs(proposedCanvas.height - currentCanvas.height)

        guard max(widthDelta, heightDelta) >= minimumDelta else { return nil }
        return heightDelta > widthDelta ? .height : .width
    }

    /// Reconciles a current frame after a toolbar/status/error-banner height
    /// changes. Keeping the current canvas width as the anchor avoids a
    /// surprising scale jump when an error strip appears or disappears.
    public func frameSizePreservingCanvasWidth(_ frameSize: PlayerWindowSize) -> PlayerWindowSize {
        let currentCanvas = canvasSize(forWindowFrameSize: frameSize)
        return windowFrameSize(forCanvasSize: Self.aspectSize(
            width: currentCanvas.width,
            ratio: guestAspectRatio
        ))
    }

    /// Reconciles a complete window frame whose content may be wider than the
    /// aspect-preserving Android canvas. This is different from
    /// `frameSizePreservingCanvasWidth`: that operation is intentionally used
    /// when only the surrounding chrome changes, while this operation fits
    /// both axes first so an oversized restored frame cannot leave horizontal
    /// letterbox space around the guest display.
    public func frameSizeFittingCanvas(_ frameSize: PlayerWindowSize) -> PlayerWindowSize {
        windowFrameSize(forCanvasSize: fittedCanvasSize(canvasSize(forWindowFrameSize: frameSize)))
    }

    private func boundedCanvasSize(_ size: PlayerWindowSize) -> PlayerWindowSize {
        let minimumWidth = minimumCanvasSize.width
        var width = max(minimumWidth, size.width)
        if let maximumCanvasSize {
            width = min(width, maximumCanvasSize.width)
        }
        return Self.aspectSize(width: width, ratio: guestAspectRatio)
    }

    private static func aspectSize(width: Double, ratio: Double) -> PlayerWindowSize {
        let safeWidth = max(0, width)
        return PlayerWindowSize(width: safeWidth, height: safeWidth / ratio)
    }
}
