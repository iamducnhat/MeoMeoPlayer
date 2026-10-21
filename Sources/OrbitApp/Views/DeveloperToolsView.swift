import AppKit
import SwiftUI
import UniformTypeIdentifiers

import EmulatorCore
import EmulatorPlatform

/// A bounded, read-only developer surface for one runtime session.
///
/// The view intentionally receives the platform client and runtime context as
/// values instead of reaching into an application-wide store. That makes it
/// safe to embed in a separate developer window and keeps stale-session errors
/// visible when a runtime is restarted or restored.
@MainActor
public struct DeveloperToolsView: View {
    @EnvironmentObject private var model: AppModel
    private let deviceID: UUID
    private let client: ADBClient?
    private let session: RuntimeSession?
    private let observation: RuntimeObservation?
    @State private var liveObservation: RuntimeObservation?
    @State private var rootStatus: ADBRootStatus?
    @State private var processes: [MemoryProcess] = []
    @State private var selectedPID: Int32?
    @State private var selectedTab: DeveloperTab = .connection
    @State private var regions: [MemoryRegion] = []
    @State private var packages: [String] = []
    @State private var selectedPackage: String?
    @State private var logs = ""
    @State private var processFilter = ""
    @State private var packageFilter = ""
    @State private var logFilter = ""
    @State private var addressText = ""
    @State private var lengthText = "64"
    @State private var hexOutput = ""
    @State private var logLineLimitText = "200"
    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var adbConnectionState: ADBConnectionState = .idle
    @State private var adbLastChecked: Date?
    @State private var adbExecutablePath = "adb"
    @State private var operationTask: Task<Void, Never>?
    @State private var showAPKImporter = false
    @State private var showUninstallConfirmation = false
    @State private var showLogExporter = false
    @State private var exportDocument = LogFileDocument()

    public init(
        deviceID: UUID,
        client: ADBClient?,
        session: RuntimeSession?,
        observation: RuntimeObservation?
    ) {
        self.deviceID = deviceID
        self.client = client
        self.session = session
        self.observation = observation
        _liveObservation = State(initialValue: observation)
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if let errorMessage {
                ErrorBanner(message: errorMessage) {
                    self.errorMessage = nil
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }

            TabView(selection: $selectedTab) {
                adbConnectionTab
                    .tabItem {
                        MeoLabel("ADB", icon: "terminal")
                    }
                    .tag(DeveloperTab.connection)

                processesTab
                    .tabItem {
                        MeoLabel("Processes", icon: "memorychip")
                    }
                    .tag(DeveloperTab.processes)

                appsTab
                    .tabItem {
                        MeoLabel("Apps", icon: "square.stack.3d.up")
                    }
                    .tag(DeveloperTab.apps)

                logsTab
                    .tabItem {
                        MeoLabel("Logs", icon: "text.alignleft")
                    }
                    .tag(DeveloperTab.logs)

                ManagedRootControlsView(deviceID: deviceID)
                    .tabItem {
                        MeoLabel("Root", icon: "checkmark.shield")
                    }
                    .tag(DeveloperTab.root)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .frame(minWidth: 900, minHeight: 620)
        .navigationTitle("\(model.device(deviceID)?.name ?? "Device unavailable"): Developer Tools")
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear {
            operationTask?.cancel()
        }
        .onChange(of: session?.epoch) { _, _ in
            invalidateSessionState()
        }
        .onChange(of: observation) { _, newValue in
            liveObservation = newValue
        }
        .onChange(of: liveObservation?.bootID) { oldValue, newValue in
            // The first successful ADB probe fills an empty observation. It
            // is not a session change; only an already-known boot id being
            // replaced should invalidate fenced developer snapshots.
            guard oldValue != nil, oldValue != newValue else { return }
            invalidateSessionState()
        }
        .fileImporter(
            isPresented: $showAPKImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false,
            onCompletion: handleAPKImport
        )
        .fileExporter(
            isPresented: $showLogExporter,
            document: exportDocument,
            contentType: .plainText,
            defaultFilename: "meomeoplayer-log.txt"
        ) { result in
            if case .failure(let error) = result {
                errorMessage = error.localizedDescription
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Developer tools")
                    .font(.title2.weight(.semibold))
                Text("Diagnostics and root access for \(model.device(deviceID)?.name ?? "this device").")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            sessionBadge
            rootBadge

            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Operation in progress")
            }

            Button {
                refreshAll()
            } label: {
                MeoLabel("Refresh", icon: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(!hasClient || isBusy)
            .keyboardShortcut("r", modifiers: [.command])
            .help("Refresh root status, device observation, and the current tab")
        }
        .padding(16)
    }

    private var sessionBadge: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(session == nil ? Color.secondary : (hasBootID ? Color.green : Color.orange))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(session == nil ? "No session" : (hasBootID ? "Session fenced" : "Waiting for boot"))
                    .font(.caption.weight(.semibold))
                if let session {
                    Text(shortID(session.epoch))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Offline")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(session == nil ? "No runtime session" : (hasBootID ? "Fenced runtime session" : "Runtime is waiting for a boot id"))
    }

    private var rootBadge: some View {
        HStack(spacing: 7) {
            MeoIcon(rootStatus?.isRoot == true ? "shield-check-fill" : "shield")
                .foregroundStyle(rootStatus?.isRoot == true ? .green : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("ADB")
                    .font(.caption.weight(.semibold))
                Text(rootStatusText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("ADB authority: \(rootStatusText)")
    }

    private var adbConnectionTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                toolbar(
                    title: "ADB connection",
                    subtitle: "Private localhost transport for this Android guest"
                ) {
                    if let adbLastChecked {
                        Text("Checked \(adbLastChecked.orbitTime)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        refreshADBConnection()
                    } label: {
                        MeoLabel("Refresh connection", icon: "arrow-clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBusy)
                    .keyboardShortcut("r", modifiers: [.command])
                }

                adbStatusCard
                if connectionDetails.hasEndpoint {
                    adbEndpointCard
                    adbCommandsCard
                    adbConnectionGuidance
                } else {
                    adbOfflineGuidance
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(.bottom, 8)
        }
        .padding(.top, 14)
        .task {
            if adbConnectionState == .idle {
                refreshADBConnection()
            }
        }
    }

    private var adbStatusCard: some View {
        HStack(alignment: .top, spacing: 14) {
            MeoIcon(adbStatusIcon, size: 24)
                .foregroundStyle(adbStatusColor)
                .frame(width: 42, height: 42)
                .background(adbStatusColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(adbStatusTitle)
                        .font(.headline)
                    if case .checking = adbConnectionState {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                Text(adbStatusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(adbStatusColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(adbStatusColor.opacity(0.22)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("ADB connection: \(adbStatusTitle). \(adbStatusMessage)")
    }

    private var adbEndpointCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Runtime endpoint")
                .font(.headline)

            Text("Each running device gets a private ADB server. The guest registers with it automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(minimum: 240), alignment: .leading),
                    GridItem(.flexible(minimum: 240), alignment: .leading)
                ],
                alignment: .leading,
                spacing: 10
            ) {
                connectionValue(title: "Transport", value: connectionDetails.serverDescription)
                connectionValue(title: "Host", value: connectionDetails.hasEndpoint ? connectionDetails.host : "Unavailable", monospaced: true)
                connectionValue(title: "Server port", value: connectionDetails.port.map(String.init) ?? "Unavailable", monospaced: true)
                connectionValue(title: "ADB serial", value: connectionDetails.serial.isEmpty ? "Unavailable" : connectionDetails.serial, monospaced: true)
                connectionValue(title: "Endpoint", value: connectionDetails.hasEndpoint ? connectionDetails.endpoint : "Unavailable", monospaced: true)
                connectionValue(title: "ADB binary", value: adbExecutablePath, monospaced: true)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
    }

    private func connectionValue(title: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var adbCommandsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Use ADB from Terminal")
                        .font(.headline)
                    Text("These commands target this private server and this serial exactly.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
            }

            commandRow(
                title: "List devices",
                command: connectionDetails.devicesCommand
            )
            commandRow(
                title: "Open an Android shell",
                command: connectionDetails.shellCommand
            )
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
    }

    private func commandRow(title: String, command: String?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 8)
                Button {
                    copyADBCommand(command)
                } label: {
                    MeoLabel("Copy", icon: "copy")
                }
                .buttonStyle(.borderless)
                .disabled(command == nil)
            }

            Text(command ?? "Start this Android device to allocate its private ADB server.")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(command == nil ? .secondary : .primary)
                .textSelection(.enabled)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        }
    }

    private var adbConnectionGuidance: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                MeoIcon("info", size: 15)
                    .foregroundStyle(.secondary)
                Text("Connection notes")
                    .font(.subheadline.weight(.semibold))
            }
            Text("The emulator is already registered with this server. Use the copied -H, -P and -s command; do not run adb connect localhost. The server listens on loopback only, so ADB is not exposed to your network.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
    }

    private var adbOfflineGuidance: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                MeoIcon("info", size: 15)
                    .foregroundStyle(.secondary)
                Text("Start this device")
                    .font(.subheadline.weight(.semibold))
            }
            Text("Start the device from the Library, then choose Refresh connection.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
    }

    private var connectionDetails: ADBConnectionInfo {
        ADBConnectionInfo(
            adbExecutable: adbExecutablePath,
            port: session?.adbServerPort,
            serial: session?.adbSerial ?? ""
        )
    }

    private var adbStatusIcon: String {
        switch adbConnectionState {
        case .connected: return "check-circle-fill"
        case .checking: return "arrow-clockwise"
        case .failed: return "warning-fill"
        case .offline, .idle: return "wifi-slash"
        }
    }

    private var adbStatusColor: Color {
        switch adbConnectionState {
        case .connected: return .green
        case .checking: return .accentColor
        case .failed: return .orange
        case .offline, .idle: return .secondary
        }
    }

    private var adbStatusTitle: String {
        switch adbConnectionState {
        case .connected: return "Connected"
        case .checking: return "Checking connection…"
        case .failed: return "Connection check failed"
        case .offline: return "Offline"
        case .idle: return "Not checked"
        }
    }

    private var adbStatusMessage: String {
        switch adbConnectionState {
        case .connected:
            let model = liveObservation?.model.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return model.isEmpty ? "The private ADB server accepted the selected serial." : "\(model) accepted the selected serial."
        case .checking:
            return "Sending a bounded getprop request to the selected guest."
        case .failed(let message):
            return message
        case .offline:
            return "No running Android session has provided a private ADB endpoint."
        case .idle:
            return "Press Refresh connection after starting the guest."
        }
    }

    private var processesTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            toolbar(title: "Processes", subtitle: "Processes in this Android session") {
                TextField("Filter name or package", text: $processFilter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
                    .accessibilityLabel("Filter processes")

                Button {
                    refreshProcesses()
                } label: {
                    MeoLabel("Refresh processes", icon: "arrow.clockwise")
                }
                .disabled(!canUseMemoryClient || isBusy)
            }

            if !canUseMemoryClient && processes.isEmpty {
                offlineState(
                    title: session == nil ? "No runtime session" : "Boot identity unavailable",
                    message: session == nil
                        ? "Start an Android guest to view processes."
                        : "A process read needs the guest boot id so stale handles cannot be reused."
                )
            } else {
                HSplitView {
                    processTable
                        .frame(minWidth: 430, idealWidth: 520)
                    processDetail
                        .frame(minWidth: 390)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(.top, 14)
        .task {
            if canUseMemoryClient && processes.isEmpty {
                refreshProcesses()
            }
        }
    }

    private var processTable: some View {
        Group {
            if filteredProcesses.isEmpty {
                offlineState(
                    title: processes.isEmpty ? "No process snapshot" : "No matching processes",
                    message: processes.isEmpty
                        ? "Use Refresh processes after the guest is ready."
                        : "Try a different process or package filter."
                )
            } else {
                Table(filteredProcesses, selection: $selectedPID) {
                    TableColumn("PID") { process in
                        Text(String(process.pid))
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .width(min: 55, ideal: 65, max: 75)

                    TableColumn("Process") { process in
                        Text(process.commandLine ?? process.packageName ?? "unknown")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .width(min: 150, ideal: 230)

                    TableColumn("UID") { process in
                        Text(process.uid.map(String.init) ?? "Unavailable")
                            .font(.system(.body, design: .monospaced))
                    }
                    .width(min: 55, ideal: 70, max: 80)

                    TableColumn("Start time") { process in
                        Text(String(process.startTimeTicks))
                            .font(.system(.caption, design: .monospaced))
                    }
                    .width(min: 105, ideal: 135)

                    TableColumn("Maps") { process in
                        Text(process.mapsGeneration == 0 ? "Unavailable" : String(process.mapsGeneration, radix: 16))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(process.mapsGeneration == 0 ? .secondary : .primary)
                    }
                    .width(min: 90, ideal: 120)
                }
                .contextMenu(forSelectionType: Int32?.self) { selection in
                    if let pid = selection.first,
                       let process = processes.first(where: { $0.pid == pid }) {
                        Button("Refresh maps") {
                            selectedPID = process.pid
                            refreshSelectedMaps()
                        }
                    }
                } primaryAction: { _ in
                    refreshSelectedMaps()
                }
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }

    private var processDetail: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let process = selectedProcess {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Fenced process")
                            .font(.headline)
                        Spacer()
                        Text("PID \(process.pid)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    InfoRow(title: "Command", value: process.commandLine ?? process.packageName ?? "unknown")
                    InfoRow(title: "Start time", value: String(process.startTimeTicks), monospaced: true)
                    InfoRow(title: "Maps generation", value: process.mapsGeneration == 0 ? "Not loaded" : String(process.mapsGeneration), monospaced: true)
                    InfoRow(title: "Session epoch", value: process.session.sessionEpoch.uuidString, monospaced: true)
                    InfoRow(title: "Boot id", value: process.session.bootID ?? "Unknown", monospaced: true)
                }

                HStack {
                    Button {
                        refreshSelectedMaps()
                    } label: {
                        MeoLabel("Refresh maps", icon: "rectangle.3.group")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canUseMemoryClient || isBusy)

                    if !regions.isEmpty {
                        Text("\(regions.count) regions")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()
                memoryReadForm(process: process)
                Divider()
                regionList
            } else {
                EmptyState(symbol: "cursor-click", title: "Select a process", message: "Choose a process to view its maps or read a bounded memory region.")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }

    @ViewBuilder
    private func memoryReadForm(process: MemoryProcess) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Bounded memory read")
                    .font(.headline)
                Spacer()
                Text("read-only")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Text("The request is checked against PID, start time, session epoch, boot ID, and maps generation before bytes are returned.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                TextField("Address (hex)", text: $addressText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Memory address in hexadecimal")
                TextField("Length", text: $lengthText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Number of bytes to read")
                Button {
                    readMemory(process: process)
                } label: {
                    MeoLabel("Read", icon: "arrow.down.to.line.compact")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canReadMemory(process))
                .help("Read at most \(MemoryRead.maxBytes) bytes after the map fence is refreshed")
            }

            if let readError = memoryInputError(process: process) {
                Text(readError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !hexOutput.isEmpty {
                ScrollView([.horizontal, .vertical]) {
                    Text(hexOutput)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120, maxHeight: 230)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary))
                .accessibilityLabel("Memory read hexadecimal output")
            }
        }
    }

    private var regionList: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Readable regions")
                    .font(.headline)
                Spacer()
                if let generation = regions.first?.mapsGeneration {
                    Text("generation \(String(generation, radix: 16))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if regions.isEmpty {
                Text("Refresh maps before reading memory. A stale or missing generation is rejected by the client.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(regions, id: \.startAddress) { region in
                            Button {
                                addressText = String(region.startAddress, radix: 16)
                                if lengthText.isEmpty { lengthText = "64" }
                            } label: {
                                HStack(spacing: 8) {
                                    Text("0x\(String(region.startAddress, radix: 16))–0x\(String(region.endAddress, radix: 16))")
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(region.permissions)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(region.isReadable ? .primary : .secondary)
                                    if let pathname = region.pathname {
                                        Text(pathname)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .frame(width: 130, alignment: .trailing)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(region.isReadable ? .primary : .secondary)
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 190)
            }
        }
    }

    private var appsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            toolbar(title: "Installed apps", subtitle: "Package actions go only to this ADB serial") {
                TextField("Filter package", text: $packageFilter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
                    .accessibilityLabel("Filter installed packages")

                Button {
                    refreshPackages()
                } label: {
                    MeoLabel("Refresh", icon: "arrow.clockwise")
                }
                .disabled(!hasClient || isBusy)

                Button {
                    showAPKImporter = true
                } label: {
                    MeoLabel("Install APK", icon: "shippingbox")
                }
                .disabled(!hasClient || isBusy)
            }

            if !hasClient {
                offlineState(title: "ADB is offline", message: "Connect a runtime session before listing or changing packages.")
            } else {
                HSplitView {
                    packageTable
                        .frame(minWidth: 360, idealWidth: 470)
                    appDetail
                        .frame(minWidth: 320)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.top, 14)
        .task {
            if hasClient && packages.isEmpty {
                refreshPackages()
            }
        }
        .confirmationDialog(
            "Uninstall \(selectedPackage ?? "this package")?",
            isPresented: $showUninstallConfirmation,
            titleVisibility: .visible
        ) {
            Button("Uninstall", role: .destructive) {
                uninstallSelectedPackage()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the selected package from the guest and cannot be undone from this panel.")
        }
    }

    private var packageTable: some View {
        Group {
            if filteredPackages.isEmpty {
                offlineState(
                    title: packages.isEmpty ? "No package snapshot" : "No matching packages",
                    message: packages.isEmpty ? "Use Refresh to query the guest package manager." : "Try a different package filter."
                )
            } else {
                Table(packageRows, selection: $selectedPackage) {
                    TableColumn("Package") { packageName in
                        Text(packageName.id)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }

    private var appDetail: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let selectedPackage {
                Text("Package actions")
                    .font(.headline)
                Text(selectedPackage)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        launchSelectedPackage()
                    } label: {
                        MeoLabel("Launch", icon: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasClient || isBusy)

                    Button {
                        stopSelectedPackage()
                    } label: {
                        MeoLabel("Force stop", icon: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!hasClient || isBusy)

                    Button(role: .destructive) {
                        showUninstallConfirmation = true
                    } label: {
                        MeoLabel("Uninstall", icon: "trash")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!hasClient || isBusy)
                }

                Text("Launch uses the package manager's default activity. This panel collects no credentials, tokens, or traffic.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                EmptyState(symbol: "stack", title: "Select an app", message: "Choose an installed package to launch, stop or uninstall it.")
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }

    private var logsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            toolbar(title: "Logcat", subtitle: "Output is limited to a diagnostic snapshot") {
                TextField("Filter output", text: $logFilter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 190)
                    .accessibilityLabel("Filter log output")

                TextField("Lines", text: $logLineLimitText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Maximum log lines")

                Button {
                    refreshLogs()
                } label: {
                    MeoLabel("Refresh", icon: "arrow.clockwise")
                }
                .disabled(!hasClient || isBusy)

                Button {
                    copyVisibleLogs()
                } label: {
                    MeoLabel("Copy", icon: "doc.on.doc")
                }
                .disabled(filteredLogs.isEmpty)

                Button {
                    exportDocument = LogFileDocument(text: filteredLogs)
                    showLogExporter = true
                } label: {
                    MeoLabel("Save", icon: "square.and.arrow.down")
                }
                .disabled(filteredLogs.isEmpty)
            }

            if !hasClient && logs.isEmpty {
                offlineState(title: "ADB is offline", message: "Connect a runtime session before reading logcat.")
            } else if filteredLogs.isEmpty {
                offlineState(title: logs.isEmpty ? "No log snapshot" : "No matching log lines", message: logs.isEmpty ? "Use Refresh to request a bounded logcat snapshot." : "Try a different filter.")
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Text(filteredLogs)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
                .accessibilityLabel("Logcat output")
            }
        }
        .padding(.top, 14)
        .task {
            if hasClient && logs.isEmpty {
                refreshLogs()
            }
        }
    }

    private func toolbar<Content: View>(title: String, subtitle: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            content()
        }
    }

    private func offlineState(title: String, message: String) -> some View {
        EmptyState(symbol: "wifi-slash", title: title, message: message)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }

    private var hasClient: Bool { client != nil }

    private var hasBootID: Bool {
        guard let bootID = liveObservation?.bootID else { return false }
        return !bootID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canUseMemoryClient: Bool {
        client != nil && session != nil && hasBootID
    }

    private var rootStatusText: String {
        guard let rootStatus else {
            if hasClient, let uid = liveObservation?.rootUID, !uid.isEmpty { return "uid \(uid)" + (uid == "0" ? " · root" : "") }
            return hasClient ? "Not checked" : "Offline"
        }
        if let uid = rootStatus.uid {
            return "uid \(uid)" + (rootStatus.isRoot ? " · root" : "")
        }
        return rootStatus.isRoot ? "root" : "unknown"
    }

    private var currentFence: MemorySessionFence? {
        guard let session, let rawBootID = liveObservation?.bootID else {
            return nil
        }
        let bootID = rawBootID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bootID.isEmpty else { return nil }
        return MemorySessionFence(runtimeSession: session, bootID: bootID, configRevision: 1)
    }

    private var selectedProcess: MemoryProcess? {
        guard let selectedPID else { return nil }
        return processes.first(where: { $0.pid == selectedPID })
    }

    private var filteredProcesses: [MemoryProcess] {
        let query = processFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return processes }
        return processes.filter { process in
            String(process.pid).contains(query)
                || (process.packageName?.lowercased().contains(query) == true)
                || (process.commandLine?.lowercased().contains(query) == true)
        }
    }

    private var filteredPackages: [String] {
        let query = packageFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return packages }
        return packages.filter { $0.lowercased().contains(query) }
    }

    private var packageRows: [PackageRow] {
        filteredPackages.map(PackageRow.init(id:))
    }

    private var filteredLogs: String {
        let query = logFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return logs }
        return logs
            .split(whereSeparator: \.isNewline)
            .filter { $0.localizedCaseInsensitiveContains(query) }
            .joined(separator: "\n")
    }

    private func refreshAll() {
        guard let client else {
            presentOfflineMemoryState()
            return
        }
        let tab = selectedTab
        startOperation { @MainActor in
            do {
                rootStatus = try await client.rootStatus()
                liveObservation = try await client.observation()
                switch tab {
                case .processes:
                    if let fence = currentFence {
                        processes = try await client.processes(session: fence)
                        regions = []
                        selectedPID = processes.first?.pid
                    }
                case .apps:
                    packages = try await client.listPackages().sorted()
                case .logs:
                    let lines = max(1, min(Int(logLineLimitText) ?? 200, 10_000))
                    logs = try await client.logcat(lines: lines)
                case .connection:
                    let adbURL = await client.adb
                    adbExecutablePath = adbURL.path
                    adbConnectionState = .connected
                    adbLastChecked = Date()
                case .root:
                    model.refreshManagedRoot(deviceID)
                }
                statusMessage = "Developer data refreshed."
            } catch {
                if tab == .connection {
                    adbConnectionState = .failed(errorMessage(for: error))
                    adbLastChecked = Date()
                }
                present(error)
            }
        }
    }

    private func refreshADBConnection() {
        guard let client else {
            adbConnectionState = .offline
            adbLastChecked = nil
            liveObservation = observation
            statusMessage = nil
            return
        }

        adbConnectionState = .checking
        startOperation { @MainActor in
            do {
                let adbURL = await client.adb
                let serial = await client.serial
                let snapshot = try await client.observation()
                guard !Task.isCancelled else { return }
                adbExecutablePath = adbURL.path
                liveObservation = snapshot
                adbConnectionState = .connected
                adbLastChecked = Date()
                statusMessage = "ADB connection verified for \(serial)."
            } catch {
                guard !Task.isCancelled else { return }
                adbConnectionState = .failed(errorMessage(for: error))
                adbLastChecked = Date()
                present(error)
            }
        }
    }

    private func refreshRootStatus() {
        guard let client else {
            rootStatus = nil
            return
        }
        startOperation { @MainActor in
            do {
                rootStatus = try await client.rootStatus()
                statusMessage = "Root status refreshed."
            } catch {
                present(error)
            }
        }
    }

    private func refreshObservation() {
        guard let client else { return }
        startOperation { @MainActor in
            do {
                liveObservation = try await client.observation()
                statusMessage = "Guest observation refreshed."
            } catch {
                present(error)
            }
        }
    }

    private func refreshProcesses() {
        guard let client, let fence = currentFence else {
            processes = []
            selectedPID = nil
            regions = []
            presentOfflineMemoryState()
            return
        }
        startOperation { @MainActor in
            do {
                let snapshot = try await client.processes(session: fence)
                guard !Task.isCancelled else { return }
                processes = snapshot
                if let selectedPID, !snapshot.contains(where: { $0.pid == selectedPID }) {
                    self.selectedPID = nil
                    regions = []
                }
                statusMessage = "Loaded \(snapshot.count) process records for this session."
            } catch {
                present(error)
            }
        }
    }

    private func refreshSelectedMaps() {
        guard let client, let process = selectedProcess else { return }
        startOperation { @MainActor in
            do {
                let refreshed = try await client.refreshMaps(for: process)
                guard !Task.isCancelled else { return }
                regions = refreshed.regions
                replaceProcess(refreshed.process)
                hexOutput = ""
                statusMessage = "Loaded \(refreshed.regions.count) map regions at generation \(refreshed.process.mapsGeneration)."
            } catch {
                present(error)
            }
        }
    }

    private func readMemory(process: MemoryProcess) {
        guard let client,
              let address = parseAddress(addressText),
              let length = Int(lengthText.trimmingCharacters(in: .whitespacesAndNewlines)),
              length >= 0,
              length <= MemoryRead.maxBytes,
              process.mapsGeneration != 0 else { return }

        startOperation { @MainActor in
            do {
                let result = try await client.readMemory(process: process, address: address, length: length)
                guard !Task.isCancelled else { return }
                hexOutput = format(result)
                statusMessage = "Read \(result.returnedBytes) of \(result.requestedBytes) bytes · \(result.status.rawValue) · \(result.consistency.rawValue)."
            } catch {
                present(error)
            }
        }
    }

    private func refreshPackages() {
        guard let client else { return }
        startOperation { @MainActor in
            do {
                let snapshot = try await client.listPackages()
                guard !Task.isCancelled else { return }
                packages = snapshot.sorted()
                if let selectedPackage, !snapshot.contains(selectedPackage) {
                    self.selectedPackage = nil
                }
                statusMessage = "Loaded \(snapshot.count) installed packages."
            } catch {
                present(error)
            }
        }
    }

    private func launchSelectedPackage() {
        guard let client, let selectedPackage else { return }
        startOperation { @MainActor in
            do {
                let output = try await client.launch(package: selectedPackage)
                statusMessage = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Launch request sent for \(selectedPackage)."
                    : output.trimmingCharacters(in: .whitespacesAndNewlines)
                errorMessage = nil
            } catch {
                present(error)
            }
        }
    }

    private func stopSelectedPackage() {
        guard let client, let selectedPackage else { return }
        startOperation { @MainActor in
            do {
                try await client.forceStop(package: selectedPackage)
                statusMessage = "Force-stop request sent for \(selectedPackage)."
                errorMessage = nil
            } catch {
                present(error)
            }
        }
    }

    private func uninstallSelectedPackage() {
        guard let client, let selectedPackage else { return }
        startOperation { @MainActor in
            do {
                let output = try await client.uninstall(selectedPackage)
                packages.removeAll { $0 == selectedPackage }
                self.selectedPackage = nil
                statusMessage = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Uninstall request sent."
                    : output.trimmingCharacters(in: .whitespacesAndNewlines)
                errorMessage = nil
            } catch {
                present(error)
            }
        }
    }

    private func handleAPKImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                present(error)
            }
        case .success(let urls):
            guard let url = urls.first, let client else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            startOperation { @MainActor in
                defer {
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let output = try await client.installPackage(url, replace: true, grantPermissions: false)
                    statusMessage = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "APK install request completed."
                        : output.trimmingCharacters(in: .whitespacesAndNewlines)
                    errorMessage = nil
                    let snapshot = try await client.listPackages()
                    packages = snapshot.sorted()
                } catch {
                    present(error)
                }
            }
        }
    }

    private func refreshLogs() {
        guard let client else { return }
        let lines = Int(logLineLimitText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 200
        guard (1...10_000).contains(lines) else {
            present(ADBClientError.invalidArgument(name: "log lines (1 to 10000)"))
            return
        }
        startOperation { @MainActor in
            do {
                logs = try await client.logcat(lines: lines)
                statusMessage = "Loaded a bounded \(lines)-line logcat snapshot."
            } catch {
                present(error)
            }
        }
    }

    private func copyVisibleLogs() {
        guard !filteredLogs.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(filteredLogs, forType: .string)
        statusMessage = "Copied the visible log snapshot."
    }

    private func copyADBCommand(_ command: String?) {
        guard let command, !command.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        statusMessage = "Copied the ADB command."
    }

    private func startOperation(_ operation: @escaping @MainActor () async -> Void) {
        operationTask?.cancel()
        isBusy = true
        errorMessage = nil
        operationTask = Task { @MainActor in
            await operation()
            if !Task.isCancelled {
                isBusy = false
            }
        }
    }

    private func present(_ error: Error) {
        guard !(error is CancellationError) else { return }
        errorMessage = errorMessage(for: error)
        isBusy = false
    }

    private func errorMessage(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func presentOfflineMemoryState() {
        errorMessage = session == nil
            ? "No runtime session is attached. Process and memory actions are offline."
            : "The guest has not reported a boot id. Process and memory actions stay offline until the session is ready."
    }

    private func invalidateSessionState() {
        operationTask?.cancel()
        processes = []
        selectedPID = nil
        regions = []
        hexOutput = ""
        rootStatus = nil
        adbConnectionState = session == nil ? .offline : .idle
        adbLastChecked = nil
        statusMessage = "Session changed. Developer snapshots were cleared."
        isBusy = false
    }

    private func replaceProcess(_ process: MemoryProcess) {
        guard let index = processes.firstIndex(where: { $0.pid == process.pid }) else {
            processes.append(process)
            return
        }
        processes[index] = process
    }

    private func canReadMemory(_ process: MemoryProcess) -> Bool {
        canUseMemoryClient
            && process.mapsGeneration != 0
            && parseAddress(addressText) != nil
            && Int(lengthText.trimmingCharacters(in: .whitespacesAndNewlines)).map { (0...MemoryRead.maxBytes).contains($0) } == true
            && !isBusy
    }

    private func memoryInputError(process: MemoryProcess) -> String? {
        guard process.mapsGeneration != 0 else { return "Refresh maps before issuing a fenced read." }
        guard parseAddress(addressText) != nil else { return "Enter a hexadecimal address, for example 7f000000." }
        guard let length = Int(lengthText.trimmingCharacters(in: .whitespacesAndNewlines)), (0...MemoryRead.maxBytes).contains(length) else {
            return "Length must be between 0 and \(MemoryRead.maxBytes) bytes."
        }
        return nil
    }

    private func parseAddress(_ text: String) -> UInt64? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("0x") {
            value.removeFirst(2)
        }
        guard !value.isEmpty else { return nil }
        return UInt64(value, radix: 16)
    }

    private func format(_ read: MemoryRead) -> String {
        var output = "address 0x\(String(read.address, radix: 16)) · requested \(read.requestedBytes) · returned \(read.returnedBytes)\n"
        output += "status \(read.status.rawValue) · consistency \(read.consistency.rawValue)\n\n"

        let bytes = [UInt8](read.data)
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            let line = Array(bytes[offset..<min(offset + 16, bytes.count)])
            let hex = line.map { String(format: "%02x", $0) }.joined(separator: " ")
            let padded = hex + String(repeating: " ", count: max(0, 47 - hex.count))
            let ascii = line.map { byte in
                (byte >= 0x20 && byte <= 0x7e) ? Character(UnicodeScalar(byte)) : "."
            }
            output += String(format: "%08x  %@ |%@|\n", offset, padded, String(ascii))
        }
        if let errorCode = read.errorCode {
            output += "\nerror \(errorCode.rawValue)"
        }
        return output
    }

    private func shortID(_ uuid: UUID) -> String {
        String(uuid.uuidString.prefix(8)).lowercased()
    }
}

private struct PackageRow: Identifiable, Hashable {
    let id: String
}

private enum DeveloperTab: Hashable {
    case connection, processes, apps, logs, root
}

private enum ADBConnectionState: Equatable {
    case idle
    case checking
    case connected
    case offline
    case failed(String)
}

private struct LogFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }

    var text: String

    init(text: String = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
