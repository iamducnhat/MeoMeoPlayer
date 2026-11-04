import AppKit
import SwiftUI
import UniformTypeIdentifiers
import EmulatorCore
import EmulatorPlatform

struct PlayerView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var dropTarget = false
    @State private var showLocation = false
    @State private var showMotionSensors = false
    @State private var showControlsHelp = false
    @State private var showControlsSettings = false
    @State private var showMacroManager = false
    @State private var showMedia = false
    @ObservedObject private var workspace: ControlsEditorWorkspace
    @ObservedObject private var controlProfileStore: ControlProfilesStore
    @StateObject private var foregroundWatcher: ForegroundPackageWatcher
    @State private var controlHintsVisible = true
    @State private var controlHintLabelsVisible = true
    @State private var controlHintGuidesVisible = true
    @State private var controlHintsOpacity = 0.84
    @State private var measuredPlayerChrome = PlayerWindowChromeMeasurement()
    @State private var displayFocusRequest = 0
    @State private var rotationInFlight = false
    @State private var relativeMouseCaptureRequested = false

    init(id: UUID, workspace: ControlsEditorWorkspace) {
        self.id = id
        self.workspace = workspace
        self.controlProfileStore = workspace.store
        _foregroundWatcher = StateObject(wrappedValue: ForegroundPackageWatcher())
    }

    private var playerGuestSize: PlayerWindowSize {
        let configuration = model.activeConfigurations[id] ?? model.device(id)?.configuration
        let width = configuration.map { Double(max(1, $0.displayWidth)) } ?? 1600
        let height = configuration.map { Double(max(1, $0.displayHeight)) } ?? 900
        return PlayerWindowSize(width: width, height: height)
    }

    private var activeHostControlProfile: HostControlProfile? {
        controlProfileStore.profile(forPackageIdentifier: foregroundWatcher.packageIdentifier)
    }

    private var activeCoreControlProfile: ControlProfile? {
        activeHostControlProfile?.coreProfile
    }

    private var activeProfileIdentity: String {
        "\(foregroundWatcher.packageIdentifier ?? ""):\(controlProfileStore.selectedID?.uuidString ?? "")"
    }

    private var canCapturePointer: Bool {
        guard model.phase(id) == .running, !workspace.isEditing,
              model.activeConfigurations[id]?.keyMappingEnabled == true else { return false }
        return activeCoreControlProfile?.bindings.contains { binding in
            switch binding.action {
            case .aim, .aimedSkill: return true
            default: return false
            }
        } == true
    }

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                ErrorBanner(message: error, dismiss: { model.error = nil })
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.bar)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: PlayerWindowChromeMeasurementKey.self,
                                value: PlayerWindowChromeMeasurement(top: proxy.size.height)
                            )
                        }
                    }
            }
            ZStack {
                // Keep the Android guest canvas black while it is active. The
                // stopped/failed placeholder is host UI, so it uses the
                // window's semantic background and semantic text colors. A
                // black host placeholder makes inactive native controls lose
                // contrast when the window is not key.
                if model.phase(id).isActive {
                    Color.black
                } else {
                    Color(nsColor: .windowBackgroundColor)
                }
                if model.phase(id).isActive, let configuration = model.activeConfigurations[id], let bridge = model.bridges[id] {
                    AndroidDisplayView(
                        bridge: bridge,
                        mappings: configuration.keyMappings,
                        mappingEnabled: configuration.keyMappingEnabled,
                        controlProfile: activeCoreControlProfile,
                        contactCoordinator: model.inputCoordinator(id),
                        clipboardEnabled: configuration.clipboardEnabled,
                        scrollSensitivity: MeoInputPreferences.scrollSensitivity(configuration.advanced),
                        invertScroll: MeoInputPreferences.scrollDirection(configuration.advanced) == .inverted,
                        keyboardCapture: MeoInputPreferences.keyboardCapture(configuration.advanced),
                        inputEnabled: !workspace.isEditing && !bridge.hasFatalDisplayError,
                        focusRequest: displayFocusRequest,
                        relativeMouseCaptureRequested: relativeMouseCaptureRequested,
                        onRelativeMouseCaptureChange: { captured, error in
                            relativeMouseCaptureRequested = captured
                            if let error { model.error = error }
                        }
                    )
                    if !workspace.isEditing, controlHintsVisible, let profile = activeHostControlProfile {
                        PlayerControlHintsOverlay(
                            profile: profile,
                            bridge: bridge,
                            fallbackGuestSize: playerGuestSize,
                            showLabels: controlHintLabelsVisible,
                            showGuides: controlHintGuidesVisible
                        )
                        .opacity(controlHintsOpacity)
                    }
                    if workspace.isEditing {
                        LiveControlsEditorOverlay(
                            workspace: workspace,
                            guestSize: bridge.frameSize.width > 0 ? bridge.frameSize : CGSize(width: playerGuestSize.width, height: playerGuestSize.height),
                            placementEnabled: model.phase(id) == .running
                        )
                    }
                    DisplayConnectionOverlay(bridge: bridge, progress: model.progress[id], retry: {
                        model.reconnectDisplay(id)
                        displayFocusRequest &+= 1
                    }, showLog: { model.revealRuntimeLog(id) }, stop: { model.stop(id) })
                    if model.phase(id) == .paused {
                        VStack(spacing: 12) {
                            MeoIcon("pause.circle.fill", size: 46)
                                .foregroundStyle(.secondary)
                            Text("Paused").font(.headline)
                            Button("Resume") { model.togglePause(id) }.buttonStyle(.borderedProminent)
                        }
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityElement(children: .combine)
                    }
                } else {
                    VStack(spacing: 16) {
                        if model.phase(id).isActive {
                            ProgressView().tint(.white).controlSize(.large)
                            Text(model.progress[id] ?? "Starting Android…")
                                .foregroundStyle(.white.opacity(0.7))
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .frame(maxWidth: 420)
                        } else {
                            MeoIcon("power", size: 42).foregroundStyle(.secondary)
                            Text(model.device(id)?.name ?? "Device unavailable")
                                .font(.title3.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if model.device(id) != nil {
                                if !model.managedSystemReady {
                                    Text(model.managedSystemDetail)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: 420)
                                    if model.managedSystemBusy {
                                        ProgressView().tint(.white)
                                    } else {
                                        Button {
                                            model.settingsTab = .runtime
                                            openSettings()
                                        } label: {
                                            MeoLabel("Runtime Settings…", icon: "gear", iconSize: 15)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.large)
                                    }
                                } else {
                                    Button {
                                        model.start(id)
                                    } label: {
                                        MeoLabel(model.phase(id) == .failed ? "Try Again" : "Start Device", icon: "play.fill", iconSize: 15)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.large)
                                    .help("Start Android device")
                                }
                                if model.phase(id) == .failed {
                                    Button {
                                        model.revealRuntimeLog(id)
                                    } label: {
                                        MeoLabel("Open Runtime Log…", icon: "text-align-left", iconSize: 14)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 4)
                                    .help("View details of the Android startup failure")
                                }
                            }
                        }
                    }
                }
                if dropTarget {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(10)
                    MeoLabel("Install APK", icon: "arrow.down.app", iconSize: 21)
                        .font(.title3.weight(.semibold))
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTarget, perform: acceptDrop)
            Divider()
            HStack(spacing: 10) {
                PhaseIndicator(phase: model.phase(id))
                    .fixedSize(horizontal: true, vertical: false)
                if let filename = model.apkInstallFilename[id], let status = model.apkInstallStatus[id] {
                    HStack(spacing: 6) {
                        if model.isAPKInstallInProgress(id) {
                            ProgressView().controlSize(.small)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(filename).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            Text(status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: 240, alignment: .leading)
                        if model.isAPKInstallInProgress(id) {
                            Button {
                                model.cancelAPKInstall(id)
                            } label: {
                                MeoIcon("xmark.circle", size: 14)
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .help("Cancel APK installation")
                            .accessibilityLabel("Cancel APK installation")
                        }
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        if let session = model.sessions[id] {
                            Text(session.adbSerial)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .fixedSize(horizontal: true, vertical: false)
                                .help("ADB serial for this Android session")
                        }
                        Spacer(minLength: 0)
                        if let bridge = model.bridges[id] {
                            FrameRateLabel(bridge: bridge)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if let configuration = model.activeConfigurations[id] ?? model.device(id)?.configuration {
                            if let bridge = model.bridges[id] {
                                DisplaySizeLabel(bridge: bridge, fallbackWidth: configuration.displayWidth, fallbackHeight: configuration.displayHeight)
                                    .fixedSize(horizontal: true, vertical: false)
                            } else {
                                Text("\(configuration.displayWidth) × \(configuration.displayHeight)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        if let bridge = model.bridges[id] {
                            FrameRateLabel(bridge: bridge)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if let configuration = model.activeConfigurations[id] ?? model.device(id)?.configuration {
                            if let bridge = model.bridges[id] {
                                DisplaySizeLabel(bridge: bridge, fallbackWidth: configuration.displayWidth, fallbackHeight: configuration.displayHeight)
                                    .fixedSize(horizontal: true, vertical: false)
                            } else {
                                Text("\(configuration.displayWidth) × \(configuration.displayHeight)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    HStack {
                        Spacer(minLength: 0)
                        if let configuration = model.activeConfigurations[id] ?? model.device(id)?.configuration {
                            if let bridge = model.bridges[id] {
                                DisplaySizeLabel(bridge: bridge, fallbackWidth: configuration.displayWidth, fallbackHeight: configuration.displayHeight)
                                    .fixedSize(horizontal: true, vertical: false)
                            } else {
                                Text("\(configuration.displayWidth) × \(configuration.displayHeight)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: PlayerWindowChromeMeasurementKey.self,
                        value: PlayerWindowChromeMeasurement(bottom: proxy.size.height)
                    )
                }
            }
        }
        .navigationTitle(model.device(id)?.name ?? "Android Player")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                AndroidNavigationButton(kind: .back, enabled: model.phase(id) == .running) {
                    sendAndroidKeyAndRestoreDisplayFocus(4)
                }
                AndroidNavigationButton(kind: .home, enabled: model.phase(id) == .running) {
                    sendAndroidKeyAndRestoreDisplayFocus(3)
                }
                AndroidNavigationButton(kind: .recent, enabled: model.phase(id) == .running) {
                    sendAndroidKeyAndRestoreDisplayFocus(187)
                }
            }
            ToolbarItemGroup {
                CaptureToolbarControl(
                    controller: model.screenRecorder(id),
                    enabled: model.phase(id) == .running,
                    screenshot: { model.screenshot(id) },
                    reportError: { model.error = $0 }
                )
                Button { rotate() } label: {
                    MeoLabel("Rotate Display", icon: "arrow-clockwise")
                }
                .disabled(model.phase(id) != .running || rotationInFlight)
                .help("Rotate Android display clockwise")
                .accessibilityLabel("Rotate Android display clockwise")
                Button { model.installAPK(id) } label: { MeoLabel("Install APK", icon: "square.and.arrow.down") }
                    .help("Install APK")
                    .disabled(model.phase(id) != .running || model.isAPKInstallInProgress(id))
                Menu {
                    Button("Rotate Display") { rotate() }
                        .disabled(rotationInFlight)
                    Button("Volume Up") { sendAndroidKeyAndRestoreDisplayFocus(24) }
                    Button("Volume Down") { sendAndroidKeyAndRestoreDisplayFocus(25) }
                    Button("Power Button") { sendAndroidKeyAndRestoreDisplayFocus(26) }
                    Divider()
                    Button("Set Location…") { showLocation = true }
                    Button("Motion Sensors…") { showMotionSensors = true }
                    Button("Battery 100%") { setBattery(100) }
                    Button("Battery 20%") { setBattery(20) }
                    Divider()
                    Button { showMedia = true } label: {
                        MeoLabel("Files & Media…", icon: "folder-open")
                    }
                    Button("Developer Tools…") { openWindow(id: "developer", value: id) }
                    Button("Snapshots…") { openWindow(id: "snapshots", value: id) }
                } label: { MeoLabel("Device Controls", icon: "iphone.gen3.radiowaves.left.and.right") }
                    .disabled(model.phase(id) != .running).help("Device Controls")
                Button { model.openControlsEditor(id) } label: {
                    MeoLabel("Controls Editor", icon: "keyboard")
                }
                .help("Edit game controls (⇧⌘A)")
                Menu {
                    Button("Input Settings…") { showControlsSettings = true }
                    Button("Keyboard & Controls Help…") { showControlsHelp = true }
                    Toggle("Lock Pointer for Aiming", isOn: Binding(
                        get: { relativeMouseCaptureRequested },
                        set: { requestPointerCapture($0) }
                    ))
                        .disabled(!canCapturePointer && !relativeMouseCaptureRequested)
                        .help("Enable an Aim or aimed Skill mapping, then lock the pointer. Press Escape to release it.")
                    Divider()
                    Toggle("Show control hints", isOn: $controlHintsVisible)
                    Toggle("Show marker labels", isOn: $controlHintLabelsVisible)
                    Toggle("Show placement guides", isOn: $controlHintGuidesVisible)
                    Divider()
                    Slider(value: $controlHintsOpacity, in: 0.25...1, step: 0.05) {
                        Text("Hint opacity")
                    }
                    Text(controlHintsOpacity, format: .percent.precision(.fractionLength(0)))
                        .foregroundStyle(.secondary)
                } label: {
                    MeoLabel("Control hints", icon: "game-controller")
                }
                    .disabled(activeHostControlProfile == nil)
                    .help("Show or hide the saved game control hints")
                MacroToolbarControl(
                    controller: model.macroController(id),
                    showManager: { showMacroManager = true }
                )
                Button { openWindow(id: "device-settings", value: id) } label: { MeoLabel("Settings", icon: "slider.horizontal.3") }
                    .help("Device Settings")
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup(placement: .primaryAction) {
                if model.phase(id).isActive {
                    Button { model.togglePause(id) } label: {
                        MeoLabel(model.phase(id) == .paused ? "Resume" : "Pause", icon: model.phase(id) == .paused ? "play.fill" : "pause.fill")
                    }
                        .disabled(![.running, .paused].contains(model.phase(id)))
                    Button { model.stop(id) } label: { MeoLabel("Stop", icon: "stop.fill") }
                        .disabled(model.phase(id) == .stopping)
                } else {
                    Button { model.start(id) } label: { MeoLabel("Start", icon: "play.fill") }
                        .disabled(!model.managedSystemReady)
                        .help(model.managedSystemReady ? "Start Android device" : "Finish MeoMeo Android setup in Settings first")
                }
            }
        }
        .sheet(isPresented: $showLocation) { LocationSheet(id: id) }
        .sheet(isPresented: $showMotionSensors) {
            if let bridge = model.bridges[id] {
                MotionSensorsView(bridge: bridge)
            } else {
                VStack {
                    EmptyState(symbol: "power", title: "Android is stopped", message: "Start this device to use motion sensors.")
                    Button("Done") { showMotionSensors = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding()
            }
        }
        .sheet(isPresented: $showControlsHelp) { ControlsHelpSheet(id: id) }
        .sheet(isPresented: $showControlsSettings) { ControlsSettingsView(id: id).environmentObject(model) }
        .sheet(isPresented: $showMacroManager) { MacroManagerView(id: id) }
        .sheet(isPresented: $showMedia) { MediaTransferView(id: id).environmentObject(model) }
        .onAppear {
            syncControlHints()
            updateForegroundWatcher()
        }
        .onDisappear {
            relativeMouseCaptureRequested = false
            foregroundWatcher.stop()
        }
        .onChange(of: model.phase(id)) { _, _ in
            if model.phase(id) != .running { relativeMouseCaptureRequested = false }
            updateForegroundWatcher()
        }
        .onChange(of: workspace.isEditing) { _, isEditing in
            if isEditing { relativeMouseCaptureRequested = false }
        }
        .onChange(of: model.sessions[id]?.epoch) { _, _ in
            updateForegroundWatcher()
        }
        .onChange(of: foregroundWatcher.packageIdentifier) { _, _ in
            syncControlHints()
        }
        .onChange(of: activeProfileIdentity) { _, _ in
            relativeMouseCaptureRequested = false
            syncControlHints()
        }
        .onChange(of: showControlsSettings) { _, isPresented in
            if !isPresented {
                controlProfileStore.load()
                syncControlHints()
            }
        }
        .onPreferenceChange(PlayerWindowChromeMeasurementKey.self) { measurement in
            if measuredPlayerChrome != measurement {
                measuredPlayerChrome = measurement
            }
        }
        .background {
            let chrome = PlayerWindowChrome(
                top: Double(measuredPlayerChrome.top),
                bottom: Double(measuredPlayerChrome.bottom)
            )
            Group {
                if let bridge = model.bridges[id] {
                    PlayerWindowSizingSource(
                        bridge: bridge,
                        fallbackGuestSize: playerGuestSize,
                        chrome: chrome
                    )
                } else {
                    PlayerWindowSizingView(guestSize: playerGuestSize, chrome: chrome)
                }
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .focusedSceneValue(\.orbitDeviceID, id)
        .focusedSceneValue(\.orbitRotateDevice) { rotate() }
        .focusedSceneValue(\.orbitPlayerInputActions, OrbitPlayerInputActions(
            showMotionSensors: { showMotionSensors = true },
            canCapturePointer: canCapturePointer,
            pointerCaptureRequested: relativeMouseCaptureRequested,
            togglePointerCapture: { requestPointerCapture(!relativeMouseCaptureRequested) }
        ))
        .focusedSceneObject(workspace.isEditing ? workspace : nil)
    }

    private func requestPointerCapture(_ requested: Bool) {
        guard !requested || canCapturePointer else { return }
        relativeMouseCaptureRequested = requested
        if requested { displayFocusRequest &+= 1 }
    }

    private func syncControlHints() {
        guard let overlay = activeHostControlProfile?.overlay else {
            controlHintsVisible = false
            controlHintLabelsVisible = true
            controlHintGuidesVisible = true
            controlHintsOpacity = 0.84
            return
        }
        controlHintsVisible = overlay.isVisible
        controlHintLabelsVisible = overlay.showLabels
        controlHintGuidesVisible = overlay.showGuides
        controlHintsOpacity = min(1, max(0.25, overlay.opacity))
    }

    private func sendAndroidKeyAndRestoreDisplayFocus(_ code: Int) {
        model.sendKey(id, code)
        displayFocusRequest &+= 1
    }

    private func updateForegroundWatcher() {
        guard model.phase(id) == .running,
              let client = model.client(id),
              let session = model.sessions[id],
              let bootID = model.observations[id]?.bootID,
              !bootID.isEmpty else {
            foregroundWatcher.stop()
            return
        }
        foregroundWatcher.start(
            client: client,
            expectedEpoch: session.epoch,
            expectedBootID: bootID,
            sessionIsCurrent: { @MainActor in
                model.phase(id) == .running && model.sessions[id]?.epoch == session.epoch
            }
        )
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard model.phase(id) == .running, !model.isAPKInstallInProgress(id),
              let expectedEpoch = model.sessions[id]?.epoch else { return false }
        guard providers.count == 1, let provider = providers.first else {
            model.error = "Drop one APK at a time to install it."
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
            let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            Task { @MainActor in
                if let error { model.report(error, id: id); return }
                guard let url, url.isFileURL, url.pathExtension.lowercased() == "apk" else {
                    model.error = "Choose an Android app file (.apk)."
                    return
                }
                guard model.sessions[id]?.epoch == expectedEpoch else {
                    model.error = "The Android session changed while reading the APK. Try again."
                    return
                }
                model.installAPK(id, url: url)
            }
        }
        return true
    }

    private func rotate() {
        guard model.phase(id) == .running,
              !rotationInFlight,
              let client = model.client(id),
              let expectedSessionEpoch = model.sessions[id]?.epoch,
              let expectedBridge = model.bridges[id] else { return }
        rotationInFlight = true
        Task { @MainActor in
            defer { rotationInFlight = false }
            do {
                guard model.phase(id) == .running,
                      model.sessions[id]?.epoch == expectedSessionEpoch,
                      model.bridges[id] === expectedBridge else {
                    return
                }
                // The watcher/bridge is authoritative when a fresh frame has
                // validated the WMS rotation. The settings value can lag the
                // actual display state after a guest rotation or reconnect, so
                // use it only before the first validated presentation frame.
                let rotation: GuestDisplayRotation
                if expectedBridge.guestDisplayOrientationAvailable,
                   let presentedRotation = expectedBridge.presentationTransform?.rotation {
                    rotation = presentedRotation
                } else {
                    let current = try await client.shell(["settings", "get", "system", "user_rotation"])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    rotation = Int(current)
                        .flatMap(GuestDisplayRotation.init(rawValue:))
                        ?? .r0
                }
                let nextRotation = rotation.nextClockwise
                guard model.phase(id) == .running,
                      model.sessions[id]?.epoch == expectedSessionEpoch else {
                    return
                }
                _ = try await client.shell(["settings", "put", "system", "accelerometer_rotation", "0"])
                guard model.phase(id) == .running,
                      model.sessions[id]?.epoch == expectedSessionEpoch else {
                    return
                }
                _ = try await client.shell(["settings", "put", "system", "user_rotation", String(nextRotation.rawValue)])
                // The settings command only changes WMS state. The watcher
                // and native frame path publish the corresponding
                // presentation transform asynchronously. Keep the action
                // fenced until that transform is visible so a fast second
                // click cannot read the old rotation and submit the same
                // value again. Legacy bridges have no authenticated watcher
                // transform, so they retain the immediate command semantics.
                guard await waitForPresentedRotation(
                    nextRotation,
                    bridge: expectedBridge,
                    sessionEpoch: expectedSessionEpoch
                ) else {
                    return
                }
            } catch { model.report(error, id: id) }
        }
    }

    /// Wait for the managed display pipeline to publish the rotation that WMS
    /// accepted. The bridge is MainActor-owned, so this async poll yields to
    /// watcher callbacks and frame publication between checks. A timeout is
    /// deliberately non-destructive: an Android app may hold a fixed
    /// orientation, in which case the next action must re-read the actual
    /// presentation state instead of forcing another settings write.
    @MainActor
    private func waitForPresentedRotation(
        _ expectedRotation: GuestDisplayRotation,
        bridge: DisplayBridge,
        sessionEpoch: UUID
    ) async -> Bool {
        guard bridge.requiresGuestDisplayOrientation else {
            return true
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            guard !Task.isCancelled,
                  model.phase(id) == .running,
                  model.sessions[id]?.epoch == sessionEpoch,
                  model.bridges[id] === bridge else {
                return false
            }
            if bridge.guestDisplayOrientationAvailable,
               bridge.presentationTransform?.rotation == expectedRotation {
                return true
            }
            do {
                try await Task.sleep(for: .milliseconds(25))
            } catch {
                return false
            }
        }

        guard !Task.isCancelled,
              model.phase(id) == .running,
              model.sessions[id]?.epoch == sessionEpoch,
              model.bridges[id] === bridge else {
            return false
        }
        return bridge.guestDisplayOrientationAvailable
            && bridge.presentationTransform?.rotation == expectedRotation
    }
    private func setBattery(_ level: Int) {
        guard let client = model.client(id) else { return }
        Task { do { try await client.setBatteryLevel(level) } catch { model.report(error, id: id) } }
    }


}

/// Lightweight, non-interactive annotations over the real Android frame.
/// The input surface remains underneath and receives every click/gesture; the
/// overlay only explains the saved profile while a game is being configured.
private struct PlayerControlHintsOverlay: View {
    let profile: HostControlProfile
    @ObservedObject var bridge: DisplayBridge
    let fallbackGuestSize: PlayerWindowSize
    let showLabels: Bool
    let showGuides: Bool

    var body: some View {
        GeometryReader { proxy in
            let currentGuestSize = validGuestSize
            let guestWidth = max(1, currentGuestSize.width)
            let guestHeight = max(1, currentGuestSize.height)
            let scale = min(proxy.size.width / guestWidth, proxy.size.height / guestHeight)
            let contentWidth = guestWidth * scale
            let contentHeight = guestHeight * scale
            let originX = (proxy.size.width - contentWidth) / 2
            let originY = (proxy.size.height - contentHeight) / 2

            ZStack(alignment: .topLeading) {
                if showGuides {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                        .frame(width: contentWidth, height: contentHeight)
                        .position(x: originX + contentWidth / 2, y: originY + contentHeight / 2)
                }
                ForEach(profile.bindings) { binding in
                    PlayerControlHintMarker(
                        binding: binding,
                        showLabel: showLabels
                    )
                    .position(
                        x: originX + min(1, max(0, binding.x)) * contentWidth,
                        y: originY + min(1, max(0, binding.y)) * contentHeight
                    )
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var validGuestSize: CGSize {
        let frameSize = bridge.frameSize
        guard frameSize.width.isFinite, frameSize.height.isFinite,
              frameSize.width > 0, frameSize.height > 0 else {
            return CGSize(width: fallbackGuestSize.width, height: fallbackGuestSize.height)
        }
        return frameSize
    }
}

private struct PlayerControlHintMarker: View {
    let binding: HostControlBinding
    let showLabel: Bool

    var body: some View {
        HStack(spacing: 5) {
            MeoIcon(iconName, size: 14)
                .foregroundStyle(.white)
            if showLabel {
                Text(binding.label.isEmpty ? binding.action.title : binding.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
        }
    }

    private var iconName: String {
        switch binding.action {
        case .touch, .hold, .skill: return "hand"
        case .analogStick, .dpad: return "game-controller"
        case .aim: return "crosshair"
        case .swipe: return "arrows-out"
        case .scroll: return "arrow-line-down"
        case .pinch: return "arrows-in"
        case .key, .systemKey: return "keyboard"
        }
    }
}

/// Groups still captures and video recording while preserving a stop action
/// when the Android session ends and the movie is being finalized.
private struct CaptureToolbarControl: View {
    @ObservedObject var controller: ScreenRecordingController
    let enabled: Bool
    let screenshot: () -> Void
    let reportError: (String) -> Void

    var body: some View {
        Menu {
            Button(action: screenshot) { MeoLabel("Save Screenshot…", icon: "camera") }
                .disabled(!enabled)
            if controller.isRecording {
                Button { controller.stop() } label: { MeoLabel("Stop Video Recording", icon: "stop-fill") }
            } else {
                Button { controller.start() } label: { MeoLabel("Record Video…", icon: "video-camera") }
                    .disabled(!enabled || controller.isFinishing)
            }
            if !controller.status.isEmpty {
                Divider()
                Text(controller.status)
            }
        } label: {
            MeoLabel(controller.isFinishing ? "Saving Video…" : (controller.isRecording ? "Recording" : "Capture"),
                     icon: controller.isRecording ? "record" : "camera")
        }
        .disabled(!enabled && !controller.isRecording && !controller.isFinishing)
        .help(controller.isRecording ? "Recording video. Use Capture to stop." : "Save a screenshot or record the Android display")
        .onChange(of: controller.error) { _, message in
            if let message { reportError(message) }
        }
    }
}

private struct MacroToolbarControl: View {
    @ObservedObject var controller: MacroController
    let showManager: () -> Void

    var body: some View {
        Group {
            if controller.isRecording {
                Button {
                    controller.stopRecording()
                    showManager()
                } label: {
                    MeoLabel("Stop Recording", icon: "record")
                }
                .help("Stop recording and review the macro")
                .accessibilityLabel("Stop recording macro input")
            } else {
                Button(action: showManager) {
                    MeoLabel("Macros", icon: "terminal")
                }
                .help("Open Android macros")
            }

            if controller.isPlaying {
                Button {
                    controller.stop()
                } label: {
                    MeoLabel("Stop Macro", icon: "stop-fill")
                }
                .help("Stop macro playback")
                .accessibilityLabel("Stop macro playback")
            }
        }
    }
}

/// Standard SwiftUI toolbar buttons using the original navigation icon set.
private struct AndroidNavigationButton: View {
    enum Kind {
        case back
        case home
        case recent

        var title: String {
            switch self {
            case .back: return "Back"
            case .home: return "Home"
            case .recent: return "Recent Apps"
            }
        }

        var help: String {
            switch self {
            case .back: return "Android Back"
            case .home: return "Android Home"
            case .recent: return "Android Recent Apps"
            }
        }

        var icon: String {
            switch self {
            case .back: return "caret-left"
            case .home: return "house"
            case .recent: return "stack"
            }
        }
    }

    let kind: Kind
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            MeoLabel(kind.title, icon: kind.icon)
        }
        .labelStyle(.iconOnly)
        .disabled(!enabled)
        .help(kind.help)
        .accessibilityLabel(kind.title)
    }
}

private struct ControlsHelpSheet: View {
    let id: UUID
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                MeoIcon("keyboard", size: 24)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keyboard & Controls")
                        .font(.title2.weight(.semibold))
                    Text("Use your Mac's keyboard, pointer, and trackpad with Android.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .accessibilityElement(children: .combine)

            Divider().padding(.vertical, 18)

            VStack(alignment: .leading, spacing: 14) {
                ControlsHelpRow(
                    icon: "cursor-click",
                    title: "Pointer and touch",
                    detail: "Click to tap or drag to swipe. Right-click adds a second touch point in supported games."
                )
                ControlsHelpRow(
                    icon: "hand",
                    title: "Trackpad gestures",
                    detail: "Pinch on the trackpad to pinch in Android. Hold Option while dragging for a one-finger drag."
                )
                ControlsHelpRow(
                    icon: "arrow-line-down",
                    title: "Scroll",
                    detail: "Scroll over the Android display with your trackpad or mouse wheel."
                )
                ControlsHelpRow(
                    icon: "keyboard",
                    title: "Keyboard",
                    detail: "Click the display to focus it. Text, modifiers, Escape, and game key mappings are sent to Android."
                )
                ControlsHelpRow(
                    icon: "copy",
                    title: "Clipboard",
                    detail: "⌘V pastes the macOS clipboard into Android. ⌘C and ⌘X request the selected Android text back to macOS."
                )
            }

            Spacer(minLength: 20)
            HStack {
                Text("Back")
                    .font(.caption.weight(.medium))
                Text("Esc")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            _ = id
        }
    }
}

private struct ControlsHelpRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            MeoIcon(icon, size: 18)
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

private struct FrameRateLabel: View {
    @ObservedObject var bridge: DisplayBridge
    var body: some View { Text("\(Int(bridge.fps.rounded())) FPS received").font(.caption.monospacedDigit()).foregroundStyle(.secondary).help("Frames received from Android") }
}

private struct DisplaySizeLabel: View {
    @ObservedObject var bridge: DisplayBridge
    let fallbackWidth: Int
    let fallbackHeight: Int

    var body: some View {
        let hasFrame = bridge.frameSize.width > 0 && bridge.frameSize.height > 0
        let width = hasFrame ? Int(bridge.frameSize.width) : fallbackWidth
        let height = hasFrame ? Int(bridge.frameSize.height) : fallbackHeight
        Text("\(width) × \(height)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
}

private struct DisplayConnectionOverlay: View {
    @ObservedObject var bridge: DisplayBridge
    @FocusState private var reconnectFocused: Bool
    var progress: String?
    var retry: () -> Void
    var showLog: () -> Void
    var stop: () -> Void
    var body: some View {
        // Keep a retained frame useful during a short reconnect, but do not
        // let it hide an exhausted transport or an exited connection.
        if (bridge.image == nil && !bridge.hasReceivedFrame)
            || bridge.hasFatalDisplayError {
            VStack(spacing: 14) {
                if let error = bridge.lastError {
                    MeoIcon("display.trianglebadge.exclamationmark", size: 32).foregroundStyle(.orange)
                    Text(bridge.status == "exited" || bridge.status == "error" ? "Display connection unavailable" : "Waiting for Android display").font(.headline).foregroundStyle(.primary)
                    Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled).lineLimit(5)
                    HStack {
                        Button("Open Runtime Log", action: showLog)
                        Button("Reconnect Display", action: retry)
                            .buttonStyle(.borderedProminent)
                            .focused($reconnectFocused)
                            .keyboardShortcut(.defaultAction)
                    }
                    .onAppear { reconnectFocused = true }
                } else {
                    ProgressView().controlSize(.large)
                    Text("Connecting to Android display…").foregroundStyle(.secondary).font(.callout)
                    Button("Open Runtime Log", action: showLog)
                }
                if let progress { Text(progress).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                Button("Stop Device", action: stop).buttonStyle(.borderless)
            }.padding(24).frame(maxWidth: 500)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

private struct LocationSheet: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var latitude = 21.0285
    @State private var longitude = 105.8542
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set Android Location").font(.title2.weight(.semibold))
            Form {
                TextField("Latitude", value: $latitude, format: .number.precision(.fractionLength(5)))
                TextField("Longitude", value: $longitude, format: .number.precision(.fractionLength(5)))
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button("Set Location") { apply() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 430)
    }
    private func apply() {
        guard let client = model.client(id) else { return }
        Task { do { try await client.setLocation(latitude: latitude, longitude: longitude); model.log(id, "Location updated"); dismiss() } catch { self.error = error.localizedDescription } }
    }
}
