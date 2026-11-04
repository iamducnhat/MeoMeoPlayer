import Foundation
import GameController
import EmulatorCore

/// Produces the typed EmulatorCore gamepad stream from Apple's
/// `GameController` profiles. This class has no guest/bridge knowledge; its
/// only output is semantic button and stick input for the host control plane.
@MainActor
public final class GameControllerInputAdapter {
    public typealias EventHandler = @MainActor (GamepadInputEvent) -> Void

    private let onEvent: EventHandler
    private var observers: [NSObjectProtocol] = []
    private var controllers: [ObjectIdentifier: (controller: GCController, deviceID: UUID)] = [:]
    private var deviceIDs: [ObjectIdentifier: UUID] = [:]
    /// The adapter owns the controller's callback queue only while it has
    /// installed its handlers. Restore the previous queue when the bounded
    /// attachment ends so another GameController consumer is not surprised.
    private var previousHandlerQueues: [ObjectIdentifier: DispatchQueue] = [:]
    private var axisCoalescer = GamepadAxisFrameCoalescer()
    private var flushScheduled = false
    private var flushScheduledGeneration: UInt64?
    /// A callback is delivered only in the generation in which it was
    /// accepted. Focus, profile, and stop boundaries advance this token so a
    /// value callback already queued on the main handler queue cannot enter a
    /// later player session.
    private var inputGeneration: UInt64 = 0
    private var isRunning = false
    private var isInputActive = false

    public init(onEvent: @escaping EventHandler) {
        self.onEvent = onEvent
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: .GCControllerDidConnect,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let controller = notification.object as? GCController else { return }
                MainActor.assumeIsolated {
                    self?.attach(controller)
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: .GCControllerDidDisconnect,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let controller = notification.object as? GCController else { return }
                MainActor.assumeIsolated {
                    self?.detach(controller)
                }
            }
        )

        advanceInputGeneration()
        for controller in GCController.controllers() {
            attach(controller)
        }
    }

    public func stop() {
        guard isRunning else { return }
        flushPendingAxes(expectedGeneration: inputGeneration)
        isRunning = false
        isInputActive = false
        advanceInputGeneration()
        for (objectID, entry) in controllers {
            clearHandlers(for: entry.controller)
            restoreHandlerQueue(for: entry.controller, objectID: objectID)
        }
        controllers.removeAll(keepingCapacity: true)
        deviceIDs.removeAll(keepingCapacity: true)
        onEvent(.stopped)
        removeObservers()
    }

    /// Opens a new focused input generation. Controller connection
    /// notifications may happen before the player window is focused, so the
    /// adapter enumerates controllers already present only after this
    /// explicit boundary has reopened input.
    public func focusGained() {
        guard isRunning, !isInputActive else { return }
        advanceInputGeneration()
        isInputActive = true
        onEvent(.focusGained(deviceID: nil))
        for entry in controllers.values.sorted(by: { $0.deviceID.uuidString < $1.deviceID.uuidString }) {
            bindController(entry.controller, deviceID: entry.deviceID)
            emitConnected(controller: entry.controller, deviceID: entry.deviceID)
        }
    }

    /// Called by the player surface when it loses focus. The event lets the
    /// Core planner release held buttons and stick contacts synchronously.
    public func focusLost() {
        guard isRunning, isInputActive else { return }
        flushPendingAxes(expectedGeneration: inputGeneration)
        isInputActive = false
        advanceInputGeneration()
        onEvent(.focusLost(deviceID: nil))
    }

    /// Called before replacing the active gamepad profile. The old planner can
    /// release all physical ownership before the caller constructs a new one.
    public func profileChanged() {
        guard isRunning else { return }
        flushPendingAxes(expectedGeneration: inputGeneration)
        isInputActive = false
        advanceInputGeneration()
        onEvent(.profileChanged)
    }

    private func attach(_ controller: GCController) {
        guard isRunning else { return }
        let objectID = ObjectIdentifier(controller)
        guard controllers[objectID] == nil else { return }

        let deviceID = deviceIDs[objectID] ?? UUID()
        deviceIDs[objectID] = deviceID
        guard controller.extendedGamepad != nil || controller.microGamepad != nil else {
            return
        }
        controllers[objectID] = (controller, deviceID)
        previousHandlerQueues[objectID] = controller.handlerQueue
        // GameController documents this queue as the dispatch target for all
        // value handlers. Keeping it on main lets the @MainActor lifecycle
        // boundary and the physical callback share one serialized order;
        // there is no extra Task hop that could cross a focus generation.
        controller.handlerQueue = .main

        bindController(controller, deviceID: deviceID)
        if isInputActive {
            emitConnected(controller: controller, deviceID: deviceID)
        }
    }

    private func detach(_ controller: GCController) {
        let objectID = ObjectIdentifier(controller)
        guard let entry = controllers.removeValue(forKey: objectID) else { return }
        deviceIDs.removeValue(forKey: objectID)
        flushPendingAxes(for: entry.deviceID)
        clearHandlers(for: controller)
        restoreHandlerQueue(for: controller, objectID: objectID)
        axisCoalescer.reset(deviceID: entry.deviceID)
        guard isRunning else { return }
        onEvent(.disconnected(deviceID: entry.deviceID))

        // The Core planner intentionally owns one controller at a time. If a
        // second controller was already present while the first one owned the
        // session, promote it after the disconnect so reconnecting hardware
        // does not leave the player permanently without a physical input
        // source.
        if isInputActive,
           let successor = controllers.values.sorted(by: { $0.deviceID.uuidString < $1.deviceID.uuidString }).first {
            onEvent(.connected(GamepadDevice(
                id: successor.deviceID,
                name: successor.controller.vendorName ?? successor.controller.productCategory
            )))
        }
    }

    private func emitConnected(controller: GCController, deviceID: UUID) {
        onEvent(.connected(GamepadDevice(
            id: deviceID,
            name: controller.vendorName ?? controller.productCategory
        )))
    }

    private func bindController(_ controller: GCController, deviceID: UUID) {
        if let gamepad = controller.extendedGamepad {
            bindExtended(gamepad, deviceID: deviceID)
        } else if let gamepad = controller.microGamepad {
            bindMicro(gamepad, deviceID: deviceID)
        }
    }

    private func bindExtended(_ gamepad: GCExtendedGamepad, deviceID: UUID) {
        bindButton(gamepad.buttonA, button: .a, deviceID: deviceID)
        bindButton(gamepad.buttonB, button: .b, deviceID: deviceID)
        bindButton(gamepad.buttonX, button: .x, deviceID: deviceID)
        bindButton(gamepad.buttonY, button: .y, deviceID: deviceID)
        bindButton(gamepad.leftShoulder, button: .leftShoulder, deviceID: deviceID)
        bindButton(gamepad.rightShoulder, button: .rightShoulder, deviceID: deviceID)
        bindButton(gamepad.leftTrigger, button: .leftTrigger, deviceID: deviceID)
        bindButton(gamepad.rightTrigger, button: .rightTrigger, deviceID: deviceID)
        if let left = gamepad.leftThumbstickButton {
            bindButton(left, button: .leftThumbstick, deviceID: deviceID)
        }
        if let right = gamepad.rightThumbstickButton {
            bindButton(right, button: .rightThumbstick, deviceID: deviceID)
        }
        bindButton(gamepad.dpad.up, button: .dpadUp, deviceID: deviceID)
        bindButton(gamepad.dpad.down, button: .dpadDown, deviceID: deviceID)
        bindButton(gamepad.dpad.left, button: .dpadLeft, deviceID: deviceID)
        bindButton(gamepad.dpad.right, button: .dpadRight, deviceID: deviceID)
        bindButton(gamepad.buttonMenu, button: .menu, deviceID: deviceID)
        if let options = gamepad.buttonOptions {
            bindButton(options, button: .options, deviceID: deviceID)
        }
        if let home = gamepad.buttonHome {
            bindButton(home, button: .home, deviceID: deviceID)
        }

        bindStick(gamepad.leftThumbstick, stick: .left, deviceID: deviceID)
        bindStick(gamepad.rightThumbstick, stick: .right, deviceID: deviceID)
    }

    private func bindMicro(_ gamepad: GCMicroGamepad, deviceID: UUID) {
        bindButton(gamepad.buttonA, button: .a, deviceID: deviceID)
        bindButton(gamepad.buttonX, button: .x, deviceID: deviceID)
        bindButton(gamepad.dpad.up, button: .dpadUp, deviceID: deviceID)
        bindButton(gamepad.dpad.down, button: .dpadDown, deviceID: deviceID)
        bindButton(gamepad.dpad.left, button: .dpadLeft, deviceID: deviceID)
        bindButton(gamepad.dpad.right, button: .dpadRight, deviceID: deviceID)
        bindButton(gamepad.buttonMenu, button: .menu, deviceID: deviceID)
    }

    private func bindButton(
        _ input: GCControllerButtonInput,
        button: GamepadButton,
        deviceID: UUID
    ) {
        // Capture the generation when the handler is installed. A physical
        // value callback may already be queued on GameController's main
        // handler queue when focus is lost; reading the adapter's *current*
        // generation inside that callback would incorrectly admit it after a
        // later focusGained. focusGained rebinds every handler with its fresh
        // token.
        let bindingGeneration = inputGeneration
        input.valueChangedHandler = { [weak self] _, _, pressed in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.emitButton(
                    deviceID: deviceID,
                    button: button,
                    pressed: pressed,
                    generation: bindingGeneration
                )
            }
        }
    }

    private func bindStick(
        _ input: GCControllerDirectionPad,
        stick: GamepadStick,
        deviceID: UUID
    ) {
        let bindingGeneration = inputGeneration
        input.valueChangedHandler = { [weak self] _, xValue, yValue in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.emitAxis(
                    deviceID: deviceID,
                    axis: stick.axes.x,
                    value: Double(xValue),
                    generation: bindingGeneration
                )
                self.emitAxis(
                    deviceID: deviceID,
                    axis: stick.axes.y,
                    value: Double(yValue),
                    generation: bindingGeneration
                )
            }
        }
    }

    private func emitButton(
        deviceID: UUID,
        button: GamepadButton,
        pressed: Bool,
        generation: UInt64
    ) {
        guard generation == inputGeneration,
              isRunning, isInputActive,
              controllers.values.contains(where: { $0.deviceID == deviceID }) else { return }
        onEvent(.buttonChanged(deviceID: deviceID, button: button, pressed: pressed))
    }

    private func emitAxis(
        deviceID: UUID,
        axis: GamepadAxis,
        value: Double,
        generation: UInt64
    ) {
        guard generation == inputGeneration,
              isRunning, isInputActive,
              controllers.values.contains(where: { $0.deviceID == deviceID }) else { return }
        axisCoalescer.append(deviceID: deviceID, axis: axis, value: value)
        scheduleAxisFlush(generation: generation)
    }

    private func scheduleAxisFlush(generation: UInt64) {
        if flushScheduled, flushScheduledGeneration == generation { return }
        flushScheduled = true
        flushScheduledGeneration = generation
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.flushScheduledGeneration == generation else { return }
            self.flushScheduled = false
            self.flushScheduledGeneration = nil
            guard self.inputGeneration == generation else { return }
            self.flushPendingAxes(expectedGeneration: generation)
        }
    }

    private func flushPendingAxes(
        for deviceID: UUID? = nil,
        expectedGeneration: UInt64? = nil
    ) {
        guard expectedGeneration == nil || expectedGeneration == inputGeneration else { return }
        let events: [GamepadInputEvent]
        if let deviceID {
            events = axisCoalescer.flush(deviceID: deviceID).map { [$0] } ?? []
        } else {
            events = axisCoalescer.flushAll()
        }
        for event in events { onEvent(event) }
    }

    private func advanceInputGeneration() {
        inputGeneration &+= 1
        axisCoalescer.reset()
        // A previously queued main-queue flush carries its own generation and
        // will return without touching a newer session. Clearing these fields
        // also permits the new session to schedule its first frame promptly.
        flushScheduled = false
        flushScheduledGeneration = nil
    }

    private func clearHandlers(for controller: GCController) {
        controller.extendedGamepad?.valueChangedHandler = nil
        controller.microGamepad?.valueChangedHandler = nil

        if let gamepad = controller.extendedGamepad {
            clearButtonHandlers(gamepad)
        } else if let gamepad = controller.microGamepad {
            clearButtonHandlers(gamepad)
        }
    }

    private func restoreHandlerQueue(for controller: GCController, objectID: ObjectIdentifier) {
        if let previous = previousHandlerQueues.removeValue(forKey: objectID) {
            controller.handlerQueue = previous
        }
    }

    private func clearButtonHandlers(_ gamepad: GCExtendedGamepad) {
        gamepad.buttonA.valueChangedHandler = nil
        gamepad.buttonB.valueChangedHandler = nil
        gamepad.buttonX.valueChangedHandler = nil
        gamepad.buttonY.valueChangedHandler = nil
        gamepad.leftShoulder.valueChangedHandler = nil
        gamepad.rightShoulder.valueChangedHandler = nil
        gamepad.leftTrigger.valueChangedHandler = nil
        gamepad.rightTrigger.valueChangedHandler = nil
        gamepad.leftThumbstickButton?.valueChangedHandler = nil
        gamepad.rightThumbstickButton?.valueChangedHandler = nil
        gamepad.dpad.up.valueChangedHandler = nil
        gamepad.dpad.down.valueChangedHandler = nil
        gamepad.dpad.left.valueChangedHandler = nil
        gamepad.dpad.right.valueChangedHandler = nil
        gamepad.buttonMenu.valueChangedHandler = nil
        gamepad.buttonOptions?.valueChangedHandler = nil
        gamepad.buttonHome?.valueChangedHandler = nil
        gamepad.leftThumbstick.valueChangedHandler = nil
        gamepad.rightThumbstick.valueChangedHandler = nil
    }

    private func clearButtonHandlers(_ gamepad: GCMicroGamepad) {
        gamepad.buttonA.valueChangedHandler = nil
        gamepad.buttonX.valueChangedHandler = nil
        gamepad.dpad.up.valueChangedHandler = nil
        gamepad.dpad.down.valueChangedHandler = nil
        gamepad.dpad.left.valueChangedHandler = nil
        gamepad.dpad.right.valueChangedHandler = nil
        gamepad.buttonMenu.valueChangedHandler = nil
        gamepad.dpad.valueChangedHandler = nil
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll(keepingCapacity: true)
    }
}
