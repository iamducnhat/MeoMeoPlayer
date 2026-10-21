import AppKit
import SwiftUI
import EmulatorCore
import EmulatorPlatform

private enum LibrarySelection: Hashable {
    case overview
    case device(UUID)
    case activity
}

private enum LibraryMetrics {
    static let contentPadding: CGFloat = 28
    static let cardRadius: CGFloat = 14
    static let controlRadius: CGFloat = 10
    static let sectionSpacing: CGFloat = 24
}

private func configuredMemoryLabel(_ memoryMB: Int) -> String {
    let gigabytes = Double(memoryMB) / 1024.0
    let formatter = NumberFormatter()
    formatter.locale = .current
    formatter.numberStyle = .decimal
    formatter.minimumFractionDigits = gigabytes.rounded() == gigabytes ? 0 : 1
    formatter.maximumFractionDigits = 1
    return "\(formatter.string(from: NSNumber(value: gigabytes)) ?? String(gigabytes)) GB"
}

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @SceneStorage("library.route") private var storedRoute = "overview"
    @SceneStorage("library.deviceID") private var storedDeviceID = ""
    @State private var restoredSceneSelection = false

    private var selection: Binding<LibrarySelection?> {
        Binding(
            get: {
                if model.showActivity { return .activity }
                if let id = model.selectedID { return .device(id) }
                return .overview
            },
            set: { value in
                switch value {
                case .overview:
                    model.showActivity = false
                    model.selectedID = nil
                    storedRoute = "overview"
                    storedDeviceID = ""
                case .device(let id):
                    guard model.device(id) != nil else { return }
                    model.selectedID = id
                    model.showActivity = false
                    storedRoute = "device"
                    storedDeviceID = id.uuidString
                case .activity:
                    model.showActivity = true
                    storedRoute = "activity"
                case nil:
                    break
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .navigationTitle(navigationTitle)
        .toolbar { toolbarContent }
        .searchable(text: $model.search, placement: .sidebar, prompt: "Search devices")
        .sheet(isPresented: $model.showNewDevice) { NewDeviceView() }
        .onAppear { restoreSceneSelectionIfNeeded() }
        .onChange(of: model.search) { _, newValue in
            guard !newValue.isEmpty, let selectedID = model.selectedID else { return }
            guard !model.filteredDevices.contains(where: { $0.id == selectedID }) else { return }
            model.selectedID = nil
            model.showActivity = false
            storedRoute = "overview"
            storedDeviceID = ""
        }
        .onChange(of: model.selectedID) { _, newValue in
            guard restoredSceneSelection, !model.showActivity else { return }
            guard let newValue else {
                storedRoute = "overview"
                storedDeviceID = ""
                return
            }
            storedRoute = "device"
            storedDeviceID = newValue.uuidString
        }
        .onChange(of: model.showActivity) { _, isActivity in
            guard restoredSceneSelection else { return }
            storedRoute = isActivity ? "activity" : (model.selectedID == nil ? "overview" : "device")
        }
        .focusedSceneValue(\.orbitDeviceID, model.selectedID)
        .frame(minWidth: 940, minHeight: 640)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: selection) {
                Section("Library") {
                    SidebarRow(title: "All Devices", icon: "squares-four", isSelected: model.selectedID == nil && !model.showActivity)
                        .tag(LibrarySelection.overview)
                    SidebarRow(title: "Activity", icon: "clock-counter-clockwise", isSelected: model.showActivity)
                        .tag(LibrarySelection.activity)
                }

                Section("Devices") {
                    if model.filteredDevices.isEmpty, !model.search.isEmpty {
                        HStack(spacing: 8) {
                            MeoIcon("magnifying-glass", size: 15)
                                .foregroundStyle(.secondary)
                            Text("No matching devices")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                        .disabled(true)
                    } else {
                        ForEach(model.filteredDevices) { device in
                            SidebarDeviceRow(device: device, phase: model.phase(device.id))
                                .tag(LibrarySelection.device(device.id))
                                .contextMenu { DeviceMenuItems(id: device.id) }
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()
            HStack(spacing: 10) {
                Button {
                    model.showNewDevice = true
                } label: {
                    MeoIcon("plus", size: 15)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("New Device")
                .help("New Device (⌘N)")

                Spacer(minLength: 0)
                if model.runningCount > 0 {
                    Text("\(model.runningCount) running")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(model.devices.count) device\(model.devices.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
        .navigationSplitViewColumnWidth(min: 210, ideal: 238, max: 310)
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                ErrorBanner(message: error, dismiss: { model.error = nil })
                    .padding([.horizontal, .top])
            }
            Group {
                if model.showActivity {
                    ActivityView()
                } else if let id = model.selectedID,
                          model.device(id) != nil,
                          model.search.isEmpty || model.filteredDevices.contains(where: { $0.id == id }) {
                    // Selection changes can reuse the surrounding detail
                    // branch in NavigationSplitView. Give the detail subtree
                    // an identity tied to the device UUID so nested SwiftUI
                    // state cannot carry the previous device's profile or
                    // runtime facts into a newly selected instance.
                    DeviceDetailView(id: id)
                        .id(id)
                } else {
                    LibraryOverviewView()
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if model.showActivity || model.selectedID == nil {
                Button {
                    model.showNewDevice = true
                } label: {
                    MeoLabel("New Device", icon: "plus")
                }
                .help("New Device (⌘N)")
            }
        }

        ToolbarItemGroup(placement: .automatic) {
            if !model.showActivity, let device = model.selectedDevice {
                Button {
                    model.openDeviceSettings(device.id)
                } label: {
                    MeoLabel("Device Settings", icon: "sliders-horizontal")
                }
                .help("Device Settings")

                Menu {
                    DeviceMenuItems(id: device.id)
                } label: {
                    MeoLabel("Actions", icon: "dots-three-circle")
                }
                .help("Device Actions")

                if model.phase(device.id).isActive {
                    Button {
                        model.stop(device.id)
                    } label: {
                        MeoLabel("Stop", icon: "stop-fill")
                    }
                    .disabled(model.phase(device.id) == .stopping)
                    .help("Stop Device")

                    Button {
                        model.openInstance(device.id)
                    } label: {
                        MeoLabel("Open Player", icon: "arrow-square-out")
                    }
                    .help("Open Player")
                }
            }
        }
    }

    private var navigationTitle: String {
        if model.showActivity { return "Activity" }
        if let device = model.selectedDevice { return device.name }
        return "All Devices"
    }

    private func restoreSceneSelectionIfNeeded() {
        guard !restoredSceneSelection else { return }
        restoredSceneSelection = true
        switch storedRoute {
        case "activity":
            model.showActivity = true
        case "device":
            if let id = UUID(uuidString: storedDeviceID), model.device(id) != nil {
                model.selectedID = id
                model.showActivity = false
            } else {
                model.selectedID = nil
                model.showActivity = false
                storedRoute = "overview"
                storedDeviceID = ""
            }
        default:
            model.selectedID = nil
            model.showActivity = false
        }
    }

    private func start(_ device: DeviceInstance) {
        model.start(device.id)
        if device.configuration.openPlayerOnStart { model.openInstance(device.id) }
    }
}

private struct SidebarRow: View {
    let title: String
    let icon: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 9) {
            MeoIcon(icon, size: 16)
                .foregroundStyle(isSelected ? .primary : .secondary)
            Text(title)
                .font(.body)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

private struct SidebarDeviceRow: View {
    let device: DeviceInstance
    let phase: DevicePhase

    var body: some View {
        HStack(spacing: 9) {
            MeoIcon(phase.isActive ? "device-mobile-fill" : "device-mobile", size: 17)
                .foregroundStyle(phase.isActive ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(phase.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if phase.isActive {
                Circle()
                    .fill(phase == .running ? .green : Color.accentColor)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel(phase.title)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(device.name), \(phase.title)")
    }
}

struct LibraryOverviewView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LibraryMetrics.sectionSpacing) {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("All Devices")
                            .font(.system(size: 26, weight: .semibold))
                        Text("Start a device or create a new one.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 20)
                    if model.devices.isEmpty {
                        Button {
                            model.showNewDevice = true
                        } label: {
                            MeoLabel("New Device", icon: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                if !model.managedSystemReady {
                    ManagedAndroidSystemCard(
                        ready: false,
                        status: model.managedSystemStatus,
                        detail: model.managedSystemDetail,
                        release: model.managedSystemRelease
                    )
                }

                if model.filteredDevices.isEmpty {
                    LibraryEmptyState(
                        icon: model.search.isEmpty ? "device-mobile" : "magnifying-glass",
                        title: model.search.isEmpty ? "No devices yet" : "No matching devices",
                        message: model.search.isEmpty
                            ? "Create a device to run Android on your Mac."
                            : "Try another name, brand, or model."
                    )
                    .frame(minHeight: 280)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 260, maximum: 360), spacing: 16)],
                        spacing: 16
                    ) {
                        ForEach(model.filteredDevices) { device in
                            DeviceCard(device: device)
                        }
                    }
                }
            }
            .padding(LibraryMetrics.contentPadding)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct DeviceCard: View {
    let device: DeviceInstance
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var phase: DevicePhase { model.phase(device.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                model.selectedID = device.id
                model.showActivity = false
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 10) {
                        MeoIcon(phase.isActive ? "device-mobile-fill" : "device-mobile", size: 20)
                            .foregroundStyle(phase.isActive ? Color.accentColor : .secondary)
                            .frame(width: 32, height: 32)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(device.name)
                                .font(.headline)
                                .lineLimit(1)
                            Text("\(device.identity.brand) \(device.identity.marketingName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }

                    DevicePreview(id: device.id, compact: true, showsAction: false, opensPlayerOnTap: false)
                        .aspectRatio(CGFloat(device.configuration.displayWidth) / CGFloat(max(1, device.configuration.displayHeight)), contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 170)
                        .padding(.top, 14)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(device.name) details")
            .accessibilityHint("\(phase.title). Select to view device details.")

            HStack(spacing: 10) {
                if phase.isActive {
                    Button {
                        model.openInstance(device.id)
                    } label: {
                        MeoLabel("Open Player", icon: "arrow-square-out")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        model.start(device.id)
                        if device.configuration.openPlayerOnStart { model.openInstance(device.id) }
                    } label: {
                        MeoLabel(phase == .failed ? "Try Again" : "Start", icon: phase == .failed ? "arrow-clockwise" : "play-fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.managedSystemReady)
                }
                Spacer(minLength: 0)
                PhaseBadge(phase: phase)
                Menu {
                    DeviceMenuItems(id: device.id)
                } label: {
                    MeoIcon("dots-three-circle", size: 17)
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("Actions for \(device.name)")
                .help("Device Actions")
            }
            .padding(.top, 14)
        }
        .padding(16)
        .background(Color.primary.opacity(isHovering ? 0.065 : 0.045), in: RoundedRectangle(cornerRadius: LibraryMetrics.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: LibraryMetrics.cardRadius)
                .strokeBorder(Color.primary.opacity(isHovering ? 0.15 : 0.08))
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .onHover { isHovering = $0 }
        .contextMenu { DeviceMenuItems(id: device.id) }
    }
}

private struct PhaseBadge: View {
    let phase: DevicePhase

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(phase.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.055), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch phase {
        case .running: return .green
        case .failed: return .red
        case .paused: return .orange
        case .preparing, .starting, .booting, .stopping: return .accentColor
        case .stopped: return .secondary.opacity(0.7)
        }
    }
}

struct DeviceDetailView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let device = model.device(id) {
            ScrollView {
                VStack(alignment: .leading, spacing: LibraryMetrics.sectionSpacing) {
                    HStack(alignment: .top, spacing: 14) {
                        MeoIcon(model.phase(id).isActive ? "device-mobile-fill" : "device-mobile", size: 29)
                            .foregroundStyle(.tint)
                            .frame(width: 58, height: 58)
                            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                        VStack(alignment: .leading, spacing: 5) {
                            Text(device.name)
                                .font(.system(size: 24, weight: .semibold))
                            HStack(spacing: 9) {
                                PhaseIndicator(phase: model.phase(id))
                                Text("·")
                                    .foregroundStyle(.tertiary)
                                Text("\(device.configuration.cpuCount) cores · \(configuredMemoryLabel(device.configuration.memoryMB))")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 10)
                    }

                    if !model.managedSystemReady {
                        ManagedAndroidSystemCard(
                            ready: false,
                            status: model.managedSystemStatus,
                            detail: model.managedSystemDetail,
                            release: model.managedSystemRelease
                        )
                    }

                    HStack(spacing: 10) {
                        if model.phase(id).isActive {
                            Button {
                                model.openInstance(id)
                            } label: {
                                MeoLabel("Open Player", icon: "arrow-square-out")
                            }
                            .buttonStyle(.borderedProminent)
                            Button {
                                model.stop(id)
                            } label: {
                                MeoLabel("Stop", icon: "stop-fill")
                            }
                            .disabled(model.phase(id) == .stopping)
                        } else {
                            Button {
                                start(device)
                            } label: {
                                MeoLabel(model.phase(id) == .failed ? "Try Again" : "Start Device", icon: model.phase(id) == .failed ? "arrow-clockwise" : "play-fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.managedSystemReady)
                        }
                        Button {
                            model.openDeviceSettings(id)
                        } label: {
                            MeoLabel("Device Settings", icon: "sliders-horizontal")
                        }
                    }

                    if model.managedSystemReady || model.phase(id) != .stopped {
                        DevicePreview(id: id, showsAction: false)
                            .aspectRatio(CGFloat(device.configuration.displayWidth) / CGFloat(max(1, device.configuration.displayHeight)), contentMode: .fit)
                            .frame(maxHeight: model.phase(id).isActive ? 390 : 240)
                    }

                    HStack(spacing: 12) {
                        DeviceMetric(title: "CPU", value: "\(device.configuration.cpuCount) cores", icon: "cpu")
                        DeviceMetric(title: "Memory", value: configuredMemoryLabel(device.configuration.memoryMB), icon: "memory")
                        DeviceMetric(title: "Display", value: "\(device.configuration.displayWidth) × \(device.configuration.displayHeight)", icon: "desktop")
                        DeviceMetric(title: "Root", value: device.configuration.rootEnabled ? "Requested at startup" : "Off", icon: "shield-check")
                    }

                    LazyVGrid(columns: [GridItem(.flexible(minimum: 280), alignment: .top), GridItem(.flexible(minimum: 280), alignment: .top)], spacing: 16) {
                        DetailInfoGroup(title: "Configuration", icon: "sliders-horizontal") {
                            InfoRow(title: "Profile", value: "\(device.identity.brand) \(device.identity.marketingName)")
                            Divider()
                            InfoRow(title: "Display", value: "\(device.configuration.displayWidth) × \(device.configuration.displayHeight)")
                            InfoRow(title: "Density", value: "\(device.configuration.displayDPI) DPI")
                            InfoRow(title: "Root access", value: device.configuration.rootEnabled ? "Requested at startup" : "Off")
                            InfoRow(title: "Graphics", value: device.configuration.graphics.capitalized)
                        }

                        DetailInfoGroup(title: "Android", icon: "package") {
                            InfoRow(title: "Version", value: model.observations[id]?.androidVersion ?? systemVersionLabel(device))
                            Divider()
                            InfoRow(title: "System release", value: model.managedSystemRelease ?? "Not verified")
                            InfoRow(title: "Reported model", value: model.observations[id]?.model ?? "Not connected")
                            InfoRow(title: "Virtual serial", value: device.identity.serial, monospaced: true)
                            InfoRow(title: "Root UID", value: model.observations[id]?.rootUID ?? "Not connected", monospaced: true)
                            InfoRow(title: "Connection", value: model.adbSerial(id) ?? "Offline", monospaced: true)
                        }
                    }

                    let recent = model.activity.filter { $0.deviceID == id }.prefix(3)
                    if !recent.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Recent Activity")
                                .font(.headline)
                            ForEach(Array(recent)) { entry in
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    MeoIcon(entry.level == "error" ? "warning-circle" : entry.level == "warning" ? "warning" : "circle-fill", size: 15)
                                        .foregroundStyle(entry.level == "error" ? .red : entry.level == "warning" ? .orange : .secondary)
                                        .frame(width: 18)
                                    Text(entry.message)
                                        .font(.callout)
                                        .foregroundStyle(entry.level == "error" ? .red : .secondary)
                                        .textSelection(.enabled)
                                    Spacer(minLength: 0)
                                    Text(entry.date.orbitTime)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }

                    if !device.notes.isEmpty {
                        Text(device.notes)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(LibraryMetrics.contentPadding)
                .frame(maxWidth: 1080, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        } else {
            LibraryEmptyState(icon: "warning-circle", title: "Device unavailable", message: "This device was removed from your library.")
        }
    }

    private func systemVersionLabel(_ device: DeviceInstance) -> String {
        if let version = model.observations[device.id]?.androidVersion, !version.isEmpty {
            return version
        }
        return device.configuration.imagePackage == ManagedAndroidSystem.packageID
            ? "MeoMeo Android" : "Previous development device"
    }

    private func start(_ device: DeviceInstance) {
        model.start(device.id)
        if device.configuration.openPlayerOnStart { model.openInstance(device.id) }
    }
}

private struct DeviceMetric: View {
    let title: String
    let value: String
    let icon: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MeoIcon(icon, size: 17)
                .foregroundStyle(.tint)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
                .lineLimit(1)
        }
        .padding(13)
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: LibraryMetrics.controlRadius))
        .overlay {
            RoundedRectangle(cornerRadius: LibraryMetrics.controlRadius)
                .strokeBorder(Color.primary.opacity(0.08))
        }
    }
}

private struct DetailInfoGroup<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                MeoIcon(icon, size: 16)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.headline)
            }
            VStack(spacing: 10) {
                content
            }
            .padding(14)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: LibraryMetrics.controlRadius))
            .overlay {
                RoundedRectangle(cornerRadius: LibraryMetrics.controlRadius)
                    .strokeBorder(Color.primary.opacity(0.07))
            }
        }
    }
}

struct DevicePreview: View {
    let id: UUID
    var compact = false
    var showsAction = true
    var opensPlayerOnTap = true
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let phase = model.phase(id)
        ZStack {
            RoundedRectangle(cornerRadius: compact ? 11 : LibraryMetrics.cardRadius)
                .fill(Color(nsColor: .controlBackgroundColor))

            if let bridge = model.bridges[id] {
                LiveDevicePreviewLayer(
                    id: id,
                    phase: phase,
                    bridge: bridge,
                    frameStore: bridge.frameStore,
                    compact: compact,
                    showsAction: showsAction,
                    opensPlayerOnTap: opensPlayerOnTap
                )
            } else {
                DevicePreviewStatus(id: id, phase: phase, compact: compact, showsAction: showsAction)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: compact ? 11 : LibraryMetrics.cardRadius)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .clipped()
    }
}

private struct LiveDevicePreviewLayer: View {
    let id: UUID
    let phase: DevicePhase
    @ObservedObject var bridge: DisplayBridge
    /// The preview is another frame consumer, so it observes the dedicated
    /// presentation channel instead of relying on the bridge's low-rate
    /// lifecycle publisher.
    @ObservedObject var frameStore: DisplayFrameStore
    let compact: Bool
    let showsAction: Bool
    let opensPlayerOnTap: Bool
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let hasActualFrame = (phase == .running || phase == .paused) && frameStore.image != nil
        ZStack {
            RoundedRectangle(cornerRadius: compact ? 10 : LibraryMetrics.cardRadius - 1)
                .fill(hasActualFrame ? Color.black : Color(nsColor: .controlBackgroundColor))
            if hasActualFrame {
                PreviewImage(store: frameStore)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : LibraryMetrics.cardRadius - 1))
                    .contentShape(Rectangle())
                    .onTapGesture { model.openInstance(id) }
                    .allowsHitTesting(opensPlayerOnTap)
                    .help("Open player")
            } else {
                DevicePreviewStatus(id: id, phase: phase, compact: compact, showsAction: showsAction)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: compact ? 10 : LibraryMetrics.cardRadius - 1)
                .strokeBorder(Color.primary.opacity(hasActualFrame ? 0.14 : 0.08))
        }
    }
}

private struct DevicePreviewStatus: View {
    let id: UUID
    let phase: DevicePhase
    let compact: Bool
    let showsAction: Bool
    @EnvironmentObject private var model: AppModel

    var body: some View {
        switch phase {
        case .preparing, .starting, .booting, .stopping:
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(compact ? .small : .regular)
                Text(model.progress[id] ?? progressTitle(for: phase))
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 18)
            }
        case .failed:
            VStack(spacing: compact ? 7 : 11) {
                MeoIcon("warning-circle", size: compact ? 25 : 34)
                    .foregroundStyle(.orange)
                Text("Android did not start")
                    .font(compact ? .caption.weight(.medium) : .headline)
                if !compact {
                    Text(model.progress[id] ?? "Check the runtime log and try again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 24)
                }
                if showsAction {
                    Button {
                        model.start(id)
                    } label: {
                        MeoLabel("Try Again", icon: "arrow-clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(compact ? .small : .regular)
                    .disabled(!model.managedSystemReady)
                }
            }
            .foregroundStyle(.secondary)
        case .stopped:
            VStack(spacing: compact ? 7 : 11) {
                MeoIcon("device-mobile", size: compact ? 28 : 38)
                    .foregroundStyle(.secondary)
                Text(compact ? "Stopped" : "Ready to start")
                    .font(compact ? .caption.weight(.medium) : .headline)
                    .foregroundStyle(.secondary)
                if showsAction {
                    Button {
                        model.start(id)
                    } label: {
                        MeoLabel("Start Device", icon: "play-fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(compact ? .small : .regular)
                    .disabled(!model.managedSystemReady)
                }
            }
        case .running, .paused:
            VStack(spacing: 9) {
                MeoIcon(model.role.isManager ? "arrow-square-out" : "desktop", size: compact ? 25 : 34)
                    .foregroundStyle(.secondary)
                Text(model.role.isManager ? "Running in player app" : "Connecting to display…")
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(.secondary)
                if model.role.isManager && showsAction {
                    Button {
                        model.openInstance(id)
                    } label: {
                        MeoLabel("Open Player", icon: "arrow-square-out")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(compact ? .small : .regular)
                }
            }
        }
    }

    private func progressTitle(for phase: DevicePhase) -> String {
        switch phase {
        case .preparing: return "Preparing Android…"
        case .starting: return "Starting virtual machine…"
        case .booting: return "Android is starting…"
        case .stopping: return "Shutting down…"
        default: return "Working…"
        }
    }
}

struct ManagedAndroidSystemCard: View {
    let ready: Bool
    let status: String
    let detail: String
    let release: String?
    @EnvironmentObject private var model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        GroupBox {
            HStack(spacing: 12) {
                if model.managedSystemBusy {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 22, height: 22)
                        .accessibilityLabel("Checking MeoMeo Android")
                } else {
                    MeoIcon(ready ? "check-circle-fill" : "package", size: 22)
                        .foregroundStyle(ready ? .green : .secondary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(status)
                        .font(.headline)
                    if let release, !release.isEmpty {
                        Text(release)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if !ready && !model.managedSystemBusy {
                    Button {
                        model.settingsTab = .runtime
                        openSettings()
                    } label: {
                        MeoLabel("Runtime Settings…", icon: "gear")
                    }
                }
            }
            .padding(8)
        }
    }
}

struct PreviewImage: View {
    @ObservedObject var store: DisplayFrameStore

    var body: some View {
        ZStack {
            Color.black
            if let image = store.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
            }
        }
    }
}

struct DeviceMenuItems: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let device = model.device(id) {
            Button {
                model.openInstance(id)
            } label: {
                MeoLabel("Open Player", icon: "arrow-square-out")
            }
            Button {
                model.openDeviceSettings(id)
            } label: {
                MeoLabel("Device Settings…", icon: "sliders-horizontal")
            }

            Divider()
            if model.phase(id).isActive {
                Button {
                    model.togglePause(id)
                } label: {
                    MeoLabel(model.phase(id) == .paused ? "Resume" : "Pause", icon: model.phase(id) == .paused ? "play-fill" : "pause-fill")
                }
                .disabled(![.running, .paused].contains(model.phase(id)))
                Button {
                    model.stop(id)
                } label: {
                    MeoLabel("Stop Device", icon: "stop-fill")
                }
                Button {
                    openWindow(id: "snapshots", value: id)
                } label: {
                    MeoLabel("Snapshots…", icon: "camera")
                }
                .disabled(model.phase(id) != .running)
            } else {
                Button {
                    model.start(id)
                    if device.configuration.openPlayerOnStart { model.openInstance(id) }
                } label: {
                    MeoLabel("Start Device", icon: "play-fill")
                }
                .disabled(!model.managedSystemReady)
            }

            Divider()
            Button {
                model.installAPK(id)
            } label: {
                MeoLabel("Install APK…", icon: "arrow-line-down")
            }
            .disabled(model.phase(id) != .running)
            Button {
                openWindow(id: "developer", value: id)
            } label: {
                MeoLabel("Developer Tools…", icon: "terminal")
            }
            Button {
                model.showData(id)
            } label: {
                MeoLabel("Show Device Data in Finder", icon: "hard-drive")
            }

            Divider()
            Button {
                model.clone(id)
            } label: {
                MeoLabel("Create Device from These Settings", icon: "copy")
            }
            Button(role: .destructive) {
                model.confirmReset(id)
            } label: {
                MeoLabel("Reset Android Data…", icon: "arrow-clockwise")
            }
            .disabled(model.phase(id).isActive)
            Button(role: .destructive) {
                model.confirmDelete(id)
            } label: {
                MeoLabel("Delete Device…", icon: "trash")
            }
            .disabled(model.phase(id).isActive)
        }
    }
}

struct NewDeviceView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Android Device"
    @State private var presetID = DevicePreset.pixel5.id
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                MeoIcon("device-mobile-fill", size: 30)
                    .foregroundStyle(.tint)
                    .frame(width: 48, height: 48)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text("New Android Device")
                        .font(.title2.weight(.semibold))
                    Text("A separate Android device on your Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Device profile")
                            .font(.headline)
                        LabeledContent("Name") {
                            TextField("Name", text: $name)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 300)
                        }
                        LabeledContent("Model") {
                            Picker("Model", selection: $presetID) {
                                ForEach(DevicePreset.all) { preset in
                                    Text("\(preset.brand) \(preset.name)").tag(preset.id)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 300)
                        }
                    }

                    HStack(alignment: .top, spacing: 10) {
                        MeoIcon(model.managedSystemReady ? "check-circle-fill" : "package", size: 19)
                            .foregroundStyle(model.managedSystemReady ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("MeoMeo Android")
                                .font(.headline)
                            Text(model.managedSystemReady
                                 ? "This device will use MeoMeo Android."
                                 : model.managedSystemDetail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            SectionCaption(text: "Starts with 4 CPU cores and 4 GB memory. Change settings in Device Settings.")
                        }
                        Spacer(minLength: 8)
                        if !model.managedSystemReady && !model.managedSystemBusy {
                            Button {
                                model.installManagedSystem()
                            } label: {
                                MeoLabel("Install MeoMeo Android…", icon: "package")
                            }
                        }
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: LibraryMetrics.controlRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: LibraryMetrics.controlRadius)
                            .strokeBorder(Color.primary.opacity(0.07))
                    }

                    if let error {
                        ErrorBanner(message: error)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
            }

            Divider()
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    create()
                } label: {
                    MeoLabel("Create Device", icon: "plus")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(12)
        }
        .frame(width: 540, height: 430)
    }

    private func create() {
        do {
            let preset = DevicePreset.preset(id: presetID) ?? .pixel5
            let device = model.makeDevice(name: name.trimmingCharacters(in: .whitespacesAndNewlines), preset: preset)
            try model.create(device)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct LibraryEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            MeoIcon(icon, size: 38)
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ActivityView: View {
    @EnvironmentObject private var model: AppModel
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Activity")
                        .font(.title2.weight(.semibold))
                    Text("Device events and runtime messages")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                TextField("Filter activity", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                Button {
                    model.activity.removeAll()
                } label: {
                    MeoLabel("Clear", icon: "trash")
                }
                .disabled(model.activity.isEmpty)
            }
            .padding(LibraryMetrics.contentPadding)

            if model.activity.isEmpty {
                LibraryEmptyState(icon: "clock-counter-clockwise", title: "No activity yet", message: "Device events and errors appear here.")
            } else {
                let entries = model.activity.filter { filter.isEmpty || $0.message.localizedCaseInsensitiveContains(filter) }
                if entries.isEmpty {
                    LibraryEmptyState(icon: "magnifying-glass", title: "No matching activity", message: "Try another search term.")
                } else {
                    List(entries) { entry in
                        HStack(alignment: .top, spacing: 12) {
                            MeoIcon(entry.level == "error" ? "warning-circle" : entry.level == "warning" ? "warning" : "circle-fill", size: 16)
                                .foregroundStyle(entry.level == "error" ? .red : entry.level == "warning" ? .orange : .secondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.message)
                                    .textSelection(.enabled)
                                Text([entry.deviceID.flatMap { model.device($0)?.name }, entry.date.formatted()].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 6)
                    }
                    .listStyle(.inset)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
