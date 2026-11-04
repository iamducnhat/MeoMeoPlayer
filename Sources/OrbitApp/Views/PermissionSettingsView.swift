import AppKit
import AVFoundation
import ServiceManagement
import SwiftUI

/// Opens the relevant pane without changing the user's privacy decisions.
/// Privacy pane URLs are best-effort; the visible path remains the fallback.
enum MacPermissionDestination {
    case filesAndFolders, microphone

    var pane: String {
        switch self {
        case .filesAndFolders: return "Privacy_FilesAndFolders"
        case .microphone: return "Privacy_Microphone"
        }
    }

    @MainActor func open() -> Bool {
        let target = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        if NSWorkspace.shared.open(target) { return true }
        return NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    /// Guest /proc failures cannot be fixed by changing macOS privacy settings.
    static func recovery(for message: String) -> MacPermissionDestination? {
        let text = message.lowercased()
        guard !text.contains("/proc/"), !text.contains("guest denied") else { return nil }
        let denied = ["permission denied", "operation not permitted", "don’t have permission", "don't have permission", "not authorized"]
            .contains { text.contains($0) }
        guard denied else { return nil }
        if text.contains("microphone") || text.contains("audio input") { return .microphone }
        if text.contains("/users/") || text.contains("/volumes/") || text.contains("/private/") || text.contains("don’t have permission") || text.contains("don't have permission") {
            return .filesAndFolders
        }
        return nil
    }
}

struct PermissionSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var openFailed = false

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    MeoIcon("hand", size: 24).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Restore access").font(.headline)
                        SectionCaption(text: "In System Settings, enable access for the app named in the permission dialog, then retry. macOS may ask you to quit and reopen that app.")
                    }
                }.padding(.vertical, 4)
            }
            Section {
                Button("Open Files & Folders…") { open(.filesAndFolders) }
                SectionCaption(text: "System Settings → Privacy & Security → Files & Folders. Enable the folder you need, such as Documents or Downloads. If the app isn't listed, select the file or folder again in MeoMeoPlayer so macOS can ask for access.")
            } header: { Text("Files & Folders") } footer: {
                Text("macOS manages file access and does not expose every folder's permission status to MeoMeoPlayer.")
            }
            Section {
                LabeledContent("MeoMeoPlayer access", value: microphoneStatusText)
                Button("Open Microphone Settings…") { open(.microphone) }
                SectionCaption(text: "System Settings → Privacy & Security → Microphone. Enable the app named in the permission request. If audio input is still unavailable, restart the Android device.")
            } header: { Text("Microphone") } footer: {
                Text("The status above is for MeoMeoPlayer. macOS may list Android runtime access separately. The emulated camera does not use your Mac’s camera.")
            }
            Section {
                Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                SectionCaption(text: "System Settings → General → Login Items & Extensions. Allow MeoMeoPlayer if you want it to open when you log in.")
            } header: { Text("Open at Login") }
            if openFailed {
                Text("Open System Settings from the Apple menu, then follow the path above.")
                    .foregroundStyle(.orange).font(.callout)
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }
    }

    private var microphoneStatusText: String {
        switch microphoneStatus {
        case .authorized: return "Allowed"
        case .denied: return "Denied. Change in System Settings."
        case .restricted: return "Restricted by macOS or device management"
        case .notDetermined: return "Not requested by this app"
        @unknown default: return "Unknown"
        }
    }

    private func refresh() { microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio) }
    private func open(_ destination: MacPermissionDestination) { openFailed = !destination.open() }
}

struct PermissionRecoveryHint: View {
    let destination: MacPermissionDestination
    @State private var openFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(destination == .microphone
                 ? "Enable microphone access in System Settings → Privacy & Security → Microphone, then retry."
                 : "Enable the required folder in System Settings → Privacy & Security → Files & Folders, or select the file or folder again and retry.")
                .foregroundStyle(.secondary)
            Button(destination == .microphone ? "Open Microphone Settings…" : "Open Files & Folders…") {
                openFailed = !destination.open()
            }
            if openFailed { Text("Open System Settings from the Apple menu and follow the path above.").foregroundStyle(.secondary) }
        }.fixedSize(horizontal: false, vertical: true)
    }
}
