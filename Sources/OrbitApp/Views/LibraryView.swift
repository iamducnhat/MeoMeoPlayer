import AppKit
import SwiftUI
import EmulatorCore
import EmulatorPlatform

private enum LibrarySelection: String, Hashable {
    case devices
    case favorites
    case recents
    case activity

    var title: String {
        switch self {
        case .devices: "All Devices"
        case .favorites: "Favorites"
        case .recents: "Recents"
        case .activity: "Activity"
        }
    }
}

private enum LibraryPresentation: String, Hashable {
    case grid
    case list
}

private enum LibraryMetrics {
    static let contentPadding: CGFloat = 24
}

private struct OrbitLibraryMenuFocusKey: FocusedValueKey {
    typealias Value = AnyView
}

extension FocusedValues {
    var orbitLibraryMenu: AnyView? {
        get { self[OrbitLibraryMenuFocusKey.self] }
        set { self[OrbitLibraryMenuFocusKey.self] = newValue }
    }
}

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @SceneStorage("library.route") private var storedRoute = "devices"
    @SceneStorage("library.deviceID") private var storedDeviceID = ""
    @SceneStorage("library.favoritesOnly") private var favoritesOnly = false
    @SceneStorage("library.presentation") private var storedPresentation = "list"
    @State private var selectedDeviceIDs: Set<UUID> = []
    @State private var sortOrder: [KeyPathComparator<DeviceInstance>] = [KeyPathComparator(\.name)]
    @State private var restoredSceneSelection = false

    private var navigationSelection: Binding<LibrarySelection?> {
        Binding(
            get: { currentCollection },
            set: { value in
                guard let value else { return }
                selectCollection(value)
            }
        )
    }

    private var currentCollection: LibrarySelection {
        if model.showActivity { return .activity }
        return switch storedRoute {
        case LibrarySelection.favorites.rawValue: .favorites
        case LibrarySelection.recents.rawValue: .recents
        default: .devices
        }
    }

    private var presentationBinding: Binding<String> {
        Binding(
            get: { LibraryPresentation(rawValue: storedPresentation)?.rawValue ?? LibraryPresentation.grid.rawValue },
            set: { storedPresentation = LibraryPresentation(rawValue: $0)?.rawValue ?? LibraryPresentation.grid.rawValue }
        )
    }

    private var focusedDeviceID: UUID? {
        guard !model.showActivity, selectedDeviceIDs.count == 1 else { return nil }
        return selectedDeviceIDs.first
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .navigationTitle(currentCollection.title)
        .toolbar { toolbarContent }
        .searchable(text: $model.search, placement: .toolbar, prompt: "Search devices")
        .sheet(isPresented: $model.showNewDevice) {
            NewDeviceView()
                .presentationSizing(.form)
        }
        .sheet(item: $model.libraryRequest) { request in
            libraryRequestSheet(request)
                .presentationSizing(.form)
        }
        .onAppear(perform: restoreSceneSelectionIfNeeded)
        .onChange(of: selectedDeviceIDs) { _, ids in
            synchronizeFocusedDevice(ids)
        }
        .onChange(of: model.selectedID) { _, id in
            guard let id, model.device(id) != nil else { return }
            if selectedDeviceIDs != [id] { selectedDeviceIDs = [id] }
        }
        .onChange(of: model.devices.map(\.id)) { _, currentIDs in
            let validIDs = Set(currentIDs)
            let retained = selectedDeviceIDs.intersection(validIDs)
            if retained != selectedDeviceIDs {
                if let focusedID = model.selectedID, validIDs.contains(focusedID) {
                    selectedDeviceIDs = [focusedID]
                } else {
                    selectedDeviceIDs = retained
                }
            }
            pruneSelectionToVisibleDevices()
        }
        .onChange(of: model.devices) { _, _ in pruneSelectionToVisibleDevices() }
        .onChange(of: model.search) { _, _ in
            pruneSelectionToVisibleDevices()
        }
        .onChange(of: favoritesOnly) { _, _ in
            pruneSelectionToVisibleDevices()
        }
        .onChange(of: model.showActivity) { _, isActivity in
            guard restoredSceneSelection else { return }
            if isActivity {
                storedRoute = LibrarySelection.activity.rawValue
                model.selectedID = nil
            } else if storedRoute == LibrarySelection.activity.rawValue {
                storedRoute = LibrarySelection.devices.rawValue
                favoritesOnly = false
            } else {
                synchronizeFocusedDevice(selectedDeviceIDs)
            }
        }
        .focusedSceneValue(\.orbitDeviceID, focusedDeviceID)
        .focusedSceneValue(\.orbitLibraryMenu, libraryMenuOptions)
        .frame(minWidth: 760, minHeight: 500)
    }

    private var libraryMenuOptions: AnyView? {
        guard !model.showActivity else { return nil }
        return AnyView(LibraryViewOptions(presentation: presentationBinding, sortOrder: $sortOrder))
    }

    private var sidebar: some View {
        List(selection: navigationSelection) {
            Section("Library") {
                Label {
                    Text("All Devices")
                } icon: {
                    MeoIcon("devices", size: 16)
                }
                .tag(LibrarySelection.devices)

                Label {
                    Text("Favorites")
                } icon: {
                    MeoIcon("star", size: 16)
                }
                .tag(LibrarySelection.favorites)

                Label {
                    Text("Recents")
                } icon: {
                    MeoIcon("clock-counter-clockwise", size: 16)
                }
                    .tag(LibrarySelection.recents)

                Label {
                    Text("Activity")
                } icon: {
                    MeoIcon("waveform", size: 16)
                }
                .tag(LibrarySelection.activity)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
    }

    @ViewBuilder
    private var detail: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                ErrorBanner(message: error, dismiss: { model.error = nil })
                    .padding([.horizontal, .top])
            }

            if model.showActivity {
                ActivityView()
            } else {
                LibraryOverviewView(
                    selectedDeviceIDs: $selectedDeviceIDs,
                    favoritesOnly: $favoritesOnly,
                    sortOrder: $sortOrder,
                    recentOnly: currentCollection == .recents,
                    presentation: presentationBinding,
                    onShowAllDevices: { selectCollection(.devices) }
                )
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.showNewDevice = true
            } label: {
                MeoLabel("New Device", icon: "plus")
            }
            .help("Create a new Android device (⌘N)")
        }

        if !model.showActivity, !selectedDeviceIDs.isEmpty {
            ToolbarItem(placement: .automatic) {
                primarySelectionAction
            }
        }

        if !model.showActivity {
            ToolbarItem(placement: .automatic) {
                Menu {
                    LibraryViewOptions(presentation: presentationBinding, sortOrder: $sortOrder)

                    if !selectedDeviceIDs.isEmpty {
                        Divider()
                        selectionActions
                    }
                } label: {
                    MeoLabel("More", icon: "dots-three-circle")
                }
                .help(selectedDeviceIDs.isEmpty ? "Choose a library view or sort order" : "More view and device actions")
            }
        }
    }

    @ViewBuilder
    private var primarySelectionAction: some View {
        let chosen = selectedDevices
        if chosen.isEmpty {
            EmptyView()
        } else if chosen.count == 1, let device = chosen.first, model.phase(device.id).isActive {
            Button {
                model.openInstance(device.id)
            } label: {
                MeoLabel("Open Player", icon: "arrow-square-out")
            }
            .buttonStyle(.borderedProminent)
            .help("Open the Android player")
        } else if chosen.count > 1, startTargets.isEmpty, !openTargets.isEmpty {
            Button {
                openSelectedPlayers()
            } label: {
                MeoLabel("Open Players", icon: "arrow-square-out")
            }
            .buttonStyle(.borderedProminent)
            .help("Open the selected Android players")
        } else {
            Button {
                startSelectedDevices()
            } label: {
                let title = chosen.count > 1 ? "Start \(startTargets.count)" : (model.phase(chosen[0].id) == .failed ? "Try Again" : "Start")
                MeoLabel(title, icon: chosen.count == 1 && model.phase(chosen[0].id) == .failed ? "arrow-clockwise" : "play-fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.managedSystemReady || startTargets.isEmpty)
            .help("Start selected Android devices")
        }
    }

    @ViewBuilder
    private var selectionActions: some View {
        if selectedDeviceIDs.count == 1, let id = selectedDeviceIDs.first {
            DeviceMenuItems(id: id)
        } else {
            if !stopTargets.isEmpty {
                Button {
                    stopSelectedDevices()
                } label: {
                    MeoLabel("Stop \(stopTargets.count)", icon: "stop-fill")
                }
                .disabled(stopTargets.contains(where: { model.phase($0.id) == .stopping }))
            }

            if selectedDevices.contains(where: { !$0.isFavorite }) {
                Button {
                    setSelectedFavorites(true)
                } label: {
                    Text("Add to Favorites")
                }
            }
            if selectedDevices.contains(where: \.isFavorite) {
                Button {
                    setSelectedFavorites(false)
                } label: {
                    Text("Remove from Favorites")
                }
            }
            Divider()
            Button(role: .destructive) {
                model.confirmDelete(ids: deletableTargets.map(\.id))
            } label: {
                MeoLabel("Delete \(selectedDeviceIDs.count) Devices…", icon: "trash")
            }
            .disabled(deletableTargets.count != selectedDeviceIDs.count || deletableTargets.isEmpty)
        }
    }

    private var selectedDevices: [DeviceInstance] {
        model.devices.filter { selectedDeviceIDs.contains($0.id) }
    }

    private var startTargets: [DeviceInstance] {
        selectedDevices.filter {
            !model.phase($0.id).isActive && !model.cloningDeviceIDs.contains($0.id)
        }
    }

    private var stopTargets: [DeviceInstance] {
        selectedDevices.filter {
            model.phase($0.id).isActive && model.phase($0.id) != .stopping && !model.cloningDeviceIDs.contains($0.id)
        }
    }

    private var openTargets: [DeviceInstance] {
        selectedDevices.filter {
            model.phase($0.id).isActive && !model.cloningDeviceIDs.contains($0.id)
        }
    }

    private var deletableTargets: [DeviceInstance] {
        selectedDevices.filter {
            !model.phase($0.id).isActive && !model.cloningDeviceIDs.contains($0.id)
        }
    }

    private func startSelectedDevices() {
        for device in startTargets { model.start(device.id) }
    }

    private func stopSelectedDevices() {
        for device in stopTargets { model.stop(device.id) }
    }

    private func openSelectedPlayers() {
        for device in openTargets { model.openInstance(device.id) }
    }

    private func setSelectedFavorites(_ value: Bool) {
        for device in selectedDevices where device.isFavorite != value {
            model.setFavorite(device.id, value)
        }
    }

    @ViewBuilder
    private func libraryRequestSheet(_ request: DeviceLibraryRequest) -> some View {
        switch request {
        case .rename(let id):
            RenameDeviceView(id: id)
        case .clone(let id):
            CloneDeviceView(id: id) { clonedID in
                selectedDeviceIDs = [clonedID]
                model.showActivity = false
            }
        }
    }

    private func synchronizeFocusedDevice(_ ids: Set<UUID>) {
        let valid = ids.intersection(Set(model.devices.map(\.id)))
        if valid != ids {
            selectedDeviceIDs = valid
            return
        }
        if let id = valid.first, valid.count == 1 {
            model.selectedID = id
            model.showActivity = false
            storedDeviceID = id.uuidString
            if storedRoute == LibrarySelection.activity.rawValue {
                storedRoute = LibrarySelection.devices.rawValue
            }
        } else {
            model.selectedID = nil
            storedDeviceID = ""
        }
    }

    private func pruneSelectionToVisibleDevices() {
        let visibleIDs = Set(visibleDevices.map(\.id))
        let retained = selectedDeviceIDs.intersection(visibleIDs)
        if retained != selectedDeviceIDs { selectedDeviceIDs = retained }
    }

    private var visibleDevices: [DeviceInstance] {
        let filtered = model.filteredDevices.filter { !favoritesOnly || $0.isFavorite }
        return storedRoute == LibrarySelection.recents.rawValue
            ? filtered.filter { $0.lastOpenedAt != nil }
            : filtered
    }

    private func restoreSceneSelectionIfNeeded() {
        guard !restoredSceneSelection else { return }
        restoredSceneSelection = true
        if storedRoute == LibrarySelection.activity.rawValue {
            model.showActivity = true
            model.selectedID = nil
            return
        }
        model.showActivity = false
        favoritesOnly = storedRoute == LibrarySelection.favorites.rawValue
        if let id = UUID(uuidString: storedDeviceID), model.device(id) != nil {
            selectedDeviceIDs = [id]
            model.selectedID = id
        } else {
            model.selectedID = nil
        }
        if ![LibrarySelection.devices.rawValue, LibrarySelection.favorites.rawValue, LibrarySelection.recents.rawValue].contains(storedRoute) {
            storedRoute = LibrarySelection.devices.rawValue
        }
        pruneSelectionToVisibleDevices()
    }

    private func selectCollection(_ collection: LibrarySelection) {
        storedRoute = collection.rawValue
        model.showActivity = collection == .activity
        favoritesOnly = collection == .favorites
        if collection == .activity {
            model.selectedID = nil
        } else {
            pruneSelectionToVisibleDevices()
            synchronizeFocusedDevice(selectedDeviceIDs)
        }
    }
}

private struct LibraryViewOptions: View {
    @Binding var presentation: String
    @Binding var sortOrder: [KeyPathComparator<DeviceInstance>]

    var body: some View {
        Picker("View", selection: $presentation) {
            Text("List").tag(LibraryPresentation.list.rawValue)
            Text("Grid").tag(LibraryPresentation.grid.rawValue)
        }

        Picker("Sort by Name", selection: Binding(
            get: { sortOrder.first?.order ?? .forward },
            set: { sortOrder = [KeyPathComparator(\.name, order: $0)] }
        )) {
            Text("A to Z").tag(SortOrder.forward)
            Text("Z to A").tag(SortOrder.reverse)
        }
    }
}

struct LibraryOverviewView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selectedDeviceIDs: Set<UUID>
    @Binding var favoritesOnly: Bool
    @Binding var sortOrder: [KeyPathComparator<DeviceInstance>]
    @Binding private var presentation: String
    @FocusState private var focusedGridDeviceID: UUID?
    @State private var gridSelectionAnchorID: UUID?

    private let recentOnly: Bool
    private let onShowAllDevices: () -> Void

    init(
        selectedDeviceIDs: Binding<Set<UUID>>,
        favoritesOnly: Binding<Bool>,
        sortOrder: Binding<[KeyPathComparator<DeviceInstance>]>,
        recentOnly: Bool = false,
        presentation: Binding<String> = .constant("grid"),
        onShowAllDevices: @escaping () -> Void = {}
    ) {
        _selectedDeviceIDs = selectedDeviceIDs
        _favoritesOnly = favoritesOnly
        _sortOrder = sortOrder
        _presentation = presentation
        self.recentOnly = recentOnly
        self.onShowAllDevices = onShowAllDevices
    }

    private var displayedDevices: [DeviceInstance] {
        var filtered = model.filteredDevices.filter { !favoritesOnly || $0.isFavorite }
        if recentOnly {
            filtered = filtered.filter { $0.lastOpenedAt != nil }
            return filtered.sorted { ($0.lastOpenedAt ?? .distantPast) > ($1.lastOpenedAt ?? .distantPast) }
        }
        return filtered.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.managedSystemReady {
                ManagedAndroidSystemCard(
                    ready: false,
                    status: model.managedSystemStatus,
                    detail: model.managedSystemDetail,
                    release: model.managedSystemRelease
                )
                .padding(LibraryMetrics.contentPadding)
            }

            if displayedDevices.isEmpty {
                emptyState
            } else if presentation == LibraryPresentation.grid.rawValue {
                gridContent
            } else {
                listContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var gridContent: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 20
            let minimumTileWidth: CGFloat = 150
            let columnCount = max(1, Int((geometry.size.width + spacing) / (minimumTileWidth + spacing)))
            let columns = Array(
                repeating: GridItem(.flexible(), spacing: spacing, alignment: .top),
                count: columnCount
            )

            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                    ForEach(displayedDevices) { device in
                        gridItem(device, columnCount: columnCount)
                    }
                }
                .padding(22)
            }
            .accessibilityLabel("Android devices")
        }
    }

    private var listContent: some View {
        List(selection: $selectedDeviceIDs) {
            ForEach(displayedDevices) { device in
                DeviceLibraryRow(device: device)
                    .tag(device.id)
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: UUID.self) { ids in
            if ids.count == 1, let id = ids.first {
                DeviceMenuItems(id: id)
            }
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first else { return }
            activate(id)
        }
        .accessibilityLabel("Android devices")
    }

    private func gridItem(_ device: DeviceInstance, columnCount: Int) -> some View {
        let selected = selectedDeviceIDs.contains(device.id)

        return Button {
            selectedDeviceIDs = [device.id]
            gridSelectionAnchorID = device.id
            focusedGridDeviceID = device.id
        } label: {
            DeviceLibraryGridItem(
                device: device,
                isSelected: selected,
                isFocused: focusedGridDeviceID == device.id
            )
        }
        .buttonStyle(.plain)
        // This is a selectable collection item. Editing focus keeps arrow-key
        // selection available without changing macOS button-tab preferences.
        .focusable(interactions: .edit)
        .focused($focusedGridDeviceID, equals: device.id)
        .onKeyPress(phases: [.down, .repeat]) { press in
            handleGridKeyPress(press, from: device.id, columnCount: columnCount)
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded { activate(device.id) }
        )
        .contextMenu {
            DeviceMenuItems(id: device.id)
        }
        .accessibilityLabel("\(device.name), \(device.identity.brand) \(device.identity.marketingName), \(device.isFavorite ? "Favorite, " : "")\(model.phase(device.id).title)")
        .accessibilityValue(selected ? "Selected" : "Not selected")
        .accessibilityHint("Use the arrow keys to move. Shift-Arrow extends the selection, Space toggles a device, and Command-A selects all. Press Return or double-click to start or open.")
        .help("Click to select. Shift-Arrow extends selection; Space toggles this device; Command-A selects all.")
    }

    private func handleGridKeyPress(_ press: KeyPress, from id: UUID, columnCount: Int) -> KeyPress.Result {
        if press.key == .return {
            guard press.phase == .down else { return .handled }
            activate(id)
            return .handled
        }

        if press.modifiers.contains(.command), press.key == "a" {
            selectedDeviceIDs = Set(displayedDevices.map(\.id))
            gridSelectionAnchorID = focusedGridDeviceID ?? displayedDevices.first?.id
            return .handled
        }

        if press.key == .space {
            guard press.phase == .down else { return .handled }
            if selectedDeviceIDs.contains(id) {
                selectedDeviceIDs.remove(id)
            } else {
                selectedDeviceIDs.insert(id)
                gridSelectionAnchorID = id
            }
            return .handled
        }

        let direction: MoveCommandDirection
        switch press.key {
        case .leftArrow: direction = .left
        case .rightArrow: direction = .right
        case .upArrow: direction = .up
        case .downArrow: direction = .down
        default: return .ignored
        }

        moveGridFocus(
            from: id,
            direction: direction,
            columnCount: columnCount,
            extendsSelection: press.modifiers.contains(.shift),
            addsToSelection: press.modifiers.contains(.shift) && press.modifiers.contains(.command)
        )
        return .handled
    }

    private func moveGridFocus(
        from id: UUID,
        direction: MoveCommandDirection,
        columnCount: Int,
        extendsSelection: Bool,
        addsToSelection: Bool
    ) {
        guard let index = displayedDevices.firstIndex(where: { $0.id == id }) else { return }
        let column = index % columnCount
        let destination: Int?
        switch direction {
        case .left:
            destination = column > 0 ? index - 1 : nil
        case .right:
            destination = column + 1 < columnCount && index + 1 < displayedDevices.count ? index + 1 : nil
        case .up:
            destination = index >= columnCount ? index - columnCount : nil
        case .down:
            destination = index + columnCount < displayedDevices.count ? index + columnCount : nil
        @unknown default:
            destination = nil
        }
        guard let destination else { return }
        let targetID = displayedDevices[destination].id
        focusedGridDeviceID = targetID

        guard extendsSelection else {
            gridSelectionAnchorID = targetID
            selectedDeviceIDs = [targetID]
            return
        }

        let anchorID = gridSelectionAnchorID.flatMap { anchor in
            displayedDevices.firstIndex(where: { $0.id == anchor })
        } ?? index
        let range = min(anchorID, destination)...max(anchorID, destination)
        let extendedSelection = Set(range.map { displayedDevices[$0].id })
        if addsToSelection {
            selectedDeviceIDs.formUnion(extendedSelection)
        } else {
            selectedDeviceIDs = extendedSelection
        }
        if gridSelectionAnchorID == nil { gridSelectionAnchorID = displayedDevices[anchorID].id }
    }

    private func activate(_ id: UUID) {
        if model.phase(id).isActive {
            model.openInstance(id)
        } else if model.managedSystemReady {
            model.start(id)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.filteredDevices.isEmpty, !model.search.isEmpty {
            LibraryEmptyState(
                icon: "magnifying-glass",
                title: "No matching devices",
                message: "Try another device name or model.",
                actionTitle: "Clear Search",
                action: { model.search = "" }
            )
        } else if favoritesOnly, !model.filteredDevices.isEmpty {
            LibraryEmptyState(
                icon: "devices",
                title: "No favorite devices",
                message: "Mark a device as a favorite to keep it in this view.",
                actionTitle: "Show All Devices",
                action: onShowAllDevices
            )
        } else if recentOnly, !model.filteredDevices.isEmpty {
            LibraryEmptyState(
                icon: "clock-counter-clockwise",
                title: "No recent devices",
                message: "Devices you open will appear here."
            )
        } else {
            LibraryEmptyState(
                icon: "device-mobile",
                title: "No devices yet",
                message: "Create an Android device to get started.",
                actionTitle: "New Device",
                action: { model.showNewDevice = true }
            )
        }
    }
}

/// The authored instance icon is content, not a replacement for native controls.
private struct DeviceInstanceIcon: View {
    let size: CGFloat

    private static let image: NSImage? = Bundle.main.resourceURL.flatMap {
        NSImage(contentsOf: $0.appendingPathComponent("InstanceAppIcon/Device.icns"))
    }

    var body: some View {
        Group {
            if let image = Self.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                MeoIcon("devices", size: size)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct DeviceLibraryThumbnail: View {
    @EnvironmentObject private var model: AppModel
    let deviceID: UUID
    let size: CGFloat

    @State private var image: NSImage?
    @State private var loadedModificationDate: Date?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 1.78, height: size)
                    .background(.quaternary)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                DeviceInstanceIcon(size: size)
            }
        }
        .task(id: deviceID) {
            while !Task.isCancelled {
                reloadIfChanged()
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
            }
        }
    }

    private func reloadIfChanged() {
        let url = InstanceThumbnailStore.thumbnailURL(baseURL: model.store.baseURL, deviceID: deviceID)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else {
            if image != nil {
                image = nil
                loadedModificationDate = nil
            }
            return
        }
        guard loadedModificationDate != modified else { return }
        guard let next = NSImage(contentsOf: url) else { return }
        image = next
        loadedModificationDate = modified
    }
}

private struct DeviceLibraryGridItem: View {
    @EnvironmentObject private var model: AppModel
    let device: DeviceInstance
    let isSelected: Bool
    let isFocused: Bool

    private var phase: DevicePhase { model.phase(device.id) }
    private var isCloning: Bool { model.cloningDeviceIDs.contains(device.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                DeviceLibraryThumbnail(deviceID: device.id, size: 58)
                Spacer(minLength: 8)
                if device.isFavorite {
                    Text("Favorite")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text("\(device.identity.brand) \(device.identity.marketingName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 7) {
                if isCloning {
                    ProgressView()
                        .controlSize(.small)
                    Text("Cloning…")
                        .foregroundStyle(.secondary)
                } else {
                    DeviceStatusLabel(phase: phase)
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 148, alignment: .topLeading)
        .background(
            isSelected ? Color.accentColor.opacity(0.12) : Color.clear,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1)
            }
        }
        .contentShape(.rect(cornerRadius: 12))
        .accessibilityHidden(true)
    }
}

private struct DeviceLibraryRow: View {
    let device: DeviceInstance
    @EnvironmentObject private var model: AppModel

    private var phase: DevicePhase { model.phase(device.id) }
    private var isCloning: Bool { model.cloningDeviceIDs.contains(device.id) }

    var body: some View {
        HStack(spacing: 10) {
            DeviceLibraryThumbnail(deviceID: device.id, size: 36)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if device.isFavorite {
                        Text("Favorite")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("\(device.identity.brand) \(device.identity.marketingName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if isCloning {
                ProgressView()
                    .controlSize(.small)
                Text("Cloning…")
                    .foregroundStyle(.secondary)
            } else {
                DeviceStatusLabel(phase: phase)
                    .font(.callout)
            }

            Button {
                if phase.isActive {
                    model.openInstance(device.id)
                } else {
                    model.start(device.id)
                }
            } label: {
                Text(phase.isActive ? "Open" : (phase == .failed ? "Try Again" : "Start"))
            }
            .buttonStyle(.bordered)
            .disabled(isCloning || phase == .stopping || (!phase.isActive && !model.managedSystemReady))
            .accessibilityLabel("\(phase.isActive ? "Open" : (phase == .failed ? "Try again" : "Start")) \(device.name)")
            .help(phase.isActive ? "Open this Android player" : "Start this Android device")

            Menu {
                DeviceMenuItems(id: device.id)
            } label: {
                MeoLabel("More", icon: "dots-three-circle")
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Actions for \(device.name)")
        }
        .padding(.vertical, 6)
    }
}

private struct DeviceStatusLabel: View {
    let phase: DevicePhase

    var body: some View {
        HStack(spacing: 7) {
            MeoIcon(iconName, size: 14)
                .foregroundStyle(color)
            Text(phase.title)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var iconName: String {
        switch phase {
        case .running: "check-circle-fill"
        case .paused: "pause-circle-fill"
        case .failed: "warning-circle"
        case .preparing, .starting, .booting, .stopping: "circle"
        case .stopped: "circle"
        }
    }

    private var color: Color {
        switch phase {
        case .running: .green
        case .paused: .orange
        case .failed: .red
        case .preparing, .starting, .booting, .stopping: .accentColor
        case .stopped: .secondary
        }
    }
}

private struct LibraryEmptyState: View {
    let icon: String
    let title: String
    let message: String
    let actionTitle: String?
    let action: (() -> Void)?

    init(
        icon: String,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        VStack(spacing: 12) {
            MeoIcon(icon, size: 36)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DeviceMenuItems: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var device: DeviceInstance? { model.device(id) }
    private var phase: DevicePhase { model.phase(id) }
    private var isCloning: Bool { model.cloningDeviceIDs.contains(id) }

    var body: some View {
        if let device {
            if phase.isActive {
                Button {
                    model.openInstance(id)
                } label: {
                    MeoLabel("Open Player", icon: "arrow-square-out")
                }
                Button {
                    model.togglePause(id)
                } label: {
                    MeoLabel(phase == .paused ? "Resume" : "Pause", icon: phase == .paused ? "play-fill" : "pause-fill")
                }
                .disabled(![.running, .paused].contains(phase))
                Button {
                    model.stop(id)
                } label: {
                    MeoLabel("Stop Device", icon: "stop-fill")
                }
                .disabled(phase == .stopping || isCloning)
            } else {
                Button {
                    model.start(id)
                } label: {
                    MeoLabel(phase == .failed ? "Try Again" : "Start Device", icon: phase == .failed ? "arrow-clockwise" : "play-fill")
                }
                .disabled(!model.managedSystemReady || isCloning)
            }

            Divider()
            Button {
                model.openDeviceSettings(id)
            } label: {
                MeoLabel("Device Settings…", icon: "sliders-horizontal")
            }
            Button {
                model.requestRename(id)
            } label: {
                MeoLabel("Rename…", icon: "text-align-left")
            }
            Button {
                model.setFavorite(id, !device.isFavorite)
            } label: {
                Text(device.isFavorite ? "Remove from Favorites" : "Add to Favorites")
            }

            Divider()
            Button {
                model.requestClone(id)
            } label: {
                MeoLabel("Clone with Apps & Data…", icon: "copy")
            }
            .disabled(phase.isActive || isCloning)
            Button {
                model.duplicateSettings(id)
            } label: {
                MeoLabel("New from These Settings…", icon: "device-mobile")
            }
            .disabled(isCloning)

            Divider()
            Button {
                model.installAPK(id)
            } label: {
                MeoLabel("Install APK…", icon: "arrow-line-down")
            }
            .disabled(phase != .running)
            Button {
                openWindow(id: "snapshots", value: id)
            } label: {
                MeoLabel("Snapshots…", icon: "camera")
            }
            .disabled(phase != .running)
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
            Button(role: .destructive) {
                model.confirmReset(id)
            } label: {
                MeoLabel("Reset Android Data…", icon: "arrow-clockwise")
            }
            .disabled(phase.isActive || isCloning)
            Button(role: .destructive) {
                model.confirmDelete(id)
            } label: {
                MeoLabel("Delete Device…", icon: "trash")
            }
            .disabled(phase.isActive || isCloning)
        }
    }
}

struct NewDeviceView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @FocusState private var nameIsFocused: Bool
    @State private var name = ""
    @State private var presetID = DevicePreset.pixel5.id
    @State private var error: String?

    var body: some View {
        Form {
            Section("Device") {
                TextField("Name", text: $name)
                    .focused($nameIsFocused)
                Picker("Model", selection: $presetID) {
                    ForEach(DevicePreset.all) { preset in
                        Text("\(preset.brand) \(preset.name)").tag(preset.id)
                    }
                }
            }

            Section("Android system") {
                LabeledContent("Image", value: "MeoMeo Android")
                LabeledContent("Status") {
                    Label {
                        Text(model.managedSystemReady ? "Ready" : model.managedSystemStatus)
                    } icon: {
                        MeoIcon(model.managedSystemReady ? "check-circle-fill" : "package", size: 15)
                    }
                    .foregroundStyle(model.managedSystemReady ? Color.green : Color.secondary)
                }
                if !model.managedSystemReady {
                    Text(model.managedSystemDetail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !model.managedSystemBusy {
                        Button {
                            model.settingsTab = .runtime
                            dismiss()
                            openSettings()
                        } label: {
                            MeoLabel("Open Runtime Settings…", icon: "gear")
                        }
                    }
                }
                Text("New devices start with the default profile. Change performance, display, and identity in Device Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let error {
                Section("Couldn’t Create Device") {
                    Text(error)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("New Device")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    create()
                } label: {
                    MeoLabel("Create Device", icon: "plus")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear {
            if name.isEmpty { name = suggestedName }
            nameIsFocused = true
        }
    }

    private var suggestedName: String {
        let names = Set(model.devices.map(\.name))
        var index = max(1, model.devices.count + 1)
        while names.contains("Android Device-\(index)") { index += 1 }
        return "Android Device-\(index)"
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

private struct RenameDeviceView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameIsFocused: Bool
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        Form {
            Section("Device") {
                TextField("Name", text: $name)
                    .focused($nameIsFocused)
                if let device = model.device(id) {
                    LabeledContent("Model", value: "\(device.identity.brand) \(device.identity.marketingName)")
                }
            }
            if let error {
                Section("Couldn’t Rename Device") {
                    Text(error)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Rename Device")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Rename") { rename() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.cloningDeviceIDs.contains(id))
            }
        }
        .onAppear {
            name = model.device(id)?.name ?? ""
            nameIsFocused = true
        }
    }

    private func rename() {
        do {
            try model.rename(id, to: name)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct CloneDeviceView: View {
    let id: UUID
    let onClone: (UUID) -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameIsFocused: Bool
    @State private var name = ""
    @State private var error: String?
    @State private var isWorking = false

    private var sourceIsStopped: Bool {
        model.device(id) != nil && !model.phase(id).isActive
    }

    var body: some View {
        Form {
            Section("New device") {
                TextField("Name", text: $name)
                    .focused($nameIsFocused)
                if let source = model.device(id) {
                    LabeledContent("Copied from", value: source.name)
                    LabeledContent("Model", value: "\(source.identity.brand) \(source.identity.marketingName)")
                }
            }

            SwiftUI.Section(
                content: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("The clone includes installed apps, Android data and signed-in accounts. It has a new instance ID and separate storage; saved Android identifiers are copied with the data.")
                            .fixedSize(horizontal: false, vertical: true)
                        if !sourceIsStopped {
                            MeoLabel("Stop the source device before cloning.", icon: "info")
                                .foregroundStyle(.secondary)
                        }
                        if isWorking {
                            ProgressView("Copying apps and Android data…")
                        }
                    }
                },
                header: { Text("What gets copied") },
                footer: { EmptyView() }
            )

            if let error {
                Section("Couldn’t Clone Device") {
                    Text(error)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Clone Device")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .disabled(isWorking)
                    .keyboardShortcut(.cancelAction)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await clone() }
                } label: {
                    MeoLabel("Clone Device", icon: "copy")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!sourceIsStopped || isWorking || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear {
            if name.isEmpty {
                name = "\(model.device(id)?.name ?? "Android Device") Copy"
            }
            nameIsFocused = true
        }
    }

    @MainActor
    private func clone() async {
        guard sourceIsStopped, !isWorking else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let device = try await model.clone(id, named: name.trimmingCharacters(in: .whitespacesAndNewlines))
            onClone(device.id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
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
                    MeoIcon(ready ? "check-circle-fill" : "package", size: 20)
                        .foregroundStyle(ready ? Color.green : Color.secondary)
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
            .padding(4)
        }
    }
}

struct ActivityView: View {
    @EnvironmentObject private var model: AppModel
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Spacer(minLength: 0)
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
            .padding(.horizontal, LibraryMetrics.contentPadding)
            .padding(.vertical, 12)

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
