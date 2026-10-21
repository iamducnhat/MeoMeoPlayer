import AppKit
import Foundation
import SwiftUI
import EmulatorCore

/// Keys for controls that belong to one device profile but are not part of
/// the boot-time `DeviceConfiguration` schema. Keeping them in the existing
/// typed JSON map lets older profiles load with sensible defaults and keeps
/// the settings editor forward-compatible with the input bridge.
enum MeoInputPreferences {
    static let scrollSensitivityKey = "meomeo.input.scrollSensitivity"
    static let scrollDirectionKey = "meomeo.input.scrollDirection"
    static let keyboardCaptureKey = "meomeo.input.keyboardCapture"

    static func scrollSensitivityValue(_ advanced: [String: JSONValue]) -> Double {
        guard case .number(let value) = advanced[scrollSensitivityKey], value.isFinite else { return 1 }
        return min(8, max(0.1, value))
    }

    static func scrollSensitivity(_ advanced: [String: JSONValue]) -> CGFloat {
        CGFloat(scrollSensitivityValue(advanced))
    }

    static func scrollDirection(_ advanced: [String: JSONValue]) -> ScrollDirection {
        guard case .string(let value) = advanced[scrollDirectionKey], let direction = ScrollDirection(rawValue: value) else {
            return .natural
        }
        return direction
    }

    static func keyboardCapture(_ advanced: [String: JSONValue]) -> Bool {
        guard case .bool(let value) = advanced[keyboardCaptureKey] else { return true }
        return value
    }

    static func setScrollSensitivity(_ value: Double, in advanced: inout [String: JSONValue]) {
        advanced[scrollSensitivityKey] = .number(min(8, max(0.1, value)))
    }

    static func setScrollDirection(_ value: ScrollDirection, in advanced: inout [String: JSONValue]) {
        advanced[scrollDirectionKey] = .string(value.rawValue)
    }

    static func setKeyboardCapture(_ value: Bool, in advanced: inout [String: JSONValue]) {
        advanced[keyboardCaptureKey] = .bool(value)
    }
}

enum ScrollDirection: String, CaseIterable, Identifiable {
    case natural
    case inverted

    var id: String { rawValue }
    var title: String {
        switch self {
        case .natural: return "Natural"
        case .inverted: return "Inverted"
        }
    }
}

struct ControlsSettingsView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if let device = model.device(id) {
                ControlsSettingsContent(id: id, original: device, storeBaseURL: model.store.baseURL)
                    .environmentObject(model)
            } else {
                EmptyState(
                    symbol: "keyboard",
                    title: "Device unavailable",
                    message: "This device was removed from the library."
                )
            }
        }
        .frame(minWidth: 640, idealWidth: 700, minHeight: 540, idealHeight: 600)
    }
}

private struct ControlsSettingsContent: View {
    let id: UUID
    let original: DeviceInstance
    @State private var draft: DeviceInstance
    @StateObject private var profileStore: ControlProfilesStore
    @State private var error: String?
    @State private var showingEditor = false
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    init(id: UUID, original: DeviceInstance, storeBaseURL: URL? = nil) {
        self.id = id
        self.original = original
        _draft = State(initialValue: original)
        _profileStore = StateObject(wrappedValue: ControlProfilesStore(deviceID: id, baseURL: storeBaseURL ?? DeviceStore().baseURL))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error {
                    ErrorBanner(message: error, dismiss: { self.error = nil })
                        .padding([.horizontal, .top])
                }
                Form {
                    Section {
                        Picker("Scroll direction", selection: scrollDirectionBinding) {
                            ForEach(ScrollDirection.allCases) { direction in
                                Text(direction.title).tag(direction)
                            }
                        }

                        HStack(spacing: 12) {
                            Text("Scroll sensitivity")
                            Slider(value: scrollSensitivityBinding, in: 0.25...4, step: 0.25)
                                .frame(maxWidth: 260)
                            Text(String(format: "%.2g×", scrollSensitivityBinding.wrappedValue))
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 38, alignment: .trailing)
                        }

                        Toggle("Capture keyboard input in the player", isOn: keyboardCaptureBinding)
                        Toggle("Use keyboard mappings in the player", isOn: $draft.configuration.keyMappingEnabled)

                        SectionCaption(text: "Natural follows the Mac's scroll direction; Inverted reverses it. Keyboard capture sends typing and Escape to Android while keeping Command shortcuts available to macOS. Mappings use the saved touch coordinates.")
                    } header: {
                        Text("Input")
                    }

                    Section {
                        ControlsGestureRow(
                            icon: "arrow-line-down",
                            title: "Mouse wheel and trackpad scroll",
                            detail: "Scroll over the Android display. Sensitivity and direction settings apply to this device."
                        )
                        ControlsGestureRow(
                            icon: "cursor-click",
                            title: "Right-click drag",
                            detail: "Adds a second finger for two-finger gestures and game controls."
                        )
                        ControlsGestureRow(
                            icon: "hand",
                            title: "Trackpad pinch",
                            detail: "Pinch on the trackpad to pinch in Android."
                        )
                        ControlsGestureRow(
                            icon: "keyboard",
                            title: "Option-drag",
                            detail: "Hold Option while dragging for a one-finger drag. Use right-click drag for a second finger."
                        )
                    } header: {
                        Text("Gestures")
                    } footer: {
                        Text("Android handles the pinch gesture.")
                    }

                    Section {
                        HStack(spacing: 8) {
                            Button {
                                model.sendKey(id, 4)
                            } label: {
                                MeoLabel("Back", icon: "caret-left", iconSize: 14)
                            }
                            .disabled(model.phase(id) != .running)

                            Button {
                                model.sendKey(id, 3)
                            } label: {
                                MeoLabel("Home", icon: "house", iconSize: 14)
                            }
                            .disabled(model.phase(id) != .running)

                            Button {
                                model.sendKey(id, 187)
                            } label: {
                                MeoLabel("Recent Apps", icon: "stack", iconSize: 14)
                            }
                            .disabled(model.phase(id) != .running)

                            Spacer()

                            Button("Open Player") {
                                model.openInstance(id)
                                dismiss()
                            }
                        }
                        SectionCaption(text: model.phase(id) == .running ? "Send Android navigation events to the current session." : "Start the Android device to send navigation events from this panel.")
                    } header: {
                        Text("Navigation")
                    }

                    Section {
                        Button {
                            showingEditor = true
                        } label: {
                            MeoLabel("Open game controls editor…", icon: "cursor-click", iconSize: 14)
                        }
                        if let selected = profileStore.selected {
                            InfoRow(title: "Active profile", value: selected.name)
                            InfoRow(title: "Markers", value: String(selected.bindings.count))
                        }
                        SectionCaption(text: "Place touch, analog, swipe, scroll, and pinch controls on the Android display. Keyboard mappings update when you save.")
                    } header: {
                        Text("Game controls")
                    }
                }
                .formStyle(.grouped)

                Divider()
                HStack(spacing: 12) {
                    Text(model.phase(id).isActive ? "Control changes apply to this player and are saved for the next start." : "Control changes apply when this device starts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Save") { save() }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(16)
                .background(.bar)
            }
            .navigationTitle("Input Controls")
        }
        .sheet(isPresented: $showingEditor) {
            GameControlsEditorView(
                deviceID: id,
                deviceName: original.name,
                store: profileStore,
                frameSize: model.bridges[id]?.frameSize ?? CGSize(width: original.configuration.displayWidth, height: original.configuration.displayHeight),
                frameStore: model.bridges[id]?.frameStore,
                bridge: model.bridges[id]
            ) { profile in
                draft.configuration.keyMappings = profile.legacyKeyMappings
                draft.configuration.keyMappingEnabled = profile.mappingEnabled
            }
            .environmentObject(model)
        }
        .onAppear {
            profileStore.seedLegacyMappings(draft.configuration.keyMappings, enabled: draft.configuration.keyMappingEnabled)
        }
    }

    private var scrollSensitivityBinding: Binding<Double> {
        Binding(
            get: { MeoInputPreferences.scrollSensitivityValue(draft.configuration.advanced) },
            set: { MeoInputPreferences.setScrollSensitivity($0, in: &draft.configuration.advanced) }
        )
    }

    private var scrollDirectionBinding: Binding<ScrollDirection> {
        Binding(
            get: { MeoInputPreferences.scrollDirection(draft.configuration.advanced) },
            set: { MeoInputPreferences.setScrollDirection($0, in: &draft.configuration.advanced) }
        )
    }

    private var keyboardCaptureBinding: Binding<Bool> {
        Binding(
            get: { MeoInputPreferences.keyboardCapture(draft.configuration.advanced) },
            set: { MeoInputPreferences.setKeyboardCapture($0, in: &draft.configuration.advanced) }
        )
    }

    private func save() {
        do {
            try model.saveDevice(draft)

            // Input settings are safe to apply to an already-running bridge.
            // Preserve the launch-only fields in the active configuration so
            // changing a control preference cannot silently mutate the guest's
            // CPU, display, identity, or storage settings mid-session.
            if var active = model.activeConfigurations[id] {
                active.advanced = draft.configuration.advanced
                active.keyMappingEnabled = draft.configuration.keyMappingEnabled
                active.keyMappings = draft.configuration.keyMappings
                model.activeConfigurations[id] = active
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct ControlsGestureRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            MeoIcon(icon, size: 17)
                .foregroundStyle(.tint)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
