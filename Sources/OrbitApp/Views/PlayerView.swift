import AppKit
import SwiftUI
import EmulatorCore
import EmulatorPlatform

struct PlayerView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var pendingFileDrop: PlayerFileDrop?
    @StateObject private var mediaTransfer = MediaTransferController()
    @State private var showLocation = false
    @State private var showMotionSensors = false
    @State private var showControlsHelp = false
    @State private var showControlsSettings = false
    @State private var showMacroManager = false
    @State private var showMedia = false
    @AppStorage("player.showsStatusBar") private var showsStatusBar = false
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

    private var playerContent: some View {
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
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .dropDestination(for: URL.self, isEnabled: isRunning && !workspace.isEditing && pendingFileDrop == nil) { urls, _ in
                prepareFileDrop(urls)
            }
            if showsStatusBar || model.isAPKInstallInProgress(id) || model.apkInstallStatus[id] != nil {
                statusBar
            }
        }
    }

    private var playerWithDropConfirmation: some View {
        playerContent
        .confirmationDialog(
            pendingFileDrop?.title ?? "Add to Android?",
            isPresented: Binding(
                get: { pendingFileDrop != nil },
                set: { if !$0 { pendingFileDrop = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingFileDrop
        ) { drop in
            Button(drop.actionTitle) { applyFileDrop(drop) }
            Button("Cancel", role: .cancel) {}
        } message: { drop in
            Text(drop.message)
        }
    }

    private var playerControls: some View {
        playerWithDropConfirmation
        .navigationTitle(model.device(id)?.name ?? "Android Player")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                AndroidNavigationButton(kind: .back, enabled: isRunning) {
                    sendAndroidKeyAndRestoreDisplayFocus(4)
                }
                AndroidNavigationButton(kind: .home, enabled: isRunning) {
                    sendAndroidKeyAndRestoreDisplayFocus(3)
                }
                AndroidNavigationButton(kind: .recent, enabled: isRunning) {
                    sendAndroidKeyAndRestoreDisplayFocus(187)
                }
            }
            ToolbarItemGroup {
                CaptureToolbarControl(
                    controller: model.screenRecorder(id),
                    enabled: isRunning,
                    screenshot: { model.screenshot(id) },
                    reportError: { model.error = $0 }
                )
                Button { model.openControlsEditor(id) } label: {
                    MeoLabel("Game Controls", icon: "keyboard")
                }
                .help("Edit game controls (⇧⌘A)")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    playerTools
                } label: {
                    MeoLabel("More", icon: "dots-three-circle")
                }
                .help("Android actions and player settings")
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
        .sheet(isPresented: $showMedia) {
            MediaTransferView(id: id, state: mediaTransfer).environmentObject(model)
        }
    }

    private var playerLifecycle: some View {
        playerControls
        .onAppear {
            mediaTransfer.configure(id: id, model: model)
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
    }

    var body: some View {
        playerLifecycle
        .onPreferenceChange(PlayerWindowChromeMeasurementKey.self) { (measurement: PlayerWindowChromeMeasurement) in
            if measuredPlayerChrome != measurement {
                measuredPlayerChrome = measurement
            }
        }
        .background {
            InstanceThumbnailCapture(id: id, model: model)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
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
        .focusedSceneValue(\.orbitPlayerMenu, AnyView(playerMenuCommands))
        .focusedSceneValue(\.orbitRotateDevice) { rotate() }
        .focusedSceneValue(\.orbitPlayerInputActions, OrbitPlayerInputActions(
            showMotionSensors: { showMotionSensors = true },
            canCapturePointer: canCapturePointer,
            pointerCaptureRequested: relativeMouseCaptureRequested,
            togglePointerCapture: { requestPointerCapture(!relativeMouseCaptureRequested) }
        ))
        .focusedSceneObject(workspace.isEditing ? workspace : nil)
    }

    private var isRunning: Bool { model.phase(id) == .running }

    private var statusBar: some View {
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
            Spacer(minLength: 0)
            if showsStatusBar {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        if let session = model.sessions[id] {
                            Text(session.adbSerial)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .help("ADB serial for this Android session")
                        }
                        statusFrameRate
                        statusDisplaySize
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    HStack(spacing: 10) {
                        statusFrameRate
                        statusDisplaySize
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    statusDisplaySize
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: PlayerWindowChromeMeasurementKey.self,
                    value: PlayerWindowChromeMeasurement(bottom: proxy.size.height)
                )
            }
        }
    }

    @ViewBuilder
    private var statusFrameRate: some View {
        if let bridge = model.bridges[id] { FrameRateLabel(bridge: bridge) }
    }

    @ViewBuilder
    private var statusDisplaySize: some View {
        if let configuration = model.activeConfigurations[id] ?? model.device(id)?.configuration {
            if let bridge = model.bridges[id] {
                DisplaySizeLabel(
                    bridge: bridge,
                    fallbackWidth: configuration.displayWidth,
                    fallbackHeight: configuration.displayHeight
                )
            } else {
                Text("\(configuration.displayWidth) × \(configuration.displayHeight)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var playerMenuCommands: some View {
        Group {
            Button("Back") { sendAndroidKeyAndRestoreDisplayFocus(4) }
            Button("Home") { sendAndroidKeyAndRestoreDisplayFocus(3) }
            Button("Recent Apps") { sendAndroidKeyAndRestoreDisplayFocus(187) }
        }
        .disabled(!isRunning)
        Divider()
        CaptureMenuItems(
            controller: model.screenRecorder(id),
            enabled: isRunning,
            screenshot: { model.screenshot(id) }
        )
        Divider()
        playerTools
    }

    @ViewBuilder
    private var playerTools: some View {
        Button("Install APK…") { model.installAPK(id) }
            .disabled(!isRunning || model.isAPKInstallInProgress(id))
        Button("Rotate Display") { rotate() }
            .disabled(!isRunning || rotationInFlight)
        Button("Files & Media…") { showMedia = true }
            .disabled(model.device(id) == nil)
        MacroToolbarControl(
            controller: model.macroController(id),
            showManager: { showMacroManager = true }
        )

        Divider()
        Menu("Input") {
            Button("Input Settings…") { showControlsSettings = true }
            Button("Keyboard & Controls Help…") { showControlsHelp = true }
            Toggle("Lock Pointer for Aiming", isOn: Binding(
                get: { relativeMouseCaptureRequested },
                set: { requestPointerCapture($0) }
            ))
            .disabled(!canCapturePointer && !relativeMouseCaptureRequested)

            Divider()
            Group {
                Toggle("Show Control Hints", isOn: $controlHintsVisible)
                Toggle("Show Marker Labels", isOn: $controlHintLabelsVisible)
                Toggle("Show Placement Guides", isOn: $controlHintGuidesVisible)
                Slider(value: $controlHintsOpacity, in: 0.25...1, step: 0.05) {
                    Text("Hint Opacity")
                }
                Text(controlHintsOpacity, format: .percent.precision(.fractionLength(0)))
            }
            .disabled(activeHostControlProfile == nil)
        }

        Menu("Android") {
            Group {
                Button("Volume Up") { sendAndroidKeyAndRestoreDisplayFocus(24) }
                Button("Volume Down") { sendAndroidKeyAndRestoreDisplayFocus(25) }
                Button("Power Button") { sendAndroidKeyAndRestoreDisplayFocus(26) }
                Divider()
                Button("Set Location…") { showLocation = true }
                Button("Motion Sensors…") { showMotionSensors = true }
                Button("Battery 100%") { setBattery(100) }
                Button("Battery 20%") { setBattery(20) }
            }
            .disabled(!isRunning)
        }

        Menu("Device") {
            Button("Device Settings…") { openWindow(id: "device-settings", value: id) }
            Button("Snapshots…") { openWindow(id: "snapshots", value: id) }
                .disabled(!isRunning)
            Button("Developer Tools…") { openWindow(id: "developer", value: id) }
            Toggle("Show Status Bar", isOn: $showsStatusBar)
        }

        Divider()
        if model.phase(id).isActive {
            Button(model.phase(id) == .paused ? "Resume Device" : "Pause Device") {
                model.togglePause(id)
            }
            .disabled(![.running, .paused].contains(model.phase(id)))
            Button("Stop Device") { model.stop(id) }
                .disabled(model.phase(id) == .stopping)
        }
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

    private func prepareFileDrop(_ urls: [URL]) {
        guard isRunning, !workspace.isEditing, pendingFileDrop == nil,
              let epoch = model.sessions[id]?.epoch, !urls.isEmpty else { return }
        guard urls.count <= MediaTransferPath.maximumFiles else {
            model.error = "Drop up to \(MediaTransferPath.maximumFiles) files at a time."
            return
        }
        var apk: URL?
        var files: [URL] = []
        for url in urls {
            guard url.isFileURL else {
                model.error = "Drop files from Finder to add them to Android."
                return
            }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    model.error = "Drop individual files from Finder."
                    return
                }
            } catch {
                model.report(error, id: id)
                return
            }
            if url.pathExtension.lowercased() == "apk" {
                guard apk == nil else {
                    model.error = "Drop one APK at a time to install it."
                    return
                }
                apk = url
            } else {
                files.append(url)
            }
        }
        pendingFileDrop = PlayerFileDrop(epoch: epoch, apk: apk, files: files)
    }

    private func applyFileDrop(_ drop: PlayerFileDrop) {
        guard isRunning, model.sessions[id]?.epoch == drop.epoch else {
            model.error = "The Android session changed. Drop the files again."
            return
        }
        guard !workspace.isEditing else {
            model.error = "Finish editing Game Controls before adding files."
            return
        }
        guard drop.apk == nil || !model.isAPKInstallInProgress(id) else {
            model.error = "An APK installation is already in progress for this device."
            return
        }
        guard drop.files.isEmpty || !mediaTransfer.busy else {
            model.error = "A file transfer is already in progress for this device."
            return
        }
        if let apk = drop.apk { model.installAPK(id, url: apk) }
        if !drop.files.isEmpty {
            mediaTransfer.importFiles(drop.files)
            showMedia = true
        }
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

private struct PlayerFileDrop {
    let epoch: UUID
    let apk: URL?
    let files: [URL]

    var title: String {
        files.isEmpty ? "Install APK?" : "Add to Android?"
    }

    var actionTitle: String {
        guard apk != nil else { return "Add to Android" }
        return files.isEmpty ? "Install APK" : "Install APK and Add Files"
    }

    var message: String {
        var lines: [String] = []
        if let apk { lines.append("Install \(apk.lastPathComponent).") }
        if files.count == 1, let file = files.first {
            lines.append("Copy \(file.lastPathComponent) to Downloads/MeoMeoPlayer.")
        } else if !files.isEmpty {
            lines.append("Copy \(files.count) files to Downloads/MeoMeoPlayer.")
        }
        return lines.joined(separator: "\n")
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
            CaptureMenuItems(controller: controller, enabled: enabled, screenshot: screenshot)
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

private struct CaptureMenuItems: View {
    @ObservedObject var controller: ScreenRecordingController
    let enabled: Bool
    let screenshot: () -> Void

    var body: some View {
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
