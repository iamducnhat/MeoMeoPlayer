import Foundation
import EmulatorCore

/// Owns the Core gamepad mapping state and forwards the resulting existing
/// control events to the active Android display planner. The sink is kept at
/// the `ControlInputEvent` boundary so the display can continue to use its
/// contact coordinator, admission checks, bridge delivery and macro recorder.
@MainActor
public final class GameControllerInputDispatcher {
    public typealias ControlEventHandler = @MainActor (ControlInputEvent) -> Void
    public typealias FailureHandler = @MainActor (Error) -> Void

    private var planner: GamepadInputPlanner
    private let onControlEvent: ControlEventHandler
    private let onFailure: FailureHandler?
    private var adapter: GameControllerInputAdapter?
    private var inputEnabled = false

    public init(
        controlProfile: ControlProfile,
        gamepadProfile: GamepadControlProfile,
        onControlEvent: @escaping ControlEventHandler,
        onFailure: FailureHandler? = nil
    ) throws {
        self.planner = try GamepadInputPlanner(
            controlProfile: controlProfile,
            gamepadProfile: gamepadProfile
        )
        self.onControlEvent = onControlEvent
        self.onFailure = onFailure
        self.adapter = nil
        self.adapter = GameControllerInputAdapter { [weak self] event in
            self?.receive(event)
        }
    }

    public func start() {
        inputEnabled = false
        adapter?.start()
    }

    public func stop() {
        adapter?.stop()
        inputEnabled = false
    }

    public func focusGained() {
        inputEnabled = true
        adapter?.focusGained()
    }

    public func focusLost() {
        adapter?.focusLost()
        inputEnabled = false
    }

    public func profileChanged() {
        adapter?.profileChanged()
        inputEnabled = false
    }

    /// Exposed for deterministic synthetic probes and direct tests. Physical
    /// hardware is not required to validate mapping transitions.
    public func receive(
        _ event: GamepadInputEvent,
        at _: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        switch event {
        case .focusGained:
            inputEnabled = true
        case .focusLost, .stopped, .profileChanged:
            // These events must pass through while the gate is still open so
            // held controls can release synchronously before input closes.
            break
        case .disconnected:
            // A disconnect can arrive after focus loss; allow it to clear any
            // stale ownership before the next focus generation.
            break
        case .connected, .buttonChanged, .axisChanged, .axisFrame:
            guard inputEnabled else { return }
        }
        let plan = planner.step(event)
        if let failure = plan.failure {
            onFailure?(failure)
        } else {
            for controlEvent in plan.events {
                onControlEvent(controlEvent)
            }
        }
        switch event {
        case .focusLost, .stopped, .profileChanged:
            inputEnabled = false
        default:
            break
        }
    }
}
