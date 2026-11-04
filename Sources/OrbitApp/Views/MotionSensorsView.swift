import Foundation
import SwiftUI
import EmulatorCore
import EmulatorPlatform

/// Native host controls for the bounded acceleration and gyroscope bridge.
/// The view owns only editable drafts and presentation state; the Android
/// service remains the source of truth for readings and command outcomes.
struct MotionSensorsView: View {
    @ObservedObject private var bridge: DisplayBridge
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSensor: MotionSensorKind = .acceleration
    @State private var accelerationDraft = MotionSensorDraft(x: 0, y: 0, z: 9.80665)
    @State private var gyroscopeDraft = MotionSensorDraft(x: 0, y: 0, z: 0)
    @State private var pulseDuration = 120
    @State private var pulseRate = 60.0
    @State private var pendingOperation: MotionSensorOperation?
    @State private var pendingSensor: MotionSensorKind?
    @State private var pendingRequestID: String?
    @State private var commandState: MotionSensorCommandState = .idle
    @State private var commandMessage: String?
    @State private var validationError: String?

    init(bridge: DisplayBridge) {
        self.bridge = bridge
    }

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                sensorSection
                if selectedSensor == .acceleration {
                    shakeSection
                }
                statusSection
            }
            .formStyle(.grouped)
            .navigationTitle("Motion Sensors")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .onChange(of: bridge.lastSensorResponse) { _, response in
                receive(response)
            }
            .onChange(of: bridge.status) { _, status in
                bridgeStatusChanged(status)
            }
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 600, idealHeight: 700)
    }

    private var connectionSection: some View {
        Section {
            LabeledContent("Android", value: bridgeStatusLabel)
            if let bridgeError = bridge.lastError, !bridgeError.isEmpty {
                ErrorBanner(message: bridgeError)
            }
            if !bridgeIsConnected {
                HStack(alignment: .top, spacing: 8) {
                    MeoIcon("warning", size: 15)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(bridgeAvailabilityMessage)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Connection")
        } footer: {
            Text("Connect to Android to read or change its motion sensors. Results appear below after Android responds.")
        }
    }

    private var sensorSection: some View {
        Section("Sensor value") {
            Picker("Sensor", selection: $selectedSensor) {
                Text("Acceleration").tag(MotionSensorKind.acceleration)
                Text("Gyroscope").tag(MotionSensorKind.gyroscope)
            }

            LabeledContent("Unit", value: selectedSensor.unit.rawValue)

            SensorAxisField(axis: "X", unit: selectedSensor.unit, value: xBinding)
            SensorAxisField(axis: "Y", unit: selectedSensor.unit, value: yBinding)
            SensorAxisField(axis: "Z", unit: selectedSensor.unit, value: zBinding)

            SectionCaption(text: axisDescription)

            HStack {
                Button {
                    readCurrent()
                } label: {
                    MeoLabel("Read current", icon: "arrow-clockwise")
                }
                .disabled(!canIssueCommand)
                .help("Read the current value from Android")

                Button {
                    applyCurrent()
                } label: {
                    MeoLabel("Apply", icon: "check-circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canIssueCommand)
                .help("Apply these values to Android")
            }

            Button {
                setToZero()
            } label: {
                MeoLabel("Set to zero", icon: "minus-circle")
            }
            .disabled(!canIssueCommand)

            SectionCaption(text: zeroDescription)
        }
    }

    private var shakeSection: some View {
        Section {
            Stepper(value: $pulseDuration, in: MotionSensorLimits.minimumPulseDurationMilliseconds...MotionSensorLimits.maximumPulseDurationMilliseconds) {
                LabeledContent("Duration", value: "\(pulseDuration) ms")
            }

            Stepper(value: $pulseRate, in: MotionSensorLimits.minimumRateHz...MotionSensorLimits.maximumRateHz, step: 1) {
                LabeledContent("Rate", value: "\(Int(pulseRate.rounded())) Hz")
            }

            Button {
                shake()
            } label: {
                MeoLabel("Shake acceleration", icon: "waveform")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canIssueCommand)

            SectionCaption(text: "Shake briefly changes acceleration, then restores the value read from Android. If that value cannot be read, Shake stops without changing it.")
        } header: {
            Text("Manual acceleration shake")
        } footer: {
            Text("Bounds: \(MotionSensorLimits.minimumPulseDurationMilliseconds)–\(MotionSensorLimits.maximumPulseDurationMilliseconds) ms and \(Int(MotionSensorLimits.minimumRateHz))–\(Int(MotionSensorLimits.maximumRateHz)) Hz.")
        }
    }

    private var statusSection: some View {
        Section {
            if let validationError {
                ErrorBanner(message: validationError, dismiss: { self.validationError = nil })
            }

            if let sensorError = bridge.lastSensorError {
                ErrorBanner(message: sensorError.localizedDescription)
            }

            if let commandMessage {
                HStack(alignment: .top, spacing: 8) {
                    if commandState == .waiting {
                        ProgressView().controlSize(.small)
                    } else {
                        MeoIcon(commandState == .failed ? "warning" : "check-circle", size: 15)
                            .foregroundStyle(commandState == .failed ? .orange : .secondary)
                            .accessibilityHidden(true)
                    }
                    Text(commandMessage)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }

            if let response = latestResponseForSelectedSensor {
                LabeledContent("Last result", value: responseStatusLabel(response))
                if let reading = response.reading {
                    LabeledContent("Returned value", value: vectorLabel(reading.vector, unit: reading.unit))
                }
                if !response.succeeded, let message = response.message, !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Status")
        } footer: {
            Text("Set to zero changes all three axes. For acceleration, this represents free fall.")
        }
    }

    private var bridgeIsConnected: Bool {
        bridge.status == "streaming" || bridge.status == "waiting for display orientation"
    }

    private var canIssueCommand: Bool {
        bridgeIsConnected && pendingOperation == nil
    }

    private var bridgeStatusLabel: String {
        switch bridge.status {
        case "streaming":
            return "Connected"
        case "waiting for display orientation":
            return "Connected; waiting for display orientation"
        case "starting", "connecting":
            return "Connecting"
        case "stopped":
            return "Stopped"
        case "exited":
            return "Exited"
        case "error":
            return "Unavailable"
        default:
            return bridge.status.isEmpty ? "Unavailable" : bridge.status.capitalized
        }
    }

    private var bridgeAvailabilityMessage: String {
        switch bridge.status {
        case "starting", "connecting":
            return "Waiting for Android to connect."
        case "stopped":
            return "Start the Android device before sending a sensor command."
        case "exited", "error":
            return "Android is disconnected. Reconnect the display or restart the device."
        default:
            return "Android is not ready to read or change sensors."
        }
    }

    private var axisDescription: String {
        "Read current fills these fields from Android. Edit the values, then choose Apply. X and Y lie in the device plane; Z is perpendicular to the screen. Each value must be a finite number within ±\(selectedSensor.maximumAbsoluteComponent) \(selectedSensor.unit.rawValue)."
    }

    private var zeroDescription: String {
        if selectedSensor == .acceleration {
            return "Zero acceleration means free fall. A resting device still measures gravity."
        }
        return "Set to zero applies 0, 0, 0 \(selectedSensor.unit.rawValue)."
    }

    private var latestResponseForSelectedSensor: MotionSensorBridgeResponse? {
        guard let response = bridge.lastSensorResponse, response.sensor == selectedSensor else { return nil }
        return response
    }

    private var currentDraft: MotionSensorDraft {
        selectedSensor == .acceleration ? accelerationDraft : gyroscopeDraft
    }

    private var xBinding: Binding<Double> { axisBinding(\.x) }
    private var yBinding: Binding<Double> { axisBinding(\.y) }
    private var zBinding: Binding<Double> { axisBinding(\.z) }

    private func axisBinding(_ keyPath: WritableKeyPath<MotionSensorDraft, Double>) -> Binding<Double> {
        Binding(
            get: { currentDraft[keyPath: keyPath] },
            set: { value in
                if selectedSensor == .acceleration {
                    accelerationDraft[keyPath: keyPath] = value
                } else {
                    gyroscopeDraft[keyPath: keyPath] = value
                }
            }
        )
    }

    private func readCurrent() {
        validationError = nil
        enqueue(
            operation: .get,
            sensor: selectedSensor,
            description: "Reading the current \(selectedSensor.title.lowercased()) value…"
        ) {
            bridge.getSensor(selectedSensor)
        }
    }

    private func applyCurrent() {
        guard let reading = makeReading() else { return }
        enqueue(
            operation: .set,
            sensor: reading.sensor,
            description: "Applying values…"
        ) {
            bridge.setSensor(reading)
        }
    }

    private func setToZero() {
        validationError = nil
        enqueue(
            operation: .set,
            sensor: selectedSensor,
            description: "Setting all axes to zero…"
        ) {
            bridge.resetSensor(selectedSensor)
        }
    }

    private func shake() {
        guard selectedSensor == .acceleration else { return }
        guard let reading = makeReading(),
              let pulse = try? MotionSensorShakePulse(
                  amplitude: reading.vector,
                  durationMilliseconds: pulseDuration,
                  rateHz: pulseRate
              ) else {
            if validationError == nil {
                validationError = "Check the shake values, rate, and duration against the displayed limits."
            }
            return
        }
        enqueue(
            operation: .shake,
            sensor: .acceleration,
            description: "Shaking, then restoring acceleration…"
        ) {
            bridge.shake(pulse)
        }
    }

    private func makeReading() -> MotionSensorReading? {
        validationError = nil
        guard currentDraft.x.isFinite, currentDraft.y.isFinite, currentDraft.z.isFinite else {
            validationError = "X, Y, and Z must be finite numbers."
            return nil
        }
        do {
            return try MotionSensorReading(
                sensor: selectedSensor,
                x: currentDraft.x,
                y: currentDraft.y,
                z: currentDraft.z
            )
        } catch let error as MotionSensorError {
            validationError = error.localizedDescription
        } catch {
            validationError = error.localizedDescription
        }
        return nil
    }

    private func enqueue(
        operation: MotionSensorOperation,
        sensor: MotionSensorKind,
        description: String,
        action: () -> Bool
    ) {
        validationError = nil
        guard bridgeIsConnected else {
            commandState = .unavailable
            commandMessage = bridgeAvailabilityMessage
            return
        }
        pendingOperation = operation
        pendingSensor = sensor
        commandState = .waiting
        commandMessage = description
        if !action() {
            pendingOperation = nil
            pendingSensor = nil
            pendingRequestID = nil
            commandState = .failed
            commandMessage = bridge.lastSensorError?.localizedDescription ?? "Could not send the sensor command."
        } else {
            pendingRequestID = bridge.lastEnqueuedSensorRequestID
        }
    }

    private func receive(_ response: MotionSensorBridgeResponse?) {
        guard let response,
              let pendingOperation,
              let pendingSensor,
              response.requestID == pendingRequestID,
              response.operation == pendingOperation,
              response.sensor == pendingSensor else {
            return
        }
        self.pendingOperation = nil
        self.pendingSensor = nil
        self.pendingRequestID = nil
        if response.succeeded {
            commandState = .succeeded
            commandMessage = response.message ?? "\(response.operation.title) completed."
            if let reading = response.reading {
                updateDraft(with: reading)
                switch response.operation {
                case .get:
                    commandMessage = "Read \(reading.sensor.title.lowercased()) from Android in \(reading.unit.rawValue)."
                case .shake:
                    commandMessage = "Shake finished. The previous \(reading.sensor.title.lowercased()) value was restored."
                case .set:
                    commandMessage = "Values applied to Android."
                }
            }
        } else {
            commandState = .failed
            if response.status == .cancelled {
                commandMessage = response.message.map { "Sensor command cancelled: \($0)" }
                    ?? "Sensor command cancelled."
            } else {
                let code = response.rpcCode.map { " (\($0))" } ?? ""
                commandMessage = response.message.map { "Sensor service failed\(code): \($0)" }
                    ?? "Sensor service failed\(code)."
            }
        }
    }

    private func updateDraft(with reading: MotionSensorReading) {
        let draft = MotionSensorDraft(
            x: reading.vector.x,
            y: reading.vector.y,
            z: reading.vector.z
        )
        if reading.sensor == .acceleration {
            accelerationDraft = draft
        } else {
            gyroscopeDraft = draft
        }
    }

    private func bridgeStatusChanged(_ status: String) {
        guard !["streaming", "waiting for display orientation"].contains(status), pendingOperation != nil else {
            return
        }
        pendingOperation = nil
        pendingSensor = nil
        pendingRequestID = nil
        commandState = .unavailable
        commandMessage = bridgeAvailabilityMessage
    }

    private func responseStatusLabel(_ response: MotionSensorBridgeResponse) -> String {
        let status: String
        switch response.status {
        case .ok:
            status = "OK"
        case .cancelled:
            status = "Cancelled"
        case .error:
            status = "Error"
        }
        if let rpcCode = response.rpcCode, !rpcCode.isEmpty {
            return "\(status) (\(rpcCode))"
        }
        return status
    }

    private func vectorLabel(_ vector: MotionSensorVector, unit: MotionSensorUnit) -> String {
        let values = vector.components.map { String(format: "%.4g", $0) }.joined(separator: ", ")
        return "[\(values)] \(unit.rawValue)"
    }
}

private struct MotionSensorDraft: Equatable {
    var x: Double
    var y: Double
    var z: Double
}

private struct SensorAxisField: View {
    let axis: String
    let unit: MotionSensorUnit
    @Binding var value: Double

    var body: some View {
        LabeledContent(axis) {
            HStack(spacing: 8) {
                TextField(axis, value: $value, format: .number.precision(.fractionLength(4)))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 140)
                    .accessibilityLabel("\(axis) axis (\(unit.rawValue))")
                Text(unit.rawValue)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 55, alignment: .leading)
            }
        }
    }
}

private enum MotionSensorCommandState: Equatable {
    case idle
    case waiting
    case succeeded
    case failed
    case unavailable
}

private extension MotionSensorKind {
    var title: String {
        switch self {
        case .acceleration:
            return "Acceleration"
        case .gyroscope:
            return "Gyroscope"
        }
    }
}

private extension MotionSensorOperation {
    var title: String {
        switch self {
        case .set:
            return "Sensor update"
        case .get:
            return "Sensor read"
        case .shake:
            return "Shake"
        }
    }
}
