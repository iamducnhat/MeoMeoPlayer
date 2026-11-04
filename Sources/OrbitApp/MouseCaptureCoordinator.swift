import AppKit
import Carbon.HIToolbox
import CoreGraphics
import EmulatorCore

/// The AppKit side of the opt-in relative pointer path. This helper owns only
/// the Android display/input boundary: it never creates host controls and it
/// never installs a system-wide keyboard monitor.
@MainActor
public final class MouseCaptureCoordinator {
    public typealias InputHandler = (ControlInputEvent) -> Void
    public typealias TransitionHandler = (RelativeMouseTransition) -> Void

    public private(set) var lastReleaseReason: RelativeMouseReleaseReason?
    public private(set) var lastSystemError: MouseCaptureError?

    public var isCaptured: Bool { state.isCaptured }
    public var captureEpoch: UInt64 { state.epoch }
    public var geometry: RelativeMouseGeometry? { state.geometry }

    private let onInput: InputHandler
    private let onTransition: TransitionHandler
    private var state = RelativeMouseState()
    private var policy = RelativeMousePolicy.default
    private weak var capturedWindow: NSWindow?
    private var localMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    /// Notification tasks are asynchronous actor hops. Advance this token
    /// before removing observers so a queued focus/close callback cannot
    /// release a later capture that happens to use the same window.
    private var observerGeneration: UInt64 = 0
    private var acceptsMouseMovedEventsBeforeCapture: Bool?
    private var mouseAndCursorAreDisconnected = false
    private var cursorHideDepth = 0

    /// The local monitor is scoped to this app and the captured player
    /// window. It is the documented AppKit event-delivery path for the
    /// display/input bridge, rather than a host-control hover implementation.
    private static let captureEventMask: NSEvent.EventTypeMask = [
        .mouseMoved,
        .leftMouseDragged,
        .rightMouseDragged,
        .otherMouseDragged,
        .keyDown
    ]

    public init(
        onInput: @escaping InputHandler,
        onTransition: @escaping TransitionHandler = { _ in }
    ) {
        self.onInput = onInput
        self.onTransition = onTransition
    }

    isolated deinit {
        // Deinitialization runs on the MainActor, so restore AppKit and Core
        // Graphics state synchronously. A queued cleanup task could otherwise
        // restore an old window's state after a replacement coordinator has
        // already started a fresh capture.
        finishSystemCapture()
    }

    /// Starts capture only after the caller has an explicit user opt-in and a
    /// focused, visible player window. Core Graphics disconnects the cursor
    /// from the mouse while the app is foreground; AppKit then delivers delta
    /// fields on local events. This path does not request Input Monitoring.
    public func beginCapture(
        in window: NSWindow,
        geometry: RelativeMouseGeometry,
        policy: RelativeMousePolicy = .default,
        userOptIn: Bool
    ) throws {
        guard userOptIn else { throw MouseCaptureError.userOptInRequired }
        guard policy.mode.capturesPointer else { throw MouseCaptureError.unsupportedMode }
        guard !isCaptured else { throw MouseCaptureError.alreadyCaptured }
        guard window.isVisible, window.isKeyWindow, NSApp?.isActive == true else {
            throw MouseCaptureError.windowNotFocused
        }

        lastSystemError = nil
        lastReleaseReason = nil
        let previousAcceptsMouseMovedEvents = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true

        let associationResult = CGAssociateMouseAndMouseCursorPosition(0)
        guard associationResult == .success else {
            window.acceptsMouseMovedEvents = previousAcceptsMouseMovedEvents
            let failure = MouseCaptureError.associationFailed(code: associationResult.rawValue)
            lastSystemError = failure
            throw failure
        }

        let transition = state.begin(
            geometry: geometry,
            policy: policy,
            userOptIn: true,
            focused: true
        )
        guard case .began = transition else {
            _ = CGAssociateMouseAndMouseCursorPosition(1)
            window.acceptsMouseMovedEvents = previousAcceptsMouseMovedEvents
            throw MouseCaptureError.stateRejected
        }

        capturedWindow = window
        self.policy = policy
        acceptsMouseMovedEventsBeforeCapture = previousAcceptsMouseMovedEvents
        mouseAndCursorAreDisconnected = true
        NSCursor.hide()
        cursorHideDepth = 1
        guard installLocalMonitor() else {
            _ = state.release(reason: .associationFailed)
            finishSystemCapture()
            let failure = MouseCaptureError.monitorInstallFailed
            lastSystemError = failure
            throw failure
        }
        installObservers(for: window)
        onTransition(transition)
    }

    /// Releases the pointer and removes all AppKit hooks. Every cursor hide is
    /// balanced here, including failure and teardown paths.
    @discardableResult
    public func releaseCapture(
        reason: RelativeMouseReleaseReason = .stopped
    ) -> RelativeMouseTransition {
        let transition = state.release(reason: reason)
        finishSystemCapture()
        if case .released = transition {
            lastReleaseReason = reason
            onTransition(transition)
        }
        return transition
    }

    public func stop() {
        _ = releaseCapture(reason: .stopped)
    }

    public func releaseForEditor() {
        _ = releaseCapture(reason: .editorActivated)
    }

    public func releaseForOrientationChange() {
        _ = releaseCapture(reason: .orientationChanged)
    }

    public func releaseForWindowClose() {
        _ = releaseCapture(reason: .windowClosed)
    }

    /// Geometry changes are a hard generation boundary. A new capture must be
    /// explicitly started after the orientation/resize transform is rebuilt.
    @discardableResult
    public func updateGeometry(
        _ geometry: RelativeMouseGeometry
    ) -> RelativeMouseTransition {
        let transition = state.updateGeometry(geometry)
        guard case .released(let reason, _) = transition else { return transition }
        finishSystemCapture()
        lastReleaseReason = reason
        onTransition(transition)
        return transition
    }

    /// Clears the state and AppKit resources at session/editor teardown.
    @discardableResult
    public func reset() -> RelativeMouseTransition {
        let transition = state.reset(reason: .stopped)
        finishSystemCapture()
        if case .released(let reason, _) = transition {
            lastReleaseReason = reason
            onTransition(transition)
        }
        return transition
    }

    private func installLocalMonitor() -> Bool {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: Self.captureEventMask) { [weak self] event in
            guard let self, self.isCaptured else { return event }
            guard let window = self.capturedWindow else {
                _ = self.releaseCapture(reason: .windowClosed)
                return event
            }
            guard event.windowNumber == window.windowNumber else {
                return event
            }

            if event.type == .keyDown, event.keyCode == UInt16(kVK_Escape) {
                // Escape is the local capture escape hatch. A Command-key
                // chord remains a normal macOS shortcut and is returned to
                // AppKit unchanged.
                guard !event.modifierFlags.contains(.command) else { return event }
                self.releaseCapture(reason: .escape)
                return nil
            }

            // The local monitor receives the four documented relative motion
            // event kinds used by the display bridge.
            guard event.type == .mouseMoved
                || event.type == .leftMouseDragged
                || event.type == .rightMouseDragged
                || event.type == .otherMouseDragged else {
                return event
            }

            // The project follows GLFW's Cocoa virtual-cursor contract:
            // cocoa_window.m adds event.deltaY directly to its upper-left
            // virtual cursor. RelativeMouseDelta uses that same +y-down
            // contract, so preserve the event sign at this boundary.
            guard let delta = try? RelativeMouseDelta(
                x: Double(event.deltaX),
                y: Double(event.deltaY)
            ) else {
                return nil
            }
            let transition = self.state.receive(
                delta,
                policy: self.policy,
                expectedEpoch: self.state.epoch
            )
            if case .delta(_, let vector) = transition {
                self.onInput(.pointerMove(delta: vector))
            }
            self.onTransition(transition)
            // The captured relative stream is consumed by this bridge so the
            // absolute/drag path cannot deliver the same motion twice.
            return nil
        }
        guard let monitor else {
            return false
        }
        localMonitor = monitor
        return true
    }

    private func installObservers(for window: NSWindow) {
        let center = NotificationCenter.default
        observerGeneration &+= 1
        let generation = observerGeneration
        let windowIdentifier = UInt(bitPattern: ObjectIdentifier(window))
        observers.append(
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self, generation, windowIdentifier] in
                    guard let self,
                          self.observerGeneration == generation,
                          self.capturedWindow.map({ UInt(bitPattern: ObjectIdentifier($0)) }) == windowIdentifier,
                          AndroidInputNotificationFocusPolicy.shouldReleaseWindowResign(
                              currentWindowIsKey: self.capturedWindow?.isKeyWindow == true,
                              applicationIsActive: NSApp?.isActive == true
                          ),
                          self.isCaptured else { return }
                    _ = self.releaseCapture(reason: .focusLost)
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self, generation, windowIdentifier] in
                    guard let self,
                          self.observerGeneration == generation,
                          self.capturedWindow.map({ UInt(bitPattern: ObjectIdentifier($0)) }) == windowIdentifier,
                          AndroidInputNotificationFocusPolicy.shouldReleaseApplicationResign(
                              applicationIsActive: NSApp?.isActive == true
                          ),
                          self.isCaptured else { return }
                    _ = self.releaseCapture(reason: .focusLost)
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self, generation, windowIdentifier] in
                    guard let self,
                          self.observerGeneration == generation,
                          self.capturedWindow.map({ UInt(bitPattern: ObjectIdentifier($0)) }) == windowIdentifier,
                          self.isCaptured else { return }
                    _ = self.releaseCapture(reason: .windowClosed)
                }
            }
        )
    }

    private func finishSystemCapture() {
        observerGeneration &+= 1
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll(keepingCapacity: true)

        if let window = capturedWindow,
           let previous = acceptsMouseMovedEventsBeforeCapture {
            window.acceptsMouseMovedEvents = previous
        }
        acceptsMouseMovedEventsBeforeCapture = nil
        capturedWindow = nil

        if mouseAndCursorAreDisconnected {
            let result = CGAssociateMouseAndMouseCursorPosition(1)
            mouseAndCursorAreDisconnected = false
            if result != .success {
                let failure = MouseCaptureError.associationFailed(code: result.rawValue)
                lastSystemError = failure
            }
        }

        while cursorHideDepth > 0 {
            NSCursor.unhide()
            cursorHideDepth -= 1
        }
    }
}

public enum MouseCaptureError: LocalizedError, Equatable, Sendable {
    case userOptInRequired
    case unsupportedMode
    case alreadyCaptured
    case windowNotFocused
    case stateRejected
    case monitorInstallFailed
    case associationFailed(code: Int32)

    public var errorDescription: String? {
        switch self {
        case .userOptInRequired:
            return "Turn on Lock Pointer for Aiming to lock the pointer to this player."
        case .unsupportedMode:
            return "Pointer locking is off."
        case .alreadyCaptured:
            return "The pointer is already locked to this player."
        case .windowNotFocused:
            return "Bring this Android window to the front, then try again."
        case .stateRejected:
            return "Could not start pointer locking. Try again."
        case .monitorInstallFailed:
            return "macOS could not start pointer locking."
        case .associationFailed(let code):
            return "macOS could not change pointer capture (error \(code))."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .associationFailed, .monitorInstallFailed:
            return "Activate the player and try again. You can keep using the pointer with Lock Pointer for Aiming turned off."
        case .windowNotFocused:
            return "Choose Lock Pointer for Aiming again after activating the player."
        case .userOptInRequired:
            return "Use the Controls menu or press Command–Option–L."
        default:
            return nil
        }
    }
}
