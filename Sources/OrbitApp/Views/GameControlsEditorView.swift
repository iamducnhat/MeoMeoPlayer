import AppKit
import Foundation
import SwiftUI
import EmulatorCore

/// Native profile editor for game controls.  The display preview is an
/// annotation canvas: it never pretends to be a second Android renderer and
/// it never reads frames or polls ADB.  Marker positions are saved in the
/// same normalized coordinate space consumed by the input bridge.
struct GameControlsEditorView: View {
    let deviceID: UUID
    let deviceName: String
    @ObservedObject var store: ControlProfilesStore
    let frameSize: CGSize
    var onApply: (HostControlProfile) -> Void

    @State private var draft = HostControlProfile()
    @State private var selectedBindingID: UUID?
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDocument = ControlProfileDocument()
    @State private var status = ""
    @State private var isReady = false
    @Environment(\.dismiss) private var dismiss

    init(
        deviceID: UUID,
        deviceName: String = "Android device",
        store: ControlProfilesStore,
        frameSize: CGSize = CGSize(width: 1600, height: 900),
        onApply: @escaping (HostControlProfile) -> Void = { _ in }
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.store = store
        self.frameSize = frameSize
        self.onApply = onApply
    }

    var body: some View {
        NavigationSplitView {
            profileList
        } detail: {
            VStack(spacing: 0) {
                if let storeError = store.error, !storeError.isEmpty {
                    ErrorBanner(message: storeError, dismiss: nil)
                        .padding([.horizontal, .top])
                }
                HStack(spacing: 16) {
                    preview
                        .frame(minWidth: 360, idealWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    inspector
                        .frame(minWidth: 330, idealWidth: 380, maxWidth: 430, maxHeight: .infinity)
                }
                Divider()
                HStack(spacing: 12) {
                    MeoIcon("game-controller", size: 16)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(status.isEmpty ? "Profiles are saved on this Mac for \(deviceName)." : status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Cancel") { reloadDraft() }
                        .keyboardShortcut(.cancelAction)
                    Button("Apply") { applyDraft() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!isReady || hasInvalidBindings)
                }
                .padding(14)
                .background(.bar)
            }
            .navigationTitle(draft.name)
        }
        .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        .frame(minWidth: 940, idealWidth: 1_180, minHeight: 640, idealHeight: 760)
        .onAppear { reloadDraft() }
        .onChange(of: store.selectedID) { _, _ in
            guard isReady else { return }
            saveDraftIfNeeded()
            reloadDraft()
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            do {
                guard let url = try result.get().first else { return }
                try store.importProfile(from: url)
                reloadDraft()
                status = "Imported a new profile."
            } catch {
                status = error.localizedDescription
            }
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: sanitizedExportName
        ) { result in
            status = (try? result.get()) == nil ? "Profile export failed." : "Profile exported."
        }
    }

    private var profileList: some View {
        List(selection: $store.selectedID) {
            Section("Profiles") {
                ForEach(store.profiles) { profile in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name)
                            .lineLimit(1)
                        Text(profile.packageIdentifier ?? "Manual profile")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .tag(profile.id)
                    .contextMenu {
                        Button("Duplicate") { duplicate(profile) }
                        Button("Reset Controls") { reset(profile) }
                        if store.profiles.count > 1 {
                            Divider()
                            Button("Delete", role: .destructive) { delete(profile) }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItemGroup {
                Button { _ = store.create() } label: { MeoIcon("plus") }
                    .help("New control profile")
                    .accessibilityLabel("New control profile")
                Menu {
                    Button("Duplicate Profile") { _ = store.duplicateSelected(); reloadDraft() }
                    Button("Reset Controls") { store.resetSelected(); reloadDraft() }
                    Divider()
                    Button("Import Profile…") { showingImporter = true }
                    Button("Export Profile…") { exportCurrent() }
                    Divider()
                    Button("Delete Profile", role: .destructive) { store.deleteSelected(); reloadDraft() }
                        .disabled(store.profiles.count <= 1)
                } label: {
                    MeoIcon("dots-three-circle", size: 16)
                }
                .help("Profile actions")
                .accessibilityLabel("Profile actions")
            }
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Control layout").font(.headline)
                    Text("Drag a marker to place it on the Android display.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Add marker") { addBinding() }
                    .help("Add a control marker")
            }
            ControlAnnotationCanvas(
                profile: $draft,
                selectedBindingID: $selectedBindingID,
                frameSize: frameSize
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 8) {
                MeoIcon("toggle-right", size: 14)
                    .foregroundStyle(.secondary)
                Text(draft.overlay.isVisible ? "Overlay preview is shown" : "Overlay preview is hidden")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(draft.bindings.count) marker\(draft.bindings.count == 1 ? "" : "s")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private var inspector: some View {
        if let bindingIndex {
            Form {
                Section("Profile") {
                    TextField("Profile name", text: $draft.name)
                    TextField("Android package (optional)", text: packageBinding)
                        .help("Optional package name for this profile.")
                    Toggle("Show control overlay", isOn: overlayVisibleBinding)
                    Toggle("Show marker labels", isOn: overlayLabelsBinding)
                    Toggle("Show placement guides", isOn: overlayGuidesBinding)
                    LabeledContent("Overlay opacity") {
                        Slider(value: overlayOpacityBinding, in: 0.25...1, step: 0.05)
                        Text(overlayOpacityBinding.wrappedValue, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .frame(width: 40, alignment: .trailing)
                    }
                }

                Section("Selected marker") {
                    TextField("Label", text: binding(for: bindingIndex).label)
                    Picker("Trigger", selection: binding(for: bindingIndex).trigger) {
                        ForEach(HostControlTrigger.allCases) { trigger in
                            Text(trigger.title).tag(trigger)
                        }
                    }
                    if draft.bindings[bindingIndex].trigger == .keyboard {
                        KeyCaptureField(
                            value: binding(for: bindingIndex).triggerValue,
                            allowNamedKeys: [.key, .systemKey].contains(draft.bindings[bindingIndex].action)
                        )
                            .frame(height: 28)
                            .accessibilityLabel("Keyboard trigger")
                        Text("Press one key while this field is focused.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("Trigger detail", text: binding(for: bindingIndex).triggerValue)
                    }
                    Picker("Action", selection: binding(for: bindingIndex).action) {
                        ForEach(HostControlAction.allCases) { action in
                            Text(action.title).tag(action)
                        }
                    }
                }

                Section("Placement") {
                    coordinateField("X", value: binding(for: bindingIndex).x)
                    coordinateField("Y", value: binding(for: bindingIndex).y)
                    if [HostControlAction.swipe, .analogStick, .dpad].contains(draft.bindings[bindingIndex].action) {
                        coordinateField("End X", value: binding(for: bindingIndex).x2)
                        coordinateField("End Y", value: binding(for: bindingIndex).y2)
                    }
                    if draft.bindings[bindingIndex].action == .scroll {
                        decimalField("Delta X", value: binding(for: bindingIndex).x2, rangeText: "-2048 to 2048")
                        decimalField("Delta Y", value: binding(for: bindingIndex).y2, rangeText: "-2048 to 2048")
                    }
                    if [HostControlAction.analogStick, .dpad, .aim, .pinch].contains(draft.bindings[bindingIndex].action) {
                        coordinateField("Radius", value: binding(for: bindingIndex).radius)
                    }
                    if draft.bindings[bindingIndex].action == .pinch {
                        decimalField("Scale", value: binding(for: bindingIndex).value, rangeText: "0.1 to 4")
                    }
                    if draft.bindings[bindingIndex].action == .aim {
                        decimalField("Sensitivity", value: binding(for: bindingIndex).value, rangeText: "0.01 to 8")
                    }
                    if [HostControlAction.swipe, .pinch].contains(draft.bindings[bindingIndex].action) {
                        coordinateField("Duration", value: binding(for: bindingIndex).duration, range: 0.01...10)
                    }
                    if draft.bindings[bindingIndex].action == .touch {
                        Stepper("Repeat", value: binding(for: bindingIndex).repeatCount, in: 1...32)
                    }
                    if let issue = draft.bindings[bindingIndex].validationMessage {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            MeoIcon("warning", size: 14)
                            Text(issue)
                        }
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }

                Section {
                    Button("Delete marker", role: .destructive) { removeBinding(at: bindingIndex) }
                }
            }
            .formStyle(.grouped)
        } else {
            VStack(spacing: 12) {
                ContentUnavailableView {
                    VStack(spacing: 8) {
                        MeoIcon("cursor-click", size: 30)
                        Text("Select a control")
                            .font(.headline)
                    }
                } description: {
                    Text("Choose a marker on the display, or add one to start a profile.")
                }
                Button("Add marker") { addBinding() }
            }
        }
    }

    private var bindingIndex: Int? {
        guard let selectedBindingID else { return draft.bindings.first.map { _ in 0 } }
        return draft.bindings.firstIndex(where: { $0.id == selectedBindingID })
    }

    private func binding(for index: Int) -> Binding<HostControlBinding> {
        Binding(
            get: { draft.bindings[index] },
            set: { newValue in
                guard draft.bindings.indices.contains(index) else { return }
                draft.bindings[index] = newValue
            }
        )
    }

    private var packageBinding: Binding<String> {
        Binding(
            get: { draft.packageIdentifier ?? "" },
            set: { draft.packageIdentifier = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        )
    }

    private var overlayVisibleBinding: Binding<Bool> { Binding(get: { draft.overlay.isVisible }, set: { draft.overlay.isVisible = $0 }) }
    private var overlayLabelsBinding: Binding<Bool> { Binding(get: { draft.overlay.showLabels }, set: { draft.overlay.showLabels = $0 }) }
    private var overlayGuidesBinding: Binding<Bool> { Binding(get: { draft.overlay.showGuides }, set: { draft.overlay.showGuides = $0 }) }
    private var overlayOpacityBinding: Binding<Double> { Binding(get: { draft.overlay.opacity }, set: { draft.overlay.opacity = $0 }) }

    private func coordinateField(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = 0...1) -> some View {
        HStack {
            Text(title)
            Slider(value: value, in: range, step: 0.01)
            Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                .font(.caption.monospacedDigit())
                .frame(width: 44, alignment: .trailing)
        }
    }

    private var sanitizedExportName: String {
        let value = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value.isEmpty ? "meomeo-controls" : value).replacingOccurrences(of: "/", with: "-")
    }

    private var hasInvalidBindings: Bool {
        draft.bindings.contains(where: { !$0.isValid }) || draft.coreValidationMessage != nil
    }

    private func reloadDraft() {
        draft = store.selected ?? HostControlProfile()
        selectedBindingID = draft.bindings.first?.id
        isReady = true
        status = ""
    }

    private func saveDraftIfNeeded() {
        guard isReady else { return }
        store.updateSelected { $0 = draft }
    }

    private func applyDraft() {
        guard !hasInvalidBindings else {
            status = "Fix the highlighted marker before applying this profile."
            return
        }
        store.updateSelected { $0 = draft }
        onApply(draft)
        status = "Applied \(draft.name)."
        dismiss()
    }

    private func addBinding() {
        let binding = HostControlBinding(
            label: "New control",
            triggerValue: "",
            action: .touch,
            x: 0.5,
            y: 0.5
        )
        draft.bindings.append(binding)
        selectedBindingID = binding.id
    }

    private func removeBinding(at index: Int) {
        guard draft.bindings.indices.contains(index) else { return }
        draft.bindings.remove(at: index)
        selectedBindingID = draft.bindings.first?.id
    }

    private func duplicate(_ profile: HostControlProfile) {
        store.select(profile.id)
        _ = store.duplicateSelected()
        reloadDraft()
    }

    private func reset(_ profile: HostControlProfile) {
        store.select(profile.id)
        store.resetSelected()
        reloadDraft()
    }

    private func delete(_ profile: HostControlProfile) {
        store.select(profile.id)
        store.deleteSelected()
        reloadDraft()
    }

    private func exportCurrent() {
        guard !hasInvalidBindings else {
            status = "Fix the highlighted marker before exporting this profile."
            return
        }
        exportDocument = store.document(for: draft)
        showingExporter = true
    }
}

private struct ControlAnnotationCanvas: View {
    @Binding var profile: HostControlProfile
    @Binding var selectedBindingID: UUID?
    let frameSize: CGSize

    var body: some View {
        GeometryReader { proxy in
            let displaySize = fittedSize(in: proxy.size)
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.black)
                    .frame(width: displaySize.width, height: displaySize.height)
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    .overlay {
                        if profile.overlay.showGuides {
                            GridGuide()
                                .stroke(Color.white.opacity(0.09), lineWidth: 1)
                                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }

                Text("Android display")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.38))
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)

                ForEach($profile.bindings) { $binding in
                    ControlMarker(
                        binding: $binding,
                        selected: selectedBindingID == binding.id,
                        showLabel: profile.overlay.showLabels,
                        opacity: profile.overlay.opacity,
                        canvasSize: displaySize
                    )
                    .opacity(profile.overlay.isVisible ? 1 : 0)
                    .allowsHitTesting(profile.overlay.isVisible)
                    .accessibilityHidden(!profile.overlay.isVisible)
                    .position(
                        x: binding.x * displaySize.width + (proxy.size.width - displaySize.width) / 2,
                        y: binding.y * displaySize.height + (proxy.size.height - displaySize.height) / 2
                    )
                    .onTapGesture { selectedBindingID = binding.id }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
    }

    private func fittedSize(in size: CGSize) -> CGSize {
        let ratio = max(0.2, frameSize.width / max(frameSize.height, 1))
        let width = min(size.width, size.height * ratio)
        return CGSize(width: max(160, width), height: max(90, width / ratio))
    }
}

private struct ControlMarker: View {
    @Binding var binding: HostControlBinding
    let selected: Bool
    let showLabel: Bool
    let opacity: Double
    let canvasSize: CGSize
    @State private var dragOrigin: CGPoint?

    var body: some View {
        VStack(spacing: 4) {
            Circle()
                .fill(selected ? Color.accentColor : Color.white.opacity(0.20))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: selected ? 2 : 1))
                .frame(width: binding.action == .analogStick ? 44 : 34, height: binding.action == .analogStick ? 44 : 34)
                .overlay {
                    MeoIcon(markerIcon, size: 16)
                        .foregroundStyle(.white)
                }
            if showLabel {
                Text(binding.label.isEmpty ? binding.action.title : binding.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(opacity))
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if dragOrigin == nil {
                        dragOrigin = CGPoint(x: binding.x, y: binding.y)
                    }
                    guard let dragOrigin else { return }
                    binding.x = min(1, max(0, dragOrigin.x + value.translation.width / max(canvasSize.width, 1)))
                    binding.y = min(1, max(0, dragOrigin.y + value.translation.height / max(canvasSize.height, 1)))
                }
                .onEnded { _ in dragOrigin = nil }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(binding.label.isEmpty ? binding.action.title : binding.label)
        .accessibilityValue("\(Int(binding.x * 100)) percent across, \(Int(binding.y * 100)) percent down")
    }

    private var markerIcon: String {
        switch binding.action {
        case .touch: return "cursor-click"
        case .hold: return "hand"
        case .analogStick: return "game-controller"
        case .dpad: return "game-controller"
        case .aim: return "cursor-click"
        case .swipe: return "arrow-line-down"
        case .scroll: return "arrow-line-down"
        case .pinch: return "hand"
        case .skill: return "plus"
        case .key: return "keyboard"
        case .systemKey: return "stack"
        }
    }
}

    private func decimalField(_ title: String, value: Binding<Double>, rangeText: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                TextField(title, value: value, format: .number.precision(.fractionLength(2)))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 86)
                Text(rangeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }

private struct GridGuide: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for fraction in stride(from: 0.2, through: 0.8, by: 0.2) {
            let x = rect.minX + rect.width * fraction
            let y = rect.minY + rect.height * fraction
            path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

/// A small native text field that records one physical key without a global
/// event monitor.  It is used only by the profile editor; Android runtime
/// keyboard routing remains in `AndroidDisplayView`.
private struct KeyCaptureField: NSViewRepresentable {
    @Binding var value: String
    let allowNamedKeys: Bool

    func makeNSView(context: Context) -> KeyCaptureTextField {
        let field = KeyCaptureTextField(frame: .zero)
        field.allowNamedKeys = allowNamedKeys
        field.placeholderString = "Press a key"
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        field.bezelStyle = .roundedBezel
        field.onKey = { key in value = key }
        return field
    }

    func updateNSView(_ nsView: KeyCaptureTextField, context: Context) {
        nsView.allowNamedKeys = allowNamedKeys
        if nsView.stringValue != value { nsView.stringValue = value }
        nsView.onKey = { key in value = key }
    }
}

private final class KeyCaptureTextField: NSTextField {
    var onKey: ((String) -> Void)?
    var allowNamedKeys = false

    override func keyDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.command) else {
            NSSound.beep()
            return
        }
        let raw = event.charactersIgnoringModifiers ?? event.characters ?? ""
        if let first = raw.first, !CharacterSet.controlCharacters.contains(first.unicodeScalars.first!) {
            onKey?(String(first))
        } else if let special = Self.specialKeyName(event.keyCode, named: allowNamedKeys) {
            onKey?(special)
        }
        selectText(nil)
    }

    private static func specialKeyName(_ keyCode: UInt16, named: Bool) -> String? {
        switch keyCode {
        case 36: return named ? "return" : "↩"
        case 48: return named ? "tab" : "⇥"
        case 49: return named ? "space" : " "
        case 51: return named ? "backspace" : "⌫"
        case 53: return named ? "escape" : "⎋"
        case 123: return named ? "left" : "←"
        case 124: return named ? "right" : "→"
        case 125: return named ? "down" : "↓"
        case 126: return named ? "up" : "↑"
        default: return nil
        }
    }
}
