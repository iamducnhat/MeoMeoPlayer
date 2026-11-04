import AppKit
import ServiceManagement
import SwiftUI
import EmulatorCore

enum GlobalSettingsTab: Hashable { case general, runtime, permissions }

struct GlobalSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearance") private var appearance = "system"
    @State private var error: String?
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var showRuntimeFiles = false
    var body: some View {
        NavigationSplitView {
            List(selection: settingsSelection) {
                Section("MeoMeoPlayer") {
                    MeoLabel("General", icon: "gearshape")
                        .tag(GlobalSettingsTab.general)
                    MeoLabel("Runtime", icon: "cpu")
                        .tag(GlobalSettingsTab.runtime)
                    MeoLabel("Permissions", icon: "hand.raised")
                        .tag(GlobalSettingsTab.permissions)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 185, max: 230)
        } detail: {
            settingsDetail
        }
        .background {
            SettingsWindowToolbarStyle()
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .frame(minWidth: 660, idealWidth: 780, minHeight: 570, idealHeight: 600)
        .onAppear { refreshLoginStatus() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshLoginStatus() } }
    }

    private var settingsSelection: Binding<GlobalSettingsTab?> {
        Binding(
            get: { model.settingsTab },
            set: { if let tab = $0 { model.settingsTab = tab } }
        )
    }

    @ViewBuilder
    private var settingsDetail: some View {
        switch model.settingsTab {
        case .general:
            generalSettingsForm
        case .runtime:
            runtimeSettingsForm
        case .permissions:
            PermissionSettingsView()
                .navigationTitle("Permissions")
        }
    }

    private var generalSettingsForm: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
            }
            Section("Startup") {
                Toggle("Open MeoMeoPlayer at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { value in
                        do {
                            if value { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch { self.error = error.localizedDescription }
                        refreshLoginStatus()
                    }))
                if loginStatus == .requiresApproval {
                    SectionCaption(text: "Open at login is waiting for your approval. Enable MeoMeoPlayer in System Settings → General → Login Items & Extensions.")
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            Section("Device Library") {
                LabeledContent("Location") {
                    Text(model.store.baseURL.path)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                Button("Show in Finder") { NSWorkspace.shared.open(model.store.baseURL) }
            }
            Section {
                Button("Permissions & Access…") { model.settingsTab = .permissions }
            } footer: {
                Text("Change access in System Settings → Privacy & Security.")
            }
            if let error { ErrorBanner(message: error, dismiss: { self.error = nil }) }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
    }

    private var runtimeSettingsForm: some View {
        Form {
            if let error = model.error {
                ErrorBanner(message: error, dismiss: { model.error = nil })
            }
            Section {
                HStack(alignment: .top, spacing: 10) {
                    MeoIcon(model.managedSystemReady ? "checkmark.seal.fill" : "shippingbox", size: 24)
                        .foregroundStyle(model.managedSystemReady ? .green : .orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.managedSystemStatus)
                            .font(.body.weight(.medium))
                        if let release = model.managedSystemRelease, !release.isEmpty {
                            Text(release).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(model.managedSystemDetail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.managedSystemBusy { ProgressView().controlSize(.small) }
                    Button("Refresh") { model.refreshManagedSystem() }
                        .disabled(model.hasActiveSessions || model.managedSystemBusy)
                }
                HStack {
                    MeoLabel("Every device uses the same managed Android system.", icon: "lock.shield")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Install MeoMeo Android…") { model.installManagedSystem() }
                        .disabled(model.hasActiveSessions || model.managedSystemBusy)
                }
                DisclosureGroup("Advanced runtime files", isExpanded: $showRuntimeFiles) {
                    Button("Reveal Managed System in Finder") { model.revealManagedSystem() }
                    Text(model.managedSystemDetail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: {
                Text("Managed Android System")
            } footer: {
                Text("MeoMeoPlayer installs and verifies the Android system. Device data stays in your device library.")
                if model.hasActiveSessions {
                    Text("Stop all active devices and wait for shutdown to finish before refreshing or replacing the Android system.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Runtime")
    }

    private func refreshLoginStatus() {
        loginStatus = SMAppService.mainApp.status
    }
}

struct SnapshotManagerView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @State private var names: [String] = []
    @State private var selected: String?
    @State private var name = "Checkpoint"
    @State private var busy = false
    @State private var error: String?
    @State private var confirmRestore = false
    @State private var confirmDelete = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Snapshots").font(.title2.weight(.semibold))
                    Text(model.device(id)?.name ?? "Android").foregroundStyle(.secondary)
                }
                Spacer()
                Button { refresh() } label: { MeoIcon("arrow.clockwise", size: 15) }
                    .buttonStyle(.borderless)
                    .help("Refresh snapshots")
                    .accessibilityLabel("Refresh snapshots")
                    .disabled(busy)
            }
            if let error { ErrorBanner(message: error, dismiss: { self.error = nil }) }
            if model.phase(id) != .running {
                EmptyState(symbol: "clock.arrow.circlepath", title: "Start this device first", message: "Start the device to manage snapshots.")
            } else {
                List(names, id: \.self, selection: $selected) { name in
                    MeoLabel(name, icon: "clock.arrow.circlepath").tag(name)
                }
                    .overlay { if names.isEmpty { Text("No saved snapshots").foregroundStyle(.secondary) } }
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.1)))
                HStack {
                    TextField("Snapshot name", text: $name)
                    Button("Save Snapshot") { save() }.disabled(busy || name.isEmpty)
                }
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Text("Restoring replaces the current Android state.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Delete…", role: .destructive) { confirmDelete = true }.disabled(selected == nil || busy)
                    Button("Restore…") { confirmRestore = true }.disabled(selected == nil || busy)
                }
            }
        }.padding(24).frame(minWidth: 580, minHeight: 420)
            .navigationTitle("Snapshots")
            .task { refresh() }
            .alert("Restore this snapshot?", isPresented: $confirmRestore) {
                Button("Cancel", role: .cancel) {}
                Button("Restore", role: .destructive) { restore() }
            } message: { Text("Unsaved Android state will be replaced. Online accounts and game servers keep their current state.") }
            .alert("Delete this snapshot?", isPresented: $confirmDelete) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { remove() }
            }
    }
    private func refresh() {
        guard model.sessions[id] != nil else { return }
        busy = true
        Task {
            do { names = try await model.snapshots(id); if let selected, !names.contains(selected) { self.selected = nil } }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }
    private func save() {
        guard model.sessions[id] != nil else { return }
        busy = true
        Task {
            do { try await model.saveSnapshot(id, name: name); model.log(id, "Saved snapshot \(name)"); busy = false; refresh() }
            catch { self.error = error.localizedDescription; busy = false }
        }
    }
    private func restore() {
        guard let selected else { return }
        busy = true
        Task {
            do { try await model.restoreSnapshot(id, name: selected); model.log(id, "Restored snapshot \(selected)") }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }
    private func remove() {
        guard let selected, model.sessions[id] != nil else { return }
        busy = true
        Task {
            do { try await model.deleteSnapshot(id, name: selected); busy = false; refresh() }
            catch { self.error = error.localizedDescription; busy = false }
        }
    }
}

// Settings can retain AppKit's expanded preference toolbar even when the scene
// requests unifiedCompact. Configure only the owning window; SwiftUI continues
// to own its toolbar items and the system sidebar toggle.
private struct SettingsWindowToolbarStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowStyleView { WindowStyleView() }

    func updateNSView(_ view: WindowStyleView, context: Context) {
        view.applyToolbarStyle()
    }

    final class WindowStyleView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.applyToolbarStyle() }
        }

        func applyToolbarStyle() {
            guard let window, window.toolbarStyle != .unifiedCompact else { return }
            window.toolbarStyle = .unifiedCompact
        }
    }
}
