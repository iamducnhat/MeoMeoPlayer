import SwiftUI

import EmulatorCore
import EmulatorPlatform

/// Live root controls for a running, verified MeoMeo Android session.
///
/// The saved device preference is deliberately kept in Device Settings. This
/// panel reports the authority that exists in the current guest and routes all
/// mutations through AppModel's session and boot-id fence.
@MainActor
struct ManagedRootControlsView: View {
    let deviceID: UUID

    @EnvironmentObject private var model: AppModel
    @State private var packageFilter = ""
    @State private var selectedPackage: ManagedRootPackage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if model.managedRootControlsAvailable(deviceID) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        statusCard
                        globalControlCard
                        packageCard
                    }
                    .padding(20)
                }
            } else {
                unavailableState
            }
        }
        .frame(minWidth: 680, minHeight: 520)
        .task {
            guard model.managedRootControlsAvailable(deviceID), !model.isManagedRootBusy(deviceID) else { return }
            model.refreshManagedRoot(deviceID)
        }
        .onChange(of: model.phase(deviceID)) { _, _ in
            selectedPackage = nil
            if model.managedRootControlsAvailable(deviceID), !model.isManagedRootBusy(deviceID) {
                model.refreshManagedRoot(deviceID)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            MeoIcon("checkmark.shield.fill", size: 24)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text("Managed root")
                    .font(.title2.weight(.semibold))
                Text("Control the verified root broker in the running guest")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if model.isManagedRootBusy(deviceID) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Managed root operation in progress")
            }
            Button {
                model.refreshManagedRoot(deviceID)
            } label: {
                MeoLabel("Refresh", icon: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(!model.managedRootControlsAvailable(deviceID) || model.isManagedRootBusy(deviceID))
        }
        .padding(16)
    }

    private var statusCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    statusItem(
                        title: "ADB authority",
                        value: adbAuthorityText,
                        symbol: adbStatus?.uid == 0 ? "terminal.fill" : "terminal",
                        color: adbStatus?.uid == 0 ? .green : .secondary
                    )
                    Divider()
                    statusItem(
                        title: "su command",
                        value: appSuText,
                        symbol: appSuVerified == true ? "person.crop.circle.badge.checkmark" : "person.crop.circle",
                        color: appSuVerified == true ? .green : .secondary
                    )
                    Divider()
                    statusItem(
                        title: "Broker",
                        value: brokerText,
                        symbol: broker?.rootVisible == true ? "checkmark.seal" : "questionmark.diamond",
                        color: broker?.rootVisible == true ? .green : .secondary
                    )
                }

                Divider()
                InfoRow(title: "ADB identity", value: adbIdentityText, monospaced: true)
                InfoRow(title: "Granted application UIDs", value: grantedUIDText, monospaced: true)
                InfoRow(title: "Session", value: sessionText, monospaced: true)
            }
            .padding(4)
        } label: {
            MeoLabel("Live authority", icon: "waveform.path.ecg")
                .font(.headline)
        }
    }

    private var globalControlCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("ADB UID 0 and app su are separate. ADB UID 0 provides host debugging authority; app su is the broker exposed to Android apps.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(globalControlTitle)
                            .font(.body.weight(.medium))
                        Text(globalControlDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(globalButtonTitle) {
                        if broker?.enabled == true {
                            model.disableManagedRoot(deviceID)
                        } else {
                            model.enableManagedRoot(deviceID)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isManagedRootBusy(deviceID) || broker == nil)
                }

                if let message = model.managedRootMessage(deviceID), !message.isEmpty {
                    MeoLabel(message, icon: message.localizedCaseInsensitiveContains("error") ? "exclamationmark.triangle" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(message.localizedCaseInsensitiveContains("error") ? .orange : .secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(4)
        } label: {
            MeoLabel("Global app root", icon: "switch.2")
                .font(.headline)
        }
    }

    private var packageCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    TextField("Filter package names", text: $packageFilter)
                        .textFieldStyle(.roundedBorder)
                    Text("\(filteredPackages.count) of \(packages.count)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    if let selectedPackage {
                        Text("UID \(selectedPackage.uid.map { String($0) } ?? "Unavailable")")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                if packages.isEmpty {
                    VStack(spacing: 8) {
                        MeoIcon("square.stack.3d.up.slash", size: 24)
                            .foregroundStyle(.secondary)
                        Text("No package snapshot")
                            .font(.body.weight(.medium))
                        Text("Refresh while Android is running to resolve package UIDs. A UID appears only when Android reports it for the package.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    VStack(spacing: 0) {
                        ForEach(filteredPackages) { package in
                            packageRow(package)
                            if package.id != filteredPackages.last?.id {
                                Divider()
                            }
                        }
                    }
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                }
            }
            .padding(4)
        } label: {
            HStack {
                MeoLabel("Per-application grants", icon: "person.2.badge.key")
                    .font(.headline)
                Spacer()
                Text("Resolved from pm list packages -U")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func packageRow(_ package: ManagedRootPackage) -> some View {
        let granted = package.uid.map { broker?.grantedUIDs.contains($0) == true } ?? false
        let sharedCount = package.uid.map { uid in packages.filter { $0.uid == uid }.count } ?? 0
        return HStack(spacing: 12) {
            MeoIcon(granted ? "checkmark.shield.fill" : "app.badge", size: 20)
                .foregroundStyle(granted ? .green : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(package.packageName)
                    .font(.body.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(packageUIDText(package, sharedCount: sharedCount))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Text(granted ? "Granted" : (package.isGrantable ? "Not granted" : "Unavailable"))
                .font(.caption.weight(.medium))
                .foregroundStyle(granted ? .green : .secondary)
            if package.isGrantable {
                Button(granted ? "Revoke" : "Grant") {
                    if granted {
                        model.revokeManagedRoot(deviceID, package: package)
                    } else {
                        model.grantManagedRoot(deviceID, package: package)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.isManagedRootBusy(deviceID))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedPackage = package
        }
    }

    private var unavailableState: some View {
        ContentUnavailableView {
            VStack(spacing: 8) {
                MeoIcon("lock.shield", size: 32)
                    .foregroundStyle(.secondary)
                Text("Managed root is unavailable")
                    .font(.headline)
            }
        } description: {
            Text(unavailableMessage)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var broker: ManagedGuestRootStatus? {
        model.managedRootStatus(deviceID)
    }

    private var adbStatus: ADBRootStatus? {
        model.adbRootStatus(deviceID)
    }

    private var appSuVerified: Bool? {
        model.managedRootSuStatus(deviceID)
    }

    private var packages: [ManagedRootPackage] {
        model.managedRootPackageList(deviceID)
    }

    private var filteredPackages: [ManagedRootPackage] {
        let query = packageFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return packages }
        return packages.filter { package in
            package.packageName.localizedCaseInsensitiveContains(query)
                || (package.uid.map { String($0).contains(query) } ?? false)
        }
    }

    private var adbAuthorityText: String {
        guard let adbStatus else { return "Not checked" }
        if let uid = adbStatus.uid { return "UID \(uid)" + (adbStatus.isRoot ? " · root" : "") }
        return adbStatus.isRoot ? "Root (UID unknown)" : "Non-root"
    }

    private var appSuText: String {
        guard let broker else { return "Not checked" }
        guard broker.enabled else { return "Disabled" }
        if appSuVerified == true { return "UID 0 via ADB" }
        if appSuVerified == false { return "Enabled · check failed" }
        return "Enabled · not checked"
    }

    private var brokerText: String {
        guard let broker else { return "Not checked" }
        return broker.enabled ? "Enabled" : "Disabled"
    }

    private var adbIdentityText: String {
        guard let adbStatus else { return "Not checked" }
        if let uid = adbStatus.uid { return "uid=\(uid), gid=\(adbStatus.gid.map { String($0) } ?? "unknown")" }
        return adbStatus.rawIdentity.isEmpty ? "Unknown" : adbStatus.rawIdentity
    }

    private var grantedUIDText: String {
        guard let broker else { return "Not checked" }
        return broker.grantedUIDs.isEmpty ? "None" : broker.grantedUIDs.map { String($0) }.joined(separator: ", ")
    }

    private var sessionText: String {
        guard let session = model.sessions[deviceID], let observation = model.observations[deviceID] else { return "Not connected" }
        return "\(String(session.epoch.uuidString.prefix(8)).lowercased()) · boot \(String(observation.bootID.prefix(8)))"
    }

    private var globalControlTitle: String {
        broker?.enabled == true ? "App root is enabled" : "App root is disabled"
    }

    private var globalControlDetail: String {
        broker?.enabled == true
            ? "The broker is visible to Android applications in this guest."
            : "Enable the broker before an app can receive the verified su service."
    }

    private var globalButtonTitle: String {
        broker?.enabled == true ? "Disable" : "Enable"
    }

    private var unavailableMessage: String {
        switch model.phase(deviceID) {
        case .stopped, .failed:
            return "Start this device first. Live root controls never boot or restart a guest."
        case .preparing, .starting, .booting:
            return "Wait for Android to report a boot id. Root controls are fenced to the running guest."
        case .stopping:
            return "The device is stopping. Start it again to inspect live root authority."
        case .paused, .running:
            return "This session is not bound to the verified MeoMeo Android distribution, or its saved binding needs attention. Legacy sessions are read-only."
        }
    }

    private func packageUIDText(_ package: ManagedRootPackage, sharedCount: Int) -> String {
        guard let uid = package.uid else { return "UID unresolved" }
        if sharedCount > 1 { return "UID \(uid) is shared by \(sharedCount) packages. A grant applies to all." }
        return "UID \(uid)"
    }
}

private extension ManagedRootControlsView {
    func statusItem(title: String, value: String, symbol: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            MeoLabel(title, icon: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.medium))
                .foregroundStyle(color)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }
}
