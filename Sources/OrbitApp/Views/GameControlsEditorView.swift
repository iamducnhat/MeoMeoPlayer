import Foundation
import SwiftUI
import UniformTypeIdentifiers
import EmulatorCore

/// The native control-mapping workspace.
///
/// The Android display remains owned by `PlayerView`. This window is the
/// palette and inspector only: its rows provide typed drag payloads, while
/// the player accepts those payloads on the actual guest content rectangle.
/// Keeping those two surfaces separate avoids the stale screenshot editor
/// that previously made it impossible to place a control where it would run.
struct GameControlsEditorView: View {
    let deviceID: UUID
    let deviceName: String
    @ObservedObject var workspace: ControlsEditorWorkspace
    @ObservedObject private var store: ControlProfilesStore
    let onApply: (HostControlProfile) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDocument = ControlProfileDocument()
    @State private var pendingProfileID: UUID?
    @State private var showingProfileSwitchAlert = false
    @State private var showingResetAlert = false
    @State private var showingDeleteAlert = false
    @State private var status = ""

    init(
        deviceID: UUID,
        deviceName: String = "Android device",
        workspace: ControlsEditorWorkspace,
        onApply: @escaping (HostControlProfile) -> Void = { _ in }
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.workspace = workspace
        _store = ObservedObject(wrappedValue: workspace.store)
        self.onApply = onApply
    }

    var body: some View {
        NavigationSplitView {
            palette
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } detail: {
            editorDetail
        }
        .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 300)
        .frame(minWidth: 760, idealWidth: 860, minHeight: 620, idealHeight: 700)
        .toolbar {
            ToolbarItemGroup {
                profileMenu
                Button("Save") { save() }
                    .disabled(!workspace.hasChanges || !workspace.canSave)
                Button("Cancel", role: .cancel) { cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Done") { done() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!workspace.canSave)
            }
        }
        .onAppear { workspace.begin() }
        .onDisappear {
            // Closing a native WindowGroup window must remove the live
            // placement overlay. `end()` intentionally keeps an unsaved draft
            // in the workspace so reopening the window can resume it.
            workspace.end()
        }
        .onChange(of: workspace.selectedBindingID) { _, id in
            guard let id else { return }
            workspace.selectedTool = workspace.draft.bindings.first(where: { $0.id == id }).flatMap(ControlTool.init(binding:))
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            importProfile(result)
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: sanitizedExportName
        ) { result in
            status = (try? result.get()) == nil ? "Profile export failed." : "Profile exported."
        }
        .confirmationDialog(
            "Unsaved control changes",
            isPresented: $showingProfileSwitchAlert,
            titleVisibility: .visible
        ) {
            Button("Save and switch") { saveAndSwitch() }
            Button("Discard changes", role: .destructive) { discardAndSwitch() }
            Button("Cancel", role: .cancel) { pendingProfileID = nil }
        } message: {
            Text("Save the current control layout before changing profiles, or discard the edits.")
        }
        .confirmationDialog(
            "Reset this profile?",
            isPresented: $showingResetAlert,
            titleVisibility: .visible
        ) {
            Button("Reset controls", role: .destructive) { resetProfile() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All controls in \(workspace.draft.name) will be removed.")
        }
        .confirmationDialog(
            "Delete this profile?",
            isPresented: $showingDeleteAlert,
            titleVisibility: .visible
        ) {
            Button("Delete profile", role: .destructive) { deleteProfile() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The profile will be removed from this device.")
        }
    }

    private var palette: some View {
        List(selection: paletteSelection) {
            Section {
                ForEach(ControlTool.allCases) { tool in
                    paletteRow(for: tool)
                        .tag(ControlEditorSelection.tool(tool))
                }
            } header: {
                Text("Supported controls")
            } footer: {
                Text("Start the Android device, then drag a control onto its screen. Edit its trigger and behavior here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
            if !workspace.draft.bindings.isEmpty {
                Section("Placed controls") {
                    ForEach(workspace.draft.bindings) { binding in
                        HStack(spacing: 10) {
                            MeoIcon(ControlTool(binding: binding)?.icon ?? "cursor-click", size: 17)
                                .foregroundStyle(.primary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(binding.label.isEmpty ? binding.action.title : binding.label)
                                    .lineLimit(1)
                                Text(triggerSummary(for: binding))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tag(ControlEditorSelection.binding(binding.id))
                        .accessibilityLabel(binding.label.isEmpty ? binding.action.title : binding.label)
                        .accessibilityHint("Show this control's properties")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Controls")
        .accessibilityLabel("Supported controls")
    }

    @ViewBuilder
    private func paletteRow(for tool: ControlTool) -> some View {
        let row = ControlToolPaletteRow(tool: tool)
        if let payload = workspace.payload(for: tool) {
            row.draggable(payload)
        } else {
            row
        }
    }

    private var paletteSelection: Binding<ControlEditorSelection?> {
        Binding(
            get: {
                if let id = workspace.selectedBindingID { return .binding(id) }
                return workspace.selectedTool.map(ControlEditorSelection.tool)
            },
            set: { selection in
                switch selection {
                case .tool(let tool):
                    workspace.selectedBindingID = nil
                    workspace.selectedTool = tool
                case .binding(let id): workspace.selectBinding(id)
                case nil: break
                }
            }
        )
    }

    private var editorDetail: some View {
        VStack(spacing: 0) {
            if let error = workspace.error ?? store.error, !error.isEmpty {
                ErrorBanner(message: error, dismiss: nil)
                    .padding([.horizontal, .top])
            }

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(workspace.selectedBinding == nil ? "Control setup" : "Control properties")
                        .font(.title2.weight(.semibold))
                    Text(deviceName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)

            Divider()

            Form {
                profileSection

                if let tool = workspace.selectedTool,
                   workspace.selectedBinding == nil {
                    toolInformationSection(tool)
                } else if workspace.selectedBinding != nil {
                    selectedControlSection
                } else {
                    emptySelectionSection
                }

                if !status.isEmpty || workspace.status != nil {
                    Section("Status") {
                        Label { Text(status.isEmpty ? (workspace.status ?? "") : status) } icon: {
                            MeoIcon("info", size: 15)
                        }
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .navigationTitle(workspace.draft.name)
    }

    private var profileSection: some View {
        Section("Profile") {
            Picker("Profile", selection: profileSelectionBinding) {
                ForEach(store.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            DisclosureGroup("Profile settings") {
                TextField("Profile name", text: profileNameBinding)
                TextField("Android package (optional)", text: packageBinding)
                    .help("Use a package name to select this profile for one Android app.")
                Toggle("Show control overlay", isOn: overlayVisibleBinding)
                Toggle("Show marker labels", isOn: overlayLabelsBinding)
                Toggle("Show placement guides", isOn: overlayGuidesBinding)
                LabeledContent("Overlay opacity") {
                    HStack(spacing: 8) {
                        Slider(value: overlayOpacityBinding, in: 0.25...1, step: 0.05)
                        Text(overlayOpacityBinding.wrappedValue, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }
        }
    }

    private func toolInformationSection(_ tool: ControlTool) -> some View {
        Section {
            LabeledContent {
                Text(tool.summary)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            } label: {
                Label { Text(tool.title) } icon: { MeoIcon(tool.icon, size: 18) }
            }
            Text(toolDetails(for: tool))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label { Text("Drag onto the running Android screen") } icon: {
                MeoIcon("cursor-click", size: 15)
            }
            .foregroundStyle(.secondary)
            Button("Add at center") {
                _ = workspace.add(tool: tool, at: CGPoint(x: 0.5, y: 0.5))
            }
        } header: {
            Text("Selected tool")
        }
    }

    private func toolDetails(for tool: ControlTool) -> String {
        switch tool {
        case .scroll:
            return "Place the marker where scrolling should land. Trackpad and wheel input use this marker; a keyboard or mouse trigger uses the saved horizontal and vertical distance."
        case .pinch:
            return "Place the marker at the gesture center. Trackpad pinch uses physical magnification; a keyboard or mouse trigger uses the saved scale."
        default:
            return tool.details
        }
    }

    private var emptySelectionSection: some View {
        Section {
            ContentUnavailableView {
                Label { Text("Choose a control") } icon: { MeoIcon("cursor-click", size: 24) }
            } description: {
                Text("Select a control from the list, or drag one onto the Android screen to begin.")
            }
        }
    }

    @ViewBuilder
    private var selectedControlSection: some View {
        if let bindingID = workspace.selectedBindingID,
           let selected = workspace.draft.bindings.first(where: { $0.id == bindingID }) {
            let action = selected.action
            Section("Selected control") {
                TextField(
                    "Label",
                    text: binding(for: bindingID, keyPath: \.label, fallback: selected.label)
                )
                Picker(
                    "Trigger",
                    selection: triggerBinding(for: bindingID, fallback: selected.trigger)
                ) {
                    ForEach(HostControlTrigger.allCases) { trigger in
                        Text(trigger.title).tag(trigger)
                    }
                }
                triggerEditor(bindingID: bindingID)
                Picker("Action", selection: actionBinding(for: bindingID, fallback: selected.action)) {
                    ForEach(HostControlAction.allCases) { action in
                        Text(action.title).tag(action)
                    }
                }
                actionDetails(bindingID: bindingID)
            }

            Section("Placement") {
                normalizedField(
                    "X",
                    value: binding(for: bindingID, keyPath: \.x, fallback: selected.x)
                )
                normalizedField(
                    "Y",
                    value: binding(for: bindingID, keyPath: \.y, fallback: selected.y)
                )
                if [.swipe, .analogStick, .dpad].contains(action) {
                    normalizedField(
                        "End X",
                        value: binding(for: bindingID, keyPath: \.x2, fallback: selected.x2)
                    )
                    normalizedField(
                        "End Y",
                        value: binding(for: bindingID, keyPath: \.y2, fallback: selected.y2)
                    )
                }
                if action == .scroll, selected.trigger != .scroll {
                    decimalField(
                        "Delta X",
                        value: binding(for: bindingID, keyPath: \.x2, fallback: selected.x2),
                        rangeText: "−2048 to 2048"
                    )
                    decimalField(
                        "Delta Y",
                        value: binding(for: bindingID, keyPath: \.y2, fallback: selected.y2),
                        rangeText: "−2048 to 2048"
                    )
                }
                if [.analogStick, .dpad, .aim, .pinch, .skill].contains(action) {
                    normalizedField(
                        "Radius",
                        value: binding(for: bindingID, keyPath: \.radius, fallback: selected.radius),
                        range: 0.01...0.25
                    )
                }
                if action == .pinch, selected.trigger != .pinch {
                    decimalField(
                        "Scale",
                        value: binding(for: bindingID, keyPath: \.value, fallback: selected.value),
                        rangeText: "0.1 to 4"
                    )
                }
                if [.aim, .skill].contains(action) {
                    decimalField(
                        "Sensitivity",
                        value: binding(for: bindingID, keyPath: \.value, fallback: selected.value),
                        rangeText: "0.01 to 8"
                    )
                }
                if action == .swipe {
                    decimalField(
                        "Duration",
                        value: binding(for: bindingID, keyPath: \.duration, fallback: selected.duration),
                        rangeText: "0.01 to 10 sec"
                    )
                }
                if action == .touch {
                    Stepper(
                        "Repeat count",
                        value: binding(for: bindingID, keyPath: \.repeatCount, fallback: selected.repeatCount),
                        in: 1...32
                    )
                }
            }

            if let validation = selected.validationMessage {
                Section {
                    Label { Text(validation) } icon: { MeoIcon("warning", size: 15) }
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                Button("Remove control", role: .destructive) {
                    _ = workspace.removeSelected()
                }
            }
        }
    }

    @ViewBuilder
    private func triggerEditor(bindingID: UUID) -> some View {
        if let selected = workspace.draft.bindings.first(where: { $0.id == bindingID }) {
            switch selected.trigger {
            case .keyboard:
                LabeledContent("Physical key") {
                    KeyCaptureField(
                        value: binding(
                            for: bindingID,
                            keyPath: \.triggerValue,
                            fallback: selected.triggerValue
                        ),
                        allowNamedKeys: true
                    )
                        .frame(minHeight: 28)
                }
                Text("Record the key that activates this control. Command shortcuts stay with macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .scroll:
                Label { Text("Trackpad or wheel gesture") } icon: {
                    MeoIcon("arrow-line-down", size: 15)
                }
                    .foregroundStyle(.secondary)
                Text("Trackpad or wheel motion uses this marker as its Android anchor.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .pinch:
                Label { Text("Trackpad pinch gesture") } icon: {
                    MeoIcon("arrows-in", size: 15)
                }
                    .foregroundStyle(.secondary)
                Text("Trackpad magnification uses this marker and keeps two stable contacts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .gamepadButton:
                Picker(
                    "Gamepad button",
                    selection: binding(
                        for: bindingID,
                        keyPath: \.triggerValue,
                        fallback: selected.triggerValue.isEmpty ? GamepadButton.a.rawValue : selected.triggerValue
                    )
                ) {
                    ForEach(GamepadButton.allCases, id: \.self) { button in
                        Text(button.title).tag(button.rawValue)
                    }
                }
                Text("A physical controller button activates this existing control and follows the same touch or key path as the profile.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .gamepadLeftStick, .gamepadRightStick:
                Label { Text("Physical \(selected.trigger.title.lowercased())") } icon: {
                    MeoIcon("game-controller", size: 15)
                }
                    .foregroundStyle(.secondary)
                Text("The stick is normalized with one radial deadzone and updates the existing mapped touch contact.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            default:
                TextField(
                    "Trigger detail",
                    text: binding(
                        for: bindingID,
                        keyPath: \.triggerValue,
                        fallback: selected.triggerValue
                    )
                )
            }
        }
    }

    private func triggerSummary(for binding: HostControlBinding) -> String {
        switch binding.trigger {
        case .scroll: return "Trackpad or wheel gesture"
        case .pinch: return "Trackpad pinch gesture"
        case .keyboard:
            return binding.triggerValue.isEmpty ? "Assign a key" : binding.triggerValue.uppercased()
        case .gamepadButton:
            return GamepadButton(rawValue: binding.triggerValue)?.title ?? "Choose a button"
        case .gamepadLeftStick, .gamepadRightStick:
            return binding.trigger.title
        default:
            return binding.trigger.title
        }
    }

    @ViewBuilder
    private func actionDetails(bindingID: UUID) -> some View {
        if let selected = workspace.draft.bindings.first(where: { $0.id == bindingID }) {
            let action = selected.action
            if [.analogStick, .dpad].contains(action) {
                GroupBox("Directional keys") {
                    VStack(alignment: .leading, spacing: 8) {
                        directionalKeyField(
                            "Up",
                            bindingID: bindingID,
                            keyPath: \.up,
                            fallback: selected.directionalKeys?.up ?? ""
                        )
                        directionalKeyField(
                            "Down",
                            bindingID: bindingID,
                            keyPath: \.down,
                            fallback: selected.directionalKeys?.down ?? ""
                        )
                        directionalKeyField(
                            "Left",
                            bindingID: bindingID,
                            keyPath: \.left,
                            fallback: selected.directionalKeys?.left ?? ""
                        )
                        directionalKeyField(
                            "Right",
                            bindingID: bindingID,
                            keyPath: \.right,
                            fallback: selected.directionalKeys?.right ?? ""
                        )
                        Text("The four keys stay on one continuous contact, including diagonal movement.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if [.key, .systemKey].contains(action) {
                LabeledContent("Android key") {
                    KeyCaptureField(
                        value: binding(
                            for: bindingID,
                            keyPath: \.targetKey,
                            fallback: selected.targetKey
                        ),
                        allowNamedKeys: true
                    )
                        .frame(minHeight: 28)
                }
                Text("This is the key sent to Android. It can differ from the physical trigger.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func directionalKeyField(
        _ title: String,
        bindingID: UUID,
        keyPath: WritableKeyPath<HostDirectionalKeys, String>,
        fallback: String
    ) -> some View {
        LabeledContent(title) {
            KeyCaptureField(
                value: directionalKeyBinding(
                    bindingID: bindingID,
                    keyPath: keyPath,
                    fallback: fallback
                ),
                allowNamedKeys: true
            )
                .frame(height: 28)
        }
    }

    private func normalizedField(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double> = 0...1
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(value: value, in: range, step: 0.01) { Text(title) }
                    .accessibilityLabel(title)
                    .labelsHidden()
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                    .frame(width: 44, alignment: .trailing)
            }
            .accessibilityElement(children: .contain)
        }
    }

    private func decimalField(_ title: String, value: Binding<Double>, rangeText: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                TextField(title, value: value, format: .number.precision(.fractionLength(2)))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 84)
                Text(rangeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }

    private var profileSelectionBinding: Binding<UUID> {
        Binding(get: { workspace.draft.id }, set: { requestProfileSelection($0) })
    }

    private var profileNameBinding: Binding<String> {
        Binding(get: { workspace.draft.name }, set: { workspace.draft.name = $0 })
    }

    private var packageBinding: Binding<String> {
        Binding(
            get: { workspace.draft.packageIdentifier ?? "" },
            set: {
                let value = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                workspace.draft.packageIdentifier = value.isEmpty ? nil : value
            }
        )
    }

    private var overlayVisibleBinding: Binding<Bool> {
        Binding(get: { workspace.draft.overlay.isVisible }, set: { workspace.draft.overlay.isVisible = $0 })
    }

    private var overlayLabelsBinding: Binding<Bool> {
        Binding(get: { workspace.draft.overlay.showLabels }, set: { workspace.draft.overlay.showLabels = $0 })
    }

    private var overlayGuidesBinding: Binding<Bool> {
        Binding(get: { workspace.draft.overlay.showGuides }, set: { workspace.draft.overlay.showGuides = $0 })
    }

    private var overlayOpacityBinding: Binding<Double> {
        Binding(get: { workspace.draft.overlay.opacity }, set: { workspace.draft.overlay.opacity = $0 })
    }

    private func actionBinding(for bindingID: UUID, fallback: HostControlAction) -> Binding<HostControlAction> {
        Binding(
            get: {
                workspace.draft.bindings.first(where: { $0.id == bindingID })?.action ?? fallback
            },
            set: { action in
                guard let index = workspace.draft.bindings.firstIndex(where: { $0.id == bindingID }) else {
                    return
                }
                workspace.draft.bindings[index].action = action
                if [.analogStick, .dpad].contains(action) {
                    if workspace.draft.bindings[index].trigger.isGamepad {
                        workspace.draft.bindings[index].directionalKeys = nil
                    } else {
                        workspace.draft.bindings[index].trigger = .keyboard
                        workspace.draft.bindings[index].triggerValue = workspace.draft.bindings[index].triggerValue.isEmpty ? "w" : workspace.draft.bindings[index].triggerValue
                        if workspace.draft.bindings[index].directionalKeys == nil {
                            workspace.draft.bindings[index].directionalKeys = .wasd
                        }
                    }
                } else if [.gamepadLeftStick, .gamepadRightStick].contains(workspace.draft.bindings[index].trigger) {
                    workspace.draft.bindings[index].trigger = .keyboard
                    workspace.draft.bindings[index].triggerValue = "w"
                    workspace.draft.bindings[index].directionalKeys = nil
                }
                workspace.selectedTool = ControlTool(binding: workspace.draft.bindings[index])
            }
        )
    }

    private func binding<Value>(
        for bindingID: UUID,
        keyPath: WritableKeyPath<HostControlBinding, Value>,
        fallback: Value
    ) -> Binding<Value> {
        workspace.binding(
            for: bindingID,
            keyPath: keyPath,
            fallback: fallback
        )
    }

    private func triggerBinding(
        for bindingID: UUID,
        fallback: HostControlTrigger
    ) -> Binding<HostControlTrigger> {
        Binding(
            get: {
                workspace.draft.bindings.first(where: { $0.id == bindingID })?.trigger ?? fallback
            },
            set: { trigger in
                guard let index = workspace.draft.bindings.firstIndex(where: { $0.id == bindingID }) else {
                    return
                }
                workspace.draft.bindings[index].trigger = trigger
                if trigger == .gamepadButton,
                   GamepadButton(rawValue: workspace.draft.bindings[index].triggerValue) == nil {
                    workspace.draft.bindings[index].triggerValue = GamepadButton.a.rawValue
                } else if [.gamepadLeftStick, .gamepadRightStick].contains(trigger) {
                    workspace.draft.bindings[index].triggerValue = ""
                }
                if trigger.isGamepad {
                    workspace.draft.bindings[index].directionalKeys = nil
                }
                workspace.selectedTool = ControlTool(binding: workspace.draft.bindings[index])
            }
        )
    }

    private func directionalKeyBinding(
        bindingID: UUID,
        keyPath: WritableKeyPath<HostDirectionalKeys, String>,
        fallback: String
    ) -> Binding<String> {
        Binding(
            get: {
                guard let binding = workspace.draft.bindings.first(where: { $0.id == bindingID }) else {
                    return fallback
                }
                return binding.directionalKeys?[keyPath: keyPath] ?? fallback
            },
            set: { value in
                guard let index = workspace.draft.bindings.firstIndex(where: { $0.id == bindingID }) else {
                    return
                }
                if workspace.draft.bindings[index].directionalKeys == nil {
                    workspace.draft.bindings[index].directionalKeys = .wasd
                }
                workspace.draft.bindings[index].directionalKeys?[keyPath: keyPath] = MeoControlKeyCodec.normalized(value)
            }
        )
    }

    private var sanitizedExportName: String {
        let name = workspace.draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name.isEmpty ? "meomeo-controls" : name).replacingOccurrences(of: "/", with: "-")
    }

    private var profileMenu: some View {
        Menu {
            Button("New profile") { createProfile() }
            Button("Duplicate profile") { duplicateProfile() }
            Button("Reset profile", role: .destructive) { showingResetAlert = true }
            Divider()
            Button("Import profile…") { showingImporter = true }
            Button("Export profile…") { exportProfile() }
            Divider()
            Button("Delete profile", role: .destructive) { showingDeleteAlert = true }
                .disabled(store.profiles.count <= 1)
        } label: {
            Label { Text("Profile") } icon: { MeoIcon("stack", size: 15) }
        }
        .help("Profile actions")
    }

    private func requestProfileSelection(_ id: UUID) {
        guard id != workspace.draft.id else { return }
        guard !workspace.hasChanges else {
            pendingProfileID = id
            showingProfileSwitchAlert = true
            return
        }
        selectProfile(id)
    }

    private func selectProfile(_ id: UUID) {
        do {
            try workspace.selectProfile(id)
            status = ""
        } catch {
            status = error.localizedDescription
        }
    }

    private func saveAndSwitch() {
        guard let id = pendingProfileID else { return }
        do {
            let profile = try workspace.save()
            onApply(profile)
            pendingProfileID = nil
            selectProfile(id)
        } catch {
            status = error.localizedDescription
        }
    }

    private func discardAndSwitch() {
        guard let id = pendingProfileID else { return }
        workspace.cancel()
        workspace.begin()
        pendingProfileID = nil
        selectProfile(id)
    }

    private func createProfile() {
        guard !workspace.hasChanges else {
            status = "Save or cancel the current changes before creating a profile."
            return
        }
        let profile = store.create()
        selectProfile(profile.id)
    }

    private func duplicateProfile() {
        guard !workspace.hasChanges else {
            status = "Save or cancel the current changes before duplicating a profile."
            return
        }
        guard let profile = store.duplicateSelected() else { return }
        selectProfile(profile.id)
    }

    private func resetProfile() {
        guard !workspace.hasChanges else {
            status = "Save or cancel the current changes before resetting a profile."
            return
        }
        let current = workspace.draft
        // Stage the reset in the shared draft. It is written only by Save or
        // Done, so Cancel still restores the profile that was on disk.
        workspace.draft = HostControlProfile(
            id: current.id,
            name: current.name,
            packageIdentifier: current.packageIdentifier
        )
        workspace.selectedBindingID = nil
        workspace.selectedTool = nil
        status = "Profile reset. Save to apply it."
    }

    private func deleteProfile() {
        guard !workspace.hasChanges else {
            status = "Save or cancel the current changes before deleting a profile."
            return
        }
        // Deletion is an explicit profile-level operation, so commit it via
        // the store and then start a fresh workspace draft for the replacement
        // selection. This keeps Cancel from restoring a profile that no
        // longer exists.
        workspace.cancel()
        store.deleteSelected()
        workspace.begin()
        if let selected = store.selected {
            workspace.draft = selected
            workspace.selectedBindingID = nil
            workspace.selectedTool = nil
        }
    }

    private func importProfile(_ result: Result<[URL], Error>) {
        guard !workspace.hasChanges else {
            status = "Save or cancel the current changes before importing a profile."
            return
        }
        do {
            guard let url = try result.get().first else { return }
            try store.importProfile(from: url)
            // Import creates a new persisted profile and selects it. Refresh
            // the workspace baseline so Cancel cannot restore the old profile
            // into a newly imported selection.
            workspace.cancel()
            workspace.begin()
            workspace.selectedBindingID = nil
            workspace.selectedTool = nil
            status = "Profile imported."
        } catch {
            status = error.localizedDescription
        }
    }

    private func exportProfile() {
        guard workspace.draft.bindings.allSatisfy(\.isValid), workspace.draft.coreValidationMessage == nil else {
            status = "Fix the selected control before exporting this profile."
            return
        }
        exportDocument = store.document(for: workspace.draft)
        showingExporter = true
    }

    private func save() {
        do {
            let profile = try workspace.save()
            onApply(profile)
        } catch {
            status = error.localizedDescription
        }
    }

    private func done() {
        do {
            let profile = try workspace.save()
            onApply(profile)
            dismiss()
        } catch {
            status = error.localizedDescription
        }
    }

    private func cancel() {
        workspace.cancel()
        dismiss()
    }
}

private struct ControlToolPaletteRow: View {
    let tool: ControlTool

    var body: some View {
        HStack(spacing: 10) {
            MeoIcon(tool.icon, size: 18)
                .foregroundStyle(.primary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.title).lineLimit(1)
                Text(tool.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tool.title)
        .accessibilityHint("Drag this control onto the Android screen to place it.")
    }
}

/// A native SwiftUI field that records one physical key without a global
/// event monitor. Escape cancels a recording and Return starts one when the
/// field has focus; normal text editing and Full Keyboard Access remain
/// available outside recording mode.
private struct KeyCaptureField: View {
    @Binding var value: String
    let allowNamedKeys: Bool

    @State private var isCapturing = false
    @State private var valueBeforeCapture = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField("", text: editableValue, prompt: Text(isCapturing ? "Press a key" : "Enter a key"))
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit { beginCapture() }
                .onChange(of: isFocused) { _, focused in
                    if !focused && isCapturing { cancelCapture() }
                }
                .onKeyPress(phases: .down) { press in
                    guard isCapturing else { return .ignored }
                    guard !press.modifiers.contains(.command) else { return .ignored }
                    if press.key == .escape {
                        cancelCapture()
                        return .handled
                    }
                    guard let key = semanticKey(for: press), allowNamedKeys || key.count == 1 else {
                        return .handled
                    }
                    value = key
                    isCapturing = false
                    return .handled
                }
                .accessibilityLabel("Physical key")
                .accessibilityValue(isCapturing ? "Recording. Press a key. Escape cancels." : (value.isEmpty ? "No key selected." : value))
                .accessibilityHint("Enter a key manually, or choose Record to capture the next physical key.")

            Button(isCapturing ? "Cancel" : "Record") {
                isCapturing ? cancelCapture() : beginCapture()
            }
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(isCapturing ? "Cancel key recording" : "Record physical key")
            .help(isCapturing ? "Cancel key recording" : "Record the next physical key")
        }
    }

    private var editableValue: Binding<String> {
        Binding(
            get: { value },
            set: { newValue in
                guard !isCapturing else { return }
                value = MeoControlKeyCodec.normalized(newValue)
            }
        )
    }

    private func beginCapture() {
        guard !isCapturing else { return }
        valueBeforeCapture = value
        isCapturing = true
        isFocused = true
    }

    private func cancelCapture() {
        value = valueBeforeCapture
        isCapturing = false
    }

    private func semanticKey(for press: KeyPress) -> String? {
        if press.key == .return { return "return" }
        if press.key == .tab { return "tab" }
        if press.key == .space { return "space" }
        if press.key == .delete { return "backspace" }
        if press.key == .deleteForward { return "deleteforward" }
        if press.key == .clear { return "clear" }
        if press.key == .home { return "home" }
        if press.key == .end { return "end" }
        if press.key == .pageUp { return "pageup" }
        if press.key == .pageDown { return "pagedown" }
        if press.key == .upArrow { return "up" }
        if press.key == .downArrow { return "down" }
        if press.key == .leftArrow { return "left" }
        if press.key == .rightArrow { return "right" }

        if let scalar = press.key.character.unicodeScalars.first?.value,
           (0xF704...0xF717).contains(scalar) {
            return "f\(scalar - 0xF703)"
        }

        let raw = press.characters.isEmpty ? String(press.key.character) : press.characters
        let normalized = MeoControlKeyCodec.normalized(raw)
        guard !normalized.isEmpty, MeoControlKeyCodec.isValid(normalized) else { return nil }
        return normalized
    }
}

private enum ControlEditorSelection: Hashable {
    case tool(ControlTool)
    case binding(UUID)
}
