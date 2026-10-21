import AppKit
import EmulatorCore
import EmulatorPlatform
import SwiftUI

/// A SwiftUI player surface backed by the real emulator gRPC frame stream.
///
/// Coordinates are calculated against the displayed content rectangle, then
/// converted to guest pixels. Window/Retina scale therefore cannot silently
/// double the touch coordinates. The view preserves active touch identifiers
/// and always emits a zero-pressure release, which is important for MOBA aim
/// cancellation and simultaneous joystick/skill contacts.
public struct AndroidDisplayView: View {
    @ObservedObject private var bridge: DisplayBridge
    /// Keep the high-rate image observation in a leaf view. The parent also
    /// observes the bridge for clipboard/session state, but never subscribes
    /// to the frame store itself; this prevents guest frames from rebuilding
    /// the surrounding player and its native toolbar.
    private let frameStore: DisplayFrameStore
    private var mappings: [KeyMapping]
    private var mappingEnabled: Bool
    private var clipboardEnabled: Bool
    private var scrollSensitivity: CGFloat
    private var invertScroll: Bool
    private var keyboardCapture: Bool

    public init(
        bridge: DisplayBridge,
        mappings: [KeyMapping] = [],
        mappingEnabled: Bool = false,
        clipboardEnabled: Bool = true,
        scrollSensitivity: CGFloat = 1,
        invertScroll: Bool = false,
        keyboardCapture: Bool = true
    ) {
        self.bridge = bridge
        self.frameStore = bridge.frameStore
        self.mappings = mappings
        self.mappingEnabled = mappingEnabled
        self.clipboardEnabled = clipboardEnabled
        self.scrollSensitivity = max(0.1, min(8, scrollSensitivity))
        self.invertScroll = invertScroll
        self.keyboardCapture = keyboardCapture
    }

    public var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            AndroidMetalFrameView(store: frameStore)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            AndroidInputSurface(
                bridge: bridge,
                mappings: mappings,
                mappingEnabled: mappingEnabled,
                clipboardEnabled: clipboardEnabled,
                scrollSensitivity: scrollSensitivity,
                invertScroll: invertScroll,
                keyboardCapture: keyboardCapture
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        }
        .onChange(of: bridge.guestClipboard) { _, value in
            if clipboardEnabled, let value { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
        }
        .clipped()
        .accessibilityLabel("Android emulator display")
    }
}

private struct AndroidInputSurface: NSViewRepresentable {
    let bridge: DisplayBridge
    let mappings: [KeyMapping]
    let mappingEnabled: Bool
    let clipboardEnabled: Bool
    let scrollSensitivity: CGFloat
    let invertScroll: Bool
    let keyboardCapture: Bool

    func makeNSView(context: Context) -> AndroidInputView {
        AndroidInputView(
            bridge: bridge,
            mappings: mappings,
            mappingEnabled: mappingEnabled,
            clipboardEnabled: clipboardEnabled,
            scrollSensitivity: scrollSensitivity,
            invertScroll: invertScroll,
            keyboardCapture: keyboardCapture
        )
    }

    func updateNSView(_ nsView: AndroidInputView, context: Context) {
        nsView.update(
            bridge: bridge,
            mappings: mappings,
            mappingEnabled: mappingEnabled,
            clipboardEnabled: clipboardEnabled,
            scrollSensitivity: scrollSensitivity,
            invertScroll: invertScroll,
            keyboardCapture: keyboardCapture
        )
    }
}

@MainActor
private final class AndroidInputView: NSView, @preconcurrency NSTextInputClient {
    private var bridge: DisplayBridge
    private var mappings: [KeyMapping]
    private var mappingEnabled: Bool
    private var clipboardEnabled: Bool
    private var scrollSensitivity: CGFloat
    private var invertScroll: Bool
    private var keyboardCapture: Bool
    private var windowObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var marked = NSAttributedString(string: "")
    private var textKeys = Set<UInt16>()
    private var modifierKeys = Set<UInt16>()
    private var wheelRemainder = CGPoint.zero
    private var activeTouches: [Int: TouchPoint] = [:]
    private var mappedKeys: [UInt16: (slot: Int, point: TouchPoint)] = [:]
    private var pinchActive = false
    private var pinchRadius: CGFloat = 80

    init(
        bridge: DisplayBridge,
        mappings: [KeyMapping],
        mappingEnabled: Bool,
        clipboardEnabled: Bool,
        scrollSensitivity: CGFloat,
        invertScroll: Bool,
        keyboardCapture: Bool
    ) {
        self.bridge = bridge
        self.mappings = mappings
        self.mappingEnabled = mappingEnabled
        self.clipboardEnabled = clipboardEnabled
        self.scrollSensitivity = max(0.1, min(8, scrollSensitivity))
        self.invertScroll = invertScroll
        self.keyboardCapture = keyboardCapture
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var acceptsFirstResponder: Bool { true }

    func update(
        bridge: DisplayBridge,
        mappings: [KeyMapping],
        mappingEnabled: Bool,
        clipboardEnabled: Bool,
        scrollSensitivity: CGFloat,
        invertScroll: Bool,
        keyboardCapture: Bool
    ) {
        if self.bridge.frameSize != bridge.frameSize {
            cancelAllInput()
        }
        if self.keyboardCapture != keyboardCapture {
            // Changing capture while a key, mapped touch, IME composition or
            // pointer contact is held must leave Android in a clean state.
            // The next setting is applied only after these releases are sent.
            cancelAllInput()
        }
        if self.invertScroll != invertScroll {
            wheelRemainder = .zero
        }
        let wasKeyboardCapture = self.keyboardCapture
        self.bridge = bridge
        self.mappings = mappings
        self.mappingEnabled = mappingEnabled
        self.clipboardEnabled = clipboardEnabled
        self.scrollSensitivity = max(0.1, min(8, scrollSensitivity))
        self.invertScroll = invertScroll
        self.keyboardCapture = keyboardCapture
        if !wasKeyboardCapture, keyboardCapture {
            window?.makeFirstResponder(self)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if keyboardCapture { window?.makeFirstResponder(self) }
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        sendTouch(id: 0, x: point.x, y: point.y, pressure: 1)
    }

    override func mouseDragged(with event: NSEvent) {
        guard activeTouches[0] != nil, let point = guestPoint(for: event.locationInWindow) else { return }
        sendTouch(id: 0, x: point.x, y: point.y, pressure: 1)
    }

    override func mouseUp(with event: NSEvent) {
        let point = guestPoint(for: event.locationInWindow) ?? activeTouches[0].map { ($0.x, $0.y) }
        guard let point else { return }
        sendTouch(id: 0, x: point.0, y: point.1, pressure: 0)
    }

    override func rightMouseDown(with event: NSEvent) {
        if keyboardCapture { window?.makeFirstResponder(self) }
        guard let point = guestPoint(for: event.locationInWindow) else { return }
        sendTouch(id: 1, x: point.x, y: point.y, pressure: 1)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard activeTouches[1] != nil, let point = guestPoint(for: event.locationInWindow) else { return }
        sendTouch(id: 1, x: point.x, y: point.y, pressure: 1)
    }

    override func rightMouseUp(with event: NSEvent) {
        let point = guestPoint(for: event.locationInWindow) ?? activeTouches[1].map { ($0.x, $0.y) }
        guard let point else { return }
        sendTouch(id: 1, x: point.0, y: point.1, pressure: 0)
    }

    override func scrollWheel(with event: NSEvent) {
        guard activeTouches.isEmpty, let point = guestPoint(for: event.locationInWindow) else { return }
        let scale = (event.hasPreciseScrollingDeltas ? 2.0 : 120.0) * scrollSensitivity
        let direction: CGFloat = invertScroll ? -1 : 1
        // Apply inversion before accumulating fractional deltas so the
        // remainder cannot retain a sign from the previous preference.
        wheelRemainder.x += event.scrollingDeltaX * scale * direction
        wheelRemainder.y += event.scrollingDeltaY * scale * direction
        let dx = Int(wheelRemainder.x.rounded(.towardZero)), dy = Int(wheelRemainder.y.rounded(.towardZero))
        guard dx != 0 || dy != 0 else { return }
        wheelRemainder.x -= CGFloat(dx); wheelRemainder.y -= CGFloat(dy)
        bridge.scroll(x: point.x, y: point.y, dx: dx, dy: dy)
    }

    override func magnify(with event: NSEvent) {
        guard let center = guestPoint(for: event.locationInWindow) else { return }
        if keyboardCapture { window?.makeFirstResponder(self) }
        if !pinchActive {
            pinchActive = true
            pinchRadius = max(48, min(240, min(bounds.width, bounds.height) * 0.08))
        }
        // Two contacts keep Android's native gesture recognizers in the loop;
        // this is preferable to translating a trackpad pinch into a private
        // command that apps cannot observe.
        let delta = max(-0.35, min(0.35, event.magnification))
        pinchRadius = max(32, min(320, pinchRadius * (1 + delta)))
        let scale = bridge.frameSize.width > 0 ? bounds.width / bridge.frameSize.width : 1
        let guestRadius = max(12, Int((pinchRadius / max(scale, 0.01)).rounded()))
        let left = TouchPoint(identifier: 90, x: max(0, center.x - guestRadius), y: center.y, pressure: 1)
        let right = TouchPoint(identifier: 91, x: min(Int(bridge.frameSize.width) - 1, center.x + guestRadius), y: center.y, pressure: 1)
        sendTouch(left)
        sendTouch(right)
        if event.phase == .ended || event.phase == .cancelled {
            sendTouch(TouchPoint(identifier: 90, x: left.x, y: left.y, pressure: 0))
            sendTouch(TouchPoint(identifier: 91, x: right.x, y: right.y, pressure: 0))
            pinchActive = false
        }
    }

    override func keyDown(with event: NSEvent) {
        guard keyboardCapture else {
            super.keyDown(with: event)
            return
        }
        if event.modifierFlags.contains(.command) { super.keyDown(with: event); return }
        if mappingEnabled, let mapping = mapping(for: event) {
            guard !event.isARepeat, let point = mappingPoint(mapping.mapping) else { return }
            let slot = 100 + mapping.index
            let touch = TouchPoint(identifier: slot, x: point.x, y: point.y, pressure: 1)
            mappedKeys[event.keyCode] = (slot: slot, point: touch)
            sendTouch(touch)
            return
        }
        if event.keyCode == 53 {
            if hasMarkedText() { marked = NSAttributedString(string: ""); textKeys.insert(event.keyCode); return }
            bridge.systemKey("GoBack")
            textKeys.insert(event.keyCode)
            return
        }
        let printable = event.characters?.unicodeScalars.contains { $0.value >= 0x20 && $0.value < 0xf700 && $0.value != 0x7f } ?? false
        if !event.modifierFlags.contains(.control) && (printable || hasMarkedText()) {
            textKeys.insert(event.keyCode)
            interpretKeyEvents([event])
            return
        }
        bridge.key(code: Int(event.keyCode), type: .keydown, codeType: .mac)
    }

    override func keyUp(with event: NSEvent) {
        guard keyboardCapture else {
            super.keyUp(with: event)
            return
        }
        if textKeys.remove(event.keyCode) != nil || event.modifierFlags.contains(.command) { return }
        if let mapped = mappedKeys.removeValue(forKey: event.keyCode) {
            sendTouch(
                TouchPoint(
                    identifier: mapped.slot,
                    x: mapped.point.x,
                    y: mapped.point.y,
                    pressure: 0
                )
            )
            return
        }
        bridge.key(code: Int(event.keyCode), type: .keyup, codeType: .mac)
    }

    override func flagsChanged(with event: NSEvent) {
        guard keyboardCapture else {
            super.flagsChanged(with: event)
            return
        }
        guard [56, 60, 59, 62, 58, 61].contains(event.keyCode) else { return }
        let down = !modifierKeys.contains(event.keyCode)
        if down { modifierKeys.insert(event.keyCode) } else { modifierKeys.remove(event.keyCode) }
        bridge.key(code: Int(event.keyCode), type: down ? .keydown : .keyup, codeType: .mac)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard keyboardCapture else { return super.performKeyEquivalent(with: event) }
        guard event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "v": paste(nil); return true
        case "c": copy(nil); return true
        case "x": cut(nil); return true
        case "a": selectAll(nil); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(paste(_:)), with: sender); return }
        guard clipboardEnabled, let value = NSPasteboard.general.string(forType: .string) else { NSSound.beep(); return }
        bridge.setClipboard(value); bridge.text(value)
    }

    @objc func copy(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(copy(_:)), with: sender); return }
        guard clipboardEnabled else { NSSound.beep(); return }
        bridge.key(code: 59, type: .keydown)
        bridge.key(code: 8, type: .keypress)
        bridge.key(code: 59, type: .keyup)
        bridge.requestClipboard()
    }

    @objc func cut(_ sender: Any?) {
        guard keyboardCapture else { nextResponder?.tryToPerform(#selector(cut(_:)), with: sender); return }
        guard clipboardEnabled else { NSSound.beep(); return }
        bridge.key(code: 59, type: .keydown); bridge.key(code: 7, type: .keypress); bridge.key(code: 59, type: .keyup)
        bridge.requestClipboard()
    }
    @objc override func selectAll(_ sender: Any?) {
        guard keyboardCapture else { super.selectAll(sender); return }
        bridge.key(code: 59, type: .keydown); bridge.key(code: 0, type: .keypress); bridge.key(code: 59, type: .keyup)
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        marked = NSAttributedString(string: "")
        guard keyboardCapture else { return }
        if !value.isEmpty { bridge.text(value) }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard keyboardCapture else {
            marked = NSAttributedString(string: "")
            return
        }
        marked = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
    }
    func unmarkText() {
        if keyboardCapture, marked.length > 0 { bridge.text(marked.string) }
        marked = NSAttributedString(string: "")
    }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { marked.length > 0 ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { 0 }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = convert(NSRect(x: bounds.midX, y: 24, width: 1, height: 20), to: nil)
        return window?.convertToScreen(rect) ?? .zero
    }
    override func doCommand(by selector: Selector) {
        guard keyboardCapture else {
            super.doCommand(by: selector)
            return
        }
        let code: Int?
        switch NSStringFromSelector(selector) {
        case "deleteBackward:": code = 51
        case "insertNewline:": code = 36
        case "insertTab:": code = 48
        case "moveLeft:": code = 123
        case "moveRight:": code = 124
        case "moveUp:": code = 126
        case "moveDown:": code = 125
        default: code = nil
        }
        if let code { bridge.key(code: code) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver); self.windowObserver = nil }
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver); self.resizeObserver = nil }
        if let window {
            windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelAllInput() }
            }
            resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelAllInput() }
            }
            if keyboardCapture { window.makeFirstResponder(self) }
        } else {
            cancelAllInput()
        }
    }

    deinit {
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
    }

    override func resignFirstResponder() -> Bool {
        cancelAllInput()
        return super.resignFirstResponder()
    }

    override func viewWillStartLiveResize() {
        cancelAllInput()
        super.viewWillStartLiveResize()
    }

    private func sendTouch(_ point: TouchPoint) {
        sendTouch(id: point.identifier, x: point.x, y: point.y, pressure: point.pressure)
    }

    private func sendTouch(id: Int, x: Int, y: Int, pressure: Int) {
        let point = TouchPoint(identifier: id, x: x, y: y, pressure: pressure)
        if pressure > 0 {
            activeTouches[id] = point
        } else {
            activeTouches.removeValue(forKey: id)
        }

        // Include every live contact so a drag and a skill press can coexist,
        // while retaining the just-released contact long enough for Android to
        // close its slot.
        var points = activeTouches.values.sorted { $0.identifier < $1.identifier }
        if pressure == 0 {
            points.append(point)
        }
        bridge.touch(points)
    }

    private func cancelAllInput() {
        for key in modifierKeys { bridge.key(code: Int(key), type: .keyup) }
        modifierKeys.removeAll(); textKeys.removeAll(); marked = NSAttributedString(string: "")
        pinchActive = false
        let active = activeTouches.values.sorted { $0.identifier < $1.identifier }
        let mapped = mappedKeys.values.map(\.point).sorted { $0.identifier < $1.identifier }
        activeTouches.removeAll()
        mappedKeys.removeAll()
        var released = Set<Int>()
        for point in active + mapped where released.insert(point.identifier).inserted {
            sendTouch(id: point.identifier, x: point.x, y: point.y, pressure: 0)
        }
    }

    private func mapping(for event: NSEvent) -> (index: Int, mapping: KeyMapping)? {
        let eventKey = (event.charactersIgnoringModifiers ?? event.characters ?? "").lowercased()
        guard !eventKey.isEmpty else { return nil }
        guard let index = mappings.firstIndex(where: { $0.key.lowercased() == eventKey }) else { return nil }
        return (index, mappings[index])
    }

    private func mappingPoint(_ mapping: KeyMapping) -> (x: Int, y: Int)? {
        let size = bridge.frameSize
        guard size.width > 0, size.height > 0 else { return nil }
        // KeyMapping stores normalized coordinates when both values are in
        // [0,1]; values outside that range are explicit guest pixels. This
        // avoids conflating a 50-pixel skill button with a 50-percent button.
        let x = mapping.x >= 0 && mapping.x <= 1 ? mapping.x * size.width : mapping.x
        let y = mapping.y >= 0 && mapping.y <= 1 ? mapping.y * size.height : mapping.y
        return (
            max(0, min(Int(size.width) - 1, Int(x.rounded()))),
            max(0, min(Int(size.height) - 1, Int(y.rounded())))
        )
    }

    private func guestPoint(for windowPoint: NSPoint) -> (x: Int, y: Int)? {
        let local = convert(windowPoint, from: nil)
        let topLeft = CGPoint(x: local.x, y: bounds.height - local.y)
        let guest = bridge.frameSize
        guard guest.width > 0, guest.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }

        let scale = min(bounds.width / guest.width, bounds.height / guest.height)
        guard scale > 0 else { return nil }
        let contentWidth = guest.width * scale
        let contentHeight = guest.height * scale
        let origin = CGPoint(
            x: (bounds.width - contentWidth) / 2,
            y: (bounds.height - contentHeight) / 2
        )
        guard topLeft.x >= origin.x,
              topLeft.y >= origin.y,
              topLeft.x < origin.x + contentWidth,
              topLeft.y < origin.y + contentHeight else { return nil }
        let x = (topLeft.x - origin.x) / scale
        let y = (topLeft.y - origin.y) / scale
        return (
            max(0, min(Int(guest.width) - 1, Int(x.rounded()))),
            max(0, min(Int(guest.height) - 1, Int(y.rounded())))
        )
    }
}
