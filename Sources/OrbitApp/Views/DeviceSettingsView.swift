import AppKit
import SwiftUI
import EmulatorCore

enum DeviceSettingsSection: String, CaseIterable, Identifiable {
    case device = "Device", display = "Display", performance = "Performance", controls = "Controls"
    case data = "Data", network = "Network", media = "Sound & Camera", sensors = "Location & Sensors"
    case developer = "Developer", advanced = "All Settings"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .device: return "iphone"
        case .display: return "display"
        case .performance: return "cpu"
        case .controls: return "keyboard"
        case .data: return "internaldrive"
        case .network: return "network"
        case .media: return "speaker.wave.2"
        case .sensors: return "location"
        case .developer: return "terminal"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

struct DeviceSettingsView: View {
    let original: DeviceInstance
    let phase: DevicePhase
    let observation: RuntimeObservation?
    let catalog: SettingsCatalog?
    let save: (DeviceInstance) throws -> Void
    let storeBaseURL: URL
    @State private var draft: DeviceInstance
    @State private var section: DeviceSettingsSection? = .device
    @SceneStorage("meomeo.device-settings.section") private var restoredSection = "Device"
    @State private var error: String?
    @State private var search = ""
    @State private var showingControlsEditor = false
    @StateObject private var profileStore: ControlProfilesStore
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    init(device: DeviceInstance, phase: DevicePhase, observation: RuntimeObservation?, catalog: SettingsCatalog?, storeBaseURL: URL, save: @escaping (DeviceInstance) throws -> Void) {
        original = device; self.phase = phase; self.observation = observation; self.catalog = catalog; self.storeBaseURL = storeBaseURL; self.save = save
        _draft = State(initialValue: device)
        _profileStore = StateObject(wrappedValue: ControlProfilesStore(deviceID: device.id, baseURL: storeBaseURL))
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                List(DeviceSettingsSection.allCases, selection: $section) { s in
                    MeoLabel(s.rawValue, icon: s.symbol)
                        .padding(.vertical, 5).tag(s)
                }.listStyle(.sidebar).navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 220)
            } detail: {
                VStack(spacing: 0) {
                    if let error { ErrorBanner(message: error, dismiss: { self.error = nil }).padding([.horizontal, .top]) }
                    if section == .advanced {
                        AdvancedSettingsView(
                            catalog: catalog,
                            values: $draft.configuration.advanced,
                            fontScale: $draft.configuration.fontScale
                        )
                    } else {
                        Form {
                            switch section ?? .device {
                            case .device: deviceForm
                            case .display: displayForm
                            case .performance: performanceForm
                            case .controls: controlsForm
                            case .data: dataForm
                            case .network: networkForm
                            case .media: mediaForm
                            case .sensors: sensorsForm
                            case .developer: developerForm
                            case .advanced: EmptyView()
                            }
                        }.formStyle(.grouped)
                    }
                }.navigationTitle("\(original.name): \(section?.rawValue ?? "Device")")
            }
            Divider()
            HStack(spacing: 12) {
                Text(phase.isActive ? "Saved changes apply the next time this device starts." : "Changes apply when this device starts.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 8)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityLabel("Cancel")
                Button("Save") { saveChanges() }.keyboardShortcut(.defaultAction).accessibilityLabel("Save").disabled(draft == original)
            }.padding(16).background(.bar)
        }
        .onAppear { section = DeviceSettingsSection(rawValue: restoredSection) ?? .device }
        .onChange(of: section) { _, value in restoredSection = value?.rawValue ?? "Device" }
        .sheet(isPresented: $showingControlsEditor) {
            GameControlsEditorView(
                deviceID: original.id,
                deviceName: original.name,
                store: profileStore,
                frameSize: model.bridges[original.id]?.frameSize ?? CGSize(width: draft.configuration.displayWidth, height: draft.configuration.displayHeight),
                frameStore: model.bridges[original.id]?.frameStore,
                bridge: model.bridges[original.id]
            ) { profile in
                draft.configuration.keyMappings = profile.legacyKeyMappings
                draft.configuration.keyMappingEnabled = profile.mappingEnabled
            }
            .environmentObject(model)
        }
        .frame(minWidth: 780, idealWidth: 880, minHeight: 600, idealHeight: 700)
    }

    private var deviceForm: some View {
        Group {
            Section {
                TextField("Name", text: $draft.name)
                Picker("Profile", selection: $draft.identity.presetID) {
                    ForEach(DevicePreset.all) { p in Text(presetDisplayName(p)).tag(p.id) }
                }.onChange(of: draft.identity.presetID) { _, value in
                    guard let preset = DevicePreset.preset(id: value) else { return }
                    draft.identity.applyPreset(preset); draft.configuration.devicePreset = preset.avdPreset
                }
                Toggle("Custom profile details", isOn: $draft.identity.isCustom)
                if draft.identity.isCustom {
                    TextField("Brand", text: $draft.identity.brand)
                    TextField("Manufacturer", text: $draft.identity.manufacturer)
                    TextField("Model", text: $draft.identity.model)
                } else {
                    InfoRow(title: "Model", value: draft.identity.model, monospaced: true)
            }
            } header: { Text("Device") } footer: {
                Text("This profile sets virtual hardware and saves your profile details. Android uses the MeoMeoPlayer product model shown below.")
            }
            gpuModelForm
            Section {
                identityField("IMEI", text: $draft.identity.imei1, valid: draft.identity.imei1.isEmpty || IdentityTools.validateIMEI(draft.identity.imei1)) {
                    draft.identity.imei1 = IdentityTools.generateIMEI(seed: Data(UUID().uuidString.utf8))
                }
                identityField("IMEI 2", text: $draft.identity.imei2, valid: draft.identity.imei2.isEmpty || IdentityTools.validateIMEI(draft.identity.imei2)) {
                    draft.identity.imei2 = IdentityTools.generateIMEI(seed: Data(UUID().uuidString.utf8))
                }
                monospacedField("Serial number", text: $draft.identity.serial)
                TextField("Phone number", text: $draft.identity.phoneNumber)
            } header: { Text("Equipment Identity") } footer: {
                Text("This profile saves IMEIs and serial numbers. This build does not apply them to Android.")
            }
            Section {
                monospacedField("ICCID", text: $draft.identity.iccid)
                monospacedField("IMSI", text: $draft.identity.imsi)
                TextField("Mobile country code", text: $draft.identity.mcc)
                TextField("Mobile network code", text: $draft.identity.mnc)
                TextField("Operator", text: $draft.identity.operatorName)
            } header: { Text("SIM Profile") } footer: {
                Text("ICCID, IMSI, and phone number are passed to the virtual SIM when entered. Use 3 to 16 digits for the phone number. MCC/MNC validate the IMSI prefix. The profile saves the operator name.")
            }
            Section("Observed in Android") {
                InfoRow(title: "Model", value: observation?.model ?? "Start the device to view")
                InfoRow(title: "Android", value: observation?.androidVersion ?? "")
                InfoRow(title: "IMEI", value: observation.map { $0.imei.isEmpty ? "Unavailable" : $0.imei } ?? "Start the device to view", monospaced: true)
            }
        }
    }

    private var gpuModelForm: some View {
        Section {
            Picker("GPU profile", selection: gpuModeBinding) {
                Text("Actual Host GPU").tag(GuestGPUProfile.Mode.automatic.rawValue)
                Text("Low").tag(GuestGPUProfile.Mode.low.rawValue)
                Text("Medium").tag(GuestGPUProfile.Mode.medium.rawValue)
                Text("High").tag(GuestGPUProfile.Mode.high.rawValue)
                Text("Ultra").tag(GuestGPUProfile.Mode.ultra.rawValue)
                Text("Custom").tag(GuestGPUProfile.Mode.custom.rawValue)
            }
            .accessibilityHint("Controls the GPU identity reported to OpenGL ES applications. It does not change the Mac rendering backend.")

            if draft.configuration.gpuProfile.mode.requiresPreset {
                Picker("Model", selection: gpuPresetBinding) {
                    ForEach(GuestGPUProfile.presets(in: draft.configuration.gpuProfile.mode)) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                }
                if let preset = selectedGPUProfilePreset {
                    LabeledContent("GPU name") {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(preset.renderer)
                            Text(preset.vendor)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                    }
                }
            } else if draft.configuration.gpuProfile.mode == .custom {
                LabeledContent("Model") {
                    TextField("Required", text: gpuCustomRendererBinding)
                        .labelsHidden()
                        .accessibilityLabel("Custom GPU model")
                        .frame(maxWidth: 360)
                }
                LabeledContent("Vendor (optional)") {
                    TextField("Use actual host vendor", text: gpuCustomVendorBinding)
                        .labelsHidden()
                        .accessibilityLabel("Custom GPU vendor")
                        .frame(maxWidth: 360)
                }
                LabeledContent("GPU name") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(customGPUModelDisplay)
                        Text(customGPUVendorDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
                }
            } else {
                InfoRow(title: "GPU name", value: "Actual host GPU")
            }
        } header: {
            Text("GPU Model")
        } footer: {
            Text(draft.configuration.graphics == "host"
                ? "Changes the GPU name seen by OpenGL ES apps. Rendering still uses your Mac’s GPU, with the same available features. Applies on next start."
                : "GPU model profiles require Host GPU. Choose Host GPU in Performance to apply a model on the next start.")
        }
    }

    private var gpuModeBinding: Binding<String> {
        Binding(
            get: { draft.configuration.gpuProfile.mode.rawValue },
            set: { rawValue in
                guard let mode = GuestGPUProfile.Mode(rawValue: rawValue) else { return }
                draft.configuration.gpuProfile.mode = mode
                guard mode.requiresPreset else { return }
                let selectedID = draft.configuration.gpuProfile.presetID
                let selectedPreset = selectedID.flatMap(GuestGPUProfile.preset(id:))
                guard selectedPreset?.tier != mode else { return }
                draft.configuration.gpuProfile.presetID = GuestGPUProfile.defaultPreset(for: mode)?.id
            }
        )
    }

    private var gpuPresetBinding: Binding<String> {
        Binding(
            get: {
                draft.configuration.gpuProfile.presetID
                    ?? GuestGPUProfile.defaultPreset(for: draft.configuration.gpuProfile.mode)?.id
                    ?? ""
            },
            set: { draft.configuration.gpuProfile.presetID = $0 }
        )
    }

    private var selectedGPUProfilePreset: GuestGPUProfile.Preset? {
        guard draft.configuration.gpuProfile.mode.requiresPreset,
              let presetID = draft.configuration.gpuProfile.presetID else { return nil }
        return GuestGPUProfile.preset(id: presetID)
    }

    private var gpuCustomRendererBinding: Binding<String> {
        Binding(
            get: { draft.configuration.gpuProfile.customRenderer ?? "" },
            set: { draft.configuration.gpuProfile.customRenderer = $0 }
        )
    }

    private var gpuCustomVendorBinding: Binding<String> {
        Binding(
            get: { draft.configuration.gpuProfile.customVendor ?? "" },
            set: { draft.configuration.gpuProfile.customVendor = $0.isEmpty ? nil : $0 }
        )
    }

    private var customGPUModelDisplay: String {
        let value = draft.configuration.gpuProfile.customRenderer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "Enter a renderer model" : value
    }

    private var customGPUVendorDisplay: String {
        let value = draft.configuration.gpuProfile.customVendor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "Actual host vendor" : value
    }

    private func monospacedField(_ title: String, text: Binding<String>) -> some View {
        LabeledContent(title) { TextField(title, text: text).labelsHidden().fontDesign(.monospaced).frame(maxWidth: 350) }
    }

    private func identityField(_ title: String, text: Binding<String>, valid: Bool, generate: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: text).labelsHidden().fontDesign(.monospaced)
                    .accessibilityHint(valid ? "" : "Use a 15-digit IMEI with a valid checksum.")
                if !valid { MeoIcon("warning-circle", size: 14).foregroundStyle(.orange).help("Use a 15-digit IMEI with a valid checksum.") }
                Button(action: generate) { MeoIcon("arrow-clockwise", size: 14) }.buttonStyle(.borderless).help("Generate a virtual \(title)")
                    .accessibilityLabel("Generate a virtual \(title)")
            }.frame(maxWidth: 350)
        }
    }

    private var displayForm: some View {
        Group {
            Section("Resolution") {
                Picker("Preset", selection: resolutionBinding) {
                    Text("1600 × 900 · Landscape").tag("1600x900")
                    Text("1920 × 1080 · Landscape").tag("1920x1080")
                    Text("1280 × 720 · Landscape").tag("1280x720")
                    Text("1080 × 1920 · Portrait").tag("1080x1920")
                    Text("Custom").tag("custom")
                }
                TextField("Width", value: $draft.configuration.displayWidth, format: .number.grouping(.never))
                TextField("Height", value: $draft.configuration.displayHeight, format: .number.grouping(.never))
                Picker("Pixel density", selection: $draft.configuration.displayDPI) {
                    ForEach([160, 200, 240, 280, 320, 400, 480, 640], id: \.self) { Text("\($0) DPI").tag($0) }
                }
            }
            Section("Accessibility") {
                Picker("Font scale", selection: $draft.configuration.fontScale) {
                    ForEach(DeviceConfiguration.fontScaleOptions, id: \.self) { value in
                        Text(DeviceConfiguration.fontScaleLabel(value)).tag(value)
                    }
                }
                SectionCaption(text: "Applied to Android when this device starts. MeoMeoPlayer reads the value back before the device is reported ready.")
            }
            Section("Player") {
                Toggle("Open player when the device starts", isOn: $draft.configuration.openPlayerOnStart)
                Toggle("Keep the Android screen awake", isOn: $draft.configuration.keepAwake)
                Toggle("Share clipboard with Android", isOn: $draft.configuration.clipboardEnabled)
            }
            Section("Frame Rate") {
                Picker("Android rendering target", selection: $draft.configuration.maxFPS) {
                    ForEach([30, 60, 90, 120, 240], id: \.self) { Text("\($0) Hz").tag($0) }
                }
                SectionCaption(text: "Requests an Android target up to 240 Hz, depending on engine support. Mac display capture is capped by the lowest connected display rate, with a 60 Hz fallback. This does not unlock a game's frame-rate options.")
            }
        }
    }

    private var resolutionBinding: Binding<String> {
        Binding(get: {
            let value = "\(draft.configuration.displayWidth)x\(draft.configuration.displayHeight)"
            return ["1600x900", "1920x1080", "1280x720", "1080x1920"].contains(value) ? value : "custom"
        }, set: { value in
            let parts = value.split(separator: "x").compactMap { Int($0) }
            if parts.count == 2 { draft.configuration.displayWidth = parts[0]; draft.configuration.displayHeight = parts[1] }
        })
    }

    private func presetDisplayName(_ preset: DevicePreset) -> String {
        preset.name.hasPrefix(preset.brand + " ") ? preset.name : "\(preset.brand) \(preset.name)"
    }

    private var performanceForm: some View {
        Group {
            Section {
                Picker("CPU cores", selection: $draft.configuration.cpuCount) {
                    ForEach(1...min(16, ProcessInfo.processInfo.processorCount), id: \.self) { Text("\($0) cores").tag($0) }
                }
                Picker("Memory", selection: $draft.configuration.memoryMB) {
                    ForEach([1024, 2048, 3072, 4096, 6144, 8192, 12288], id: \.self) { Text("\($0 / 1024) GB\($0 == 3072 ? " · Light" : $0 == 4096 ? " · Recommended" : "")").tag($0) }
                }
                InfoRow(title: "Mac memory", value: ByteCountFormatter.orbit(Int64(ProcessInfo.processInfo.physicalMemory)))
            } header: { Text("Resources") } footer: { Text("Leave memory available for macOS and other apps. Each running device reserves its own resources.") }
            Section("Graphics") {
                Picker("Renderer", selection: $draft.configuration.graphics) {
                    Text("Automatic").tag("auto")
                    Text("Host GPU").tag("host")
                    Text("Software · SwiftShader").tag("swiftshader")
                }
                SectionCaption(text: "Host GPU uses the Mac's graphics hardware and is the default for new Apple Silicon devices. Automatic may select software rendering. Android reports the renderer in use.")
            }
            Section("Startup") {
                Toggle("Quick Boot", isOn: $draft.configuration.quickBoot)
                SectionCaption(text: "Restore the last saved boot state when compatible. Turn it off for a cold boot.")
            }
        }
    }

    private var controlsForm: some View {
        Group {
            Section("Keyboard Mapping") {
                Toggle("Use keyboard mappings in the player", isOn: $draft.configuration.keyMappingEnabled)
                SectionCaption(text: "Enter one unique character per mapping; letter case is ignored. For Space, press the spacebar instead of typing its name.")
                ForEach($draft.configuration.keyMappings) { $mapping in
                    HStack {
                        TextField("Key", text: $mapping.key).frame(width: 60)
                        TextField("Label", text: $mapping.label)
                        TextField("X", value: $mapping.x, format: .number.precision(.fractionLength(2))).frame(width: 65)
                        TextField("Y", value: $mapping.y, format: .number.precision(.fractionLength(2))).frame(width: 65)
                        Button(role: .destructive) { draft.configuration.keyMappings.removeAll { $0.id == mapping.id } } label: { MeoIcon("minus-circle", size: 14) }.buttonStyle(.borderless).help("Remove mapping").accessibilityLabel("Remove key mapping")
                    }
                }
                Button { draft.configuration.keyMappings.append(.init(key: "", x: 0.5, y: 0.5)) } label: { MeoLabel("Add Mapping", icon: "plus") }
            }
            Section("Game Control Profiles") {
                Button {
                    showingControlsEditor = true
                } label: {
                    MeoLabel("Open game controls editor…", icon: "game-controller")
                }
                SectionCaption(text: "Save a profile for each game with display markers, keyboard triggers, analog sticks, swipes, scroll, and pinch. Keyboard mappings update when you save.")
            }
            Section("Player Shortcuts") {
                InfoRow(title: "Home", value: "Home button in the toolbar")
                InfoRow(title: "Back", value: "Escape")
                InfoRow(title: "Paste text", value: "⌘V")
                InfoRow(title: "Install APK", value: "Drag an APK into the player")
            }
        }
    }

    private var dataForm: some View {
        Group {
            Section("Storage") {
                Picker("Data partition", selection: $draft.configuration.diskGB) {
                    ForEach([8, 16, 32, 64, 128], id: \.self) { Text("\($0) GB").tag($0) }
                }
                SectionCaption(text: "The partition size is set when the device is created. Existing user data is never resized or erased automatically.")
            }
            Section("Snapshots & Reset") {
                SectionCaption(text: "Manage snapshots in the player's Device Controls menu. Reset this device from Device Library's Actions. Reset erases installed apps and Android user data.")
            }
            Section("Notes") {
                TextEditor(text: $draft.notes).frame(minHeight: 140).font(.body)
            }
        }
    }

    private var networkForm: some View {
        Group {
            Section {
                TextField("DNS servers", text: $draft.configuration.dnsServers, prompt: Text("Use system DNS"))
                TextField("HTTP proxy", text: $draft.configuration.proxy, prompt: Text("http://host:port"))
                Picker("Speed", selection: $draft.configuration.networkSpeed) {
                    Text("Full speed").tag("full"); Text("LTE").tag("lte"); Text("HSDPA").tag("hsdpa"); Text("EDGE").tag("edge"); Text("GPRS").tag("gprs")
                }
                Picker("Latency", selection: $draft.configuration.networkLatency) {
                    Text("None").tag("none"); Text("LTE").tag("lte"); Text("UMTS").tag("umts"); Text("EDGE").tag("edge"); Text("GPRS").tag("gprs")
                }
            } header: { Text("Connection") } footer: { Text("The Android guest uses a private emulator network. These settings apply to this device.") }
            Section {
                monospacedField("Wi-Fi MAC profile", text: $draft.identity.wifiMAC)
                monospacedField("Bluetooth MAC profile", text: $draft.identity.bluetoothMAC)
            } header: { Text("Interface Identity") } footer: { Text("This profile saves these MAC addresses. This build does not apply them to Android network interfaces.") }
        }
    }

    private var mediaForm: some View {
        Group {
            Section("Sound") {
                Toggle("Play Android audio", isOn: $draft.configuration.audioEnabled)
                Toggle("Allow microphone input", isOn: $draft.configuration.microphoneEnabled)
                if draft.configuration.microphoneEnabled {
                    PermissionRecoveryHint(destination: .microphone)
                }
            }
            Section("Camera") {
                Toggle("Enable virtual camera", isOn: $draft.configuration.cameraEnabled)
                SectionCaption(text: "The virtual camera provides an emulated scene. This switch does not enable access to your Mac's camera.")
            }
        }
    }

    private var sensorsForm: some View {
        Group {
            Section("Region") {
                InfoRow(title: "Language", value: "Managed in Android Settings")
                TextField("Time zone", text: $draft.configuration.timeZone, prompt: Text("Asia/Ho_Chi_Minh"))
            }
            Section("Live Controls") {
                SectionCaption(text: "Adjust location, battery, and rotation in the player's Device Controls menu while Android is running.")
            }
        }
    }

    private var developerForm: some View {
        Group {
            Section("Android System") {
                MeoLabel(model.managedSystemStatus, icon: model.managedSystemReady ? "checkmark.seal.fill" : "shippingbox")
                    .foregroundStyle(model.managedSystemReady ? .green : .orange)
                if let release = model.managedSystemRelease, !release.isEmpty {
                    InfoRow(title: "Release", value: release)
                }
                SectionCaption(text: "All devices share one MeoMeo Android system. Manage it in Settings → Runtime.")
                if !model.managedSystemReady {
                    HStack {
                        Text(model.managedSystemDetail).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Install…") { model.installManagedSystem() }
                            .disabled(model.managedSystemBusy)
                    }
                }
            }
            Section {
                Toggle("Root on next start", isOn: $draft.configuration.rootEnabled)
                Toggle("Writable Android system", isOn: $draft.configuration.writableSystem)
                InfoRow(title: "Current ADB UID", value: observation?.rootUID ?? "Not connected", monospaced: true)
            } header: { Text("Root & Debugging") } footer: { Text("For live root controls and app grants, open Developer Tools → Root.") }
            Section("Google Services") {
                InfoRow(title: "Play Integrity", value: "Reported by the app or service making the request")
                SectionCaption(text: "Model, IMEI, and root preferences do not issue device certificates or Integrity verdicts.")
            }
        }
    }

    private func saveChanges() {
        do {
            draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !draft.name.isEmpty else { throw OrbitError.message("Enter a device name.") }
            try draft.configuration.validate()
            for (label, value) in [("IMEI", draft.identity.imei1), ("IMEI 2", draft.identity.imei2)] {
                if !value.isEmpty && !IdentityTools.validateIMEI(value) { throw OrbitError.message("\(label) needs 15 digits and a valid checksum.") }
            }
            if draft.identity != original.identity { draft.identity.epoch = original.identity.epoch + 1 }
            try save(draft); dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct AdvancedSettingsView: View {
    let catalog: SettingsCatalog?
    @Binding var values: [String: JSONValue]
    @Binding var fontScale: Double
    @State private var search = ""
    @State private var showUnavailable = false
    private static let repeatedConfigurationOnlyDescription = "Stored in the device configuration. This version cannot apply it to Android."

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                MeoIcon("magnifying-glass", size: 14).foregroundStyle(.secondary)
                TextField("Search all settings", text: $search).textFieldStyle(.plain)
                Toggle("Include unavailable", isOn: $showUnavailable).toggleStyle(.checkbox).font(.callout)
            }.padding(14)
            Divider()
            if let catalog {
                Form {
                    Section {
                        SectionCaption(text: "Edit settings in the panels on the left. This list is read-only. Configuration only values do not change Android; unset values show defaults.")
                    }
                    if hasMatchingSettings(in: catalog) {
                        ForEach(catalog.groups) { group in
                            let settings = filteredSettings(in: group)
                            if !settings.isEmpty {
                                Section(group.title) {
                                    ForEach(settings) { s in
                                        VStack(alignment: .leading, spacing: 5) {
                                            HStack(alignment: .firstTextBaseline) {
                                                Text(s.title)
                                                Spacer()
                                                Text(displayValue(for: s))
                                                    .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                                                    .lineLimit(2).frame(maxWidth: 250, alignment: .trailing)
                                            }
                                            if let description = rowDescription(for: s) {
                                                Text(description).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Text(capabilityLabel(s.applicationCapability)).font(.caption2).foregroundStyle(.tertiary)
                                        }.padding(.vertical, 3)
                                    }
                                }
                            }
                        }
                    } else {
                        Section {
                            EmptyState(
                                symbol: "magnifying-glass",
                                title: "No matching settings",
                                message: showUnavailable ? "Try another search." : "Try another search or include unavailable settings."
                            )
                            .frame(maxWidth: .infinity, minHeight: 220)
                        }
                    }
                }.formStyle(.grouped)
            } else { EmptyState(symbol: "slider.horizontal.3", title: "Advanced settings unavailable", message: "Advanced settings could not be loaded.") }
        }
    }

    private func filteredSettings(in group: CatalogGroup) -> [SettingDescriptor] {
        group.settings.filter { setting in
            (showUnavailable || setting.editorEnabled) &&
                (search.isEmpty || "\(setting.title) \(setting.key) \(setting.description)".localizedCaseInsensitiveContains(search))
        }
    }

    private func hasMatchingSettings(in catalog: SettingsCatalog) -> Bool {
        catalog.groups.contains { !filteredSettings(in: $0).isEmpty }
    }

    private func rowDescription(for setting: SettingDescriptor) -> String? {
        setting.applicationCapability == .configOnly && setting.description == Self.repeatedConfigurationOnlyDescription ? nil : setting.description
    }

    private func displayValue(for setting: SettingDescriptor) -> String {
        if setting.id == "font_scale" {
            return DeviceConfiguration.fontScaleLabel(fontScale)
        }
        return (values[setting.key] ?? setting.defaultValue).displayValue
    }

    private func capabilityLabel(_ capability: SettingApplicationCapability) -> String {
        switch capability {
        case .configOnly: return "Configuration only"
        case .providerObservation: return "Observed"
        case .unavailable: return "Unavailable"
        case .implemented: return "Implemented"
        }
    }
}
