import SwiftUI
import Combine
import EmulatorCore
import EmulatorPlatform

/// A self-contained ARM64 system-image manager for the Runtime settings sheet.
///
/// The view intentionally owns its installer and does not reach into AppModel.
/// Listing and installation are explicit sdkmanager operations; a missing
/// sdkmanager disables the controls instead of falling back to a guessed path.
struct ImageManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state: ImageManagerState
    @State private var search = ""

    private let sdk: SDKInstallation
    private let installer: SDKInstaller?
    private let setupError: String?
    private let onInstalled: () -> Void

    init(sdk: SDKInstallation, onInstalled: @escaping () -> Void) {
        self.sdk = sdk
        self.onInstalled = onInstalled

        do {
            self.installer = try SDKInstaller(sdkRoot: sdk.root)
            self.setupError = nil
        } catch {
            self.installer = nil
            self.setupError = error.localizedDescription
        }

        _state = StateObject(wrappedValue: ImageManagerState())
    }

    private var sdkmanagerAvailable: Bool {
        installer != nil && sdk.sdkmanager != nil
    }

    private var filteredPackages: [SDKImagePackage] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return state.packages }
        return state.packages.filter { package in
            "\(package.package) \(package.displayName) \(package.api) \(package.variant)"
                .localizedCaseInsensitiveContains(query)
        }
    }

    private var selectedPackage: SDKImagePackage? {
        guard let selectedID = state.selectedPackageID else { return nil }
        return state.packages.first { $0.id == selectedID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            HStack(spacing: 7) {
                MeoIcon("magnifyingglass", size: 14).foregroundStyle(.secondary)
                TextField("Search API, variant, or package", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { MeoIcon("xmark.circle.fill", size: 14).foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                        .help("Clear search")
                }
            }.padding(8).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.12)))

            if let setupError {
                ErrorBanner(message: setupError)
            }
            if let error = state.error {
                ErrorBanner(message: error, dismiss: { state.error = nil })
            }

            if state.packages.isEmpty && state.busy {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Reading ARM64 system images from sdkmanager…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.packages.isEmpty {
                EmptyState(
                    symbol: "shippingbox",
                    title: sdkmanagerAvailable ? "No ARM64 images found" : "sdkmanager unavailable",
                    message: sdkmanagerAvailable
                        ? "Refresh to query the Android SDK. Only arm64-v8a system-image packages are shown."
                        : "Install Android command-line tools with sdkmanager, then choose that SDK in MeoMeoPlayer Settings."
                )
            } else if filteredPackages.isEmpty {
                EmptyState(symbol: "magnifyingglass", title: "No matching images", message: "Try a different API level, variant, or package name.")
            } else {
                imageTable
            }

            footer
            sheetControls
        }
        .padding(20)
        .frame(minWidth: 820, minHeight: 540)
        .onAppear { refresh() }
        .onDisappear { state.cancelAllWork() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Android system images")
                    .font(.title2.weight(.semibold))
                Text("Install ARM64 images for this Android SDK. MeoMeoPlayer never accepts SDK licenses for you.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                refresh()
            } label: {
                MeoLabel("Refresh", icon: "arrow.clockwise")
            }
            .disabled(!sdkmanagerAvailable || state.busy)
        }
    }

    private var imageTable: some View {
        Table(filteredPackages, selection: $state.selectedPackageID) {
            TableColumn("Image") { package in
                VStack(alignment: .leading, spacing: 2) {
                    Text(package.displayName.isEmpty ? package.package : package.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(package.package)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 3)
            }
            TableColumn("API") { package in
                Text(package.api.replacingOccurrences(of: "android-", with: "API "))
            }
            TableColumn("Variant") { package in
                Text(package.variant.replacingOccurrences(of: "_", with: " "))
            }
            TableColumn("License") { package in
                licenseLabel(for: package)
            }
            TableColumn("Status") { package in
                statusLabel(for: package)
            }
        }
        .tableStyle(.inset)
        .frame(minHeight: 300)
        .onChange(of: state.selectedPackageID) { _, packageID in
            checkLicense(for: packageID)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state.operationTitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if !state.liveOutput.isEmpty {
                ScrollView {
                    Text(state.liveOutput)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 92)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.08)))
            }

            HStack(alignment: .firstTextBaseline) {
                if let selectedPackage {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(selectedPackage.displayName.isEmpty ? selectedPackage.package : selectedPackage.displayName)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(selectionMessage(for: selectedPackage))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else {
                    Text("Select an available image to install.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Install") {
                    if let selectedPackage { install(selectedPackage) }
                }
                .disabled(!canInstall(selectedPackage))
            }
        }
    }

    private var sheetControls: some View {
        HStack {
            Button("Cancel", role: .cancel) {
                cancelAndClose()
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            Button("Done") {
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(state.busy)
        }
    }

    private func licenseLabel(for package: SDKImagePackage) -> some View {
        let status = state.licenseStates[package.package]
        return Group {
            switch status {
            case .accepted:
                MeoLabel("Accepted", icon: "checkmark.circle.fill").foregroundStyle(.green)
            case .notAccepted:
                MeoLabel("Required", icon: "exclamationmark.circle").foregroundStyle(.orange)
            case .unknown(let reason):
                MeoLabel("Unknown", icon: "questionmark.circle").foregroundStyle(.secondary).help(reason)
            case nil:
                Text(state.checkingLicenseIDs.contains(package.package) ? "Checking…" : (package.isInstalled ? "Installed" : "Select to check"))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private func statusLabel(for package: SDKImagePackage) -> some View {
        Group {
            if package.isInstalled {
                MeoLabel("Installed", icon: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                MeoLabel("Available", icon: "arrow.down.circle").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private func selectionMessage(for package: SDKImagePackage) -> String {
        if package.isInstalled { return "Already installed. MeoMeoPlayer will not download it again." }
        switch state.licenseStates[package.package] {
        case .accepted:
            return "License accepted locally. Installation is ready."
        case .notAccepted:
            return "Read and accept the Android SDK terms with sdkmanager --licenses, then refresh."
        case .unknown(let reason):
            return "License state is unknown: \(reason)"
        case nil:
            return state.checkingLicenseIDs.contains(package.package) ? "Checking local license state…" : "Select this image to check its local license state."
        }
    }

    private func canInstall(_ package: SDKImagePackage?) -> Bool {
        guard let package,
              !package.isInstalled,
              !state.busy,
              sdkmanagerAvailable,
              case .accepted? = state.licenseStates[package.package]
        else { return false }
        return true
    }

    private func refresh() {
        guard let installer, sdkmanagerAvailable else { return }
        let generation = state.beginMainOperation(title: "Refreshing image list…")

        state.mainWork = Task { @MainActor in
            do {
                let catalog = try await installer.listImagePackages()
                try Task.checkCancellation()
                guard state.isCurrentMainOperation(generation) else { return }
                let packages = catalog.packages.filter { $0.abi == "arm64-v8a" }
                state.packages = packages
                if let selectedID = state.selectedPackageID,
                   !packages.contains(where: { $0.id == selectedID }) {
                    state.selectedPackageID = nil
                }
                state.licenseStates = state.licenseStates.filter { key, _ in
                    packages.contains(where: { $0.package == key })
                }.reduce(into: [String: SDKLicenseStatus]()) { result, entry in
                    result[entry.key] = entry.value
                }
                state.finishMainOperation(generation, title: "Image list refreshed")
            } catch is CancellationError {
                state.finishMainOperation(generation, title: "Refresh canceled")
            } catch {
                state.failMainOperation(generation, title: "Refresh failed", error: error)
            }
        }
    }

    private func checkLicense(for packageID: String?) {
        guard let packageID,
              let package = state.packages.first(where: { $0.id == packageID }),
              let installer,
              !state.checkingLicenseIDs.contains(package.package)
        else { return }

        let generation = state.beginLicenseCheck(for: package.package)
        state.licenseWork[package.package] = Task { @MainActor in
            defer { state.finishLicenseCheck(for: package.package, generation: generation) }
            do {
                let status = try installer.licenseStatus(for: package.package)
                try Task.checkCancellation()
                state.storeLicenseStatus(status, for: package.package, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                state.storeLicenseStatus(.unknown(reason: error.localizedDescription), for: package.package, generation: generation)
            }
        }
    }

    private func install(_ package: SDKImagePackage) {
        guard canInstall(package), let installer else { return }
        let generation = state.beginMainOperation(title: "Installing \(package.package)…")

        state.mainWork = Task { @MainActor in
            do {
                _ = try await installer.install(package: package.package) { progress in
                    Task { @MainActor in
                        state.apply(progress: progress, generation: generation)
                    }
                }
                try Task.checkCancellation()
                guard state.isCurrentMainOperation(generation) else { return }
                state.finishMainOperation(generation, title: "Installation complete")
                onInstalled()
                refresh()
            } catch is CancellationError {
                state.finishMainOperation(generation, title: "Installation canceled")
            } catch {
                state.failMainOperation(generation, title: "Installation failed", error: error)
            }
        }
    }

    private func cancelAndClose() {
        state.cancelAllWork()
        dismiss()
    }
}

@MainActor
private final class ImageManagerState: ObservableObject {
    @Published var packages: [SDKImagePackage] = []
    @Published var selectedPackageID: SDKImagePackage.ID?
    @Published var licenseStates: [String: SDKLicenseStatus] = [:]
    @Published var checkingLicenseIDs: Set<String> = []
    @Published var busy = false
    @Published var operationTitle = ""
    @Published var liveOutput = ""
    @Published var error: String?

    var mainWork: Task<Void, Never>?
    var licenseWork: [String: Task<Void, Never>] = [:]

    private var mainGeneration = 0
    private var licenseGenerations: [String: Int] = [:]

    func beginMainOperation(title: String) -> Int {
        mainGeneration &+= 1
        mainWork?.cancel()
        mainWork = nil
        busy = true
        operationTitle = title
        error = nil
        liveOutput = ""
        return mainGeneration
    }

    func isCurrentMainOperation(_ generation: Int) -> Bool {
        mainGeneration == generation
    }

    func finishMainOperation(_ generation: Int, title: String) {
        guard isCurrentMainOperation(generation) else { return }
        busy = false
        operationTitle = title
        mainWork = nil
    }

    func failMainOperation(_ generation: Int, title: String, error: Error) {
        guard isCurrentMainOperation(generation) else { return }
        self.error = error.localizedDescription
        busy = false
        operationTitle = title
        mainWork = nil
    }

    func beginLicenseCheck(for package: String) -> Int {
        licenseWork[package]?.cancel()
        let generation = (licenseGenerations[package] ?? 0) &+ 1
        licenseGenerations[package] = generation
        checkingLicenseIDs.insert(package)
        return generation
    }

    func storeLicenseStatus(_ status: SDKLicenseStatus, for package: String, generation: Int) {
        guard licenseGenerations[package] == generation else { return }
        licenseStates[package] = status
    }

    func finishLicenseCheck(for package: String, generation: Int) {
        guard licenseGenerations[package] == generation else { return }
        checkingLicenseIDs.remove(package)
        licenseWork[package] = nil
    }

    func cancelAllWork() {
        mainGeneration &+= 1
        mainWork?.cancel()
        mainWork = nil
        busy = false

        for task in licenseWork.values { task.cancel() }
        licenseWork.removeAll()
        for package in Array(licenseGenerations.keys) {
            licenseGenerations[package, default: 0] &+= 1
        }
        checkingLicenseIDs.removeAll()
    }

    func apply(progress: SDKInstallProgress, generation: Int) {
        guard isCurrentMainOperation(generation) else { return }
        switch progress {
        case .started(let package):
            operationTitle = "Installing \(package)…"
        case .output(_, _, let text):
            let combined = liveOutput + text
            liveOutput = String(combined.suffix(6_000))
        case .completed(let package):
            operationTitle = "Installed \(package)"
        }
    }
}
