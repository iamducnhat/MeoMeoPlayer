import AppKit
import Foundation
import ImageIO
import SwiftUI
import EmulatorCore
import EmulatorPlatform

/// Native profile editor for game controls. The preview annotates one
/// authenticated IOSurface snapshot captured on open or by an explicit
/// refresh, while keeping marker positions in the normalized coordinate space
/// consumed by input. It does not create a second renderer or poll ADB.
struct GameControlsEditorView: View {
    let deviceID: UUID
    let deviceName: String
    @ObservedObject var store: ControlProfilesStore
    @ObservedObject private var frameStore: DisplayFrameStore
    private let bridge: DisplayBridge?
    let frameSize: CGSize
    var onApply: (HostControlProfile) -> Void

    @State private var draft = HostControlProfile()
    @State private var selectedBindingID: UUID?
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDocument = ControlProfileDocument()
    @State private var status = ""
    @State private var isReady = false
    @State private var previewImage: CGImage?
    @State private var previewCapturedAt: Date?
    @State private var previewCapturedAtUptime: TimeInterval?
    @State private var previewSequence: UInt64?
    @State private var previewGeneration: UInt64?
    @State private var previewError: String?
    @State private var previewIsCapturing = false
    @State private var previewTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    init(
        deviceID: UUID,
        deviceName: String = "Android device",
        store: ControlProfilesStore,
        frameSize: CGSize = CGSize(width: 1600, height: 900),
        frameStore: DisplayFrameStore? = nil,
        bridge: DisplayBridge? = nil,
        onApply: @escaping (HostControlProfile) -> Void = { _ in }
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.store = store
        _frameStore = ObservedObject(wrappedValue: frameStore ?? DisplayFrameStore())
        self.bridge = bridge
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
        .onAppear {
            reloadDraft()
            capturePreview()
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
        }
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
                Button {
                    capturePreview()
                } label: {
                    HStack(spacing: 6) {
                        MeoIcon("arrow-clockwise", size: 14)
                        Text(previewIsCapturing ? "Capturing…" : "Refresh frame")
                    }
                }
                .disabled(previewIsCapturing || bridge == nil)
                .help("Capture one current Android frame")
                Button("Add marker") { addBinding() }
                    .help("Add a control marker")
            }
            ControlAnnotationCanvas(
                profile: $draft,
                selectedBindingID: $selectedBindingID,
                frameSize: frameSize,
                guestImage: previewImage ?? frameStore.image,
                previewCapturedAt: previewCapturedAt,
                previewCapturedAtUptime: previewCapturedAtUptime,
                previewSequence: previewSequence,
                previewGeneration: previewGeneration,
                previewError: previewError,
                previewIsCapturing: previewIsCapturing,
                lastFrameArrivalUptime: bridge?.lastFrameArrivalUptime ?? 0,
                hasReceivedFrame: bridge?.hasReceivedFrame == true,
                onRefresh: capturePreview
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
                            allowNamedKeys: true
                        )
                            .frame(height: 28)
                            .accessibilityLabel("Physical keyboard trigger")
                        Text("Press a key while this field is focused. Named keys such as Return, arrows, and F1 are saved semantically.")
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
                    .onChange(of: draft.bindings[bindingIndex].action) { _, action in
                        if [.analogStick, .dpad].contains(action), draft.bindings[bindingIndex].directionalKeys == nil {
                            draft.bindings[bindingIndex].directionalKeys = .wasd
                            draft.bindings[bindingIndex].trigger = .keyboard
                        }
                    }
                    if [.analogStick, .dpad].contains(draft.bindings[bindingIndex].action),
                       draft.bindings[bindingIndex].directionalKeys != nil {
                        GroupBox("Directional keys") {
                            VStack(alignment: .leading, spacing: 8) {
                                directionalKeyField("Up", keyPath: \.up, index: bindingIndex)
                                directionalKeyField("Down", keyPath: \.down, index: bindingIndex)
                                directionalKeyField("Left", keyPath: \.left, index: bindingIndex)
                                directionalKeyField("Right", keyPath: \.right, index: bindingIndex)
                                Text("All four keys drive one continuous contact. Diagonal movement is normalized and keeps the joystick down while another direction remains pressed.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if [.key, .systemKey].contains(draft.bindings[bindingIndex].action) {
                        KeyCaptureField(
                            value: binding(for: bindingIndex).targetKey,
                            allowNamedKeys: true
                        )
                            .frame(height: 28)
                            .accessibilityLabel("Android key output")
                        Text("This key is sent to Android when the physical trigger is pressed. It can be different from the trigger.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                    if [HostControlAction.analogStick, .dpad, .aim, .pinch, .skill].contains(draft.bindings[bindingIndex].action) {
                        coordinateField("Radius", value: binding(for: bindingIndex).radius)
                    }
                    if draft.bindings[bindingIndex].action == .pinch {
                        decimalField("Scale", value: binding(for: bindingIndex).value, rangeText: "0.1 to 4")
                    }
                    if [HostControlAction.aim, .skill].contains(draft.bindings[bindingIndex].action) {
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

    private func directionalKeyField(
        _ title: String,
        keyPath: WritableKeyPath<HostDirectionalKeys, String>,
        index: Int
    ) -> some View {
        LabeledContent(title) {
            KeyCaptureField(
                value: directionalKeyBinding(index: index, keyPath: keyPath),
                allowNamedKeys: true
            )
            .frame(height: 28)
        }
    }

    private func directionalKeyBinding(
        index: Int,
        keyPath: WritableKeyPath<HostDirectionalKeys, String>
    ) -> Binding<String> {
        Binding(
            get: {
                guard draft.bindings.indices.contains(index) else { return "" }
                return draft.bindings[index].directionalKeys?[keyPath: keyPath] ?? ""
            },
            set: { newValue in
                guard draft.bindings.indices.contains(index) else { return }
                if draft.bindings[index].directionalKeys == nil {
                    draft.bindings[index].directionalKeys = .wasd
                }
                draft.bindings[index].directionalKeys?[keyPath: keyPath] = MeoControlKeyCodec.normalized(newValue)
            }
        )
    }

    private var sanitizedExportName: String {
        let value = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value.isEmpty ? "meomeo-controls" : value).replacingOccurrences(of: "/", with: "-")
    }

    private var hasInvalidBindings: Bool {
        draft.bindings.contains(where: { !$0.isValid }) || draft.coreValidationMessage != nil
    }

    private func capturePreview() {
        previewTask?.cancel()
        guard let bridge else {
            previewImage = nil
            previewCapturedAt = nil
            previewCapturedAtUptime = nil
            previewSequence = nil
            previewGeneration = nil
            previewError = DisplayDiagnosticSnapshotError.surfaceUnavailable.localizedDescription
            previewIsCapturing = false
            return
        }

        previewIsCapturing = true
        previewError = nil
        let task = Task { @MainActor in
            do {
                let snapshot = try await bridge.captureDiagnosticSnapshot()
                guard !Task.isCancelled else { return }
                guard let source = CGImageSourceCreateWithData(snapshot.pngData as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    throw DisplayDiagnosticSnapshotError.invalidImage
                }
                previewImage = image
                previewCapturedAt = Date()
                previewCapturedAtUptime = snapshot.capturedAtUptime
                previewSequence = snapshot.sequence
                previewGeneration = snapshot.generation
                previewError = nil
            } catch is CancellationError {
                return
            } catch {
                previewError = error.localizedDescription
            }
            previewIsCapturing = false
        }
        previewTask = task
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
    let guestImage: CGImage?
    let previewCapturedAt: Date?
    let previewCapturedAtUptime: TimeInterval?
    let previewSequence: UInt64?
    let previewGeneration: UInt64?
    let previewError: String?
    let previewIsCapturing: Bool
    let lastFrameArrivalUptime: TimeInterval
    let hasReceivedFrame: Bool
    let onRefresh: () -> Void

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

                if let guestImage {
                    Image(decorative: guestImage, scale: 1, orientation: .up)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: displaySize.width, height: displaySize.height)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay {
                            if profile.overlay.showGuides {
                                GridGuide()
                                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
                                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            }
                        }
                        .overlay(alignment: .topLeading) {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                previewBadge(now: context.date)
                                    .padding(10)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if let previewError, !previewError.isEmpty {
                                Text("Snapshot: \(previewError)")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .padding(10)
                            }
                        }
                } else {
                    VStack(spacing: 10) {
                        Text(previewIsCapturing ? "Capturing Android frame…" : "Android display\nStart the device to preview its frame")
                            .multilineTextAlignment(.center)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.64))
                        if !previewIsCapturing {
                            Button("Capture frame", action: onRefresh)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        if let previewError, !previewError.isEmpty {
                            Text(previewError)
                                .font(.caption2)
                                .foregroundStyle(.orange.opacity(0.9))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 260)
                        }
                    }
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }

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

    @ViewBuilder
    private func previewBadge(now: Date) -> some View {
        let metadata = previewMetadata(now: now)
        HStack(spacing: 5) {
            MeoIcon(metadata.isStale ? "warning" : "check-circle", size: 12)
            Text(metadata.text)
                .font(.caption2.weight(.medium))
                .lineLimit(2)
        }
        .foregroundStyle(metadata.isStale ? .orange : .white.opacity(0.84))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.black.opacity(0.46), in: Capsule())
    }

    private func previewMetadata(now: Date) -> (text: String, isStale: Bool) {
        if let previewCapturedAt {
            let age: TimeInterval
            if let previewCapturedAtUptime,
               previewCapturedAtUptime.isFinite,
               previewCapturedAtUptime > 0 {
                age = max(0, ProcessInfo.processInfo.systemUptime - previewCapturedAtUptime)
            } else {
                age = max(0, now.timeIntervalSince(previewCapturedAt))
            }
            let ageText = Self.durationText(age)
            let timestamp = previewCapturedAt.formatted(date: .omitted, time: .standard)
            var text = "Captured \(timestamp) · \(ageText)"
            if let previewSequence {
                text += " · frame \(previewSequence)"
            }
            if let previewGeneration {
                text += " · gen \(previewGeneration)"
            }
            return (text, age >= 5)
        }

        if hasReceivedFrame, lastFrameArrivalUptime > 0 {
            let age = max(0, ProcessInfo.processInfo.systemUptime - lastFrameArrivalUptime)
            return ("Last received frame · \(Self.durationText(age))", age >= 5)
        }
        return (previewIsCapturing ? "Capturing Android frame…" : "No current frame", false)
    }

    private static func durationText(_ duration: TimeInterval) -> String {
        if duration < 1 { return "just now" }
        if duration < 60 { return "\(Int(duration.rounded()))s ago" }
        return "\(Int((duration / 60).rounded()))m ago"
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
        let key = MeoControlKeyCodec.eventKey(for: event)
        if !key.isEmpty, allowNamedKeys || key.count == 1 {
            onKey?(key)
        }
        selectText(nil)
    }
}
