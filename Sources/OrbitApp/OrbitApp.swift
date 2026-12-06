import AppKit
import SwiftUI
import EmulatorCore
import EmulatorPlatform

@main
struct OrbitApp: App {
    @NSApplicationDelegateAdaptor(OrbitAppDelegate.self) private var delegate
    private let role: OrbitAppRole
    @StateObject private var model: AppModel
    @AppStorage("appearance") private var appearance = "system"
    private var colorScheme: ColorScheme? { appearance == "dark" ? .dark : appearance == "light" ? .light : nil }
    private var instanceWindowTitle: String {
        guard let id = role.instanceID else { return "MeoMeoPlayer" }
        return model.device(id)?.name ?? "MeoMeo Android Device"
    }

    init() {
        let role = OrbitAppRole.current
        self.role = role
        _model = StateObject(wrappedValue: AppModel(role: role))
    }

    var body: some Scene {
        Window(role.isManager ? "MeoMeoPlayer" : instanceWindowTitle, id: "library") {
            Group {
                if role.isManager {
                    LibraryView().environmentObject(model).preferredColorScheme(colorScheme)
                } else if let id = role.instanceID {
                    InstanceAppView(id: id).environmentObject(model).preferredColorScheme(colorScheme)
                }
            }
            .onAppear { delegate.bind(model: model) }
            .alert(
                model.destructiveRequest?.title ?? "",
                isPresented: Binding(
                    get: { model.destructiveRequest != nil },
                    set: { if !$0 { model.destructiveRequest = nil } }
                ),
                presenting: model.destructiveRequest
            ) { request in
                Button(request.actionLabel, role: .destructive) {
                    model.performDestructiveRequest(request)
                }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text(request.message)
            }
        }.defaultSize(width: role.isManager ? 840 : 1160, height: role.isManager ? 540 : 800).windowToolbarStyle(.unified)
            .windowResizability(.contentMinSize)
            .commands { OrbitCommands(model: model) }
        WindowGroup("Device Settings", id: "device-settings", for: UUID.self) { $id in
            if let id, let device = model.device(id) {
                DeviceSettingsView(
                    device: device,
                    phase: model.phase(id),
                    observation: model.observations[id],
                    catalog: model.catalog,
                    storeBaseURL: model.store.baseURL,
                    save: { draft, original in
                        try model.saveDevice(draft, original: original)
                    }
                )
                    .environmentObject(model).preferredColorScheme(colorScheme).focusedSceneValue(\.orbitDeviceID, id)
            } else { EmptyState(symbol: "iphone", title: "Device unavailable", message: "This device was removed from your library.") }
        }.defaultSize(width: 880, height: 700).windowToolbarStyle(.unifiedCompact)
            .windowResizability(.contentMinSize)
        WindowGroup("Controls Editor", id: "controls-editor", for: UUID.self) { $id in
            if let id, let device = model.device(id), model.role.instanceID == id {
                let workspace = model.controlsWorkspace(id)
                GameControlsEditorView(
                    deviceID: id, deviceName: device.name,
                    workspace: workspace,
                    onApply: { model.applyControlsProfile($0, to: id) }
                )
                .environmentObject(model).preferredColorScheme(colorScheme)
                .focusedSceneValue(\.orbitDeviceID, id)
                .focusedSceneObject(workspace.isEditing ? workspace : nil)
            } else {
                EmptyState(symbol: "keyboard", title: "Open this device's player", message: "Game controls are edited in the app that owns the Android device.")
            }
        }.defaultSize(width: 780, height: 680).windowToolbarStyle(.unifiedCompact)
            .windowResizability(.contentMinSize)
        WindowGroup("Developer Tools", id: "developer", for: UUID.self) { $id in
            if let id {
                DeveloperToolsView(deviceID: id, client: model.client(id), session: model.sessions[id], observation: model.observations[id])
                    .environmentObject(model).preferredColorScheme(colorScheme).focusedSceneValue(\.orbitDeviceID, id)
            }
        }.defaultSize(width: 1080, height: 720).windowToolbarStyle(.unifiedCompact)
        WindowGroup("Snapshots", id: "snapshots", for: UUID.self) { $id in
            if let id { SnapshotManagerView(id: id).environmentObject(model).preferredColorScheme(colorScheme).focusedSceneValue(\.orbitDeviceID, id) }
        }.defaultSize(width: 620, height: 480).windowToolbarStyle(.unifiedCompact)
        Settings { GlobalSettingsView().environmentObject(model).preferredColorScheme(colorScheme) }
            .defaultSize(width: 780, height: 620)
            .windowToolbarStyle(.unifiedCompact)
    }
}

@MainActor
final class OrbitAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var pendingOpenURLs: [URL] = []
    private var quitting = false

    func bind(model: AppModel) {
        self.model = model
        let pending = pendingOpenURLs
        pendingOpenURLs.removeAll(keepingCapacity: false)
        if !pending.isEmpty {
            routeOpenURLs(pending, to: model)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let model else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        routeOpenURLs(urls, to: model)
    }

    private func routeOpenURLs(_ urls: [URL], to model: AppModel) {
        guard urls.count == 1, let url = urls.first else {
            model.error = "Open one .meomeosystem package at a time."
            return
        }
        model.installManagedSystem(from: url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The library manager is only a controller.  Per-device apps own
        // their emulator processes, so quitting the manager must leave those
        // children (and their Dock items) running.
        if model?.role.isManager == true {
            if model?.cloningDeviceIDs.isEmpty == false {
                model?.error = "Wait for Android cloning to finish before quitting MeoMeoPlayer."
                return .terminateCancel
            }
            return .terminateNow
        }
        guard !quitting, let model, model.runningCount > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit MeoMeoPlayer and stop running devices?"
        alert.informativeText = "Android devices will shut down. Their saved app data will remain on your Mac."
        alert.addButton(withTitle: "Quit and Stop Devices"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        quitting = true
        Task { await model.stopAll(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct OrbitCommands: Commands {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @FocusedValue(\.orbitDeviceID) private var focusedDeviceID
    @FocusedValue(\.orbitRotateDevice) private var focusedRotateDevice: (() -> Void)?
    @FocusedValue(\.orbitPlayerInputActions) private var focusedPlayerInputActions
    @FocusedValue(\.orbitPlayerMenu) private var focusedPlayerMenu
    @FocusedValue(\.orbitLibraryMenu) private var focusedLibraryMenu
    @FocusedObject private var focusedControlsWorkspace: ControlsEditorWorkspace?
    private var commandDevice: DeviceInstance? { (focusedDeviceID ?? model.selectedID).flatMap { model.device($0) } }

    /// The player and Controls Editor scenes publish the same per-device
    /// workspace. Keeping it separate from `commandDevice` prevents Cmd-S
    /// from appearing for unrelated device windows or settings surfaces.
    private var focusedControlsWorkspaceForDevice: ControlsEditorWorkspace? {
        guard let focusedDeviceID,
              let workspace = focusedControlsWorkspace,
              workspace.isEditing,
              workspace.deviceID == focusedDeviceID else { return nil }
        return workspace
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            if model.role.isManager {
                Button("New Device…") { openWindow(id: "library"); model.showNewDevice = true }.keyboardShortcut("n")
                Button("Device Library") { openWindow(id: "library") }.keyboardShortcut("1")
            } else {
                // A child owns one running device; opening its local library
                // would be misleading. Route the command to the manager.
                Button("Device Library") { model.openManagerApp() }.keyboardShortcut("1")
            }
        }
        CommandMenu("Device") {
            if let device = commandDevice {
                Button("Start Device") { model.start(device.id) }.keyboardShortcut("r").disabled(model.phase(device.id).isActive || !model.managedSystemReady || model.cloningDeviceIDs.contains(device.id))
                Button("Stop Device") { model.stop(device.id) }.keyboardShortcut(".").disabled(!model.phase(device.id).isActive)
                Button(model.phase(device.id) == .paused ? "Resume Device" : "Pause Device") {
                    model.phase(device.id) == .paused ? model.resume(device.id) : model.pause(device.id)
                }
                .disabled(![.running, .paused].contains(model.phase(device.id)))
                Button("Open Player") { model.openInstance(device.id) }.keyboardShortcut("2")
                if focusedRotateDevice != nil {
                    Button("Rotate Display") { focusedRotateDevice?() }
                        .keyboardShortcut("r", modifiers: [.command, .option])
                        .disabled(model.phase(device.id) != .running)
                }
                Button("Reconnect Display") { model.reconnectDisplay(device.id) }
                    .disabled(model.sessions[device.id] == nil || model.phase(device.id) != .running)
                Divider()
                Button("Device Settings…") { model.openDeviceSettings(device.id) }.keyboardShortcut(",", modifiers: [.command, .option])
                Button("Controls Editor…") { model.openControlsEditor(device.id) }.keyboardShortcut("a", modifiers: [.command, .shift])
                if let input = focusedPlayerInputActions {
                    Button("Motion Sensors…") { input.showMotionSensors() }
                        .disabled(model.phase(device.id) != .running)
                    Button(input.pointerCaptureRequested ? "Release Pointer" : "Lock Pointer for Aiming") {
                        input.togglePointerCapture()
                    }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                    .disabled(!input.canCapturePointer && !input.pointerCaptureRequested)
                }
                if let workspace = focusedControlsWorkspaceForDevice,
                   workspace.deviceID == device.id {
                    Button("Save Controls") { saveControls(workspace) }
                        .keyboardShortcut("s", modifiers: [.command])
                        .disabled(!workspace.isEditing || !workspace.hasChanges || !workspace.canSave)
                }
                Button("Developer Tools…") { openWindow(id: "developer", value: device.id) }.keyboardShortcut("d", modifiers: [.command, .option])
                Button("Install APK…") { model.installAPK(device.id) }.keyboardShortcut("i", modifiers: [.command, .shift]).disabled(model.phase(device.id) != .running)
                if model.role.isManager {
                    Divider()
                    Button("Rename Device…") { model.requestRename(device.id) }
                        .disabled(model.cloningDeviceIDs.contains(device.id))
                    Button("Clone Instance…") { model.requestClone(device.id) }
                        .keyboardShortcut("d", modifiers: [.command, .shift])
                        .disabled(model.phase(device.id).isActive || model.cloningDeviceIDs.contains(device.id))
                    Button("New from These Settings") { model.duplicateSettings(device.id) }
                    Button(device.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                        model.setFavorite(device.id, !device.isFavorite)
                    }
                    Divider()
                    Button("Delete Device…", role: .destructive) { model.confirmDelete(device.id) }
                        .disabled(model.phase(device.id).isActive || model.cloningDeviceIDs.contains(device.id))
                }
            }
        }
        if model.role.isManager {
            CommandGroup(after: .toolbar) {
                focusedLibraryMenu
            }
        } else {
            CommandMenu("Player") {
                focusedPlayerMenu
            }
        }
        CommandGroup(replacing: .help) {
            Button("Permissions & Access…") {
                model.settingsTab = .permissions
                openSettings()
            }
            Button("Show MeoMeoPlayer Data in Finder") { NSWorkspace.shared.open(model.store.baseURL) }
        }
    }

    private func saveControls(_ workspace: ControlsEditorWorkspace) {
        do {
            let profile = try workspace.save()
            model.applyControlsProfile(profile, to: workspace.deviceID)
        } catch {
            model.error = error.localizedDescription
        }
    }
}

private struct OrbitDeviceFocusKey: FocusedValueKey { typealias Value = UUID }

private struct OrbitRotateDeviceFocusKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct OrbitPlayerInputActions {
    let showMotionSensors: () -> Void
    let canCapturePointer: Bool
    let pointerCaptureRequested: Bool
    let togglePointerCapture: () -> Void
}

private struct OrbitPlayerInputActionsFocusKey: FocusedValueKey {
    typealias Value = OrbitPlayerInputActions
}

private struct OrbitPlayerMenuFocusKey: FocusedValueKey {
    typealias Value = AnyView
}

extension FocusedValues {
    var orbitPlayerMenu: AnyView? {
        get { self[OrbitPlayerMenuFocusKey.self] }
        set { self[OrbitPlayerMenuFocusKey.self] = newValue }
    }

    var orbitDeviceID: UUID? {
        get { self[OrbitDeviceFocusKey.self] }
        set { self[OrbitDeviceFocusKey.self] = newValue }
    }

    var orbitRotateDevice: (() -> Void)? {
        get { self[OrbitRotateDeviceFocusKey.self] }
        set { self[OrbitRotateDeviceFocusKey.self] = newValue }
    }

    var orbitPlayerInputActions: OrbitPlayerInputActions? {
        get { self[OrbitPlayerInputActionsFocusKey.self] }
        set { self[OrbitPlayerInputActionsFocusKey.self] = newValue }
    }
}
