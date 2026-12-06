import AppKit
import Combine
import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import EmulatorCore
import EmulatorPlatform

enum DeviceLibraryRequest: Identifiable {
    case rename(UUID)
    case clone(UUID)

    var deviceID: UUID {
        switch self { case .rename(let id), .clone(let id): return id }
    }

    var id: String {
        switch self {
        case .rename(let id): return "rename-\(id)"
        case .clone(let id): return "clone-\(id)"
        }
    }
}

struct DeviceDestructiveRequest: Identifiable {
    enum Action { case delete, reset }
    let id = UUID()
    let action: Action
    let deviceIDs: [UUID]
    let title: String

    var actionLabel: String { action == .delete ? "Delete" : "Reset Android Data" }
    var message: String {
        action == .delete
            ? "This permanently deletes the selected devices and their Android app data."
            : "Installed apps and Android data will be erased. The device profile is preserved."
    }
}

struct ManagedRootPackage: Identifiable, Equatable, Hashable, Sendable {
    let packageName: String
    let uid: UInt32?

    var id: String { packageName }
    var isGrantable: Bool {
        guard let uid else { return false }
        return ManagedGuestRootStatus.isValidApplicationUID(uid)
    }
}

private enum DeviceStoreReloadFailure: Error, Sendable {
    case message(String)
}

/// Decides whether a value should be written to a device-keyed published
/// dictionary. Callers must perform the comparison before touching the
/// `inout` property wrapper storage: even a no-op `inout` access can invoke an
/// `@Published` writeback and invalidate the manager scene.
enum InstancePublishedValuePolicy {
    static func shouldSet<Value: Equatable>(
        _ value: Value,
        for id: UUID,
        in values: [UUID: Value]
    ) -> Bool {
        values[id] != value
    }

    static func shouldSetOptional<Value: Equatable>(
        _ value: Value?,
        for id: UUID,
        in values: [UUID: Value]
    ) -> Bool {
        values[id] != value
    }
}

/// The complete content identity of a heartbeat used by the manager's
/// rejected-heartbeat diagnostic. `updatedAt` is intentionally included: a
/// later heartbeat is a distinct record, even if it carries the same intent.
/// This keeps the diagnostic conservative and prevents a meaningful change
/// from being hidden by de-duplication.
struct InstanceStatusFingerprint: Equatable, Sendable {
    let id: UUID
    let phase: DevicePhase
    let processID: Int32?
    let runtimeEpoch: UUID?
    let lifecycleIntentID: UUID?
    let updatedAt: Date
    let message: String?
    let remoteObservation: RuntimeObservation?
    let adbSerial: String?
    let frameFPS: Double?
    let stopObservation: InstanceStopObservation?

    init(status: InstanceStatusEnvelope) {
        id = status.id
        phase = status.phase
        processID = status.processID
        runtimeEpoch = status.runtimeEpoch
        lifecycleIntentID = status.lifecycleIntentID
        updatedAt = status.updatedAt
        message = status.message
        remoteObservation = status.remoteObservation
        adbSerial = status.adbSerial
        frameFPS = status.frameFPS
        stopObservation = status.stopObservation
    }
}

enum InstanceHeartbeatWarningPolicy {
    static func shouldLog(
        status: InstanceStatusEnvelope,
        previous: InstanceStatusFingerprint?
    ) -> Bool {
        InstanceStatusFingerprint(status: status) != previous
    }
}

/// Applies a settings window's three-way edit against the newest library
/// record. The window keeps its original snapshot while the manager may be
/// reloaded by the instance app watcher; only fields changed in the draft may
/// replace a newer value from disk.
enum DeviceSettingsMergePolicy {
    static func merge(
        draft: DeviceInstance,
        original: DeviceInstance,
        latest: DeviceInstance
    ) -> DeviceInstance {
        guard draft.id == original.id, original.id == latest.id else { return latest }
        var merged = latest
        apply(\DeviceInstance.name, draft: draft, original: original, to: &merged)
        apply(\DeviceInstance.notes, draft: draft, original: original, to: &merged)
        apply(\DeviceInstance.isFavorite, draft: draft, original: original, to: &merged)
        merged.configuration = mergeConfiguration(
            draft: draft.configuration,
            original: original.configuration,
            latest: latest.configuration
        )
        merged.identity = mergeIdentity(
            draft: draft.identity,
            original: original.identity,
            latest: latest.identity
        )
        return merged
    }

    private static func apply<Root, Value: Equatable>(
        _ keyPath: WritableKeyPath<Root, Value>,
        draft: Root,
        original: Root,
        to merged: inout Root
    ) {
        if draft[keyPath: keyPath] != original[keyPath: keyPath] {
            merged[keyPath: keyPath] = draft[keyPath: keyPath]
        }
    }

    private static func mergeConfiguration(
        draft: DeviceConfiguration,
        original: DeviceConfiguration,
        latest: DeviceConfiguration
    ) -> DeviceConfiguration {
        var merged = latest
        apply(\DeviceConfiguration.cpuCount, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.memoryMB, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.diskGB, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.imagePackage, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.devicePreset, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.displayWidth, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.displayHeight, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.displayDPI, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.fontScale, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.maxFPS, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.graphics, draft: draft, original: original, to: &merged)
        merged.gpuProfile = mergeGPUProfile(
            draft: draft.gpuProfile,
            original: original.gpuProfile,
            latest: latest.gpuProfile
        )
        apply(\DeviceConfiguration.rootEnabled, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.writableSystem, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.quickBoot, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.audioEnabled, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.microphoneEnabled, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.cameraEnabled, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.clipboardEnabled, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.keepAwake, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.showDeviceFrame, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.launchAtLogin, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.openPlayerOnStart, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.proxy, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.dnsServers, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.locale, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.timeZone, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.networkSpeed, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.networkLatency, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.windowScale, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.keyMappingEnabled, draft: draft, original: original, to: &merged)
        apply(\DeviceConfiguration.keyMappings, draft: draft, original: original, to: &merged)
        merged.advanced = mergeDictionary(
            draft: draft.advanced,
            original: original.advanced,
            latest: latest.advanced
        )
        return merged
    }

    private static func mergeGPUProfile(
        draft: GuestGPUProfile,
        original: GuestGPUProfile,
        latest: GuestGPUProfile
    ) -> GuestGPUProfile {
        var merged = latest
        apply(\GuestGPUProfile.mode, draft: draft, original: original, to: &merged)
        apply(\GuestGPUProfile.presetID, draft: draft, original: original, to: &merged)
        apply(\GuestGPUProfile.customRenderer, draft: draft, original: original, to: &merged)
        apply(\GuestGPUProfile.customVendor, draft: draft, original: original, to: &merged)
        apply(\GuestGPUProfile.targetPackages, draft: draft, original: original, to: &merged)
        return merged
    }

    private static func mergeIdentity(
        draft: DeviceIdentity,
        original: DeviceIdentity,
        latest: DeviceIdentity
    ) -> DeviceIdentity {
        var merged = latest
        apply(\DeviceIdentity.presetID, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.isCustom, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.brand, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.manufacturer, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.marketingName, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.model, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.serial, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.imei1, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.imei2, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.imeisv, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.phoneNumber, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.iccid, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.imsi, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.mcc, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.mnc, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.operatorName, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.wifiMAC, draft: draft, original: original, to: &merged)
        apply(\DeviceIdentity.bluetoothMAC, draft: draft, original: original, to: &merged)
        // An older settings window must not move the identity generation
        // backwards after another process has already advanced it.
        merged.epoch = max(latest.epoch, draft.epoch)
        return merged
    }

    private static func mergeDictionary<Value: Equatable>(
        draft: [String: Value],
        original: [String: Value],
        latest: [String: Value]
    ) -> [String: Value] {
        var merged = latest
        for key in Set(draft.keys).union(original.keys) {
            guard draft[key] != original[key] else { continue }
            if let value = draft[key] {
                merged[key] = value
            } else {
                merged[key] = nil
            }
        }
        return merged
    }
}

/// Decides whether an accepted terminal heartbeat may retire the manager's
/// LaunchServices open attempt. The status identity gate runs in
/// `applyRemoteStatus`; this second token fence makes the ownership explicit:
/// a rejected stale heartbeat cannot clear anything, and a status accepted for
/// attempt A cannot clear a replacement attempt B that was installed while
/// the status was being handled.
enum InstanceOpenAttemptDecision {
    static func shouldClearAcceptedTerminal(
        status: InstanceStatusEnvelope,
        statusWasAccepted: Bool,
        attemptTokenBeforeApply: UUID?,
        currentAttemptToken: UUID?
    ) -> Bool {
        guard statusWasAccepted,
              !status.phase.isActive,
              let attemptTokenBeforeApply,
              currentAttemptToken == attemptTokenBeforeApply else {
            return false
        }
        return true
    }
}

/// Allows one bounded display-watcher retry for a live runtime epoch.
///
/// A failed helper must remain visible to the user until a fresh presentation
/// frame proves recovery. The retry is therefore limited to one attempt per
/// session epoch and is admitted only while the device remains running and
/// the existing reconnect marker is still present. A later manual reconnect
/// remains available after the automatic attempt is consumed.
enum DisplayWatcherRecoveryPolicy {
    static let automaticRetryDelayMilliseconds = 250

    static func shouldScheduleAutomaticRetry(
        isRunning: Bool,
        needsRestart: Bool,
        sessionEpoch: UUID,
        attemptedEpoch: UUID?,
        retryTaskExists: Bool
    ) -> Bool {
        isRunning
            && needsRestart
            && attemptedEpoch != sessionEpoch
            && !retryTaskExists
    }

    static func ownsAutomaticRetryTask(currentToken: UUID?, taskToken: UUID) -> Bool {
        currentToken == taskToken
    }

    /// The epoch marker is committed only after the delayed task has passed
    /// its session guards and the reconnect operation has been accepted. A
    /// pending task that is canceled during pause/resume therefore does not
    /// consume the one retry allowed for that runtime epoch.
    static func shouldStartAutomaticRetry(
        isRunning: Bool,
        needsRestart: Bool,
        sessionEpoch: UUID,
        attemptedEpoch: UUID?,
        currentToken: UUID?,
        taskToken: UUID
    ) -> Bool {
        isRunning
            && needsRestart
            && attemptedEpoch != sessionEpoch
            && ownsAutomaticRetryTask(currentToken: currentToken, taskToken: taskToken)
    }
}

/// Startup may preserve a verified installed Home when the bundled resource
/// is intentionally older or is a same-version byte variant without fresh
/// strict provenance. These are the only updater outcomes that leave startup
/// usable; all other updater errors remain fatal to the boot job.
enum GuestHomeStartupDecision: Equatable, Sendable {
    case keptNewerInstalled(versionCode: UInt64, versionName: String)
    case keptSameVersionInstalled(versionCode: UInt64, versionName: String)

    var progressMessage: String {
        switch self {
        case .keptNewerInstalled:
            return "Kept the newer installed Android home."
        case .keptSameVersionInstalled:
            return "Kept the installed Android home version."
        }
    }

    var logMessage: String {
        switch self {
        case .keptNewerInstalled(let versionCode, let versionName):
            return "Managed Android Home: kept newer installed Home \(versionName) (version \(versionCode)); bundled Home was not installed."
        case .keptSameVersionInstalled(let versionCode, let versionName):
            return "Managed Android Home: kept installed distribution Home \(versionName) (version \(versionCode)); same-version bundled bytes were not installed."
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let role: OrbitAppRole
    @Published var settingsTab: GlobalSettingsTab = .general
    @Published var devices: [DeviceInstance] = []
    @Published var selectedID: UUID?
    @Published var phases: [UUID: DevicePhase] = [:]
    @Published var sessions: [UUID: RuntimeSession] = [:]
    /// The latest terminal process observation is retained until the next
    /// launch and copied into the instance heartbeat. It is intentionally
    /// bounded to one record per device; the session epoch prevents a later
    /// start from being mistaken for the process that produced it.
    private var lastStopObservations: [UUID: InstanceStopObservation] = [:]
    @Published var activeConfigurations: [UUID: DeviceConfiguration] = [:]
    @Published var observations: [UUID: RuntimeObservation] = [:]
    /// Read-only snapshots published by a per-instance child. The manager
    /// never adopts the child's ADB client or runtime session to display them.
    @Published private(set) var remoteADBSerials: [UUID: String] = [:]
    @Published private(set) var remoteFrameFPS: [UUID: Double] = [:]
    @Published private(set) var remoteStopObservations: [UUID: InstanceStopObservation] = [:]
    @Published var activity: [ActivityEntry] = []
    @Published var apkInstallFilename: [UUID: String] = [:]
    @Published var apkInstallStatus: [UUID: String] = [:]
    @Published var error: String? {
        didSet { displayWatcherBannerOwner = nil }
    }
    @Published var progress: [UUID: String] = [:]
    @Published var showNewDevice = false
    @Published var libraryRequest: DeviceLibraryRequest?
    @Published var destructiveRequest: DeviceDestructiveRequest?
    @Published private(set) var cloningDeviceIDs: Set<UUID> = []
    @Published var showActivity = false
    /// Set by the manager's trusted instance command and consumed by the
    /// child scene once its SwiftUI window environment is available.
    @Published var pendingInstanceSettingsID: UUID?
    @Published var pendingInstanceControlsID: UUID?
    @Published var search = ""
    @Published var bridges: [UUID: DisplayBridge] = [:]
    @Published private(set) var managedSystemStatus = "MeoMeo Android is not installed"
    @Published private(set) var managedSystemDetail = "Install the MeoMeo Android system to start a device."
    @Published private(set) var managedSystemRelease: String?
    @Published private(set) var managedSystemBusy = false
    @Published private(set) var managedRootStatuses: [UUID: ManagedGuestRootStatus] = [:]
    @Published private(set) var adbRootStatuses: [UUID: ADBRootStatus] = [:]
    @Published private(set) var managedRootSuVerified: [UUID: Bool] = [:]
    @Published private(set) var managedRootPackages: [UUID: [ManagedRootPackage]] = [:]
    @Published private(set) var managedRootMessages: [UUID: String] = [:]
    @Published private(set) var managedRootBusy: Set<UUID> = []
    private var verifiedManagedSystem: VerifiedManagedAndroidSystem?
    /// First-launch package adoption is manager-owned and intentionally
    /// single-shot for this process. Manual installation remains available
    /// after a missing/invalid bundled package is reported.
    private var managedSystemBootstrapAttempted = false
    private var managedSystemBootstrapTask: Task<Void, Never>?
    private var managedSystemRefreshGeneration = 0
    let store: DeviceStore
    let runtime: AndroidRuntime
    let catalog: SettingsCatalog?
    private var clients: [UUID: ADBClient] = [:]
    private var macroControllers: [UUID: MacroController] = [:]
    private var inputCoordinators: [UUID: ControlContactCoordinator] = [:]
    private var controlsWorkspaces: [UUID: ControlsEditorWorkspace] = [:]
    private var screenRecorders: [UUID: ScreenRecordingController] = [:]
    private var displayWatchers: [UUID: GuestDisplayWatcherSession] = [:]
    private var displayWatcherEpochs: [UUID: UUID] = [:]
    private var displayWatcherTokens: [UUID: UUID] = [:]
    private var displayWatcherNeedsRestart: Set<UUID> = []
    private var displayWatcherReportedIssues: [UUID: String] = [:]
    private var displayWatcherBannerOwner: UUID?
    /// One accepted automatic retry is allowed for a watcher failure in each
    /// runtime epoch. A delayed task is not consumed until its reconnect has
    /// actually been accepted; this lets pause/resume cancel a pending task
    /// without losing the retry for the same runtime epoch.
    private var displayWatcherAutomaticRetryEpochs: [UUID: UUID] = [:]
    private var displayWatcherAutomaticRetryTasks: [UUID: Task<Void, Never>] = [:]
    private var displayWatcherAutomaticRetryTokens: [UUID: UUID] = [:]
    /// A watcher state is only a recovery input. This observer clears the
    /// recovery surface after DisplayBridge has admitted the first fresh
    /// native frame and published a non-nil presentation transform.
    private var displayWatcherPresentationObservers: [UUID: (bridge: DisplayBridge, token: UUID)] = [:]
    /// Progress ownership for the short gap between a validated watcher state
    /// and the first native frame that crosses its fresh-frame barrier. The
    /// observer may clear only this exact value for this bridge/session; an
    /// unrelated operation that updates `progress` must remain visible.
    private struct DisplayWatcherPresentationWait {
        let bridge: DisplayBridge
        let sessionEpoch: UUID
        let message: String
    }
    private var displayWatcherPresentationWaits: [UUID: DisplayWatcherPresentationWait] = [:]
    private static let displayWatcherPresentationWaitMessage = "Waiting for a fresh Android display frame…"
    /// Pause/resume is a host-side operation layered over the guest's ADB
    /// console. Keep one serial task per device so a rapid Pause/Resume pair
    /// cannot issue overlapping console commands or let an older operation
    /// publish a phase after a newer request has won.
    private var pauseOperationTokens: [UUID: UUID] = [:]
    private var pauseOperationTasks: [UUID: Task<PauseOperationResult, Never>] = [:]
    /// Display reconnect is another owner of the watcher and bridge. It is
    /// fenced separately so a pause cannot let an older reconnect finish by
    /// starting a helper against the paused guest.
    private var displayReconnectTokens: [UUID: UUID] = [:]
    private var displayReconnectTasks: [UUID: Task<Void, Never>] = [:]
    /// A start task must clear only its own slot. A cancelled old boot may
    /// finish after a replacement job has already been installed for the
    /// same device ID.
    private var startJobTokens: [UUID: UUID] = [:]
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var apkInstallJobs: [UUID: Task<Void, Never>] = [:]
    private var apkInstallTokens: [UUID: UUID] = [:]
    private var monitors: [UUID: Task<Void, Never>] = [:]
    private var managedRootJobs: [UUID: Task<Void, Never>] = [:]
    private var runtimeSubscription: AnyCancellable?
    /// The manager observes the shared library because each instance app can
    /// save its own name and configuration. The watcher listens to the parent
    /// directory so DeviceStore's atomic replacement is visible without a
    /// polling loop.
    private var deviceStoreMonitor: DeviceStoreFileMonitor?
    private var deviceStoreReloadTask: Task<Void, Never>?
    private var deviceStoreReloadGeneration: UInt64 = 0
    private var instanceStatusMonitor: Task<Void, Never>?
    private var instanceCommandMonitor: Task<Void, Never>?
    private var instanceChannel: InstanceControlChannel?
    /// The poller owns command-directory I/O on a serialized utility actor.
    /// The monitor task remains main-actor isolated so nonce/epoch decisions
    /// and the resulting lifecycle/UI actions cannot race model state.
    private var instanceCommandPoller: InstanceCommandPoller?
    private var instanceCommandMonitorToken: UUID?
    private var instanceCommandMonitorReady = false
    /// Child heartbeat snapshots are sampled on the main actor, then written
    /// by this serial coalescing writer so filesystem replacement cannot stall
    /// SwiftUI/AppKit presentation.
    private var instanceStatusWriter: InstanceStatusWriter?
    private var managerInstanceChannels: [UUID: InstanceControlChannel] = [:]
    private var managerInstanceBundles: [UUID: URL] = [:]
    private var instanceAutoStartRequested = false
    private var instanceAutoStartSuppressed = false
    /// An implicit start is allowed to wait for package readiness, but that
    /// waiter must be cancelled when Stop wins.  Keeping the task and the
    /// lifecycle fence together prevents a late readiness callback from
    /// launching a replacement runtime.
    private var instanceAutoStartTask: Task<Void, Never>?
    private var instanceLifecycleFence = InstanceLifecycleFence()
    /// Child-side identity for the currently owned startup or recovered
    /// runtime. It is also written to the heartbeat so a manager can bind a
    /// Stop before the runtime epoch exists.
    private var instanceLifecycleIntentID: UUID?
    /// The manager keeps each explicit Start intent, including its issued
    /// time and whether the exact child has acknowledged it. A heartbeat
    /// from an older child must never replace this pending record.
    private var instanceStartIntents: [UUID: InstanceStartIntentRecord] = [:]
    /// Last lifecycle identity observed from an accepted heartbeat. This is
    /// deliberately keyed by intent, rather than represented by a device-only
    /// active bit, so a stale terminal status cannot clear a newer Start.
    private var instanceObservedLifecycleIntentIDs: [UUID: UUID] = [:]
    /// Runtime identity paired with the accepted lifecycle marker. This lets
    /// a terminal heartbeat that clears both fields prove it belongs to the
    /// same session, while rejecting an older terminal file for a replacement.
    private var instanceObservedRuntimeEpochs: [UUID: UUID] = [:]
    /// The last rejected heartbeat content per device. A stale record can be
    /// sampled repeatedly by the 400 ms manager monitor; retain only the
    /// latest fingerprint so an unchanged rejection does not flood the
    /// published activity list. A changed heartbeat is still reported.
    private var lastRejectedHeartbeatFingerprints: [UUID: InstanceStatusFingerprint] = [:]
    private struct InstanceStopCommandRetry {
        let token: UUID
        let issuedAt: Date
        var targetLifecycleIntentID: UUID?
        var targetRuntimeEpoch: UUID?
    }
    private struct InstanceStopCommandAcknowledgement {
        let issuedAt: Date
        let targetLifecycleIntentID: UUID?
        let targetRuntimeEpoch: UUID?
    }
    private var instanceStopCommandRetries: [UUID: InstanceStopCommandRetry] = [:]
    private var instanceStopCommandRetryTasks: [UUID: Task<Void, Never>] = [:]
    /// A pre-runtime Stop must wait for the runtime's fresh AVD ownership
    /// scan before retiring the manager intent.  Keep a separate token from
    /// the ordinary command retry so a canceled scan can never clear a newer
    /// Stop or Start for the same device.
    private var instancePendingStartCancellationTasks: [UUID: Task<Void, Never>] = [:]
    private var instancePendingStartCancellationTokens: [UUID: UUID] = [:]
    private var instanceStopCommandAcknowledgements: [UUID: InstanceStopCommandAcknowledgement] = [:]
    private struct InstanceOpenAttempt {
        let token: UUID
        let startIntentID: UUID?
    }
    private var instanceOpenAttempts: [UUID: InstanceOpenAttempt] = [:]
    private var storeReadable = true
    private var resolvedSDKByDevice: [UUID: SDKInstallation] = [:]
    /// A binding validated during launch or ownership-safe recovery. UI reads
    /// this set instead of rehashing the engine and image on every render.
    private var verifiedManagedBindingByDevice: Set<UUID> = []
    /// A child Start can be consumed while the previous runtime is still
    /// draining. Keep that exact intent until `finishStop` reaches a
    /// terminal state instead of letting the old stop clear the replacement.
    private var deferredExplicitStarts: [UUID: InstanceDeferredExplicitStart] = [:]

    private struct DisplayWatcherBuildReceipt: Decodable {
        let schema: String
        let jarName: String
        let jarSHA256: String
        let jarBytes: Int
        let sourceFileInventorySHA256: String

        enum CodingKeys: String, CodingKey {
            case schema
            case jarName = "jar_name"
            case jarSHA256 = "jar_sha256"
            case jarBytes = "jar_bytes"
            case sourceFileInventorySHA256 = "source_file_inventory_sha256"
        }
    }

    var selectedDevice: DeviceInstance? { devices.first { $0.id == selectedID } }
    var runningCount: Int { phases.values.filter(\.isActive).count }
    var managedSystemReady: Bool { verifiedManagedSystem != nil && !managedSystemBusy }
    var hasActiveSessions: Bool { runningCount > 0 || !sessions.isEmpty }
    var filteredDevices: [DeviceInstance] {
        devices.filter { search.isEmpty || "\($0.name) \($0.identity.brand) \($0.identity.model)".localizedCaseInsensitiveContains(search) }
    }

    /// Returns a locally owned session serial when this process owns the
    /// runtime, otherwise the last serial reported by the child heartbeat.
    /// The fallback is presentation-only and never creates a manager client.
    func adbSerial(_ id: UUID) -> String? {
        sessions[id]?.adbSerial ?? remoteADBSerials[id]
    }

    init(role: OrbitAppRole = .current) {
        self.role = role
        let override = ProcessInfo.processInfo.environment["ORBIT_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let store = DeviceStore(baseURL: override)
        self.store = store
        runtime = AndroidRuntime(baseDirectory: store.baseURL.appendingPathComponent("Runtime", isDirectory: true))
        let bundledCatalogURL: URL?
        // A generated child app intentionally has no copied resource
        // directory. Resolve the shared catalog from the validated manager
        // bundle when running as a child, while retaining SwiftPM lookup for
        // development.
        bundledCatalogURL = InstanceAppBundle.resourceURL(
            forResource: "settings-catalog",
            withExtension: "json",
            subdirectory: "OrbitAppResources"
        ) ?? InstanceAppBundle.swiftPackageResourceURL(
            forResource: "settings-catalog",
            withExtension: "json",
            subdirectory: "Resources"
        )
        var catalogLoadError: String?
        if let bundledCatalogURL {
            do {
                catalog = try SettingsCatalog.load(data: Data(contentsOf: bundledCatalogURL))
            } catch {
                catalog = nil
                catalogLoadError = "Could not load settings: \(error.localizedDescription)"
            }
        } else {
            catalog = nil
            catalogLoadError = "Settings catalog is missing from this MeoMeoPlayer build."
        }
        if let catalogLoadError { self.error = catalogLoadError }
        refreshManagedSystem()
        do {
            let storedDevices = try store.load()
            if case .instance(let instanceID) = role {
                guard let owned = storedDevices.first(where: { $0.id == instanceID }) else {
                    throw OrbitError.message("This device is no longer in the library.")
                }
                devices = [owned]
                selectedID = instanceID
            } else {
                devices = storedDevices
            }
            if role.isManager, devices.isEmpty {
                let device = makeDevice(name: "Android Device 1", preset: .pixel5)
                try store.save([device]); devices = [device]
            }
            if role.isManager {
                selectedID = Self.preferredDeviceID(in: devices)
            }
        } catch { self.error = error.localizedDescription; storeReadable = false }
        runtimeSubscription = runtime.$activeSessions.dropFirst().sink { [weak self] active in
            guard let self else { return }
            for (id, session) in self.sessions where active[id] == nil && self.phases[id] != .stopping {
                Task { @MainActor [weak self] in
                    await self?.handleUnexpectedRuntimeExit(id, expectedSession: session)
                }
            }
        }
        if case .instance(let instanceID) = role {
            do {
                let channel = try InstanceControlChannel(
                    storeBase: store.baseURL,
                    instanceID: instanceID,
                    nonce: Self.instanceNonce(from: Bundle.main.infoDictionary) ?? UUID().uuidString
                )
                instanceChannel = channel
                instanceStatusWriter = InstanceStatusWriter(channel: channel)
            } catch {
                self.error = error.localizedDescription
            }
            startInstanceCommandMonitor()
            startInstanceStatusPublisher()
            Task { [weak self] in await self?.recoverExistingSessions() }
        } else {
            startDeviceStoreMonitor()
            startManagerStatusMonitor()
        }
    }

    deinit {
        managedSystemBootstrapTask?.cancel()
        deviceStoreMonitor?.cancel()
        deviceStoreReloadTask?.cancel()
        runtimeSubscription?.cancel()
    }

    private static func instanceNonce(from info: [String: Any]?) -> String? {
        info?[InstanceAppBundle.nonceKey] as? String
    }

    private func recoverExistingSessions() async {
        guard case .instance(let ownedID) = role else { return }
        let recoveryGeneration = instanceLifecycleFence.generation
        // Synchronous discovery is deliberately cache-only so app relaunch
        // never adopts a persisted PID before its complete ownership fence is
        // rechecked through bounded asynchronous process inspection.
        let lingering: [RuntimeSession]
        do {
            lingering = try await runtime.discoverLingeringSessionsAsync()
        } catch {
            // A failed or incomplete process scan is a lifecycle error, not
            // an empty recovery result. Surface it and leave every persisted
            // process unadopted until the next bounded scan succeeds.
            report(error, id: ownedID)
            return
        }
        guard instanceLifecycleFence.generation == recoveryGeneration else { return }
        for previous in lingering {
            let id = previous.deviceID
            guard id == ownedID else { continue }
            guard let instance = device(id), sessions[id] == nil, !phase(id).isActive else { continue }
            guard instanceLifecycleFence.generation == recoveryGeneration else { return }
            var recoveryNavigationPolicyFailed = false
            var adoptedSession: RuntimeSession?
            do {
                let sessionSDK: SDKInstallation
                var hasVerifiedManagedBinding = false
                do {
                    if let pinned = try runtime.runtimeBinding(for: previous) {
                        sessionSDK = pinned
                        hasVerifiedManagedBinding = true
                    } else if let legacy = SDKDiscovery.discover() {
                        // Read-only recovery of an already-owned legacy process.
                        // New device starts never enter SDK discovery.
                        sessionSDK = legacy
                        log(id, "Recovered an older development session. Its Android data stays separate from MeoMeo Android.", level: "warning")
                    } else {
                        throw OrbitError.message("The tools for this older Android session are missing. Its saved data is intact.")
                    }
                } catch {
                    // Artifact verification gates new launches, but must not
                    // strand an already-owned process. Keep the recorded
                    // engine path for identity and use only the official
                    // discovered ADB for display/stop; no engine is launched
                    // on this recovery path.
                    guard runtime.distributionIdentity(for: previous) != nil,
                          let recordedEngine = runtime.engineIdentity(for: previous)?.enginePath,
                          let official = SDKDiscovery.discover()
                    else {
                        throw error
                    }
                    sessionSDK = SDKInstallation(
                        root: official.root,
                        emulator: recordedEngine,
                        adb: official.adb,
                        avdmanager: official.avdmanager,
                        sdkmanager: official.sdkmanager
                    )
                    log(id, "Recovered Android using its saved engine path. The system files could not be verified, so root controls are unavailable until they are repaired. You can still view or stop the device.", level: "warning")
                }
                let session = try await runtime.adoptLingeringSession(session: previous)
                guard instanceLifecycleFence.generation == recoveryGeneration else {
                    // A manual Stop or a newer explicit Start won while the
                    // ownership check was suspended. The adopted process is
                    // still ours, but it must never be attached to the stale
                    // recovery intent.
                    _ = try? await runtime.stop(session: session, sdk: sessionSDK)
                    return
                }
                adoptedSession = session
                resolvedSDKByDevice[id] = sessionSDK
                if hasVerifiedManagedBinding {
                    verifiedManagedBindingByDevice.insert(id)
                }
                var launchConfiguration = instance.configuration
                launchConfiguration.maxFPS = DisplayFrameRatePolicy.normalizedAndroidLaunchFPS(requested: launchConfiguration.maxFPS)
                instanceLifecycleIntentID = instanceLifecycleFence.beginImplicitStart()
                sessions[id] = session; activeConfigurations[id] = launchConfiguration
                phases[id] = .booting; progress[id] = "Reconnecting to Android…"
                let client = ADBClient(adb: sessionSDK.adb, serial: session.adbSerial, serverPort: session.adbServerPort)
                clients[id] = client
                let bootClient = ADBClient(
                    adb: sessionSDK.adb,
                    serial: session.adbSerial,
                    runner: ProcessRunnerADBAdapter(timeout: 5),
                    serverPort: session.adbServerPort
                )
                do {
                    try await AndroidStartupPolicy.waitUntilBooted(
                        isBooted: { try await bootClient.isBooted() },
                        sessionIsCurrent: { self.runtime.activeSessions[id]?.epoch == session.epoch },
                        progress: { _ in self.progress[id] = "Reconnecting to Android…" }
                    )
                } catch AndroidStartupPolicy.Error.timedOut {
                    throw OrbitError.message("The recovered device did not finish booting within ten minutes. Stop it and start again.")
                } catch AndroidStartupPolicy.Error.sessionChanged {
                    throw ADBClientError.sessionChanged
                }
                guard self.runtime.activeSessions[id]?.epoch == session.epoch else { throw ADBClientError.sessionChanged }
                let observation = try await client.observation()
                guard self.runtime.activeSessions[id]?.epoch == session.epoch,
                      !observation.bootID.isEmpty else {
                    throw OrbitError.message("The recovered device has not finished booting. Stop it and start again.")
                }
                observations[id] = observation
                await client.setSessionFence(.init(runtimeSession: session, bootID: observation.bootID, configRevision: 1))
                guard self.runtime.activeSessions[id]?.epoch == session.epoch else { throw ADBClientError.sessionChanged }
                if hasVerifiedManagedBinding {
                    progress[id] = "Verifying physical Android navigation…"
                    do {
                        let result = try await GuestPhysicalNavigationPolicy().applyWithSystemAccess(
                            to: client, instanceID: id
                        )
                        if result.usersChanged.isEmpty {
                            log(id, "Physical Android navigation verified for \(result.usersChecked.count) user(s)")
                        } else {
                            log(id, "Physical Android navigation enabled for \(result.usersChanged.count) user(s)")
                        }
                    } catch ADBClientError.sessionChanged {
                        throw ADBClientError.sessionChanged
                    } catch {
                        // Do not expose a recovered managed guest while its
                        // navigation overlay state is unverified. Keep the
                        // adopted session stoppable, but leave the player
                        // failed until the next bounded recovery.
                        recoveryNavigationPolicyFailed = true
                        log(id, "Physical Android navigation verification stopped recovery: \(error.localizedDescription)", level: "error")
                        throw error
                    }
                }
                progress[id] = "Applying Android accessibility settings…"
                let appliedFontScale = try await client.applySystemFontScale(launchConfiguration.fontScale)
                log(id, "Android font scale applied and read back: \(DeviceConfiguration.fontScaleLabel(appliedFontScale))")
                log(id, "Android boot identity verified; connecting display")
                let bridge = DisplayBridge(); bridges[id] = bridge
                let bridgeResources = try displayBridgeResources()
                try await bridge.start(
                    grpcPort: session.grpcPort,
                    tokenFile: nil,
                    discoveryDirectory: runtime.discoveryDirectory(session: session),
                    maxFPS: DisplayFrameRatePolicy.compatCaptureFPS(guestTargetFPS: launchConfiguration.maxFPS),
                    guestTargetFPS: DisplayFrameRatePolicy.normalizedAndroidLaunchFPS(requested: launchConfiguration.maxFPS),
                    runtimeBridgeScript: bridgeResources.script,
                    runtimePython: bridgeResources.python,
                    surfaceServiceName: session.surfaceServiceName,
                    surfaceServerPID: session.processID,
                    requireGuestDisplayOrientation: self.requiresGuestDisplayOrientation(
                        id: id,
                        session: session
                    )
                )
                try await startDisplayWatcher(
                    id: id,
                    session: session,
                    sdk: sessionSDK,
                    bootID: observation.bootID
                )
                phases[id] = .running
                clearDisplayWatcherRecoveryIfReady(id)
                monitor(session: session, client: client)
                if hasVerifiedManagedBinding {
                    refreshManagedRoot(id)
                } else if runtime.distributionIdentity(for: session) != nil {
                    log(id, "Recovered Android. Its saved engine could not be verified, so root controls are unavailable until it is repaired. You can still view or stop the device.", level: "warning")
                }
                log(id, "Reconnected to Android after reopening MeoMeoPlayer")
            } catch {
                guard instanceLifecycleFence.generation == recoveryGeneration else { return }
                // Once adoptLingeringSession succeeds, keep the exact SDK
                // pin even if display or observation recovery fails.  The
                // controls must still be able to stop that owned process.
                if let adoptedSession,
                   sessions[id] != adoptedSession || phases[id] == .stopping {
                    return
                }
                if sessions[id] == nil {
                    resolvedSDKByDevice[id] = nil
                    verifiedManagedBindingByDevice.remove(id)
                }
                phases[id] = sessions[id] == nil || recoveryNavigationPolicyFailed ? .failed : .running
                if error is GuestDisplayWatcherSessionError
                    || error.localizedDescription.localizedCaseInsensitiveContains("display watcher") {
                    bridges[id]?.invalidateGuestDisplayOrientation()
                    progress[id] = "Display orientation is unavailable. Reconnect the display to retry."
                    log(
                        id,
                        "Android display orientation watcher could not be restored: \(error.localizedDescription). Reconnect the display to retry.",
                        level: "error"
                    )
                } else {
                    progress[id] = error.localizedDescription
                }
                report(error, id: id)
            }
        }
    }

    private func runtimeSDK(for id: UUID) -> SDKInstallation? {
        resolvedSDKByDevice[id] ?? verifiedManagedSystem?.sdk
    }

    private func handleUnexpectedRuntimeExit(_ id: UUID, expectedSession: RuntimeSession) async {
        guard sessions[id] == expectedSession,
              runtime.activeSessions[id] == nil,
              phases[id] != .stopping else { return }
        let stopObservation = makeStopObservation(
            id: id,
            session: expectedSession,
            source: .unexpectedExit
        )
        cancelManagedRootControl(id)
        invalidateAPKInstall(id)
        // The watcher owns a guest process and remote JAR. Reap it before
        // dropping the session identity or stopping the host bridge so its
        // cleanup fence can still validate the exact boot.
        let reconnectTask = invalidateDisplayReconnect(id)
        _ = await reconnectTask?.value
        let pauseTask = invalidatePauseOperation(id)
        _ = await pauseTask?.value
        await stopDisplayWatcher(id, expectedSession: expectedSession)
        // Stopping the helper is asynchronous. A user stop/restart can win
        // that race and install a new session for the same device ID, so the
        // old exit notification must never tear down the replacement.
        guard sessions[id] == expectedSession,
              runtime.activeSessions[id] == nil,
              phases[id] != .stopping else { return }
        bridges[id]?.stop(); bridges[id] = nil; activeConfigurations[id] = nil
        sessions[id] = nil; clients[id] = nil
        clearInstanceLifecycleIntentAfterTerminalStart()
        remoteADBSerials[id] = nil; remoteFrameFPS[id] = nil
        resolvedSDKByDevice[id] = nil
        verifiedManagedBindingByDevice.remove(id)
        managedRootStatuses[id] = nil; adbRootStatuses[id] = nil; managedRootSuVerified[id] = nil; managedRootPackages[id] = nil
        managedRootMessages[id] = nil
        monitors[id]?.cancel(); monitors[id] = nil
        if phases[id] != .stopped {
            phases[id] = .failed
            progress[id] = "The Android process exited. Open the runtime log for details."
            error = "Android stopped unexpectedly. Open Runtime Log in the player for details, then try again."
            log(id, "Android process exited", level: "error")
        }
        if let stopObservation {
            lastStopObservations[id] = stopObservation
        }
        publishInstanceStatus(id: id)
    }

    private struct ManagedRootContext {
        let deviceID: UUID
        let session: RuntimeSession
        let client: ADBClient
        let sdk: SDKInstallation
        let distribution: AndroidRuntimeDistributionIdentity
        let bootID: String
    }

    func managedRootStatus(_ id: UUID) -> ManagedGuestRootStatus? {
        managedRootStatuses[id]
    }

    func adbRootStatus(_ id: UUID) -> ADBRootStatus? {
        adbRootStatuses[id]
    }

    func managedRootSuStatus(_ id: UUID) -> Bool? {
        managedRootSuVerified[id]
    }

    func managedRootPackageList(_ id: UUID) -> [ManagedRootPackage] {
        managedRootPackages[id] ?? []
    }

    func isManagedRootBusy(_ id: UUID) -> Bool {
        managedRootBusy.contains(id)
    }

    func managedRootMessage(_ id: UUID) -> String? {
        managedRootMessages[id]
    }

    /// Root controls are live-session controls. A saved rootEnabled value is
    /// a startup preference and is deliberately not used as proof that the
    /// currently running guest has an enabled broker.
    func managedRootControlsAvailable(_ id: UUID) -> Bool {
        guard phase(id) == .running,
              sessions[id] != nil,
              clients[id] != nil,
              resolvedSDKByDevice[id] != nil,
              verifiedManagedBindingByDevice.contains(id),
              let session = sessions[id],
              runtime.distributionIdentity(for: session) != nil
        else { return false }
        return true
    }

    func refreshManagedRoot(_ id: UUID) {
        enqueueManagedRootOperation(id, label: "Refreshing managed root status") { [weak self] context in
            guard let self else { return }
            let state = try await self.fetchManagedRootState(context)
            try self.assertManagedRootContext(context)
            self.applyManagedRootState(state, deviceID: id)
            self.managedRootMessages[id] = "Managed root status refreshed."
        }
    }

    func enableManagedRoot(_ id: UUID) {
        enqueueManagedRootOperation(id, label: "Enabling managed app root") { [weak self] context in
            guard let self else { return }
            var changedADB = false
            do {
                try await self.verifyManagedRootContext(context)
                let initialADB = try await context.client.rootStatus()
                try await self.verifyManagedRootContext(context)
                changedADB = initialADB.uid != 0 || !initialADB.isRoot
                let adb = try await context.client.root()
                try await self.verifyManagedRootContext(context)
                guard adb.uid == 0, adb.isRoot else {
                    throw OrbitError.message("ADB did not report UID 0. The root service was left unchanged.")
                }

                let broker = try await context.client.configureManagedRoot(enabled: true)
                try await self.verifyManagedRootContext(context)
                guard broker.enabled else {
                    throw OrbitError.message("The root service did not confirm that root access for apps is enabled.")
                }

                let suUID = try await context.client.shell(["/system/bin/su", "-c", "id -u"], maxOutputBytes: 4 * 1024)
                try await self.verifyManagedRootContext(context)
                guard suUID.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
                    throw OrbitError.message("The root service was enabled, but su did not run as UID 0.")
                }

                let observation = try await context.client.observation()
                try await self.verifyManagedRootContext(context)
                try self.persistRootPreference(id, enabled: true)
                self.applyManagedRootState(
                    .init(adb: adb, broker: broker, suVerified: true, packages: self.managedRootPackages[id] ?? [], observation: observation),
                    deviceID: id
                )
                self.managedRootMessages[id] = "App root is enabled for this running guest."
            } catch {
                if changedADB {
                    await self.restoreTemporaryADBRootIfSafe(context)
                }
                await self.refreshManagedRootStateAfterFailure(id, context: context)
                throw error
            }
        }
    }

    func disableManagedRoot(_ id: UUID) {
        enqueueManagedRootOperation(id, label: "Disabling managed app root") { [weak self] context in
            guard let self else { return }
            var changedADB = false
            var brokerDisabled = false
            do {
                try await self.verifyManagedRootContext(context)
                let initialADB = try await context.client.rootStatus()
                try await self.verifyManagedRootContext(context)
                var adb = initialADB
                if initialADB.uid != 0 || !initialADB.isRoot {
                    changedADB = true
                    adb = try await context.client.root()
                    try await self.verifyManagedRootContext(context)
                    guard adb.uid == 0, adb.isRoot else {
                        throw OrbitError.message("ADB could not switch to UID 0. The root service was left unchanged.")
                    }
                }

                let broker = try await context.client.configureManagedRoot(enabled: false)
                try await self.verifyManagedRootContext(context)
                guard !broker.enabled else {
                    throw OrbitError.message("The root service did not confirm that root access for apps is disabled.")
                }
                brokerDisabled = true

                adb = try await context.client.unroot()
                try await self.verifyManagedRootContext(context)
                guard adb.uid != 0 else {
                    throw OrbitError.message("ADB remained UID 0 after disabling the managed root broker.")
                }
                let observation = try await context.client.observation()
                try await self.verifyManagedRootContext(context)
                try self.persistRootPreference(id, enabled: false)
                self.applyManagedRootState(
                    .init(adb: adb, broker: broker, suVerified: false, packages: self.managedRootPackages[id] ?? [], observation: observation),
                    deviceID: id
                )
                self.managedRootMessages[id] = "App root is disabled for this running guest."
            } catch {
                if changedADB || brokerDisabled {
                    await self.restoreTemporaryADBRootIfSafe(context)
                }
                await self.refreshManagedRootStateAfterFailure(id, context: context)
                throw error
            }
        }
    }

    func grantManagedRoot(_ id: UUID, package: ManagedRootPackage) {
        guard let uid = package.uid, package.isGrantable else {
            error = "\(package.packageName) does not resolve to a grantable Android application UID."
            return
        }
        mutateManagedRoot(id, packageName: package.packageName, expectedUID: uid, granting: true)
    }

    func revokeManagedRoot(_ id: UUID, package: ManagedRootPackage) {
        guard let uid = package.uid, package.isGrantable else {
            error = "\(package.packageName) does not resolve to a grantable Android application UID."
            return
        }
        mutateManagedRoot(id, packageName: package.packageName, expectedUID: uid, granting: false)
    }

    func cancelManagedRootControl(_ id: UUID) {
        if let job = managedRootJobs[id] {
            job.cancel()
        } else {
            managedRootBusy.remove(id)
        }
    }

    private struct ManagedRootState {
        let adb: ADBRootStatus
        let broker: ManagedGuestRootStatus
        let suVerified: Bool?
        let packages: [ManagedRootPackage]
        let observation: RuntimeObservation
    }

    private func mutateManagedRoot(
        _ id: UUID,
        packageName: String,
        expectedUID: UInt32,
        granting: Bool
    ) {
        enqueueManagedRootOperation(id, label: granting ? "Granting app root" : "Revoking app root") { [weak self] context in
            guard let self else { return }
            try await self.verifyManagedRootContext(context)
            let packageText = try await context.client.shell(["pm", "list", "packages", "-U"], maxOutputBytes: 2 * 1_048_576)
            try await self.verifyManagedRootContext(context)
            let packages = Self.parseManagedRootPackages(packageText)
            guard let current = packages.first(where: { $0.packageName == packageName }), current.uid == expectedUID else {
                throw OrbitError.message("The package list changed. Refresh Root Access to check the app UID again.")
            }

            let initialADB = try await context.client.rootStatus()
            try await self.verifyManagedRootContext(context)
            var restoredADB = false
            var finalADB = initialADB
            do {
                if initialADB.uid != 0 || !initialADB.isRoot {
                    finalADB = try await context.client.root()
                    restoredADB = true
                    try await self.verifyManagedRootContext(context)
                    guard finalADB.uid == 0, finalADB.isRoot else {
                        throw OrbitError.message("ADB could not switch to UID 0. The app grant was left unchanged.")
                    }
                }

                let broker: ManagedGuestRootStatus
                if granting {
                    broker = try await context.client.grantManagedRoot(uid: expectedUID)
                } else {
                    broker = try await context.client.revokeManagedRoot(uid: expectedUID)
                }
                try await self.verifyManagedRootContext(context)

                let suVerified: Bool
                if broker.enabled {
                    if let suOutput = try? await context.client.shell(["/system/bin/su", "-c", "id -u"], maxOutputBytes: 4 * 1024) {
                        suVerified = suOutput.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
                    } else {
                        suVerified = false
                    }
                    try await self.verifyManagedRootContext(context)
                } else {
                    suVerified = false
                }

                if restoredADB {
                    finalADB = try await context.client.unroot()
                    try await self.verifyManagedRootContext(context)
                    guard finalADB.uid != 0 else {
                        throw OrbitError.message("The app grant was updated, but ADB could not return to its previous non-root state.")
                    }
                }

                let observation = try await context.client.observation()
                try await self.verifyManagedRootContext(context)
                self.applyManagedRootState(
                    .init(adb: finalADB, broker: broker, suVerified: suVerified, packages: packages, observation: observation),
                    deviceID: id
                )
                self.managedRootMessages[id] = granting
                    ? "Granted app root to \(packageName) · UID \(expectedUID)."
                    : "Revoked app root from \(packageName) · UID \(expectedUID)."
            } catch {
                // Do not issue an unroot command after the session fence has
                // changed: that could mutate a newly started guest. If the
                // same fenced session is still present, restore the previous
                // non-root ADB authority before surfacing the error.
                if restoredADB {
                    await self.restoreTemporaryADBRootIfSafe(context)
                }
                await self.refreshManagedRootStateAfterFailure(id, context: context)
                throw error
            }
        }
    }

    private func enqueueManagedRootOperation(
        _ id: UUID,
        label: String,
        operation: @escaping @MainActor (ManagedRootContext) async throws -> Void
    ) {
        guard managedRootJobs[id] == nil else {
            managedRootMessages[id] = "A managed root operation is already running for this device."
            return
        }
        let context: ManagedRootContext
        do {
            context = try makeManagedRootContext(id)
        } catch {
            report(error, id: id)
            return
        }

        managedRootBusy.insert(id)
        managedRootMessages[id] = "\(label)…"
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await operation(context)
            } catch is CancellationError {
                if self.sessions[id] == context.session, self.phase(id).isActive {
                    self.managedRootMessages[id] = "Root change canceled. Saved settings are unchanged."
                }
            } catch {
                if self.sessions[id] == context.session, self.phase(id).isActive {
                    self.managedRootMessages[id] = error.localizedDescription
                    self.report(error, id: id)
                }
            }
            self.managedRootJobs[id] = nil
            self.managedRootBusy.remove(id)
        }
        managedRootJobs[id] = task
    }

    private func makeManagedRootContext(_ id: UUID) throws -> ManagedRootContext {
        guard phase(id) == .running else {
            throw OrbitError.message("Start Android before using root controls.")
        }
        guard let session = sessions[id], let client = clients[id], let observation = observations[id] else {
            throw OrbitError.message("Root controls are waiting for the Android boot ID.")
        }
        let bootID = observation.bootID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bootID.isEmpty else {
            throw OrbitError.message("Root controls are waiting for the Android boot ID.")
        }
        guard runtime.activeSessions[id]?.epoch == session.epoch, runtime.isRunning(session: session) else {
            throw OrbitError.message("This Android session is no longer active.")
        }
        guard verifiedManagedBindingByDevice.contains(id),
              let distribution = runtime.distributionIdentity(for: session),
              let sdk = resolvedSDKByDevice[id]
        else {
            throw OrbitError.message("Root controls require a running device with a verified MeoMeo Android system.")
        }
        return ManagedRootContext(
            deviceID: id,
            session: session,
            client: client,
            sdk: sdk,
            distribution: distribution,
            bootID: bootID
        )
    }

    private func assertManagedRootContext(_ context: ManagedRootContext) throws {
        guard phase(context.deviceID) == .running,
              sessions[context.deviceID] == context.session,
              clients[context.deviceID] === context.client,
              observations[context.deviceID]?.bootID == context.bootID,
              runtime.activeSessions[context.deviceID]?.epoch == context.session.epoch,
              runtime.distributionIdentity(for: context.session) == context.distribution,
              runtime.isRunning(session: context.session)
        else {
            throw OrbitError.message("The Android session changed during the root operation. Nothing was applied to the new session.")
        }
    }

    private func verifyManagedRootContext(_ context: ManagedRootContext) async throws {
        try Task.checkCancellation()
        try assertManagedRootContext(context)
        let actualBootID = try await context.client.bootID()
        try Task.checkCancellation()
        try assertManagedRootContext(context)
        guard actualBootID == context.bootID else {
            throw OrbitError.message("Android restarted during the root operation.")
        }
    }

    private func fetchManagedRootState(_ context: ManagedRootContext) async throws -> ManagedRootState {
        try await verifyManagedRootContext(context)
        let adb = try await context.client.rootStatus()
        try await verifyManagedRootContext(context)
        let broker = try await context.client.managedRootStatus()
        try await verifyManagedRootContext(context)
        let suVerified: Bool?
        if broker.enabled && adb.uid == 0 && adb.isRoot {
            if let suOutput = try? await context.client.shell(["/system/bin/su", "-c", "id -u"], maxOutputBytes: 4 * 1024) {
                suVerified = suOutput.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
            } else {
                suVerified = false
            }
            try await verifyManagedRootContext(context)
        } else if !broker.enabled {
            suVerified = false
        } else {
            // The unprivileged ADB shell is not an application grant. A
            // denied shell probe would not establish whether app su works.
            suVerified = nil
        }
        let packageText = try await context.client.shell(["pm", "list", "packages", "-U"], maxOutputBytes: 2 * 1_048_576)
        try await verifyManagedRootContext(context)
        let observation = try await context.client.observation()
        try await verifyManagedRootContext(context)
        return ManagedRootState(
            adb: adb,
            broker: broker,
            suVerified: suVerified,
            packages: Self.parseManagedRootPackages(packageText),
            observation: observation
        )
    }

    private func applyManagedRootState(_ state: ManagedRootState, deviceID: UUID) {
        managedRootStatuses[deviceID] = state.broker
        adbRootStatuses[deviceID] = state.adb
        managedRootSuVerified[deviceID] = state.suVerified
        managedRootPackages[deviceID] = state.packages
        observations[deviceID] = state.observation
    }

    /// Refresh state after a partial live mutation without allowing a
    /// cancelled parent task to skip the read. The operation never changes
    /// the guest and is still fenced to the exact session and boot id.
    private func refreshManagedRootStateAfterFailure(_ id: UUID, context: ManagedRootContext) async {
        let refresh = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let state = try await self.fetchManagedRootState(context)
                try self.assertManagedRootContext(context)
                self.applyManagedRootState(state, deviceID: id)
            } catch {
                // The original mutation error is more useful to the user. If
                // the guest changed or stopped, its next session starts with
                // a fresh status read rather than this stale snapshot.
            }
        }
        await refresh.value
    }

    /// Restore temporary ADB authority only after checking both the cached
    /// session fence and the guest's current boot id. The unstructured task
    /// continues a bounded cleanup even when the initiating operation was
    /// cancelled; it can never issue unroot to a different boot.
    private func restoreTemporaryADBRootIfSafe(_ context: ManagedRootContext) async {
        let cleanup = Task { @MainActor [weak self] in
            guard let self else { return }
            guard (try? self.assertManagedRootContext(context)) != nil else { return }
            guard let actualBootID = try? await context.client.bootID(),
                  actualBootID == context.bootID
            else { return }
            guard (try? self.assertManagedRootContext(context)) != nil else { return }
            _ = try? await context.client.unroot()
        }
        await cleanup.value
    }

    private func persistRootPreference(_ id: UUID, enabled: Bool) throws {
        guard let index = devices.firstIndex(where: { $0.id == id }) else {
            throw OrbitError.message("This device no longer exists. The live root change was not saved.")
        }
        let updated = try store.update(id) { stored in
            stored.configuration.rootEnabled = enabled
        }
        devices[index] = updated
        activeConfigurations[id]?.rootEnabled = enabled
    }

    /// Parse only package identities returned by Android's package manager.
    /// Duplicate lines with a conflicting UID are omitted entirely so a later
    /// grant cannot target an arbitrary interpretation of a shared identity.
    /// A malformed or out-of-range UID remains visible as unresolved, which
    /// keeps the diagnostic list useful while isGrantable blocks mutation.
    nonisolated static func parseManagedRootPackages(_ text: String) -> [ManagedRootPackage] {
        var seen = Set<String>()
        var uids: [String: UInt32] = [:]
        var ambiguous = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let value = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("package:") else { continue }
            let rest = String(value.dropFirst("package:".count))
            let parts = rest.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let packagePart = parts.first, !packagePart.isEmpty else { continue }
            let packageName = String(packagePart)
            let packageSegments = packageName.split(separator: ".", omittingEmptySubsequences: false)
            guard !packageSegments.isEmpty,
                  packageSegments.allSatisfy({ segment in
                      guard let first = segment.first, first.isASCII, first.isLetter else { return false }
                      return segment.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
                  })
            else { continue }
            var parsedUID: UInt32?
            var malformedUID = false
            for token in parts.dropFirst() where token.hasPrefix("uid:") {
                let value = String(token.dropFirst("uid:".count))
                guard let uid = UInt32(value), ManagedGuestRootStatus.isValidApplicationUID(uid) else {
                    malformedUID = true
                    continue
                }
                if let parsedUID, parsedUID != uid {
                    malformedUID = true
                } else {
                    parsedUID = uid
                }
            }
            if !seen.insert(packageName).inserted {
                let prior = uids[packageName]
                if prior != parsedUID || malformedUID {
                    ambiguous.insert(packageName)
                }
                continue
            }
            if let parsedUID, !malformedUID {
                uids[packageName] = parsedUID
            }
        }
        return seen
            .filter { !ambiguous.contains($0) }
            .map { ManagedRootPackage(packageName: $0, uid: uids[$0]) }
            .sorted { $0.packageName.localizedCaseInsensitiveCompare($1.packageName) == .orderedAscending }
    }

    func device(_ id: UUID) -> DeviceInstance? { devices.first { $0.id == id } }
    func phase(_ id: UUID) -> DevicePhase { phases[id] ?? .stopped }

    private func publishStartIntent(_ intent: InstanceStartIntentRecord, for id: UUID) -> Bool {
        guard let device = device(id),
              var pending = instanceStartIntents[id],
              pending.id == intent.id else { return false }
        if pending.commandPublished { return true }
        do {
            let channel = try instanceChannel(for: device)
            try channel.write(
                .start,
                issuedAt: pending.issuedAt,
                runtimeEpoch: nil,
                lifecycleIntentID: pending.id
            )
            pending.commandPublished = true
            instanceStartIntents[id] = pending
            return true
        } catch {
            report(error, id: id)
            return false
        }
    }

    /// Opens the per-device application.  The manager never creates a
    /// DisplayBridge or adopts the guest; the child application owns the
    /// runtime session and therefore has its own Dock item and window.
    ///
    /// When a start intent is supplied, its command is written to the fenced
    /// channel after bundle generation but before LaunchServices is asked to
    /// open the child. This removes the start-before-ready race without
    /// generating a second bundle.
    @discardableResult
    func openInstance(_ id: UUID, startIntent: InstanceStartIntentRecord? = nil) -> Bool {
        guard let device = device(id) else { return false }
        guard role.isManager else {
            NSApp.activate(ignoringOtherApps: true)
            return false
        }
        guard instanceStartIntents[id]?.id == startIntent?.id || startIntent == nil else { return false }
        if instanceOpenAttempts[id] != nil {
            return startIntent.map { publishStartIntent($0, for: id) } ?? true
        }
        do {
            let generated = try instanceBundle(for: device)
            if let startIntent {
                guard var pending = instanceStartIntents[id], pending.id == startIntent.id else { return false }
                if !pending.commandPublished {
                    try generated.channel.write(
                        .start,
                        issuedAt: pending.issuedAt,
                        runtimeEpoch: nil,
                        lifecycleIntentID: pending.id
                    )
                    pending.commandPublished = true
                    instanceStartIntents[id] = pending
                }
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.hides = false
            // Keep the manager and its per-instance app on the same explicit
            // store. OpenConfiguration only needs this one allowlisted value;
            // inheriting the manager's full environment could leak unrelated
            // development credentials or overrides into the child.
            configuration.environment = ["ORBIT_DATA_DIR": store.baseURL.standardizedFileURL.path]
            NSWorkspace.shared.openApplication(at: generated.url, configuration: configuration) { [weak self] _, error in
                guard let error else { return }
                Task { @MainActor in
                    guard let self else { return }
                    if let startIntent {
                        guard self.instanceStartIntents[id]?.id == startIntent.id else { return }
                    } else if self.instanceStartIntents[id] != nil {
                        // A later explicit Start owns the pending intent; an
                        // older settings/controls open error must not erase it.
                        return
                    }
                    self.instanceOpenAttempts[id] = nil
                    self.instanceStartIntents[id] = nil
                    self.instanceObservedLifecycleIntentIDs[id] = nil
                    self.instanceObservedRuntimeEpochs[id] = nil
                    self.instanceStopCommandAcknowledgements[id] = nil
                    self.phases[id] = .failed
                    self.progress[id] = nil
                    self.error = "Could not open \(device.name): \(error.localizedDescription)"
                    self.log(id, "Could not open instance app: \(error.localizedDescription)", level: "error")
                }
            }
            let wasActive = phase(id).isActive
            phases[id] = wasActive ? phase(id) : .preparing
            if !wasActive {
                progress[id] = "Opening instance…"
                let attempt = InstanceOpenAttempt(token: UUID(), startIntentID: startIntent?.id)
                instanceOpenAttempts[id] = attempt
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    guard let self,
                          self.instanceOpenAttempts[id]?.token == attempt.token,
                          self.phase(id) == .preparing else { return }
                    if let startIntentID = attempt.startIntentID {
                        guard self.instanceStartIntents[id]?.id == startIntentID else { return }
                    } else if self.instanceStartIntents[id] != nil {
                        // A Start issued while a settings/controls open was
                        // already in flight owns the newer intent. Let that
                        // caller decide its next attempt; never erase it from
                        // this older timeout.
                        return
                    }
                    self.instanceOpenAttempts[id] = nil
                    self.instanceStartIntents[id] = nil
                    self.instanceObservedLifecycleIntentIDs[id] = nil
                    self.instanceObservedRuntimeEpochs[id] = nil
                    self.instanceStopCommandAcknowledgements[id] = nil
                    self.phases[id] = .failed
                    self.progress[id] = nil
                    self.error = "The player app did not become ready within 15 seconds. Open it from the Dock or try again."
                    self.log(id, "Timed out waiting for instance app to open", level: "error")
                }
            }
            return true
        } catch {
            instanceStartIntents[id] = nil
            instanceObservedLifecycleIntentIDs[id] = nil
            instanceObservedRuntimeEpochs[id] = nil
            instanceStopCommandAcknowledgements[id] = nil
            report(error, id: id)
            return false
        }
    }

    private func startDeviceStoreMonitor() {
        guard role.isManager else { return }
        let monitor = DeviceStoreFileMonitor(directory: store.baseURL) { [weak self] generation in
            Task { @MainActor [weak self] in
                self?.scheduleDeviceStoreReload(for: generation)
            }
        }
        do {
            try monitor.start()
            deviceStoreMonitor = monitor
        } catch {
            storeReadable = false
            self.error = error.localizedDescription
        }
    }

    /// Coalesce any callbacks that were already admitted by the native
    /// directory source and load the latest complete JSON document off the
    /// main actor. The monitor generation prevents a callback from a stopped
    /// source from replacing a newer manager state.
    private func scheduleDeviceStoreReload(for monitorGeneration: UInt64) {
        guard role.isManager,
              let monitor = deviceStoreMonitor,
              monitor.currentGeneration == monitorGeneration else { return }
        deviceStoreReloadGeneration &+= 1
        let reloadGeneration = deviceStoreReloadGeneration
        deviceStoreReloadTask?.cancel()
        let baseURL = store.baseURL
        deviceStoreReloadTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                () -> Result<[DeviceInstance], DeviceStoreReloadFailure> in
                do {
                    return .success(try DeviceStore(baseURL: baseURL).load())
                } catch {
                    return .failure(.message(error.localizedDescription))
                }
            }.value

            guard !Task.isCancelled,
                  let self,
                  self.deviceStoreReloadGeneration == reloadGeneration,
                  self.deviceStoreMonitor?.currentGeneration == monitorGeneration else {
                return
            }
            switch result {
            case .success(let latestDevices):
                let recoveredStore = !self.storeReadable
                self.storeReadable = true
                self.devices = latestDevices
                if let selectedID = self.selectedID,
                   !latestDevices.contains(where: { $0.id == selectedID }) {
                    self.selectedID = Self.preferredDeviceID(in: latestDevices)
                }
                // `phases`, `sessions`, bridges and remote child snapshots
                // are intentionally untouched: reloading library metadata
                // must never stop or adopt a runtime.
                if recoveredStore {
                    self.error = nil
                }
            case .failure(.message(let message)):
                // Keep the last known-good device list and runtime state. A
                // transient half-written/invalid replacement is actionable,
                // but must not erase the library from the UI.
                self.storeReadable = false
                self.error = message
            }
        }
    }

    private static func preferredDeviceID(in devices: [DeviceInstance]) -> UUID? {
        let managedDevices = devices.filter { $0.configuration.imagePackage == ManagedAndroidSystem.packageID }
        return (managedDevices.isEmpty ? devices : managedDevices).max {
            ($0.lastOpenedAt ?? $0.createdAt) < ($1.lastOpenedAt ?? $1.createdAt)
        }?.id
    }

    private func startManagerStatusMonitor() {
        guard role.isManager else { return }
        instanceStatusMonitor?.cancel()
        instanceStatusMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                for device in self.devices {
                    guard let status = self.readInstanceStatus(device.id) else { continue }
                    let attemptTokenBeforeApply = self.instanceOpenAttempts[device.id]?.token
                    let statusWasAccepted = self.applyRemoteStatus(status, for: device.id)
                    guard statusWasAccepted else { continue }
                    let currentAttemptToken = self.instanceOpenAttempts[device.id]?.token
                    if InstanceOpenAttemptDecision.shouldClearAcceptedTerminal(
                        status: status,
                        statusWasAccepted: statusWasAccepted,
                        attemptTokenBeforeApply: attemptTokenBeforeApply,
                        currentAttemptToken: currentAttemptToken
                    ) {
                        self.instanceOpenAttempts[device.id] = nil
                    }
                    if InstancePublishedValuePolicy.shouldSet(
                        status.phase,
                        for: device.id,
                        in: self.phases
                    ) {
                        self.phases[device.id] = status.phase
                    }
                    let nextProgress = status.phase.isActive ? status.message : nil
                    if InstancePublishedValuePolicy.shouldSetOptional(
                        nextProgress,
                        for: device.id,
                        in: self.progress
                    ) {
                        self.progress[device.id] = nextProgress
                    }
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    /// Applies only presentation facts from a child heartbeat. The manager
    /// deliberately leaves `sessions`, `clients`, and `bridges` untouched so
    /// one process cannot adopt or control another process's runtime.
    private func applyRemoteStatus(_ status: InstanceStatusEnvelope, for id: UUID) -> Bool {
        guard role.isManager else { return false }

        let pendingIntentID = instanceStartIntents[id]?.id
        let acknowledgement = instanceStopCommandAcknowledgements[id]
        let acknowledgedIntentID = acknowledgement?.targetLifecycleIntentID
        guard InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: status.lifecycleIntentID,
            statusRuntimeEpoch: status.runtimeEpoch,
            statusStopObservationSessionEpoch: status.stopObservation?.sessionEpoch,
            statusIsTerminal: !status.phase.isActive,
            pendingIntentID: pendingIntentID,
            acknowledgedIntentID: acknowledgedIntentID,
            acknowledgedRuntimeEpoch: acknowledgement?.targetRuntimeEpoch,
            observedIntentID: instanceObservedLifecycleIntentIDs[id],
            observedRuntimeEpoch: instanceObservedRuntimeEpochs[id]
        ) else {
            // Keep the currently accepted state visible while an older child
            // (or a stale terminal heartbeat) is still writing its status.
            if InstanceHeartbeatWarningPolicy.shouldLog(
                status: status,
                previous: lastRejectedHeartbeatFingerprints[id]
            ) {
                lastRejectedHeartbeatFingerprints[id] = InstanceStatusFingerprint(status: status)
                log(id, "Ignored a heartbeat for a different lifecycle intent.", level: "warning")
            }
            return false
        }

        // An accepted heartbeat establishes a new diagnostic boundary. If
        // the same old record is rejected again after this point, it should be
        // reported once rather than being confused with the currently
        // accepted lifecycle.
        lastRejectedHeartbeatFingerprints[id] = nil

        if status.phase.isActive {
            if InstancePublishedValuePolicy.shouldSetOptional(
                nil,
                for: id,
                in: remoteStopObservations
            ) {
                remoteStopObservations[id] = nil
            }
            if let lifecycleIntentID = status.lifecycleIntentID {
                instanceObservedLifecycleIntentIDs[id] = lifecycleIntentID
                if let runtimeEpoch = status.runtimeEpoch {
                    instanceObservedRuntimeEpochs[id] = runtimeEpoch
                }
                if var pending = instanceStartIntents[id], pending.id == lifecycleIntentID {
                    pending.observedActive = true
                    instanceStartIntents[id] = pending
                }
            }
            // An active heartbeat for the matching intent is not a Stop ack;
            // keep the acknowledgement until the matching terminal heartbeat.
        } else {
            if InstancePublishedValuePolicy.shouldSetOptional(
                status.stopObservation,
                for: id,
                in: remoteStopObservations
            ) {
                remoteStopObservations[id] = status.stopObservation
            }
            let pendingMatches = pendingIntentID.map {
                status.lifecycleIntentID == $0
            } ?? false
            let observedMatches = instanceObservedLifecycleIntentIDs[id].map {
                status.lifecycleIntentID == $0
            } ?? (status.lifecycleIntentID == nil && pendingIntentID == nil)
            let observedTerminalProof: Bool = {
                guard let observedRuntimeEpoch = instanceObservedRuntimeEpochs[id],
                      status.lifecycleIntentID == nil else { return false }
                return status.runtimeEpoch == observedRuntimeEpoch
                    || status.stopObservation?.sessionEpoch == observedRuntimeEpoch
            }()
            let stopAcknowledged = acknowledgement.map { acknowledgement in
                guard status.updatedAt >= acknowledgement.issuedAt else { return false }
                if let targetIntent = acknowledgement.targetLifecycleIntentID {
                    if status.lifecycleIntentID == targetIntent { return true }
                    guard status.lifecycleIntentID == nil,
                          !status.phase.isActive,
                          let targetEpoch = acknowledgement.targetRuntimeEpoch else { return false }
                    return status.runtimeEpoch == targetEpoch
                        || status.stopObservation?.sessionEpoch == targetEpoch
                }
                if let targetEpoch = acknowledgement.targetRuntimeEpoch {
                    return status.runtimeEpoch == targetEpoch
                        || status.stopObservation?.sessionEpoch == targetEpoch
                }
                return false
            } ?? false
            // A terminal status may clear a pending intent only when its
            // lifecycle identity (or the exact legacy runtime epoch) matches.
            // In particular, a device-level active bit is never enough.
            let terminalIntent = pendingMatches || stopAcknowledged || observedTerminalProof
                || (pendingIntentID == nil && observedMatches
                    && (status.phase == .failed || status.lifecycleIntentID != nil))
            if terminalIntent {
                instanceStartIntents[id] = nil
                instanceObservedLifecycleIntentIDs[id] = nil
                instanceObservedRuntimeEpochs[id] = nil
                instanceStopCommandAcknowledgements[id] = nil
                cancelInstanceStopCommandRetry(id)
            }
        }
        guard status.phase.isActive else {
            if InstancePublishedValuePolicy.shouldSetOptional(nil, for: id, in: observations) {
                observations[id] = nil
            }
            if InstancePublishedValuePolicy.shouldSetOptional(nil, for: id, in: remoteADBSerials) {
                remoteADBSerials[id] = nil
            }
            if InstancePublishedValuePolicy.shouldSetOptional(nil, for: id, in: remoteFrameFPS) {
                remoteFrameFPS[id] = nil
            }
            return true
        }
        if InstancePublishedValuePolicy.shouldSetOptional(
            status.remoteObservation,
            for: id,
            in: observations
        ) {
            observations[id] = status.remoteObservation
        }
        let serial: String?
        if let candidate = status.adbSerial?.trimmingCharacters(in: .whitespacesAndNewlines),
           !candidate.isEmpty {
            serial = candidate
        } else {
            serial = nil
        }
        if InstancePublishedValuePolicy.shouldSetOptional(serial, for: id, in: remoteADBSerials) {
            remoteADBSerials[id] = serial
        }
        let fps = status.frameFPS.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if InstancePublishedValuePolicy.shouldSetOptional(fps, for: id, in: remoteFrameFPS) {
            remoteFrameFPS[id] = fps
        }
        return true
    }

    /// Read the heartbeat exactly as published by the child.  The manager's
    /// normal status path may synthesize `.stopped` for an old active record
    /// after its child disappears; Stop-before-runtime recovery must inspect
    /// the raw record so that stale activity is never mistaken for an actual
    /// terminal heartbeat.
    private func rawInstanceStatus(_ id: UUID) -> InstanceStatusEnvelope? {
        guard let channel = managerInstanceChannels[id] ?? existingInstanceChannel(id) else { return nil }
        managerInstanceChannels[id] = channel
        if managerInstanceBundles[id] == nil {
            managerInstanceBundles[id] = InstanceAppBundle.existingURL(storeBase: store.baseURL, instanceID: id, deviceName: device(id)?.name)
        }
        return channel.readStatus()
    }

    private func readInstanceStatus(_ id: UUID) -> InstanceStatusEnvelope? {
        guard let status = rawInstanceStatus(id) else { return nil }
        // A child writes a heartbeat every 400 ms.  A status file can survive
        // a crash or a force-quit, so never leave the manager showing a stale
        // running device after its Dock process has disappeared.
        if status.phase.isActive,
           Date().timeIntervalSince(status.updatedAt) > 1.5 {
            if !isInstanceProcessRunning(id) {
                return InstanceStatusEnvelope(
                    id: id,
                    phase: .stopped,
                    processID: nil,
                    runtimeEpoch: nil,
                    updatedAt: Date(),
                    message: nil,
                    stopObservation: status.stopObservation
                )
            }
        }
        return status
    }

    private func isInstanceProcessRunning(_ id: UUID) -> Bool {
        NSRunningApplication
            .runningApplications(withBundleIdentifier: InstanceAppBundle.bundleIdentifier(for: id))
            .contains { !$0.isTerminated }
    }

    private func existingInstanceChannel(_ id: UUID) -> InstanceControlChannel? {
        let directory = store.baseURL
            .appendingPathComponent("Instances", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nonce = object["nonce"] as? String,
              let channel = try? InstanceControlChannel(storeBase: store.baseURL, instanceID: id, nonce: nonce)
        else { return nil }
        return channel
    }

    func startInstanceIfNeeded() {
        guard case .instance(let id) = role else { return }
        // The first command poll must settle before auto-start. A manager can
        // queue Settings or Controls immediately before opening this app; the
        // old synchronous drain guaranteed those commands won over startup.
        guard instanceCommandMonitorReady else { return }
        guard !instanceAutoStartSuppressed,
              !phase(id).isActive,
              !instanceAutoStartRequested else { return }
        if instanceLifecycleIntentID == nil {
            _ = instanceLifecycleFence.beginImplicitStart()
            instanceLifecycleIntentID = instanceLifecycleFence.activeIntentID
        }
        instanceAutoStartRequested = true
        let generation = instanceLifecycleFence.generation
        guard managedSystemReady else {
            let task = Task { @MainActor [weak self] in
                var launched = false
                defer {
                    if let self,
                       self.instanceLifecycleFence.generation == generation {
                        self.instanceAutoStartTask = nil
                        if !launched {
                            self.instanceAutoStartRequested = false
                        }
                    }
                }
                for _ in 0..<300 {
                    guard let self,
                          !Task.isCancelled,
                          self.instanceLifecycleFence.acceptsDeferredLaunch(
                              generation: generation,
                              suppressed: self.instanceAutoStartSuppressed,
                              phaseIsActive: self.phase(id).isActive
                          ) else { return }
                    if self.managedSystemReady {
                        guard self.instanceLifecycleFence.acceptsDeferredLaunch(
                            generation: generation,
                            suppressed: self.instanceAutoStartSuppressed,
                            phaseIsActive: self.phase(id).isActive
                        ) else { return }
                        launched = true
                        self.startLocal(id)
                        return
                    }
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        return
                    }
                }
            }
            instanceAutoStartTask = task
            return
        }
        instanceAutoStartTask = nil
        startLocal(id)
    }

    /// Explicit Start is the only operation that clears a manual-stop fence.
    /// It also invalidates any implicit readiness waiter that may still be
    /// suspended from the first window appearance.
    private func startInstanceExplicitly(_ id: UUID, lifecycleIntentID: UUID? = nil) {
        guard case .instance = role else {
            startLocal(id)
            return
        }
        let intentID = instanceLifecycleFence.beginExplicitStart(intentID: lifecycleIntentID ?? UUID())
        instanceLifecycleIntentID = intentID
        instanceAutoStartTask?.cancel()
        instanceAutoStartTask = nil
        // Route through the same readiness-aware path as implicit startup.
        // Setting this true before the guard would wedge the child forever
        // when the first Start command arrives before package verification.
        instanceAutoStartRequested = false
        instanceAutoStartSuppressed = false
        if phase(id) == .stopping {
            deferredExplicitStarts[id] = InstanceDeferredExplicitStart(
                intentID: intentID,
                generation: instanceLifecycleFence.generation
            )
            // The old runtime owns the stopping phase. `finishStop` will
            // replay this exact intent after the old session is terminal.
            return
        }
        deferredExplicitStarts[id] = nil
        startInstanceIfNeeded()
    }

    /// Stop wins synchronously on the main actor before any runtime cleanup
    /// can suspend.  The fence remains in force after finishStop; otherwise a
    /// late `.start` or a reappearing SwiftUI scene could relaunch the guest.
    private func beginInstanceManualStop(id: UUID, issuedAt: Date = Date()) {
        guard case .instance = role else { return }
        // A later manual Stop cancels a deferred replacement Start before it
        // can be replayed after the current runtime drains.
        deferredExplicitStarts[id] = nil
        instanceLifecycleFence.markManualStop(at: issuedAt)
        instanceAutoStartTask?.cancel()
        instanceAutoStartTask = nil
        instanceAutoStartRequested = false
        instanceAutoStartSuppressed = true
    }

    private func clearInstanceLifecycleIntentAfterTerminalStart() {
        guard case .instance(let id) = role else { return }
        let ownsDeferredStart = InstanceDeferredExplicitStartPolicy.owns(
            pending: deferredExplicitStarts[id],
            activeIntentID: instanceLifecycleFence.activeIntentID,
            currentGeneration: instanceLifecycleFence.generation,
            phase: phase(id)
        )
        let shouldResume = InstanceDeferredExplicitStartPolicy.canResume(
            pending: deferredExplicitStarts[id],
            activeIntentID: instanceLifecycleFence.activeIntentID,
            currentGeneration: instanceLifecycleFence.generation,
            phase: phase(id),
            autoStartSuppressed: instanceAutoStartSuppressed
        )
        guard ownsDeferredStart else {
            deferredExplicitStarts[id] = nil
            instanceLifecycleFence.finishStop()
            instanceLifecycleIntentID = nil
            return
        }
        // A settings/controls command can intentionally suppress an automatic
        // launch after Stop A has drained. Keep Start B's exact identity alive
        // until that suppression is lifted or a newer command supersedes it.
        guard shouldResume else { return }
        instanceAutoStartTask?.cancel()
        instanceAutoStartTask = nil
        instanceAutoStartRequested = false
        instanceAutoStartSuppressed = false
        startInstanceIfNeeded()
    }

    private func startInstanceCommandMonitor() {
        guard case .instance(let id) = role else { return }
        instanceCommandMonitor?.cancel()
        instanceCommandMonitorToken = UUID()
        instanceCommandMonitorReady = false

        guard let channel = instanceChannel,
              let token = instanceCommandMonitorToken else {
            // Preserve the previous no-channel behavior: the view may still
            // start the device, but there is no command stream to monitor.
            instanceCommandPoller = nil
            instanceCommandMonitorReady = true
            return
        }

        let poller = InstanceCommandPoller(channel: channel)
        instanceCommandPoller = poller
        instanceCommandMonitor = Task { @MainActor [weak self, poller, id, token] in
            var initialPoll = true
            do {
                while !Task.isCancelled {
                    // This await is the only command-directory read. The
                    // actor serializes it off the main actor and returns an
                    // immutable, ordered batch for main-actor validation.
                    let commands = await poller.poll()
                    guard !Task.isCancelled else { return }
                    guard let self, self.instanceCommandMonitorToken == token else { return }
                    self.processInstanceCommands(commands, id: id)

                    if initialPoll {
                        initialPoll = false
                        self.instanceCommandMonitorReady = true
                        // Reproduce the former synchronous-drain ordering:
                        // only after the initial batch has been applied may
                        // the view request its normal auto-start.
                        self.startInstanceIfNeeded()
                    }

                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Cancellation is expected when the monitor is replaced or
                // the instance app is torn down. A late poll result is fenced
                // by the token and is never applied to model state.
            } catch {
                // The monitor currently only awaits cancellation-aware
                // sleeps, but keep the task non-throwing if that wait gains
                // another failure mode later.
            }
        }
    }

    private func processInstanceCommands(_ commands: [InstanceCommandEnvelope], id: UUID) {
        for command in commands {
            let startupStop = command.command == .stop
                && command.runtimeEpoch == nil
                && command.lifecycleIntentID != nil
            if command.command == .stop,
               let lifecycleIntentID = command.lifecycleIntentID {
                let accepted = startupStop
                    ? instanceLifecycleFence.acceptsPreRuntimeStopCommand(
                        intentID: lifecycleIntentID,
                        issuedAt: command.issuedAt
                    )
                    : instanceLifecycleFence.acceptsStopCommand(intentID: lifecycleIntentID)
                guard accepted else {
                    log(id, "Ignored a Stop command for a different startup intent.", level: "warning")
                    continue
                }
            }
            if command.command.requiresRuntimeEpoch {
                guard startupStop
                    || (command.runtimeEpoch.flatMap { self.sessions[id]?.epoch == $0 } == true) else {
                    let epoch = command.runtimeEpoch?.uuidString ?? "missing"
                    self.log(id, "Ignored stale instance command for runtime epoch \(epoch).", level: "warning")
                    continue
                }
            } else if let commandEpoch = command.runtimeEpoch,
                      self.sessions[id]?.epoch != commandEpoch {
                self.log(id, "Ignored stale instance command for runtime epoch \(commandEpoch.uuidString).", level: "warning")
                continue
            }
            switch command.command {
            case .start:
                guard instanceLifecycleFence.acceptsStartCommand(issuedAt: command.issuedAt) else {
                    log(id, "Ignored a late start command issued before the manual Stop fence.", level: "warning")
                    continue
                }
                startInstanceExplicitly(id, lifecycleIntentID: command.lifecycleIntentID)
            case .stop:
                stopLocal(id, issuedAt: command.issuedAt)
            case .pause:
                pauseLocal(id)
            case .resume:
                resumeLocal(id)
            case .open:
                NSApp.activate(ignoringOtherApps: true)
            case .controls:
                instanceAutoStartSuppressed = true
                pendingInstanceControlsID = id
                NSApp.activate(ignoringOtherApps: true)
            case .settings:
                instanceAutoStartSuppressed = true
                pendingInstanceSettingsID = id
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    private func startInstanceStatusPublisher() {
        guard case .instance(let id) = role else { return }
        instanceStatusMonitor?.cancel()
        instanceStatusMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.instanceStatusWriter != nil else { return }
                self.publishInstanceStatus(id: id)
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    /// Construct the heartbeat while isolated to the main actor.  The
    /// resulting value is immutable and handed to the writer immediately;
    /// no AppModel state is read from its background queue.
    private func instanceStatus(id: UUID) -> InstanceStatusEnvelope {
        // While a replacement explicit Start is waiting for the previous
        // Stop to finish, keep its lifecycle identity out of a terminal
        // heartbeat. Publishing `.stopped` with Start B's identity would let
        // the manager retire B before the deferred launch begins.
        let publishedLifecycleIntentID: UUID? = {
            if phase(id) == .stopped, deferredExplicitStarts[id] != nil {
                return nil
            }
            return instanceLifecycleIntentID
        }()
        return InstanceStatusEnvelope(
            id: id,
            phase: phase(id),
            processID: sessions[id].map(\.processID),
            runtimeEpoch: sessions[id]?.epoch,
            updatedAt: Date(),
            message: progress[id],
            lifecycleIntentID: publishedLifecycleIntentID,
            remoteObservation: observations[id],
            adbSerial: sessions[id]?.adbSerial,
            frameFPS: bridges[id]?.fps,
            stopObservation: lastStopObservations[id]
        )
    }

    @discardableResult
    private func publishInstanceStatus(id: UUID) -> UInt64? {
        guard case .instance(let ownedID) = role, ownedID == id,
              let writer = instanceStatusWriter else { return nil }
        return writer.enqueue(instanceStatus(id: id))
    }

    /// Used after a stop transition so the `.stopped` heartbeat is committed
    /// before an orderly child termination returns to the app delegate.
    private func flushInstanceStatus(id: UUID) async {
        guard case .instance(let ownedID) = role, ownedID == id,
              let writer = instanceStatusWriter else { return }
        await writer.flush(instanceStatus(id: id))
    }

    /// Copy the runtime's actual termination observation while the exact
    /// session is still known. A missing runtime observation is deliberately
    /// represented by nil rather than synthesized from `isRunning == false`;
    /// the latter cannot prove that the child was waited/reaped.
    private func makeStopObservation(
        id: UUID,
        session: RuntimeSession,
        source: InstanceStopObservation.Source
    ) -> InstanceStopObservation? {
        guard let binding = runtime.lastProcessTerminationObservations[id],
              binding.sessionEpoch == session.epoch,
              binding.observation.processID == session.processID,
              let mode = InstanceStopObservation.TerminationMode(rawValue: binding.observation.mode.rawValue),
              let reason = InstanceStopObservation.TerminationReason(rawValue: binding.observation.reason.rawValue) else {
            return nil
        }
        let observation = binding.observation
        return InstanceStopObservation(
            sessionEpoch: session.epoch,
            processID: session.processID,
            exitStatus: observation.status,
            observedAt: observation.observedAt,
            source: source,
            waitedForExit: observation.waitedForExit,
            terminationMode: mode,
            terminationReason: reason
        )
    }

    private func cancelInstanceStopCommandRetry(_ id: UUID) {
        instanceStopCommandRetries[id] = nil
        instanceStopCommandRetryTasks[id]?.cancel()
        instanceStopCommandRetryTasks[id] = nil
        instancePendingStartCancellationTasks[id]?.cancel()
        instancePendingStartCancellationTasks[id] = nil
        instancePendingStartCancellationTokens[id] = nil
    }

    private func finishInstanceStopCommandRetry(_ id: UUID, token: UUID) {
        guard instanceStopCommandRetries[id]?.token == token else { return }
        cancelInstanceStopCommandRetry(id)
    }

    private func scheduleInstanceStopCommandRetry(
        id: UUID,
        token: UUID,
        attempt: Int
    ) {
        guard instanceStopCommandRetries[id]?.token == token else { return }
        instanceStopCommandRetryTasks[id]?.cancel()
        instanceStopCommandRetryTasks[id] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.instanceStopCommandRetries[id]?.token == token else { return }
            self.instanceStopCommandRetryTasks[id] = nil
            self.sendInstanceCommand(.stop, id: id, attempt: attempt + 1, stopRetryToken: token)
        }
    }

    /// Start the normal epoch/intent-bound Stop path.  This helper is also
    /// the fail-closed fallback for a pre-runtime ownership scan: an error or
    /// a detected engine must leave the pending intent in place and continue
    /// through the existing fenced command handling.
    private func beginInstanceStopRetry(
        _ id: UUID,
        issuedAt: Date,
        statusOverride: InstanceStatusEnvelope? = nil
    ) {
        let token = UUID()
        let status = statusOverride ?? rawInstanceStatus(id) ?? readInstanceStatus(id)
        let targetLifecycleIntentID = instanceStartIntents[id]?.id ?? status?.lifecycleIntentID
        let targetRuntimeEpoch: UUID? = {
            guard targetLifecycleIntentID == nil,
                  let status,
                  status.phase.isActive,
                  Date().timeIntervalSince(status.updatedAt) <= 1.5 else { return nil }
            // Legacy child builds have no lifecycle intent field. Bind the
            // Stop to the current runtime epoch at the moment the command is
            // issued; a later replacement must not inherit it.
            return status.runtimeEpoch
        }()
        instanceStopCommandRetries[id] = InstanceStopCommandRetry(
            token: token,
            issuedAt: issuedAt,
            targetLifecycleIntentID: targetLifecycleIntentID,
            targetRuntimeEpoch: targetRuntimeEpoch
        )
        sendInstanceCommand(.stop, id: id, stopRetryToken: token)
    }

    private func clearPendingStartCancellation(
        _ id: UUID,
        token: UUID
    ) -> Bool {
        guard instancePendingStartCancellationTokens[id] == token else { return false }
        instancePendingStartCancellationTokens[id] = nil
        instancePendingStartCancellationTasks[id] = nil
        return true
    }

    private func pendingStartCancellationContextMatches(
        id: UUID,
        cancellationToken: UUID,
        pendingIntentID: UUID,
        openAttemptToken: UUID?
    ) -> Bool {
        // This is an ownership identity check, not an eligibility check. An
        // active heartbeat may arrive while the AVD scan is suspended and
        // legitimately move the child from stopping to running. The strict
        // stopped/unobserved policy remains in stillOwnsPendingStartCancellation;
        // keeping the phase gate here would drop the same Stop owner and leave
        // the newer active child without the ordinary fenced retry path.
        instancePendingStartCancellationTokens[id] == cancellationToken
            && instanceStartIntents[id]?.id == pendingIntentID
            && instanceOpenAttempts[id]?.token == openAttemptToken
            && sessions[id] == nil
            && device(id) != nil
    }

    /// Validate the exact manager-side state again after the process scan
    /// suspends.  The scan proves that no generated AVD engine existed at one
    /// instant; these local fences prove that the Stop still owns the same
    /// pending start when the result returns to the actor.
    private func stillOwnsPendingStartCancellation(
        id: UUID,
        cancellationToken: UUID,
        pendingIntentID: UUID,
        openAttemptToken: UUID?,
        rawStatus: InstanceStatusEnvelope?
    ) -> Bool {
        guard pendingStartCancellationContextMatches(
                  id: id,
                  cancellationToken: cancellationToken,
                  pendingIntentID: pendingIntentID,
                  openAttemptToken: openAttemptToken
              ),
              let rawStatus,
              InstancePendingStartCancellationPolicy.shouldCancel(
                  pendingIntent: instanceStartIntents[id],
                  statusPhase: rawStatus.phase,
                  statusRuntimeEpoch: rawStatus.runtimeEpoch,
                  statusLifecycleIntentID: rawStatus.lifecycleIntentID,
                  childIsRunning: false
              ),
              !isInstanceProcessRunning(id),
              device(id) != nil else {
            return false
        }
        return true
    }

    /// Retire a manager Start that never reached a child runtime.  The Stop
    /// tombstone is written before the in-memory intent is cleared so a child
    /// that is still between LaunchServices and its first heartbeat observes
    /// the same lifecycle ordering.  If the channel cannot be updated, keep
    /// the pending state and let the normal epoch-bound Stop retry handle it.
    private func cancelPendingStartBeforeRuntime(
        _ id: UUID,
        pendingIntent: InstanceStartIntentRecord,
        issuedAt: Date,
        status: InstanceStatusEnvelope
    ) -> Bool {
        guard let channel = managerInstanceChannels[id] ?? existingInstanceChannel(id) else {
            // Without the authenticated channel there is no way to fence a
            // child that may still finish launching. Keep the pending state so
            // the normal Stop retry path remains responsible for recovery.
            return false
        }
        do {
            try channel.write(
                .stop,
                issuedAt: issuedAt,
                runtimeEpoch: nil,
                lifecycleIntentID: pendingIntent.id
            )
            managerInstanceChannels[id] = channel
        } catch {
            report(error, id: id)
            return false
        }

        instanceOpenAttempts[id] = nil
        instanceStartIntents[id] = nil
        instanceObservedLifecycleIntentIDs[id] = nil
        instanceObservedRuntimeEpochs[id] = nil
        instanceStopCommandAcknowledgements[id] = nil
        cancelInstanceStopCommandRetry(id)
        remoteStopObservations[id] = status.stopObservation
        observations[id] = nil
        remoteADBSerials[id] = nil
        remoteFrameFPS[id] = nil
        phases[id] = .stopped
        progress[id] = nil
        log(id, "Cancelled a pending Android start after Stop won before a runtime was created.")
        return true
    }

    private func beginInstanceStopCommand(_ id: UUID, issuedAt: Date = Date()) {
        cancelInstanceStopCommandRetry(id)
        instanceStopCommandAcknowledgements[id] = nil
        let rawStatus = rawInstanceStatus(id)
        guard let pendingIntent = instanceStartIntents[id],
              let rawStatus,
              InstancePendingStartCancellationPolicy.shouldCancel(
                  pendingIntent: pendingIntent,
                  statusPhase: rawStatus.phase,
                  statusRuntimeEpoch: rawStatus.runtimeEpoch,
                  statusLifecycleIntentID: rawStatus.lifecycleIntentID,
                  childIsRunning: isInstanceProcessRunning(id)
              ),
              let device = device(id) else {
            beginInstanceStopRetry(id, issuedAt: issuedAt)
            return
        }
        let cancellationToken = UUID()
        let pendingIntentID = pendingIntent.id
        let openAttemptToken = instanceOpenAttempts[id]?.token
        instancePendingStartCancellationTokens[id] = cancellationToken
        instancePendingStartCancellationTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let ownership = try await self.runtime.checkAVDOwnership(for: device)
                guard !Task.isCancelled,
                      self.instancePendingStartCancellationTokens[id] == cancellationToken else { return }

                switch ownership {
                case .conflict(let processID):
                    guard self.pendingStartCancellationContextMatches(
                        id: id,
                        cancellationToken: cancellationToken,
                        pendingIntentID: pendingIntentID,
                        openAttemptToken: openAttemptToken
                    ) else {
                        _ = self.clearPendingStartCancellation(id, token: cancellationToken)
                        return
                    }
                    guard self.clearPendingStartCancellation(id, token: cancellationToken) else { return }
                    self.log(id, "A pending Stop found Android process " + String(processID) + " for this generated AVD; keeping the start intent fenced.", level: "warning")
                    self.beginInstanceStopRetry(id, issuedAt: issuedAt)
                case .absent:
                    let latestStatus = self.rawInstanceStatus(id)
                    let contextStillOwned = self.pendingStartCancellationContextMatches(
                        id: id,
                        cancellationToken: cancellationToken,
                        pendingIntentID: pendingIntentID,
                        openAttemptToken: openAttemptToken
                    )
                    let canCancel = contextStillOwned && self.stillOwnsPendingStartCancellation(
                        id: id,
                        cancellationToken: cancellationToken,
                        pendingIntentID: pendingIntentID,
                        openAttemptToken: openAttemptToken,
                        rawStatus: latestStatus
                    )
                    guard self.clearPendingStartCancellation(id, token: cancellationToken) else { return }
                    if canCancel,
                       let latestStatus,
                       let latestPendingIntent = self.instanceStartIntents[id],
                       latestPendingIntent.id == pendingIntentID {
                        guard self.cancelPendingStartBeforeRuntime(
                            id,
                            pendingIntent: latestPendingIntent,
                            issuedAt: issuedAt,
                            status: latestStatus
                        ) else {
                            self.beginInstanceStopRetry(id, issuedAt: issuedAt)
                            return
                        }
                    } else if contextStillOwned {
                        // The AVD scan was clean, but another local state
                        // transition appeared while it was suspended. Keep
                        // the same Stop owner and let the ordinary fenced
                        // retry bind to the now-current status.
                        self.beginInstanceStopRetry(id, issuedAt: issuedAt)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let contextStillOwned = self.pendingStartCancellationContextMatches(
                    id: id,
                    cancellationToken: cancellationToken,
                    pendingIntentID: pendingIntentID,
                    openAttemptToken: openAttemptToken
                )
                guard self.clearPendingStartCancellation(id, token: cancellationToken) else { return }
                guard contextStillOwned else { return }
                self.report(error, id: id)
                self.beginInstanceStopRetry(id, issuedAt: issuedAt)
            }
        }
    }

    private func sendInstanceCommand(
        _ command: InstanceCommand,
        id: UUID,
        attempt: Int = 0,
        stopRetryToken: UUID? = nil,
        lifecycleIntentID: UUID? = nil
    ) {
        guard let device = device(id) else {
            if let stopRetryToken { finishInstanceStopCommandRetry(id, token: stopRetryToken) }
            return
        }
        if command == .stop {
            guard let stopRetryToken,
                  instanceStopCommandRetries[id]?.token == stopRetryToken else { return }
        } else if stopRetryToken != nil {
            return
        }
        do {
            let channel = try instanceChannel(for: device)
            let status = channel.readStatus()
            let statusIsFresh = status.map { Date().timeIntervalSince($0.updatedAt) <= 1.5 } ?? false
            let runtimeEpoch = statusIsFresh ? status?.runtimeEpoch : nil

            if command == .stop {
                guard let stopRetryToken,
                      let retry = instanceStopCommandRetries[id],
                      retry.token == stopRetryToken else { return }
                if statusIsFresh, status?.phase.isActive == false {
                    let pendingStartupStop = retry.targetLifecycleIntentID != nil
                        && instanceStartIntents[id]?.id == retry.targetLifecycleIntentID
                        && instanceStartIntents[id]?.observedActive != true
                    if !pendingStartupStop {
                        finishInstanceStopCommandRetry(id, token: stopRetryToken)
                        return
                    }
                }
                let observedLifecycleIntentID = statusIsFresh ? status?.lifecycleIntentID : nil
                let observedEpoch = statusIsFresh ? status?.runtimeEpoch : nil
                let targetLifecycleIntentID: UUID?
                if let target = retry.targetLifecycleIntentID {
                    if let observedLifecycleIntentID, observedLifecycleIntentID != target {
                        guard attempt < 20 else {
                            finishInstanceStopCommandRetry(id, token: stopRetryToken)
                            log(id, "Discarded a delayed stop command after the lifecycle intent changed.", level: "warning")
                            return
                        }
                        // The child may still be draining the older heartbeat.
                        // Keep the stop bound to its original intent and wait
                        // for that exact identity; never retarget it to the
                        // replacement just because it is currently active.
                        scheduleInstanceStopCommandRetry(id: id, token: stopRetryToken, attempt: attempt)
                        return
                    }
                    // A legacy child may have a live runtime epoch but no
                    // lifecycle field. The epoch is the safe identity in
                    // that case; retaining the manager-only intent would
                    // make the legacy child reject an otherwise valid Stop.
                    targetLifecycleIntentID = observedLifecycleIntentID == nil && observedEpoch != nil ? nil : target
                } else {
                    if let observedLifecycleIntentID {
                        instanceStopCommandRetries[id]?.targetLifecycleIntentID = observedLifecycleIntentID
                        targetLifecycleIntentID = observedLifecycleIntentID
                    } else {
                        if let targetRuntimeEpoch = retry.targetRuntimeEpoch {
                            guard observedEpoch == targetRuntimeEpoch else {
                                if statusIsFresh, observedEpoch != nil {
                                    finishInstanceStopCommandRetry(id, token: stopRetryToken)
                                    log(id, "Discarded a delayed stop command after the runtime session changed.", level: "warning")
                                } else {
                                    scheduleInstanceStopCommandRetry(id: id, token: stopRetryToken, attempt: attempt)
                                }
                                return
                            }
                        } else {
                            // Without either lifecycle identity or an epoch
                            // captured before Stop, a newer heartbeat may be
                            // a replacement runtime. Wait for a safe fence;
                            // never retarget it merely because it is current.
                            guard statusIsFresh,
                                  let status,
                                  status.updatedAt <= retry.issuedAt,
                                  observedEpoch != nil else {
                                scheduleInstanceStopCommandRetry(id: id, token: stopRetryToken, attempt: attempt)
                                return
                            }
                            instanceStopCommandRetries[id]?.targetRuntimeEpoch = observedEpoch
                        }
                        guard observedEpoch != nil else {
                            scheduleInstanceStopCommandRetry(id: id, token: stopRetryToken, attempt: attempt)
                            return
                        }
                        targetLifecycleIntentID = nil
                    }
                }
                if let targetRuntimeEpoch = retry.targetRuntimeEpoch,
                   let observedEpoch,
                   targetRuntimeEpoch != observedEpoch {
                    finishInstanceStopCommandRetry(id, token: stopRetryToken)
                    log(id, "Discarded a delayed stop command after the runtime session changed.", level: "warning")
                    return
                }
                if retry.targetRuntimeEpoch != nil,
                   observedEpoch == nil,
                   targetLifecycleIntentID == nil {
                    scheduleInstanceStopCommandRetry(id: id, token: stopRetryToken, attempt: attempt)
                    return
                }
                if let observedEpoch {
                    instanceStopCommandRetries[id]?.targetRuntimeEpoch = observedEpoch
                }
                let acknowledgedRuntimeEpoch = retry.targetRuntimeEpoch ?? observedEpoch
                try channel.write(
                    command,
                    issuedAt: retry.issuedAt,
                    runtimeEpoch: observedEpoch,
                    lifecycleIntentID: targetLifecycleIntentID
                )
                instanceStopCommandAcknowledgements[id] = InstanceStopCommandAcknowledgement(
                    issuedAt: retry.issuedAt,
                    targetLifecycleIntentID: targetLifecycleIntentID,
                    targetRuntimeEpoch: acknowledgedRuntimeEpoch
                )
                finishInstanceStopCommandRetry(id, token: stopRetryToken)
                return
            }

            if command.requiresRuntimeEpoch && runtimeEpoch == nil {
                guard attempt < 20 else {
                    report(OrbitError.message("The device has not published a live runtime session; the \(command.rawValue) command was discarded."), id: id)
                    return
                }
                // The child may still be launching and has not published its
                // session epoch yet. Retry briefly instead of writing an
                // unscoped stop/pause/resume that a later session could run.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    self?.sendInstanceCommand(command, id: id, attempt: attempt + 1)
                }
                return
            }
            try channel.write(command, runtimeEpoch: runtimeEpoch, lifecycleIntentID: lifecycleIntentID)
        } catch {
            if command == .stop, let stopRetryToken {
                scheduleInstanceStopCommandRetry(id: id, token: stopRetryToken, attempt: attempt)
            }
            report(error, id: id)
        }
    }

    /// The manager has no Android session or display of its own. Device
    /// settings therefore open in the per-instance process, alongside the
    /// Android window that owns the live runtime. The command can safely be
    /// queued before the child finishes launching.
    func openDeviceSettings(_ id: UUID) {
        guard role.isManager else {
            pendingInstanceSettingsID = id
            return
        }
        guard openInstance(id) else { return }
        // Generate/sign the child bundle once, then queue the command through
        // the channel that openInstance just established. Sending first would
        // call instanceBundle(for:) and make a second bundle while
        // LaunchServices is still registering the first one.
        sendInstanceCommand(.settings, id: id)
    }

    func controlsWorkspace(_ id: UUID) -> ControlsEditorWorkspace {
        if let workspace = controlsWorkspaces[id] { return workspace }
        let workspace = ControlsEditorWorkspace(deviceID: id, baseURL: store.baseURL)
        if let configuration = device(id)?.configuration {
            workspace.store.seedLegacyMappings(configuration.keyMappings, enabled: configuration.keyMappingEnabled)
        }
        controlsWorkspaces[id] = workspace
        return workspace
    }

    func openControlsEditor(_ id: UUID) {
        guard role.isManager else {
            pendingInstanceControlsID = id
            return
        }
        guard openInstance(id) else { return }
        sendInstanceCommand(.controls, id: id)
    }

    func applyControlsProfile(_ profile: HostControlProfile, to id: UUID) {
        guard var device = device(id) else {
            error = "This device was removed. The control profile is still saved on this Mac."
            return
        }
        device.configuration.keyMappings = profile.legacyKeyMappings
        do {
            try saveDevice(device)
            if var active = activeConfigurations[id] {
                active.keyMappings = profile.legacyKeyMappings
                activeConfigurations[id] = active
            }
        } catch {
            self.error = "The profile was saved, but device controls could not be updated: \(error.localizedDescription)"
        }
    }

    /// A child app's global Library/New Device commands belong to the
    /// manager. Keep the child Dock window focused while routing those
    /// commands back to the validated manager bundle.
    func openManagerApp() {
        guard role.isManager else {
            guard let manager = InstanceAppBundle.managerBundleURL else {
                error = "Could not find the MeoMeoPlayer manager app. Repair the installation to open the device library."
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.hides = false
            // The child and manager must resolve the same device store when
            // this command launches a fresh manager process. Pass only the
            // store binding; do not inherit the caller's full environment.
            configuration.environment = ["ORBIT_DATA_DIR": store.baseURL.standardizedFileURL.path]
            NSWorkspace.shared.openApplication(at: manager, configuration: configuration) { [weak self] _, error in
                guard let error else { return }
                Task { @MainActor in
                    self?.error = "Could not open MeoMeoPlayer: \(error.localizedDescription)"
                }
            }
            return
        }
    }

    private func instanceBundle(for device: DeviceInstance) throws -> (url: URL, channel: InstanceControlChannel) {
        // Always pass through make. It is a no-op for a live child, while a
        // stopped child is refreshed from the current manager executable and
        // re-signed after a manager update.
        let generated = try InstanceAppBundle.make(device: device, storeBase: store.baseURL)
        managerInstanceChannels[device.id] = generated.channel
        managerInstanceBundles[device.id] = generated.url
        return generated
    }

    private func instanceChannel(for device: DeviceInstance) throws -> InstanceControlChannel {
        if let channel = managerInstanceChannels[device.id] { return channel }
        let generated = try InstanceAppBundle.make(device: device, storeBase: store.baseURL)
        managerInstanceChannels[device.id] = generated.channel
        managerInstanceBundles[device.id] = generated.url
        return generated.channel
    }

    private func bundledGuestResource(_ name: String, extension suffix: String) -> URL? {
        if let url = InstanceAppBundle.resourceURL(forResource: name, withExtension: suffix, subdirectory: "OrbitAppResources") {
            return url
        }
        return InstanceAppBundle.swiftPackageResourceURL(
            forResource: name,
            withExtension: suffix,
            subdirectory: "Resources"
        )
    }

    /// Resolve the display watcher only from the signed app resource tree and
    /// bind the helper to the adjacent build receipt. The receipt's source
    /// inventory digest is provenance metadata; the host verifies that it is
    /// present and well formed but never treats an end-user checkout as a
    /// trusted source of runtime code.
    private func bundledDisplayWatcherResource() throws -> URL {
        guard let helperURL = bundledGuestResource("MeoMeoDisplayWatcher", extension: "jar"),
              let receiptURL = bundledGuestResource("MeoMeoDisplayWatcherBuild", extension: "json") else {
            throw OrbitError.message(
                "The Android display watcher is missing from this MeoMeoPlayer build. Reinstall the signed app before starting Android."
            )
        }

        let fileManager = FileManager.default
        func regularFileData(_ url: URL, field: String, maximumBytes: Int) throws -> Data {
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            } catch {
                throw OrbitError.message("The bundled display watcher \(field) could not be inspected.")
            }
            guard values.isRegularFile == true, values.isSymbolicLink == false else {
                throw OrbitError.message("The bundled display watcher \(field) is not a regular non-symlink file.")
            }
            guard let fileSize = values.fileSize,
                  fileSize >= 0,
                  fileSize <= Int64(maximumBytes) else {
                throw OrbitError.message("The bundled display watcher \(field) exceeds its safety bound.")
            }
            guard fileManager.fileExists(atPath: url.path) else {
                throw OrbitError.message("The bundled display watcher \(field) is missing.")
            }
            do {
                return try Data(contentsOf: url, options: [.mappedIfSafe])
            } catch {
                throw OrbitError.message("The bundled display watcher \(field) could not be read.")
            }
        }

        let helperData = try regularFileData(helperURL, field: "JAR", maximumBytes: 1 * 1_048_576)
        let receiptData = try regularFileData(receiptURL, field: "build receipt", maximumBytes: 256 * 1_024)
        let receipt: DisplayWatcherBuildReceipt
        do {
            receipt = try JSONDecoder().decode(DisplayWatcherBuildReceipt.self, from: receiptData)
        } catch {
            throw OrbitError.message("The bundled display watcher build receipt is invalid.")
        }

        guard receipt.schema == "meomeoplayer.display-watcher-build.v1",
              receipt.jarName == helperURL.lastPathComponent,
              receipt.jarBytes == helperData.count,
              Self.isDisplayWatcherDigest(receipt.jarSHA256),
              Self.isDisplayWatcherDigest(receipt.sourceFileInventorySHA256) else {
            throw OrbitError.message("The bundled display watcher build receipt does not describe this helper.")
        }
        let actualHash = SHA256.hash(data: helperData).map { String(format: "%02x", $0) }.joined()
        guard actualHash.caseInsensitiveCompare(receipt.jarSHA256) == .orderedSame else {
            throw OrbitError.message("The bundled display watcher JAR failed its build receipt hash check.")
        }
        return helperURL
    }

    private static func isDisplayWatcherDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy(\.isHexDigit)
    }

    private func displayWatcherClient(
        sdk: SDKInstallation,
        session: RuntimeSession,
        bootID: String
    ) -> ADBClient {
        ADBClient(
            adb: sdk.adb,
            serial: session.adbSerial,
            runner: ProcessRunnerADBAdapter(timeout: 5),
            sessionFence: MemorySessionFence(runtimeSession: session, bootID: bootID, configRevision: 1),
            serverPort: session.adbServerPort
        )
    }

    private func isCurrentDisplayWatcherSession(_ id: UUID, session: RuntimeSession) -> Bool {
        sessions[id]?.epoch == session.epoch
            && runtime.activeSessions[id]?.epoch == session.epoch
    }

    private func removeDisplayWatcherPresentationObserver(_ id: UUID) {
        displayWatcherPresentationWaits.removeValue(forKey: id)
        guard let registration = displayWatcherPresentationObservers.removeValue(forKey: id) else {
            return
        }
        registration.bridge.removeGuestDisplayPresentationChangeObserver(registration.token)
    }

    private func cancelDisplayWatcherAutomaticRetry(_ id: UUID) {
        displayWatcherAutomaticRetryTasks.removeValue(forKey: id)?.cancel()
        displayWatcherAutomaticRetryTokens.removeValue(forKey: id)
    }

    private func clearDisplayWatcherAutomaticRetry(_ id: UUID) {
        cancelDisplayWatcherAutomaticRetry(id)
        displayWatcherAutomaticRetryEpochs.removeValue(forKey: id)
    }

    private func finishDisplayWatcherAutomaticRetry(_ id: UUID, taskToken: UUID) {
        guard DisplayWatcherRecoveryPolicy.ownsAutomaticRetryTask(
            currentToken: displayWatcherAutomaticRetryTokens[id],
            taskToken: taskToken
        ) else { return }
        displayWatcherAutomaticRetryTokens[id] = nil
        displayWatcherAutomaticRetryTasks[id] = nil
    }

    /// Schedule one short, session-fenced retry after a live watcher failure.
    /// The alert and progress remain owned by the failure until the existing
    /// fresh-frame observer proves that the presentation path recovered.
    private func scheduleDisplayWatcherAutomaticRetry(
        _ id: UUID,
        sessionEpoch: UUID
    ) {
        guard DisplayWatcherRecoveryPolicy.shouldScheduleAutomaticRetry(
            isRunning: phase(id) == .running,
            needsRestart: displayWatcherNeedsRestart.contains(id),
            sessionEpoch: sessionEpoch,
            attemptedEpoch: displayWatcherAutomaticRetryEpochs[id],
            retryTaskExists: displayWatcherAutomaticRetryTasks[id] != nil
        ) else { return }

        let taskToken = UUID()
        displayWatcherAutomaticRetryTokens[id] = taskToken
        let task = Task { @MainActor [weak self] in
            defer {
                self?.finishDisplayWatcherAutomaticRetry(
                    id,
                    taskToken: taskToken
                )
            }
            do {
                try await Task.sleep(
                    for: .milliseconds(DisplayWatcherRecoveryPolicy.automaticRetryDelayMilliseconds)
                )
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.sessions[id]?.epoch == sessionEpoch,
                  self.runtime.activeSessions[id]?.epoch == sessionEpoch,
                  self.phase(id) == .running,
                  self.pauseOperationTokens[id] == nil,
                  self.displayReconnectTasks[id] == nil,
                  self.displayWatcherNeedsRestart.contains(id) else {
                return
            }
            guard DisplayWatcherRecoveryPolicy.shouldStartAutomaticRetry(
                isRunning: self.phase(id) == .running,
                needsRestart: self.displayWatcherNeedsRestart.contains(id),
                sessionEpoch: sessionEpoch,
                attemptedEpoch: self.displayWatcherAutomaticRetryEpochs[id],
                currentToken: self.displayWatcherAutomaticRetryTokens[id],
                taskToken: taskToken
            ) else {
                return
            }
            guard self.reconnectDisplay(id, automaticRetry: true) else {
                return
            }
            // Commit the per-epoch limit only after reconnectDisplay accepted
            // and installed the reconnect task. A canceled sleep above never
            // reaches this point and remains eligible for a later failure.
            self.displayWatcherAutomaticRetryEpochs[id] = sessionEpoch
        }
        displayWatcherAutomaticRetryTasks[id] = task
    }

    /// Install one readiness observer for the current bridge. The bridge
    /// invokes presentation observers before publishing the new transform, so
    /// `newTransform != nil` is the precise event that proves a fresh native
    /// frame crossed the host request fence. Watcher state alone is not enough.
    private func installDisplayWatcherPresentationObserver(
        _ id: UUID,
        bridge: DisplayBridge,
        session: RuntimeSession
    ) {
        removeDisplayWatcherPresentationObserver(id)
        let expectedBridgeGeneration = bridge.sessionGeneration
        let expectedSessionEpoch = session.epoch
        let token = bridge.addGuestDisplayPresentationChangeObserver { [weak self, weak bridge] _, newTransform in
            guard let self, let bridge, newTransform != nil else { return }
            guard let wait = self.displayWatcherPresentationWaits[id],
                  wait.bridge === bridge,
                  wait.sessionEpoch == expectedSessionEpoch else { return }
            guard self.bridges[id] === bridge,
                  bridge.sessionGeneration == expectedBridgeGeneration,
                  self.displayWatcherEpochs[id] == expectedSessionEpoch,
                  self.isCurrentDisplayWatcherSession(id, session: session) else { return }
            self.displayWatcherPresentationWaits.removeValue(forKey: id)
            // A fresh frame proves recovery and cancels only the pending task.
            // If the retry was accepted, its epoch marker remains; if the
            // task was still sleeping, no marker was committed and a later
            // failure may still use the one retry for this runtime epoch.
            self.cancelDisplayWatcherAutomaticRetry(id)
            self.clearDisplayWatcherIssue(id)
            if self.progress[id] == wait.message {
                self.progress[id] = nil
            }
        }
        displayWatcherPresentationObservers[id] = (bridge: bridge, token: token)
    }

    /// Mark that a completed lifecycle transition is waiting for a native
    /// frame. The watcher state is already valid when this is called; a
    /// non-nil orientation error therefore means the watcher is unavailable,
    /// not that a frame is merely late. `replaceCurrentProgress` is used only
    /// by transition completion paths, while live watcher callbacks preserve
    /// an unrelated operation's progress string.
    @discardableResult
    private func markDisplayWatcherPresentationWait(
        _ id: UUID,
        bridge: DisplayBridge,
        replaceCurrentProgress: Bool
    ) -> Bool {
        guard bridges[id] === bridge,
              bridge.requiresGuestDisplayOrientation,
              bridge.guestDisplayOrientationError == nil,
              bridge.presentationTransform == nil,
              let session = sessions[id],
              isCurrentDisplayWatcherSession(id, session: session) else {
            displayWatcherPresentationWaits.removeValue(forKey: id)
            return false
        }
        let wait = DisplayWatcherPresentationWait(
            bridge: bridge,
            sessionEpoch: session.epoch,
            message: Self.displayWatcherPresentationWaitMessage
        )
        displayWatcherPresentationWaits[id] = wait
        if replaceCurrentProgress
            || progress[id] == nil
            || progress[id] == wait.message
            || progress[id]?.hasPrefix("Display orientation") == true {
            progress[id] = wait.message
        }
        return true
    }

    /// Complete a lifecycle transition's progress only after its display
    /// recovery boundary is ready. Callers are transition owners, so an
    /// already-ready bridge clears the ordinary operation message as well;
    /// the pending-frame branch replaces it with the explicitly owned wait
    /// message. Live watcher callbacks use `markDisplayWatcherPresentationWait`
    /// directly and therefore never clear an unrelated operation's progress.
    private func clearDisplayWatcherRecoveryIfReady(_ id: UUID, bridge: DisplayBridge) {
        guard bridges[id] === bridge else { return }
        guard bridge.requiresGuestDisplayOrientation else {
            displayWatcherPresentationWaits.removeValue(forKey: id)
            clearDisplayWatcherIssue(id)
            progress[id] = nil
            return
        }
        guard bridge.guestDisplayOrientationAvailable && bridge.presentationTransform != nil else {
            // A valid watcher state with no orientation error is a pending
            // fresh-frame wait. An unavailable state keeps its explicit
            // recovery progress and issue instead of being relabeled as a
            // normal display wait.
            _ = markDisplayWatcherPresentationWait(id, bridge: bridge, replaceCurrentProgress: true)
            return
        }
        displayWatcherPresentationWaits.removeValue(forKey: id)
        clearDisplayWatcherIssue(id)
        progress[id] = nil
    }

    private func clearDisplayWatcherRecoveryIfReady(_ id: UUID) {
        guard let bridge = bridges[id] else {
            displayWatcherPresentationWaits.removeValue(forKey: id)
            clearDisplayWatcherIssue(id)
            progress[id] = nil
            return
        }
        clearDisplayWatcherRecoveryIfReady(id, bridge: bridge)
    }

    /// Managed MMAP/gRPC captures use the same guest orientation contract as
    /// native IOSurface captures.  The distribution identity check is paired
    /// with the per-device verified-binding fence so a stale persisted identity
    /// from a degraded recovery cannot opt an unmanaged legacy process into the
    /// transform/input path.  A caller with no native surface and no verified
    /// managed binding remains on the legacy identity path.
    private func requiresGuestDisplayOrientation(
        id: UUID,
        session: RuntimeSession
    ) -> Bool {
        GuestDisplayOrientationTransportPolicy.requiresWatcher(
            hasNativeSurface: session.surfaceServiceName != nil && session.processID > 0,
            hasVerifiedManagedDistribution: verifiedManagedBindingByDevice.contains(id)
                && runtime.distributionIdentity(for: session) != nil
        )
    }

    /// Start or reattach the one watcher owned by a runtime session. The
    /// watcher waits for its initial state before returning; callbacks are
    /// fenced again at the bridge boundary so a late line cannot reach a new
    /// bridge or session.
    private func startDisplayWatcher(
        id: UUID,
        session: RuntimeSession,
        sdk: SDKInstallation,
        bootID: String
    ) async throws {
        guard self.isCurrentDisplayWatcherSession(id, session: session),
              phases[id] != .stopping else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
        guard let bridgeAtEntry = bridges[id] else {
            throw OrbitError.message("The Android display bridge is unavailable. Reconnect the display to retry.")
        }

        // Reap only the watcher generation that was present at entry. The
        // exact epoch fence matters because a replacement session may install
        // its own watcher while the old process is being stopped.
        if let existingEpoch = displayWatcherEpochs[id], existingEpoch != session.epoch {
            await stopDisplayWatcher(id, expectedEpoch: existingEpoch)
            guard self.isCurrentDisplayWatcherSession(id, session: session),
                  phases[id] != .stopping,
                  let currentBridge = bridges[id], currentBridge === bridgeAtEntry else {
                throw GuestDisplayWatcherSessionError.sessionChanged
            }
        }

        // The helper is required for native IOSurface and verified managed
        // MMAP/gRPC paths. Unmanaged legacy pipe/MMAP bridges keep their
        // identity-compatible input behavior and must not be blocked on an
        // orientation helper they do not consume.
        guard bridgeAtEntry.requiresGuestDisplayOrientation else {
            removeDisplayWatcherPresentationObserver(id)
            if displayWatcherEpochs[id] == session.epoch {
                await stopDisplayWatcher(id, expectedSession: session)
                guard self.isCurrentDisplayWatcherSession(id, session: session),
                      phases[id] != .stopping,
                      let currentBridge = bridges[id], currentBridge === bridgeAtEntry else {
                    throw GuestDisplayWatcherSessionError.sessionChanged
                }
            }
            return
        }

        let helperURL = try bundledDisplayWatcherResource()
        guard self.isCurrentDisplayWatcherSession(id, session: session),
              phases[id] != .stopping,
              let activeBridge = bridges[id], activeBridge === bridgeAtEntry else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
        let watcher = displayWatchers[id] ?? GuestDisplayWatcherSession()
        displayWatchers[id] = watcher
        displayWatcherEpochs[id] = session.epoch
        installDisplayWatcherPresentationObserver(id, bridge: activeBridge, session: session)

        let needsRestart = displayWatcherNeedsRestart.remove(id) != nil
        if !needsRestart, let currentState = watcher.state {
            // A healthy watcher can be reattached after the host bridge was
            // recreated. Reset the bridge's presentation baseline before
            // accepting its retained state; generation one is valid only at a
            // new bridge-session boundary, and a fresh native frame must cross
            // the bridge before input is admitted again.
            activeBridge.invalidateGuestDisplayOrientation()
            guard activeBridge.applyGuestDisplayOrientation(currentState) else {
                throw OrbitError.message(
                    "The Android display orientation could not be applied after reconnect. Reconnect the display again."
                )
            }
            // The cached watcher state only starts a new native request
            // barrier. Keep the recovery surface until a fresh frame is
            // admitted and the presentation observer fires.
            return
        }

        let callbackToken = UUID()
        displayWatcherTokens[id] = callbackToken
        let watcherClient = displayWatcherClient(sdk: sdk, session: session, bootID: bootID)
        let currentSession: @Sendable () async -> Bool = { [weak self] in
            guard let self else { return false }
            return await self.isCurrentDisplayWatcherSession(id, session: session)
        }
        _ = try await watcher.start(
            adbURL: sdk.adb,
            serial: session.adbSerial,
            serverPort: session.adbServerPort,
            client: watcherClient,
            helperJarURL: helperURL,
            session: session,
            expectedBootID: bootID,
            sessionIsCurrent: currentSession,
            onState: { @MainActor [weak self] state in
                guard let self,
                      self.displayWatcherTokens[id] == callbackToken,
                      self.isCurrentDisplayWatcherSession(id, session: session),
                      let bridge = self.bridges[id] else { return }
                let wasUnavailable = state.event == .unavailable
                guard bridge.applyGuestDisplayOrientation(state) else {
                    self.displayWatcherPresentationWaits.removeValue(forKey: id)
                    self.progress[id] = "Display orientation is unavailable. Reconnect the display to retry."
                    self.reportDisplayWatcherIssue(
                        id,
                        message: "Android display orientation was rejected. Choose Device → Reconnect Display to try again.",
                        detail: "Android display orientation was rejected; reconnect the display to retry."
                    )
                    return
                }
                guard wasUnavailable else {
                    // A valid watcher event is not yet a valid native frame.
                    // The presentation observer clears the issue after the
                    // fresh transform is published by DisplayBridge.
                    _ = self.markDisplayWatcherPresentationWait(
                        id,
                        bridge: bridge,
                        replaceCurrentProgress: false
                    )
                    return
                }
                self.displayWatcherPresentationWaits.removeValue(forKey: id)
                self.progress[id] = "Display orientation is unavailable. Reconnect the display to retry."
                let detail = state.unavailabilityReason.map {
                    "Android display orientation is unavailable: \($0). Reconnect the display to retry."
                } ?? "Android display orientation is unavailable. Reconnect the display to retry."
                self.reportDisplayWatcherIssue(
                    id,
                    message: "Android display orientation is unavailable. Choose Device → Reconnect Display to try again.",
                    detail: detail
                )
            },
            onFailure: { @MainActor [weak self] failure in
                guard let self,
                      self.displayWatcherTokens[id] == callbackToken,
                      self.isCurrentDisplayWatcherSession(id, session: session) else { return }
                self.displayWatcherNeedsRestart.insert(id)
                self.displayWatcherPresentationWaits.removeValue(forKey: id)
                self.bridges[id]?.invalidateGuestDisplayOrientation()
                self.progress[id] = "Display orientation is unavailable. Reconnect the display to retry."
                self.reportDisplayWatcherIssue(
                    id,
                    message: "Android display orientation watcher stopped. Choose Device → Reconnect Display to try again.",
                    detail: "Android display orientation watcher stopped: \(failure.localizedDescription). Reconnect the display to retry."
                )
                self.scheduleDisplayWatcherAutomaticRetry(id, sessionEpoch: session.epoch)
            }
        )
        guard self.isCurrentDisplayWatcherSession(id, session: session),
              phases[id] != .stopping,
              let currentBridge = bridges[id], currentBridge === bridgeAtEntry else {
            await stopDisplayWatcher(id, expectedSession: session)
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
    }

    private func stopDisplayWatcher(
        _ id: UUID,
        expectedSession: RuntimeSession? = nil,
        expectedEpoch: UUID? = nil,
        preserveAutomaticRetryAttempt: Bool = false
    ) async {
        if let expectedSession,
           displayWatcherEpochs[id] != expectedSession.epoch {
            return
        }
        if let expectedEpoch,
           displayWatcherEpochs[id] != expectedEpoch {
            return
        }
        if !preserveAutomaticRetryAttempt {
            clearDisplayWatcherAutomaticRetry(id)
        } else {
            // Pausing/resuming tears down and recreates the watcher within the
            // same runtime epoch. Keep an already accepted marker, while the
            // cancel below removes a not-yet-started delayed task without
            // consuming the epoch's retry budget.
            cancelDisplayWatcherAutomaticRetry(id)
        }
        removeDisplayWatcherPresentationObserver(id)
        displayWatcherTokens[id] = nil
        displayWatcherEpochs[id] = nil
        displayWatcherNeedsRestart.remove(id)
        guard let watcher = displayWatchers.removeValue(forKey: id) else { return }
        await watcher.stop()
    }

    /// RuntimeBridge is shared by the manager and every generated child app.
    /// A child has deliberately no copied Resources directory, so resolve the
    /// two executable inputs through the manager bundle recorded in its
    /// signed metadata.  The manager may still use its normal development
    /// lookup when running directly from SwiftPM.
    private func displayBridgeResources() throws -> (script: URL?, python: URL?) {
        let script = InstanceAppBundle.runtimeBridgeScriptURL
        let python = InstanceAppBundle.runtimePythonURL
        if case .instance = role, script == nil || python == nil {
            throw OrbitError.message(
                "This player cannot find the manager app's signed RuntimeBridge. Repair MeoMeoPlayer before reconnecting the Android display."
            )
        }
        return (script, python)
    }

    func client(_ id: UUID) -> ADBClient? { clients[id] }

    /// Return the package identities from the exact ADB session that belongs
    /// to this device. Package inventory is deliberately separate from the
    /// managed-root package list: choosing a guest GPU identity is a read-only
    /// package operation and must not require root or reuse a root snapshot.
    ///
    /// The boot id, runtime epoch, client identity, and ADB serial are checked
    /// before and after the transport request. A package list from a replaced
    /// or restarted guest is therefore rejected instead of being shown as a
    /// valid target list for the next session.
    func installedPackageSnapshot(_ id: UUID) async throws -> [String] {
        guard phase(id) == .running,
              let session = sessions[id],
              let client = clients[id],
              let rawBootID = observations[id]?.bootID else {
            throw ADBClientError.sessionNotReady
        }
        let expectedBootID = rawBootID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expectedBootID.isEmpty,
              runtime.activeSessions[id]?.epoch == session.epoch else {
            throw ADBClientError.sessionNotReady
        }

        let expectedEpoch = session.epoch
        let expectedSerial = session.adbSerial
        guard await client.serial == expectedSerial else {
            throw ADBClientError.sessionChanged
        }

        let packages = try await client.listPackages()
        let observedBootID = try await client.bootID()
        let observedSerial = await client.serial
        let currentBootID = observations[id]?.bootID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard observedBootID == expectedBootID,
              observedSerial == expectedSerial,
              currentBootID == expectedBootID,
              phase(id) == .running,
              sessions[id]?.epoch == expectedEpoch,
              sessions[id]?.adbSerial == expectedSerial,
              runtime.activeSessions[id]?.epoch == expectedEpoch,
              clients[id] === client else {
            throw ADBClientError.sessionChanged
        }
        return packages.sorted()
    }

    func screenRecorder(_ id: UUID) -> ScreenRecordingController {
        if let controller = screenRecorders[id] { return controller }
        let controller = ScreenRecordingController(deviceID: id, model: self)
        screenRecorders[id] = controller
        return controller
    }

    func macroController(_ id: UUID) -> MacroController {
        if let controller = macroControllers[id] { return controller }
        let controller = MacroController(deviceID: id, model: self)
        macroControllers[id] = controller
        return controller
    }

    /// One contact allocator per instance is shared by the live display and
    /// macro playback. Keeping it at the AppModel boundary prevents two host
    /// input sources from assigning the same Android pointer ID.
    func inputCoordinator(_ id: UUID) -> ControlContactCoordinator {
        if let coordinator = inputCoordinators[id] { return coordinator }
        let coordinator = ControlContactCoordinator()
        inputCoordinators[id] = coordinator
        return coordinator
    }

    var managedSystemURL: URL {
        store.baseURL.appendingPathComponent("Systems/MeoMeoAndroid.meomeosystem", isDirectory: true)
    }

    func refreshManagedSystem() {
        guard !managedSystemBusy else { return }
        managedSystemBusy = true
        managedSystemStatus = "Checking MeoMeo Android…"
        managedSystemDetail = "Verifying Android system files…"
        let root = managedSystemURL
        managedSystemBootstrapTask?.cancel()
        managedSystemRefreshGeneration &+= 1
        let refreshGeneration = managedSystemRefreshGeneration
        let shouldAttemptBundledBootstrap = role.isManager
            && !managedSystemBootstrapAttempted
            && !FileManager.default.fileExists(atPath: root.path)
        if shouldAttemptBundledBootstrap {
            managedSystemBootstrapAttempted = true
        }
        let task = Task { [weak self] in
            do {
                let system: VerifiedManagedAndroidSystem
                if shouldAttemptBundledBootstrap {
                    guard let self else { return }
                    guard let bundled = self.bundledManagedSystemURL() else {
                        throw ManagedAndroidSystemBootstrap.Error.bundledPackageMissing(
                            self.managerBundledManagedSystemURL()
                        )
                    }
                    self.managedSystemStatus = "Preparing bundled MeoMeo Android…"
                    self.managedSystemDetail = "Verifying the AOSP-only system before first launch…"
                    let bootstrap = try await Task.detached(priority: .utility) {
                        try ManagedAndroidSystemBootstrap.adoptIfNeeded(
                            bundledPackage: bundled,
                            canonicalPackage: root,
                            roleIsManager: true
                        )
                    }.value
                    guard self.managedSystemRefreshGeneration == refreshGeneration else { return }
                    system = bootstrap.system
                    self.log(nil, bootstrap.adopted
                        ? "Adopted bundled AOSP-only MeoMeo Android \(system.releaseID)"
                        : "Kept the existing MeoMeo Android \(system.releaseID) discovered during first-launch adoption")
                } else {
                    system = try await Task.detached(priority: .utility) {
                        try ManagedAndroidSystem.loadInstalled(from: root)
                    }.value
                }
                guard let self else { return }
                guard self.managedSystemRefreshGeneration == refreshGeneration else { return }
                self.verifiedManagedSystem = system
                self.managedSystemRelease = system.releaseID
                self.managedSystemStatus = "MeoMeo Android is installed"
                self.managedSystemDetail = "System files verified. Start Android to check its apps and root access."
            } catch {
                guard let self else { return }
                guard self.managedSystemRefreshGeneration == refreshGeneration else { return }
                self.verifiedManagedSystem = nil
                self.managedSystemRelease = nil
                let exists = FileManager.default.fileExists(atPath: root.path)
                self.managedSystemStatus = exists ? "MeoMeo Android needs attention" : "MeoMeo Android is not installed"
                self.managedSystemDetail = exists
                    ? error.localizedDescription
                    : "Install a MeoMeo Android system package to start a device."
            }
            if let self, self.managedSystemRefreshGeneration == refreshGeneration {
                self.managedSystemBusy = false
            }
        }
        managedSystemBootstrapTask = task
    }

    /// The bundled package has one fixed, inspectable location in the manager
    /// app. Generated instance apps deliberately do not carry this resource;
    /// their `AppModel` may refresh an installed canonical package but can
    /// never trigger first-launch adoption.
    private func bundledManagedSystemURL() -> URL? {
        InstanceAppBundle.resourceURL(
            forResource: "MeoMeoAndroid",
            withExtension: "meomeosystem",
            subdirectory: "OrbitAppResources"
        )
    }

    private func managerBundledManagedSystemURL() -> URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/OrbitAppResources/MeoMeoAndroid.meomeosystem", isDirectory: true)
    }

    private func canInstallManagedSystem() -> Bool {
        guard !managedSystemBusy, !hasActiveSessions, runtime.discoverLingeringSessions().isEmpty else {
            error = "Stop running devices before installing MeoMeo Android."
            return false
        }
        return true
    }

    /// Present the existing authorized file importer.  The actual installation
    /// lives in `installManagedSystem(from:)` so Finder/open -a and Settings
    /// share the same validation, lifecycle guards, and transactional installer.
    func installManagedSystem() {
        guard canInstallManagedSystem() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose the MeoMeo Android system package."
        panel.prompt = "Install System"
        guard panel.runModal() == .OK, let source = panel.url else { return }
        installManagedSystem(from: source)
    }

    /// Install a verified `.meomeosystem` package received from Finder or the
    /// Settings importer.  This method deliberately does not start a runtime;
    /// the normal start path will use the newly verified managed system later.
    func installManagedSystem(from source: URL) {
        guard source.isFileURL else {
            error = "Choose a local .meomeosystem package for MeoMeo Android."
            return
        }
        if let host = source.host, !host.isEmpty, host.caseInsensitiveCompare("localhost") != .orderedSame {
            error = "Choose a local .meomeosystem package for MeoMeo Android."
            return
        }
        let source = source.standardizedFileURL
        guard source.pathExtension.caseInsensitiveCompare("meomeosystem") == .orderedSame else {
            error = "Choose a .meomeosystem package for MeoMeo Android."
            return
        }
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            error = "The selected MeoMeo Android package is missing or is not a package folder."
            return
        }
        guard canInstallManagedSystem() else { return }

        let sourceReceipt: URL?
        let sourceInputTopologyReceipt: URL?
        do {
            sourceReceipt = try ManagedAndroidSystem.promotionReceiptIfPresent(for: source)
            sourceInputTopologyReceipt = try ManagedInputTopologyPromotion.receiptIfPresent(for: source)
        } catch {
            self.error = error.localizedDescription
            self.managedSystemStatus = "MeoMeo Android installation failed"
            self.managedSystemDetail = error.localizedDescription
            self.verifiedManagedSystem = nil
            return
        }
        managedSystemBusy = true
        managedSystemStatus = "Installing MeoMeo Android…"
        managedSystemDetail = "Verifying and installing Android. Your device data stays in the library."
        let destination = managedSystemURL
        Task { [weak self] in
            do {
                let system = try await Task.detached(priority: .utility) {
                    try ManagedAndroidSystemInstaller.install(
                        from: source,
                        to: destination,
                        acceptedPromotionReceipt: sourceReceipt,
                        acceptedInputTopologyReceipt: sourceInputTopologyReceipt
                    )
                }.value
                guard let self else { return }
                self.verifiedManagedSystem = system
                self.managedSystemRelease = system.releaseID
                self.managedSystemStatus = "MeoMeo Android is installed"
                self.managedSystemDetail = "System files verified. Start Android to check its apps and root access."
                self.log(nil, "Installed MeoMeo Android \(system.releaseID)")
            } catch {
                guard let self else { return }
                self.error = error.localizedDescription
                self.managedSystemStatus = "MeoMeo Android installation failed"
                self.managedSystemDetail = error.localizedDescription
                self.verifiedManagedSystem = nil
            }
            self?.managedSystemBusy = false
        }
    }

    func revealManagedSystem() {
        let url = managedSystemURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(store.baseURL)
        }
    }

    func makeDevice(name: String, preset: DevicePreset) -> DeviceInstance {
        var configuration = DeviceConfiguration()
        configuration.cpuCount = min(4, ProcessInfo.processInfo.processorCount)
        configuration.imagePackage = ManagedAndroidSystem.packageID
        configuration.rootEnabled = true
        configuration.devicePreset = preset.avdPreset
        return DeviceInstance(name: name, configuration: configuration, identity: .generated(preset: preset))
    }

    func create(_ device: DeviceInstance) throws {
        guard storeReadable else { throw OrbitError.message("Fix the device library error before creating a device. The existing library file is intact.") }
        _ = try store.insert(device)
        // Refresh from the transaction's latest document so a concurrent
        // child or manager update is retained in this process's view.
        devices = try store.load()
        selectedID = device.id
        error = nil
        log(device.id, "Created \(device.name)")
    }

    func saveDevice(_ device: DeviceInstance, original: DeviceInstance? = nil) throws {
        guard let index = devices.firstIndex(where: { $0.id == device.id }) else { throw OrbitError.message("This device no longer exists.") }
        let baseline = original ?? devices[index]
        try device.configuration.validate()
        let updated = try store.update(device.id) { stored in
            // Merge only fields edited by this settings draft. Runtime
            // bookkeeping (lastOpenedAt) and fields changed by another
            // process remain from the latest on-disk record.
            let merged = DeviceSettingsMergePolicy.merge(
                draft: device,
                original: baseline,
                latest: stored
            )
            try merged.configuration.validate()
            stored = merged
        }
        devices[index] = updated
        log(device.id, "Saved device settings\(phase(device.id).isActive ? "; applies on next start" : "")")
    }

    func requestRename(_ id: UUID) {
        guard role.isManager, device(id) != nil, !cloningDeviceIDs.contains(id) else { return }
        libraryRequest = .rename(id)
    }

    func requestClone(_ id: UUID) {
        guard role.isManager, device(id) != nil, !cloningDeviceIDs.contains(id) else { return }
        guard !phase(id).isActive else {
            error = "Stop this device before cloning its Android data."
            return
        }
        libraryRequest = .clone(id)
    }

    func rename(_ id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .newlines) == nil else {
            throw OrbitError.message("Enter a device name on one line.")
        }
        guard !cloningDeviceIDs.contains(id) else {
            throw OrbitError.message("Wait for cloning to finish before renaming this device.")
        }
        _ = try store.update(id) { $0.name = trimmed }
        devices = try store.load()
    }

    func setFavorite(_ id: UUID, _ value: Bool) {
        do {
            _ = try store.update(id) { $0.isFavorite = value }
            devices = try store.load()
        } catch { report(error, id: id) }
    }

    func clone(_ id: UUID, named name: String) async throws -> DeviceInstance {
        guard role.isManager, storeReadable, device(id) != nil else {
            throw OrbitError.message("Open the device library to clone an instance.")
        }
        guard !phase(id).isActive, !cloningDeviceIDs.contains(id) else {
            throw OrbitError.message("Stop this device and wait for any current copy to finish before cloning it.")
        }
        cloningDeviceIDs.insert(id)
        progress[id] = "Cloning Android apps and data…"
        defer {
            cloningDeviceIDs.remove(id)
            if progress[id] == "Cloning Android apps and data…" { progress[id] = nil }
        }
        let storeBase = store.baseURL
        let runtimeBase = storeBase.appendingPathComponent("Runtime", isDirectory: true)
        let copy = try await Task.detached(priority: .userInitiated) {
            try AndroidInstanceCloner.clone(
                sourceID: id, name: name,
                storeBaseURL: storeBase, runtimeBaseDirectory: runtimeBase
            )
        }.value
        devices = try store.load()
        selectedID = copy.id
        error = nil
        log(copy.id, "Cloned Android apps and data into \(copy.name)")
        return copy
    }

    func duplicateSettings(_ id: UUID) {
        guard let source = device(id) else { return }
        do {
            let clone = try store.cloneNewIdentity(source, imagePackage: ManagedAndroidSystem.packageID)
            devices = try store.load(); selectedID = clone.id
            error = nil
            log(clone.id, "Created \(clone.name) from settings; fresh Android data and identity")
        } catch { report(error, id: id) }
    }

    func delete(_ id: UUID) {
        guard !phase(id).isActive, !cloningDeviceIDs.contains(id), let instance = device(id) else { return }
        do {
            try requireClosedPlayer(instance)
            let artifacts = try instanceArtifactsDirectory(id)
            try runtime.reset(instance: instance)
            try store.delete(id); devices = try store.load()
            if FileManager.default.fileExists(atPath: artifacts.path) {
                try FileManager.default.removeItem(at: artifacts)
            }
            if selectedID == id { selectedID = devices.first?.id }
            phases[id] = nil; observations[id] = nil; bridges[id] = nil
            log(id, "Deleted \(instance.name)")
        } catch { report(error, id: id) }
    }

    func confirmDelete(_ id: UUID) {
        confirmDelete(ids: [id])
    }

    func confirmDelete(ids: [UUID]) {
        let ids = Array(Set(ids)).sorted { $0.uuidString < $1.uuidString }
        guard !ids.isEmpty,
              ids.allSatisfy({ device($0) != nil && !phase($0).isActive && !cloningDeviceIDs.contains($0) }) else { return }
        let title = ids.count == 1 ? "Delete \(device(ids[0])!.name)?" : "Delete \(ids.count) devices?"
        destructiveRequest = DeviceDestructiveRequest(action: .delete, deviceIDs: ids, title: title)
    }

    func confirmReset(_ id: UUID) {
        guard let instance = device(id), !phase(id).isActive, !cloningDeviceIDs.contains(id) else { return }
        destructiveRequest = DeviceDestructiveRequest(action: .reset, deviceIDs: [id], title: "Reset \(instance.name)?")
    }

    func performDestructiveRequest(_ request: DeviceDestructiveRequest) {
        destructiveRequest = nil
        do {
            for id in request.deviceIDs {
                guard let instance = device(id), !phase(id).isActive, !cloningDeviceIDs.contains(id) else {
                    throw OrbitError.message("Stop the selected devices and wait for cloning to finish first.")
                }
                try requireClosedPlayer(instance)
            }
            for id in request.deviceIDs {
                switch request.action { case .delete: delete(id); case .reset: reset(id) }
            }
        } catch { self.error = error.localizedDescription }
    }

    func reset(_ id: UUID) {
        guard !phase(id).isActive, !cloningDeviceIDs.contains(id), let instance = device(id) else { return }
        do {
            try requireClosedPlayer(instance)
            try runtime.reset(instance: instance)
            observations[id] = nil; phases[id] = .stopped; progress[id] = nil
            log(id, "Reset Android data; preserved the device profile")
        } catch { report(error, id: id) }
    }

    private func requireClosedPlayer(_ instance: DeviceInstance) throws {
        let identifier = InstanceAppBundle.bundleIdentifier(for: instance.id)
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .contains(where: { !$0.isTerminated }) else {
            throw OrbitError.message("Quit the player app for \(instance.name) before deleting or resetting this device.")
        }
    }

    private func instanceArtifactsDirectory(_ id: UUID) throws -> URL {
        let root = store.baseURL.resolvingSymlinksInPath()
            .appendingPathComponent("Instances", isDirectory: true)
        guard root.resolvingSymlinksInPath().standardizedFileURL == root.standardizedFileURL else {
            throw OrbitError.message("The instance app folder points outside its expected location. No device data was deleted.")
        }
        return root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    func start(_ id: UUID) {
        guard !cloningDeviceIDs.contains(id) else {
            error = "Wait for cloning to finish before starting this device."
            return
        }
        guard role.isManager else {
            startInstanceExplicitly(id)
            return
        }
        // A new explicit Start supersedes a Stop that is still waiting for a
        // runtime epoch. The old stop remains on disk, but its lifecycle
        // intent no longer matches the child fence and therefore cannot stop
        // this replacement.
        cancelInstanceStopCommandRetry(id)
        instanceStopCommandAcknowledgements[id] = nil
        instanceStartIntents[id] = nil
        instanceObservedLifecycleIntentIDs[id] = nil
        instanceObservedRuntimeEpochs[id] = nil

        let intent = InstanceStartIntentRecord(id: UUID(), issuedAt: Date())
        instanceStartIntents[id] = intent
        // Generate/sign once, publish the Start envelope, then ask
        // LaunchServices to open the child. If an open is already preparing,
        // publish into its existing fenced channel instead of making another
        // bundle.
        if instanceOpenAttempts[id] == nil, phase(id) != .preparing {
            openInstance(id, startIntent: intent)
        } else {
            _ = publishStartIntent(intent, for: id)
        }
    }

    private func startLocal(_ id: UUID) {
        guard !phase(id).isActive, let instance = device(id) else { return }
        guard managedSystemReady, let system = verifiedManagedSystem else {
            error = "Install MeoMeo Android in Settings → Runtime before starting a device."
            settingsTab = .runtime
            return
        }
        guard instance.configuration.imagePackage == ManagedAndroidSystem.packageID else {
            error = "This device uses an older development system. Create a new MeoMeo Android device. Existing Android data is intact."
            return
        }
        let selectedSDK = system.sdk
        let engineIdentity = AndroidRuntimeEngineIdentity(enginePath: selectedSDK.emulator, engineSHA256: system.engineSHA256)
        var launchInstance = instance
        launchInstance.configuration.quickBoot = false
        let reserved = devices.filter { phase($0.id).isActive }.reduce(0) { $0 + (activeConfigurations[$1.id] ?? $1.configuration).memoryMB }
        let budgetMB = Int(Double(ProcessInfo.processInfo.physicalMemory) * 0.75 / 1_048_576)
        guard reserved + instance.configuration.memoryMB <= budgetMB else {
            error = "Starting this device would reserve more than 75% of your Mac's memory. Stop another device or lower its memory allocation."; return
        }
        do {
            try launchInstance.configuration.validate()
        } catch {
            report(error, id: id)
            return
        }
        // The replacement explicit Start has now crossed the deferred
        // boundary and owns a real launch job. Its lifecycle identity is
        // published with the next non-terminal heartbeat; retaining the
        // marker past this point would make every stopped/failed heartbeat
        // hide an intent that has already been consumed.
        deferredExplicitStarts[id] = nil
        launchInstance.configuration.maxFPS = DisplayFrameRatePolicy.normalizedAndroidLaunchFPS(requested: launchInstance.configuration.maxFPS)
        resolvedSDKByDevice[id] = selectedSDK
        verifiedManagedBindingByDevice.remove(id)
        // A new launch owns a new runtime epoch. Do not let a terminal
        // observation from the previous process survive into its heartbeat.
        lastStopObservations[id] = nil
        error = nil; phases[id] = .preparing; activeConfigurations[id] = launchInstance.configuration; progress[id] = "Preparing Android…"
        let startJobToken = UUID()
        startJobTokens[id] = startJobToken
        jobs[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.clearStartJob(id, token: startJobToken) }
            var startedSession: RuntimeSession?
            do {
                // Revalidate the managed package off the UI thread before every
                // new boot; cached Settings status never authorizes changed files.
                let checkedSystem = try await Task.detached(priority: .utility) {
                    try ManagedAndroidSystem.loadInstalled(from: system.root)
                }.value
                guard checkedSystem.manifestSHA256 == system.manifestSHA256 else {
                    throw OrbitError.message("MeoMeo Android changed. Refresh it in Runtime settings, then start again.")
                }
                try Task.checkCancellation()
                try await self.runtime.prepare(instance: launchInstance, sdk: selectedSDK, image: checkedSystem.image, engineIdentity: engineIdentity, distribution: checkedSystem.runtimeDistributionIdentity)
                try Task.checkCancellation()
                self.phases[id] = .starting; self.progress[id] = "Starting virtual machine…"
                let session = try await self.runtime.start(instance: launchInstance, sdk: selectedSDK, image: checkedSystem.image, engineIdentity: engineIdentity, distribution: checkedSystem.runtimeDistributionIdentity)
                startedSession = session
                self.sessions[id] = session
                self.verifiedManagedBindingByDevice.insert(id)
                self.activeConfigurations[id] = launchInstance.configuration
                let client = ADBClient(adb: selectedSDK.adb, serial: session.adbSerial, serverPort: session.adbServerPort)
                self.clients[id] = client
                self.phases[id] = .booting; self.progress[id] = "Android is starting…"
                // A new userdata image performs encryption and package setup.
                // Keep that work bounded without killing it after only 3 minutes.
                let bootClient = ADBClient(adb: selectedSDK.adb, serial: session.adbSerial, runner: ProcessRunnerADBAdapter(timeout: 5), serverPort: session.adbServerPort)
                do {
                    try await AndroidStartupPolicy.waitUntilBooted(
                        isBooted: { try await bootClient.isBooted() },
                        sessionIsCurrent: { self.runtime.activeSessions[id]?.epoch == session.epoch },
                        progress: { elapsed in
                            let seconds = Int(elapsed)
                            self.progress[id] = "Starting Android · \(seconds / 60)m \(seconds % 60)s elapsed · first boot can take several minutes"
                        }
                    )
                } catch AndroidStartupPolicy.Error.timedOut {
                    throw OrbitError.message("Android did not start within ten minutes. Your data is intact. Open Runtime Log to check the image, then try again.")
                } catch AndroidStartupPolicy.Error.sessionChanged {
                    throw OrbitError.message("The Android process exited before it finished starting.")
                }
                let startupBootID = try await client.bootID()
                guard self.runtime.activeSessions[id]?.epoch == session.epoch,
                      !startupBootID.isEmpty else {
                    throw OrbitError.message("MeoMeo Android did not report its boot identity.")
                }
                await client.setSessionFence(.init(instanceID: id, sessionEpoch: session.epoch, bootID: startupBootID, configRevision: 1))
                guard self.runtime.activeSessions[id]?.epoch == session.epoch else {
                    throw ADBClientError.sessionChanged
                }
                do {
                    // The managed guest restricts this hardware property to
                    // privileged callers. Startup already requires root ADB
                    // for its system setup below; establish that authority
                    // before verifying navigation, without changing app grants.
                    let result = try await GuestPhysicalNavigationPolicy().applyWithSystemAccess(
                        to: client, instanceID: id, restoringADBIdentity: false
                    )
                    if result.usersChanged.isEmpty {
                        self.log(id, "Physical Android navigation verified for \(result.usersChecked.count) user(s)")
                    } else {
                        self.log(id, "Physical Android navigation enabled for \(result.usersChanged.count) user(s)")
                    }
                } catch ADBClientError.sessionChanged {
                    throw ADBClientError.sessionChanged
                } catch {
                    // A non-zero effective navigation mode can intercept the
                    // bottom edge even while the software bar is hidden. Do
                    // not connect the display until the host Back/Home/Recent
                    // contract has been verified.
                    self.log(id, "Physical Android navigation setup stopped startup: \(error.localizedDescription)", level: "error")
                    throw error
                }
                self.progress[id] = "Applying Android accessibility settings…"
                let appliedFontScale = try await client.applySystemFontScale(launchInstance.configuration.fontScale)
                self.log(id, "Android font scale applied and read back: \(DeviceConfiguration.fontScaleLabel(appliedFontScale))")
                self.log(id, "Android boot identity verified; connecting display")
                let bridge = DisplayBridge()
                self.bridges[id] = bridge
                do {
                    let bridgeResources = try self.displayBridgeResources()
                    try await bridge.start(
                        grpcPort: session.grpcPort,
                        tokenFile: nil,
                        discoveryDirectory: self.runtime.discoveryDirectory(session: session),
                        maxFPS: DisplayFrameRatePolicy.compatCaptureFPS(guestTargetFPS: launchInstance.configuration.maxFPS),
                        guestTargetFPS: DisplayFrameRatePolicy.normalizedAndroidLaunchFPS(requested: launchInstance.configuration.maxFPS),
                        runtimeBridgeScript: bridgeResources.script,
                        runtimePython: bridgeResources.python,
                        surfaceServiceName: session.surfaceServiceName,
                        surfaceServerPID: session.processID,
                        requireGuestDisplayOrientation: self.requiresGuestDisplayOrientation(
                            id: id,
                            session: session
                        )
                    )
                }
                catch { self.log(id, "Display connection: \(error.localizedDescription)", level: "warning") }
                self.progress[id] = "Configuring Android root access…"
                var adbRootStatus = try await client.root()
                guard adbRootStatus.uid == 0, adbRootStatus.isRoot else {
                    throw OrbitError.message("The root service required by MeoMeo Android is missing.")
                }
                self.progress[id] = "Waiting for the Android root service…"
                _ = try await client.waitForManagedRootReady(timeout: 30)
                guard self.runtime.activeSessions[id]?.epoch == session.epoch else {
                    throw ADBClientError.sessionChanged
                }
                let brokerStatus = try await client.configureManagedRoot(enabled: instance.configuration.rootEnabled)
                do {
                    let changes = try await GuestRectangularDisplayPolicy().apply(to: client, instanceID: id)
                    self.log(id, "Rectangular Android display: \(changes) old hardware overlays removed")
                } catch ADBClientError.sessionChanged {
                    throw ADBClientError.sessionChanged
                } catch {
                    // Hardware-skin cleanup is a migration aid for existing
                    // userdata. Keep the boot usable if an older guest does
                    // not expose the overlay command, while preserving an
                    // actionable diagnostic in the activity log.
                    self.log(id, "Rectangular display setup could not finish: \(error.localizedDescription)", level: "warning")
                }
                if let rootAPK = self.bundledGuestResource("MeoMeoRoot", extension: "apk") {
                    self.progress[id] = "Updating managed root controls…"
                    do {
                        let result = try await GuestRootUIUpdate().updateIfNeeded(from: rootAPK, to: client, instanceID: id)
                        self.log(id, "Managed root controls: \(result.installedAPK ? "updated" : "already current")")
                    } catch ADBClientError.sessionChanged {
                        throw ADBClientError.sessionChanged
                    } catch {
                        // The root broker is already configured and the APK is
                        // an optional UI refresh. Keep booting with the prior
                        // signed UI, while retaining an actionable activity log.
                        self.log(id, "Managed root controls could not be refreshed: \(error.localizedDescription)", level: "warning")
                    }
                }
                if let homeAPK = self.bundledGuestResource("MeoMeoHome", extension: "apk") {
                    self.progress[id] = "Updating your Android home…"
                    do {
                        _ = try await GuestHomeUpdate().updateIfNeeded(from: homeAPK, to: client, instanceID: id)
                    } catch let error as GuestHomeUpdateError {
                        guard let decision = Self.guestHomeStartupDecision(for: error) else {
                            throw error
                        }
                        self.progress[id] = decision.progressMessage
                        self.log(id, decision.logMessage, level: "warning")
                    }
                }
                if let policy = self.bundledGuestResource("lightweight-policy", extension: "json") {
                    self.progress[id] = "Preparing lightweight Android…"
                    do {
                        let profile = try GuestLightweightProfile.load(
                            policyURL: policy,
                            receiptDirectory: self.store.baseURL.appendingPathComponent("GuestProfiles", isDirectory: true)
                        )
                        let result = try await profile.apply(to: client, instanceID: id)
                        self.log(id, "Lightweight Android profile: \(result.receipt.changedPackages.count) optional apps disabled")
                    } catch ADBClientError.sessionChanged {
                        throw ADBClientError.sessionChanged
                    } catch {
                        self.log(id, "Lightweight profile could not finish: \(error.localizedDescription)", level: "warning")
                    }
                }
                let homeInitialized = try await client.shell([
                    "settings", "get", "secure", "meomeoplayer_home_initialized",
                ], maxOutputBytes: 4096)
                if homeInitialized.trimmingCharacters(in: .whitespacesAndNewlines) != "1" {
                    self.progress[id] = "Setting up your Android home…"
                    let homeResult = try await client.shell([
                        "cmd", "package", "set-home-activity", "--user", "0",
                        "dev.meomeoplayer.home/.MainActivity",
                    ], maxOutputBytes: 4096)
                    guard homeResult.trimmingCharacters(in: .whitespacesAndNewlines) == "Success" else {
                        throw OrbitError.message("Could not finish setting up the Android home screen. Your data is intact.")
                    }
                    _ = try await client.shell(["input", "keyevent", "3"], maxOutputBytes: 4096)
                    _ = try await client.shell([
                        "settings", "put", "secure", "meomeoplayer_home_initialized", "1",
                    ], maxOutputBytes: 4096)
                }
                if instance.configuration.rootEnabled {
                    let uid = try await client.shell(["/system/bin/su", "-c", "id -u"], maxOutputBytes: 4096)
                    guard uid.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
                        throw OrbitError.message("The Android root service did not run the startup check as UID 0.")
                    }
                } else {
                    adbRootStatus = try await client.unroot()
                }
                if instance.configuration.keepAwake { _ = try? await client.shell(["svc", "power", "stayon", "true"]) }
                _ = try? await client.shell(["settings", "put", "system", "peak_refresh_rate", String(launchInstance.configuration.maxFPS)])
                let observation = try await client.observation()
                guard observation.bootID == startupBootID,
                      self.runtime.activeSessions[id]?.epoch == session.epoch else {
                    throw ADBClientError.sessionChanged
                }
                self.observations[id] = observation
                self.adbRootStatuses[id] = adbRootStatus
                self.managedRootStatuses[id] = brokerStatus
                self.managedRootSuVerified[id] = instance.configuration.rootEnabled
                self.managedRootPackages[id] = []
                try await self.startDisplayWatcher(
                    id: id,
                    session: session,
                    sdk: selectedSDK,
                    bootID: observation.bootID
                )
                self.phases[id] = .running
                self.clearDisplayWatcherRecoveryIfReady(id)
                if let index = self.devices.firstIndex(where: { $0.id == id }) {
                    let openedAt = Date()
                    self.devices[index].lastOpenedAt = openedAt
                    _ = try? self.store.update(id) { stored in stored.lastOpenedAt = openedAt }
                }
                self.log(id, "Android \(observation.androidVersion) ready · UID \(observation.rootUID)")
                self.monitor(session: session, client: client)
            } catch is CancellationError {
                self.cancelManagedRootControl(id)
                if let startedSession {
                    await self.stopDisplayWatcher(id, expectedSession: startedSession)
                }
                guard self.isCurrentStartJob(id, token: startJobToken),
                      self.sessions[id] == startedSession else {
                    return
                }
                if let startedSession {
                    await self.bridges[id]?.stopAndDrain()
                    guard self.isCurrentStartJob(id, token: startJobToken),
                          self.sessions[id] == startedSession else { return }
                    _ = try? await self.runtime.stop(session: startedSession, sdk: selectedSDK)
                    guard self.isCurrentStartJob(id, token: startJobToken),
                          self.sessions[id] == startedSession else { return }
                    let stopObservation = self.makeStopObservation(
                        id: id,
                        session: startedSession,
                        source: .orderlyStop
                    )
                    self.finishStop(id, expectedSession: startedSession, stopObservation: stopObservation)
                } else {
                    // No runtime session was created by this task. Avoid a
                    // nil-fenced watcher/bridge cleanup that could belong to
                    // a separate recovery path.
                    guard self.displayWatchers[id] == nil,
                          self.sessions[id] == nil else { return }
                    self.activeConfigurations[id] = nil
                    self.phases[id] = .stopped
                    self.progress[id] = nil
                    self.clearInstanceLifecycleIntentAfterTerminalStart()
                }
                guard self.isCurrentStartJob(id, token: startJobToken) else { return }
                await self.flushInstanceStatus(id: id)
            } catch {
                self.cancelManagedRootControl(id)
                if let startedSession {
                    await self.stopDisplayWatcher(id, expectedSession: startedSession)
                }
                guard self.isCurrentStartJob(id, token: startJobToken),
                      self.sessions[id] == startedSession else {
                    return
                }
                if let startedSession {
                    await self.bridges[id]?.stopAndDrain()
                    guard self.isCurrentStartJob(id, token: startJobToken),
                          self.sessions[id] == startedSession else { return }
                    _ = try? await self.runtime.stop(session: startedSession, sdk: selectedSDK)
                    guard self.isCurrentStartJob(id, token: startJobToken),
                          self.sessions[id] == startedSession else { return }
                    let stopObservation = self.makeStopObservation(
                        id: id,
                        session: startedSession,
                        source: .orderlyStop
                    )
                    self.bridges[id]?.stop(); self.bridges[id] = nil; self.activeConfigurations[id] = nil; self.sessions[id] = nil; self.clients[id] = nil
                    if let stopObservation {
                        self.lastStopObservations[id] = stopObservation
                    }
                } else {
                    // Nothing owned a runtime session, so leave any unrelated
                    // bridge/watcher untouched and only surface the failure if
                    // this task still owns the device slot.
                    guard self.displayWatchers[id] == nil,
                          self.sessions[id] == nil else { return }
                    self.activeConfigurations[id] = nil
                }
                self.clearInstanceLifecycleIntentAfterTerminalStart()
                self.resolvedSDKByDevice[id] = nil
                self.verifiedManagedBindingByDevice.remove(id)
                self.managedRootStatuses[id] = nil; self.adbRootStatuses[id] = nil; self.managedRootSuVerified[id] = nil; self.managedRootPackages[id] = nil; self.managedRootMessages[id] = nil
                let fallback = error.localizedDescription
                let logURL = self.runtime.dataDirectory(for: launchInstance)
                    .appendingPathComponent("runtime", isDirectory: true)
                    .appendingPathComponent("emulator.log")
                let logTail = await Self.readStartupLogTail(at: logURL)
                guard self.isCurrentStartJob(id, token: startJobToken),
                      self.sessions[id] == nil else { return }
                let message = Self.startupFailureMessage(fallback: fallback, logTail: logTail)
                self.phases[id] = .failed; self.progress[id] = message
                self.error = message
                self.log(id, message, level: "error")
                self.publishInstanceStatus(id: id)
            }
        }
    }

    func stop(_ id: UUID) {
        guard role.isManager else {
            stopLocal(id)
            return
        }
        let issuedAt = Date()
        phases[id] = .stopping
        progress[id] = "Shutting down…"
        beginInstanceStopCommand(id, issuedAt: issuedAt)
    }

    private func stopLocal(_ id: UUID, issuedAt: Date? = nil) {
        beginInstanceManualStop(id: id, issuedAt: issuedAt ?? Date())
        let reconnectTask = invalidateDisplayReconnect(id)
        let watcherEpochAtEntry = displayWatcherEpochs[id]
        let pauseTask = invalidatePauseOperation(id)
        cancelAPKInstall(id)
        let managedRootJob = managedRootJobs[id]
        cancelManagedRootControl(id)
        if let job = jobs[id] {
            phases[id] = .stopping; progress[id] = "Shutting down…"
            job.cancel()
            return
        }
        guard let session = sessions[id], let sdk = runtimeSDK(for: id) else {
            if jobs[id] == nil {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // A session-less stop can be cleaning up a stale helper
                    // after a replacement start. Fence that cleanup to the
                    // watcher generation observed at entry and recheck that
                    // no replacement session/job won while we awaited.
                    guard self.sessions[id] == nil, self.jobs[id] == nil else { return }
                    _ = await reconnectTask?.value
                    _ = await pauseTask?.value
                    guard self.sessions[id] == nil, self.jobs[id] == nil else { return }
                    if let watcherEpochAtEntry {
                        await self.stopDisplayWatcher(id, expectedEpoch: watcherEpochAtEntry)
                    }
                    guard self.sessions[id] == nil, self.jobs[id] == nil else { return }
                    self.finishStop(id)
                    await self.flushInstanceStatus(id: id)
                }
            }
            return
        }
        phases[id] = .stopping; progress[id] = "Shutting down…"
        monitors[id]?.cancel(); monitors[id] = nil
        Task {
            _ = await reconnectTask?.value
            _ = await pauseTask?.value
            await managedRootJob?.value
            await stopDisplayWatcher(id, expectedSession: session)
            guard sessions[id] == session else { return }
            await bridges[id]?.stopAndDrain()
            guard sessions[id] == session else { return }
            do {
                try await runtime.stop(session: session, sdk: sdk)
                guard sessions[id] == session else { return }
                let stopObservation = makeStopObservation(
                    id: id,
                    session: session,
                    source: .orderlyStop
                )
                if stopObservation == nil {
                    log(id, "Android stopped, but no waited process termination observation was available", level: "warning")
                }
                finishStop(id, expectedSession: session, stopObservation: stopObservation)
                await flushInstanceStatus(id: id)
                if let status = runtime.lastProcessExitStatuses[id], status != 0 {
                    report(OrbitError.message("Android stopped with exit status \(status). Open Runtime Log for details."), id: id)
                } else {
                    log(id, "Device stopped")
                }
            }
            catch {
                if sessions[id] == session,
                   let stopObservation = makeStopObservation(id: id, session: session, source: .orderlyStop) {
                    lastStopObservations[id] = stopObservation
                }
                report(error, id: id)
                phases[id] = .failed
                publishInstanceStatus(id: id)
                await flushInstanceStatus(id: id)
            }
        }
    }

    func stopAll() async {
        if role.isManager {
            for id in devices.map(\.id) where phase(id).isActive {
                stop(id)
            }
            return
        }
        let pendingInstalls = Array(apkInstallJobs.values)
        for id in Array(apkInstallJobs.keys) { cancelAPKInstall(id) }
        let pendingReconnectTasks = sessions.keys.compactMap { invalidateDisplayReconnect($0) }
        let pendingPauseTasks = sessions.keys.compactMap { invalidatePauseOperation($0) }
        let pendingManagedRoot = Array(managedRootJobs.values)
        for id in Array(managedRootJobs.keys) { cancelManagedRootControl(id) }
        for id in sessions.keys {
            phases[id] = .stopping
            monitors[id]?.cancel()
        }
        for task in pendingInstalls { await task.value }
        for task in pendingReconnectTasks { _ = await task.value }
        for task in pendingPauseTasks { _ = await task.value }
        let pending = Array(jobs.values)
        pending.forEach { $0.cancel() }
        monitors.values.forEach { $0.cancel() }
        for job in pending { await job.value }
        for job in pendingManagedRoot { await job.value }
        for (id, session) in sessions {
            guard let sdk = runtimeSDK(for: id) else { continue }
            phases[id] = .stopping
            await stopDisplayWatcher(id, expectedSession: session)
            guard sessions[id] == session else { continue }
            await bridges[id]?.stopAndDrain()
            guard sessions[id] == session else { continue }
            _ = try? await runtime.stop(session: session, sdk: sdk)
            let stopObservation = makeStopObservation(id: id, session: session, source: .orderlyStop)
            if stopObservation == nil {
                log(id, "Android stopped, but no waited process termination observation was available", level: "warning")
            }
            if let status = runtime.lastProcessExitStatuses[id], status != 0 {
                log(id, "Android shutdown process exit status \(status)", level: "warning")
            }
            finishStop(id, expectedSession: session, stopObservation: stopObservation)
            await flushInstanceStatus(id: id)
        }
    }

    func togglePause(_ id: UUID) {
        guard role.isManager else {
            togglePauseLocal(id)
            return
        }
        let command: InstanceCommand = phase(id) == .paused ? .resume : .pause
        sendInstanceCommand(command, id: id)
    }

    func pause(_ id: UUID) {
        guard phase(id) == .running else { return }
        if role.isManager {
            sendInstanceCommand(.pause, id: id)
        } else {
            pauseLocal(id)
        }
    }

    func resume(_ id: UUID) {
        guard phase(id) == .paused else { return }
        if role.isManager {
            sendInstanceCommand(.resume, id: id)
        } else {
            resumeLocal(id)
        }
    }

    private func togglePauseLocal(_ id: UUID) {
        setPauseLocal(id, paused: phase(id) != .paused)
    }

    private func pauseLocal(_ id: UUID) {
        setPauseLocal(id, paused: true)
    }

    private func resumeLocal(_ id: UUID) {
        setPauseLocal(id, paused: false)
    }

    private enum PauseOperationResult: Equatable {
        case paused
        case running
        case superseded
    }

    private func isCurrentPauseSession(
        _ id: UUID,
        session: RuntimeSession,
        bridge: DisplayBridge
    ) -> Bool {
        sessions[id] == session
            && runtime.activeSessions[id] == session
            && runtime.isRunning(session: session)
            && phases[id] != .stopping
            && bridges[id] === bridge
    }

    private func isCurrentPauseOperation(
        _ id: UUID,
        session: RuntimeSession,
        bridge: DisplayBridge,
        token: UUID
    ) -> Bool {
        pauseOperationTokens[id] == token
            && isCurrentPauseSession(id, session: session, bridge: bridge)
    }

    private func finishPauseOperation(_ id: UUID, token: UUID) {
        guard pauseOperationTokens[id] == token else { return }
        pauseOperationTokens[id] = nil
        pauseOperationTasks[id] = nil
    }

    private func finishDisplayReconnect(_ id: UUID, token: UUID) {
        guard displayReconnectTokens[id] == token else { return }
        displayReconnectTokens[id] = nil
        displayReconnectTasks[id] = nil
    }

    @discardableResult
    private func invalidateDisplayReconnect(_ id: UUID) -> Task<Void, Never>? {
        displayReconnectTokens[id] = nil
        let task = displayReconnectTasks.removeValue(forKey: id)
        task?.cancel()
        return task
    }

    private func isCurrentDisplayReconnect(
        _ id: UUID,
        session: RuntimeSession,
        bridge: DisplayBridge,
        token: UUID
    ) -> Bool {
        displayReconnectTokens[id] == token
            && sessions[id] == session
            && runtime.activeSessions[id] == session
            && runtime.isRunning(session: session)
            && phases[id] == .running
            && bridges[id] === bridge
    }

    /// When a serialized pause/reconnect request is superseded, the phase is
    /// the last authoritative console state. Preserve it for the next queued
    /// request; only a dead/replaced session remains genuinely unknown.
    private func authoritativePauseResult(
        _ id: UUID,
        session: RuntimeSession,
        bridge: DisplayBridge
    ) -> PauseOperationResult {
        guard isCurrentPauseSession(id, session: session, bridge: bridge) else {
            return .superseded
        }
        switch phase(id) {
        case .paused:
            return .paused
        case .running:
            return .running
        default:
            return .superseded
        }
    }

    @discardableResult
    private func invalidatePauseOperation(_ id: UUID) -> Task<PauseOperationResult, Never>? {
        pauseOperationTokens[id] = nil
        let task = pauseOperationTasks.removeValue(forKey: id)
        task?.cancel()
        return task
    }

    /// Re-establish the authenticated ADB fence and managed display watcher
    /// after the emulator's guest CPU has resumed. The watcher is deliberately
    /// restarted only after Android reports boot completion again; starting it
    /// against a paused guest would turn an intentional pause into a helper
    /// timeout and leave the bridge in an ambiguous state.
    private func restartDisplayAfterResume(
        id: UUID,
        session: RuntimeSession,
        sdk: SDKInstallation,
        client: ADBClient,
        bridge: DisplayBridge,
        token: UUID
    ) async throws {
        guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
        try await client.waitUntilBooted(timeout: 15)
        guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
        let bootID = try await client.bootID()
        guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
        await client.setSessionFence(.init(runtimeSession: session, bootID: bootID, configRevision: 1))
        guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
        try await startDisplayWatcher(id: id, session: session, sdk: sdk, bootID: bootID)
        guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
            throw GuestDisplayWatcherSessionError.sessionChanged
        }
    }

    /// A failed pause must not strand the guest with its display/input path
    /// stopped. The pause command is bounded, so when it fails the runtime is
    /// kept running and the watcher is restored before the failure is shown.
    private func recoverDisplayAfterPauseFailure(
        id: UUID,
        session: RuntimeSession,
        sdk: SDKInstallation,
        client: ADBClient,
        bridge: DisplayBridge,
        token: UUID,
        pauseError: Error
    ) async -> PauseOperationResult {
        guard isCurrentPauseSession(id, session: session, bridge: bridge) else {
            return .superseded
        }
        guard pauseOperationTokens[id] == token else {
            return authoritativePauseResult(id, session: session, bridge: bridge)
        }
        do {
            try await restartDisplayAfterResume(
                id: id,
                session: session,
                sdk: sdk,
                client: client,
                bridge: bridge,
                token: token
            )
            guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                return authoritativePauseResult(id, session: session, bridge: bridge)
            }
            // The pause command failed, so the guest remained running. The
            // watcher is healthy again; resume the bridge's frame-consumption
            // gate only after that watcher restart has completed.
            bridge.setFrameConsumptionPaused(false)
            phases[id] = .running
            clearDisplayWatcherRecoveryIfReady(id, bridge: bridge)
            error = "Android could not be paused. It remains running."
            log(
                id,
                "Android pause failed but the display watcher was restored: \(pauseError.localizedDescription)",
                level: "error"
            )
            return .running
        } catch is CancellationError {
            return authoritativePauseResult(id, session: session, bridge: bridge)
        } catch {
            // A failed watcher restart must leave the VM stoppable and the
            // display fail-closed. Do not mark it paused when the guest is
            // still running but its presentation path needs reconnection.
            guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                return authoritativePauseResult(id, session: session, bridge: bridge)
            }
            await stopDisplayWatcher(
                id,
                expectedSession: session,
                preserveAutomaticRetryAttempt: true
            )
            guard isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                return authoritativePauseResult(id, session: session, bridge: bridge)
            }
            bridge.invalidateGuestDisplayOrientation()
            // The runtime is still running even though the orientation
            // watcher could not be restored. Keep starvation recovery tied to
            // that actual guest state; its own bounded attempt cap prevents a
            // repeated transport replacement loop.
            bridge.setFrameConsumptionPaused(false)
            phases[id] = .running
            progress[id] = "Display orientation is unavailable. Reconnect the display to retry."
            reportDisplayWatcherIssue(
                id,
                message: "Android could not be paused and its display is unavailable. Choose Device → Reconnect Display to try again.",
                detail: "Android pause failed: \(pauseError.localizedDescription). Display watcher recovery failed: \(error.localizedDescription)."
            )
            return .running
        }
    }

    private func recoverRunningAfterResumeFailure(
        id: UUID,
        session: RuntimeSession,
        bridge: DisplayBridge,
        token: UUID,
        resumeCommandSucceeded: Bool,
        error: Error
    ) async -> PauseOperationResult {
        guard isCurrentPauseSession(id, session: session, bridge: bridge) else {
            return .superseded
        }
        guard resumeCommandSucceeded else {
            // `emu avd resume` can fail before the guest CPU is released. In
            // that case retain the paused phase and leave the watcher stopped
            // rather than presenting a false running state or starting a
            // watchdog against a guest that may still be paused.
            guard pauseOperationTokens[id] == token else {
                return authoritativePauseResult(id, session: session, bridge: bridge)
            }
            bridge.setFrameConsumptionPaused(true)
            bridge.invalidateGuestDisplayOrientation()
            phases[id] = .paused
            progress[id] = "Android remains paused. Try Resume again."
            self.error = "Android could not resume. It remains paused. Choose Resume to try again."
            log(
                id,
                "Android resume command failed; the guest remains paused: \(error.localizedDescription)",
                level: "error"
            )
            return .paused
        }
        guard pauseOperationTokens[id] == token else {
            return authoritativePauseResult(id, session: session, bridge: bridge)
        }
        await stopDisplayWatcher(
            id,
            expectedSession: session,
            preserveAutomaticRetryAttempt: true
        )
        guard isCurrentPauseSession(id, session: session, bridge: bridge) else {
            return .superseded
        }
        guard pauseOperationTokens[id] == token else {
            return authoritativePauseResult(id, session: session, bridge: bridge)
        }
        bridge.invalidateGuestDisplayOrientation()
        // The runtime resume command may have succeeded even when the helper
        // could not be restarted. Keep the device in a running/stoppable
        // state and make the blocked display recovery explicit.
        bridge.setFrameConsumptionPaused(false)
        phases[id] = .running
        progress[id] = "Display orientation is unavailable. Reconnect the display to retry."
        reportDisplayWatcherIssue(
            id,
            message: "Android resumed, but its display is unavailable. Choose Device → Reconnect Display to try again.",
            detail: "Android resume/display recovery failed: \(error.localizedDescription)."
        )
        return .running
    }

    private func setPauseLocal(_ id: UUID, paused: Bool) {
        guard let session = sessions[id],
              let sdk = runtimeSDK(for: id),
              let bridge = bridges[id],
              let client = clients[id],
              phase(id) == .running || phase(id) == .paused else { return }
        let token = UUID()
        let previousTask = pauseOperationTasks[id]
        pauseOperationTokens[id] = token
        let reconnectTask = invalidateDisplayReconnect(id)
        let managedRootJob = managedRootJobs[id]
        cancelManagedRootControl(id)
        let task: Task<PauseOperationResult, Never> = Task { @MainActor [weak self] in
            guard let self else { return .superseded }
            defer { self.finishPauseOperation(id, token: token) }

            let previousResult = await previousTask?.value
            await reconnectTask?.value
            guard self.isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                return self.authoritativePauseResult(id, session: session, bridge: bridge)
            }
            await managedRootJob?.value
            guard self.isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                return self.authoritativePauseResult(id, session: session, bridge: bridge)
            }

            if paused {
                if previousResult == .paused {
                    self.phases[id] = .paused
                    return .paused
                }
                if previousResult == .running, self.phase(id) != .running {
                    self.phases[id] = .running
                }
                guard self.phase(id) == .running else { return .superseded }

                // Invalidate the presentation first. This synchronously
                // releases physical contacts through the bridge observer;
                // macro playback is fenced and released before the guest CPU
                // is paused, so no held input survives the transition.
                self.macroControllers[id]?.stop()
                // The guest is about to stop producing display frames. Fence
                // bridge starvation recovery before stopping the orientation
                // watcher so an intentional pause cannot look like transport
                // failure.
                bridge.setFrameConsumptionPaused(true)
                bridge.invalidateGuestDisplayOrientation()
                await self.stopDisplayWatcher(
                    id,
                    expectedSession: session,
                    preserveAutomaticRetryAttempt: true
                )
                guard self.isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                    let result = self.authoritativePauseResult(id, session: session, bridge: bridge)
                    if result == .running {
                        bridge.setFrameConsumptionPaused(false)
                    }
                    return result
                }
                do {
                    try await self.runtime.pause(session: session, sdk: sdk)
                } catch is CancellationError {
                    let result = self.authoritativePauseResult(id, session: session, bridge: bridge)
                    if result == .running {
                        bridge.setFrameConsumptionPaused(false)
                    }
                    return result
                } catch {
                    guard self.isCurrentPauseSession(id, session: session, bridge: bridge) else {
                        return .superseded
                    }
                    if self.pauseOperationTokens[id] == token {
                        return await self.recoverDisplayAfterPauseFailure(
                            id: id,
                            session: session,
                            sdk: sdk,
                            client: client,
                            bridge: bridge,
                            token: token,
                            pauseError: error
                        )
                    }
                    return self.authoritativePauseResult(id, session: session, bridge: bridge)
                }
                // Publish the console transition before checking the token.
                // A newer request may supersede this task while the command
                // is in flight; the next queued operation must still see the
                // guest's actual paused state.
                guard self.isCurrentPauseSession(id, session: session, bridge: bridge) else {
                    return .superseded
                }
                self.phases[id] = .paused
                guard self.pauseOperationTokens[id] == token else {
                    return self.authoritativePauseResult(id, session: session, bridge: bridge)
                }
                return .paused
            }

            if previousResult == .paused, self.phase(id) != .paused {
                self.phases[id] = .paused
            }
            if previousResult == .running {
                // The previous serialized operation established that the
                // guest is running before its watcher transition completed.
                // Rebuild the display fence without issuing a duplicate
                // resume command. This is the handoff used by a rapid
                // pause → resume → pause sequence when the old pause stopped
                // its watcher before reaching ADB.
                bridge.setFrameConsumptionPaused(false)
                do {
                    try await self.restartDisplayAfterResume(
                        id: id,
                        session: session,
                        sdk: sdk,
                        client: client,
                        bridge: bridge,
                        token: token
                    )
                    guard self.isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                        return self.authoritativePauseResult(id, session: session, bridge: bridge)
                    }
                    self.phases[id] = .running
                    self.clearDisplayWatcherRecoveryIfReady(id, bridge: bridge)
                    return .running
                } catch is CancellationError {
                    return self.authoritativePauseResult(id, session: session, bridge: bridge)
                } catch {
                    return await self.recoverRunningAfterResumeFailure(
                        id: id,
                        session: session,
                        bridge: bridge,
                        token: token,
                        resumeCommandSucceeded: true,
                        error: error
                    )
                }
            }
            guard self.phase(id) == .paused else { return .superseded }
            var resumeCommandSucceeded = false
            do {
                try await self.runtime.resume(session: session, sdk: sdk)
                resumeCommandSucceeded = true
                // Publish the console transition before any await that may
                // let a newer request supersede this task. This prevents a
                // queued pause from mistaking a successfully resumed guest
                // for the old paused phase.
                guard self.isCurrentPauseSession(id, session: session, bridge: bridge) else {
                    return .superseded
                }
                self.phases[id] = .running
                guard self.pauseOperationTokens[id] == token else {
                    bridge.setFrameConsumptionPaused(false)
                    return self.authoritativePauseResult(id, session: session, bridge: bridge)
                }
                try await self.restartDisplayAfterResume(
                    id: id,
                    session: session,
                    sdk: sdk,
                    client: client,
                    bridge: bridge,
                    token: token
                )
                guard self.isCurrentPauseOperation(id, session: session, bridge: bridge, token: token) else {
                    return self.authoritativePauseResult(id, session: session, bridge: bridge)
                }
                // The guest is running and the orientation watcher is back;
                // begin a fresh transport-silence observation window now.
                bridge.setFrameConsumptionPaused(false)
                self.clearDisplayWatcherRecoveryIfReady(id, bridge: bridge)
                return .running
            } catch is CancellationError {
                if resumeCommandSucceeded,
                   self.isCurrentPauseSession(id, session: session, bridge: bridge) {
                    bridge.setFrameConsumptionPaused(false)
                }
                return self.authoritativePauseResult(id, session: session, bridge: bridge)
            } catch {
                return await self.recoverRunningAfterResumeFailure(
                    id: id,
                    session: session,
                    bridge: bridge,
                    token: token,
                    resumeCommandSucceeded: resumeCommandSucceeded,
                    error: error
                )
            }
        }
        pauseOperationTasks[id] = task
    }

    func sendKey(_ id: UUID, _ code: Int) {
        guard phase(id) == .running else { return }
        if let bridge = bridges[id], let name = [3: "GoHome", 4: "GoBack", 187: "AppSwitch", 26: "Power"][code] {
            bridge.systemKey(name)
            return
        }
        guard let client = clients[id] else { return }
        Task { do { try await client.keyEvent(code) } catch { report(error, id: id) } }
    }

    func installAPK(_ id: UUID, url: URL? = nil) {
        guard let client = clients[id], let session = sessions[id], phase(id) == .running else { return }
        if apkInstallJobs[id] != nil {
            error = "An APK installation is already in progress for this device."
            return
        }
        if let url {
            install(url: url, client: client, id: id, expectedEpoch: session.epoch)
            return
        }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false; panel.message = "Choose an Android application to install."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in self?.install(url: url, client: client, id: id, expectedEpoch: session.epoch) }
        }
    }

    func isAPKInstallInProgress(_ id: UUID) -> Bool {
        apkInstallJobs[id] != nil
    }

    func cancelAPKInstall(_ id: UUID) {
        guard let job = apkInstallJobs[id] else { return }
        if apkInstallStatus[id] != "Cancelling…" {
            apkInstallStatus[id] = "Cancelling…"
            log(id, "Cancelling APK installation", level: "warning")
        }
        job.cancel()
    }

    private func install(url: URL, client: ADBClient, id: UUID, expectedEpoch: UUID) {
        guard phase(id) == .running,
              sessions[id]?.epoch == expectedEpoch,
              let currentClient = clients[id],
              currentClient === client
        else {
            error = "The Android session changed while choosing the APK. Try again."
            log(id, "APK installation rejected because the Android session changed", level: "warning")
            return
        }
        guard apkInstallJobs[id] == nil else {
            error = "An APK installation is already in progress for this device."
            return
        }
        let token = UUID()
        apkInstallTokens[id] = token
        apkInstallFilename[id] = url.lastPathComponent
        apkInstallStatus[id] = "Installing…"
        error = nil

        apkInstallJobs[id] = Task { [weak self] in
            guard let self else { return }
            do {
                guard self.isCurrentAPKInstall(id, token: token),
                      self.phase(id) == .running,
                      self.sessions[id]?.epoch == expectedEpoch,
                      let currentClient = self.clients[id],
                      currentClient === client
                else { throw OrbitError.message("The Android session changed before APK installation started.") }
                self.log(id, "Installing \(url.lastPathComponent)…")
                let hasSecurityScope = url.startAccessingSecurityScopedResource()
                defer {
                    if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
                }
                let response = try await client.install(url)
                guard self.isCurrentAPKInstall(id, token: token) else { return }
                self.apkInstallStatus[id] = "Installed"
                self.log(id, "Installed \(url.lastPathComponent): \(response.trimmingCharacters(in: .whitespacesAndNewlines))")
                self.clearAPKInstallJob(id, token: token)
            } catch is CancellationError {
                guard self.isCurrentAPKInstall(id, token: token) else { return }
                self.apkInstallStatus[id] = "Cancelled"
                self.log(id, "Cancelled APK installation for \(url.lastPathComponent)", level: "warning")
                self.clearAPKInstallJob(id, token: token)
            } catch {
                guard self.isCurrentAPKInstall(id, token: token) else { return }
                self.apkInstallStatus[id] = "Failed"
                self.report(error, id: id)
                self.clearAPKInstallJob(id, token: token)
            }
        }
    }

    private func isCurrentAPKInstall(_ id: UUID, token: UUID) -> Bool {
        apkInstallTokens[id] == token && apkInstallJobs[id] != nil
    }

    private func clearAPKInstallJob(_ id: UUID, token: UUID) {
        guard apkInstallTokens[id] == token else { return }
        apkInstallJobs[id] = nil
        apkInstallTokens[id] = nil
    }

    private func isCurrentStartJob(_ id: UUID, token: UUID) -> Bool {
        startJobTokens[id] == token
    }

    private func clearStartJob(_ id: UUID, token: UUID) {
        guard startJobTokens[id] == token else { return }
        startJobTokens[id] = nil
        jobs[id] = nil
    }

    private func invalidateAPKInstall(_ id: UUID) {
        apkInstallJobs[id]?.cancel()
        apkInstallJobs[id] = nil
        apkInstallTokens[id] = nil
        apkInstallFilename[id] = nil
        apkInstallStatus[id] = nil
    }

    func screenshot(_ id: UUID) {
        guard let client = clients[id] else { return }
        Task {
            do {
                let data = try await client.screenshot()
                let panel = NSSavePanel(); panel.allowedContentTypes = [.png]
                panel.nameFieldStringValue = "\(device(id)?.name ?? "Android") Screenshot.png"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try data.write(to: url, options: .atomic); log(id, "Saved screenshot")
            } catch { report(error, id: id) }
        }
    }

    func refreshObservation(_ id: UUID) {
        guard let client = clients[id] else { return }
        Task { do { observations[id] = try await client.observation() } catch { report(error, id: id) } }
    }

    func reconnectDisplay(_ id: UUID) {
        reconnectDisplay(id, automaticRetry: false)
    }

    @discardableResult
    private func reconnectDisplay(_ id: UUID, automaticRetry: Bool) -> Bool {
        if !automaticRetry {
            // A user action supersedes a delayed automatic retry, but keeps
            // the per-epoch attempt marker so a second automatic attempt
            // cannot start while this explicit operation is in flight.
            cancelDisplayWatcherAutomaticRetry(id)
        }
        guard let session = sessions[id],
              let bridge = bridges[id],
              let sdk = runtimeSDK(for: id),
              let client = clients[id],
              phase(id) == .running,
              pauseOperationTokens[id] == nil,
              displayReconnectTasks[id] == nil else { return false }
        let bridgeGenerationAtRequest = bridge.sessionGeneration
        let requestedFPS = activeConfigurations[id]?.maxFPS ?? device(id)?.configuration.maxFPS ?? DisplayFrameRatePolicy.conservativeFallback
        let token = UUID()
        displayReconnectTokens[id] = token
        let task: Task<Void, Never> = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishDisplayReconnect(id, token: token) }
            do {
                guard self.isCurrentDisplayReconnect(id, session: session, bridge: bridge, token: token) else {
                    return
                }
                let bootID = try await client.bootID()
                guard self.isCurrentDisplayReconnect(id, session: session, bridge: bridge, token: token) else {
                    return
                }
                // Reconnect Display is available only for a running guest;
                // clear any pause fence left by a failed transition before
                // rebuilding the native transport.
                bridge.setFrameConsumptionPaused(false)
                let restartWatcherOnly = self.displayWatcherNeedsRestart.contains(id)
                    && bridge.sessionGeneration == bridgeGenerationAtRequest
                    && bridge.canRestartGuestDisplayWatcherWithoutTransportReset
                if restartWatcherOnly {
                    // The watcher owns only orientation metadata. Keep the
                    // authenticated RuntimeBridge, IOSurface worker, and last
                    // valid lease alive while the guest compositor is idle.
                    // `invalidateGuestDisplayOrientation()` has already
                    // fenced input from the failure callback; repeating it is
                    // idempotent and makes this branch safe if the failure
                    // callback raced the user's reconnect action.
                    bridge.invalidateGuestDisplayOrientation()
                } else {
                    // A failed or never-established transport still needs the
                    // existing full bridge rebuild. The health predicate is
                    // intentionally conservative so a stale worker cannot be
                    // mistaken for a reusable authenticated display channel.
                    let bridgeResources = try self.displayBridgeResources()
                    try await bridge.start(
                        grpcPort: session.grpcPort,
                        tokenFile: nil,
                        discoveryDirectory: self.runtime.discoveryDirectory(session: session),
                        maxFPS: DisplayFrameRatePolicy.compatCaptureFPS(guestTargetFPS: requestedFPS),
                        guestTargetFPS: DisplayFrameRatePolicy.normalizedAndroidLaunchFPS(requested: requestedFPS),
                        runtimeBridgeScript: bridgeResources.script,
                        runtimePython: bridgeResources.python,
                        surfaceServiceName: session.surfaceServiceName,
                        surfaceServerPID: session.processID,
                        requireGuestDisplayOrientation: self.requiresGuestDisplayOrientation(
                            id: id,
                            session: session
                        )
                    )
                }
                guard self.isCurrentDisplayReconnect(id, session: session, bridge: bridge, token: token) else {
                    return
                }
                try await self.startDisplayWatcher(
                    id: id,
                    session: session,
                    sdk: sdk,
                    bootID: bootID
                )
                guard self.isCurrentDisplayReconnect(id, session: session, bridge: bridge, token: token) else {
                    return
                }
                // `startDisplayWatcher` may have only replayed a cached
                // state. Do not clear a recovery banner until the bridge has
                // accepted a fresh native frame and published its transform.
                self.clearDisplayWatcherRecoveryIfReady(id, bridge: bridge)
            } catch is CancellationError {
                return
            }
            catch {
                // A reconnect can outlive a stop/restart for the same device
                // ID. Do not report the old operation or invalidate the new
                // bridge when its session fence no longer matches.
                guard self.isCurrentDisplayReconnect(id, session: session, bridge: bridge, token: token) else {
                    return
                }
                bridge.invalidateGuestDisplayOrientation()
                self.progress[id] = "Display orientation is unavailable. Reconnect the display to retry."
                self.report(error, id: id)
            }
        }
        guard displayReconnectTokens[id] == token else { return false }
        displayReconnectTasks[id] = task
        return true
    }

    func snapshots(_ id: UUID) async throws -> [String] {
        guard let session = sessions[id], let sdk = runtimeSDK(for: id) else {
            throw OrbitError.message("Start the device before viewing snapshots.")
        }
        return try await runtime.snapshots(session: session, sdk: sdk)
    }

    func saveSnapshot(_ id: UUID, name: String) async throws {
        guard let session = sessions[id], let sdk = runtimeSDK(for: id) else {
            throw OrbitError.message("Start the device before saving a snapshot.")
        }
        try await runtime.saveSnapshot(session: session, name: name, sdk: sdk)
    }

    func deleteSnapshot(_ id: UUID, name: String) async throws {
        guard let session = sessions[id], let sdk = runtimeSDK(for: id) else {
            throw OrbitError.message("Start the device before deleting a snapshot.")
        }
        try await runtime.deleteSnapshot(session: session, name: name, sdk: sdk)
    }

    func restoreSnapshot(_ id: UUID, name: String) async throws {
        guard let session = sessions[id], let sdk = runtimeSDK(for: id), let client = clients[id] else { throw OrbitError.message("Start the device before restoring a snapshot.") }
        // Snapshot loading changes the guest boot identity and session epoch.
        // Reap the helper that is fenced to the old epoch before allowing the
        // restored runtime to publish a state to this bridge.
        await stopDisplayWatcher(id, expectedSession: session)
        guard sessions[id] == session else { throw ADBClientError.sessionChanged }
        bridges[id]?.invalidateGuestDisplayOrientation()
        await client.setSessionFence(nil)
        let restored: RuntimeSession
        do { restored = try await runtime.loadSnapshot(session: session, name: name, sdk: sdk) }
        catch {
            let observation = try? await client.observation()
            guard sessions[id] == session, phases[id] != .stopping else { throw ADBClientError.sessionChanged }
            await client.setSessionFence(.init(instanceID: id, sessionEpoch: session.epoch, bootID: observation?.bootID, configRevision: 1))
            if let observation, !observation.bootID.isEmpty, let bridge = bridges[id] {
                do {
                    try await startDisplayWatcher(
                        id: id,
                        session: session,
                        sdk: sdk,
                        bootID: observation.bootID
                    )
                } catch {
                    guard sessions[id] == session,
                          phases[id] != .stopping,
                          let currentBridge = bridges[id], currentBridge === bridge else {
                        throw error
                    }
                    currentBridge.invalidateGuestDisplayOrientation()
                    log(id, "Android display orientation watcher could not be restored after the snapshot operation: \(error.localizedDescription)", level: "error")
                }
            }
            throw error
        }
        guard sessions[id] == session, phases[id] != .stopping else { throw ADBClientError.sessionChanged }
        sessions[id] = restored
        phases[id] = .booting; progress[id] = "Reconnecting after snapshot restore…"
        do {
            try await client.waitUntilBooted()
            let observation = try await client.observation()
            observations[id] = observation
            await client.setSessionFence(.init(instanceID: id, sessionEpoch: restored.epoch, bootID: observation.bootID.isEmpty ? nil : observation.bootID, configRevision: 1))
            guard sessions[id] == restored,
                  runtime.activeSessions[id]?.epoch == restored.epoch,
                  phases[id] != .stopping,
                  !observation.bootID.isEmpty else { throw ADBClientError.sessionChanged }
            if bridges[id] != nil {
                try await startDisplayWatcher(
                    id: id,
                    session: restored,
                    sdk: sdk,
                    bootID: observation.bootID
                )
            }
            phases[id] = .running
            clearDisplayWatcherRecoveryIfReady(id)
            monitor(session: restored, client: client)
        } catch {
            guard sessions[id] == restored, phases[id] != .stopping else { throw error }
            bridges[id]?.invalidateGuestDisplayOrientation()
            monitor(session: restored, client: client)
            throw error
        }
    }

    func showData(_ id: UUID) {
        guard let instance = device(id) else { return }
        let directory = runtime.dataDirectory(for: instance)
        if FileManager.default.fileExists(atPath: directory.path) { NSWorkspace.shared.open(directory) }
        else { NSWorkspace.shared.open(store.baseURL) }
    }

    func revealRuntimeLog(_ id: UUID) {
        guard let instance = device(id) else { return }
        let directory = runtime.dataDirectory(for: instance).appendingPathComponent("runtime", isDirectory: true)
        let log = directory.appendingPathComponent("emulator.log")
        if FileManager.default.fileExists(atPath: log.path) { NSWorkspace.shared.open(log) }
        else if FileManager.default.fileExists(atPath: directory.path) { NSWorkspace.shared.open(directory) }
        else { showData(id) }
    }

    func log(_ id: UUID? = nil, _ message: String, level: String = "info") {
        activity.insert(.init(deviceID: id, level: level, message: message), at: 0)
        if activity.count > 500 { activity.removeLast(activity.count - 500) }
    }

    private func reportDisplayWatcherIssue(_ id: UUID, message: String, detail: String? = nil) {
        displayWatcherReportedIssues[id] = message
        error = message
        displayWatcherBannerOwner = id
        log(id, detail ?? message, level: "error")
    }

    private func clearDisplayWatcherIssue(_ id: UUID) {
        guard let message = displayWatcherReportedIssues.removeValue(forKey: id) else { return }
        // Another operation or another device may have replaced the banner.
        // A recovered watcher owns only the exact issue it reported.
        if displayWatcherBannerOwner == id, error == message { error = nil }
    }

    func report(_ error: Error, id: UUID? = nil) { self.error = error.localizedDescription; log(id, error.localizedDescription, level: "error") }

    /// Read only the end of the owned emulator log after a failed launch. The
    /// engine can emit the actionable reason after `runtime.start` throws, so
    /// this is deliberately bounded and detached from the main actor.
    nonisolated private static func readStartupLogTail(at url: URL) async -> String? {
        let limit = 64 * 1024
        return await Task.detached(priority: .utility) { () -> String? in
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            do {
                let end = try handle.seekToEnd()
                let start = end > UInt64(limit) ? end - UInt64(limit) : 0
                try handle.seek(toOffset: start)
                guard let data = try handle.read(upToCount: limit), !data.isEmpty else { return nil }
                return String(decoding: data, as: UTF8.self)
            } catch {
                return nil
            }
        }.value
    }

    /// Convert a known emulator startup failure into an action the user can
    /// take. Unknown failures intentionally retain their original message.
    nonisolated static func startupFailureMessage(fallback: String, logTail: String?) -> String {
        guard fallback == "The Android process exited before it finished starting.",
              let logTail,
              let match = diskSpaceFailureMatch(in: logTail)
        else { return fallback }

        return "Not enough space to start Android. Available: \(match.available) MB; required: \(match.required) MB. Free at least \(match.shortfall) MB, then try again. Open Runtime Log for details."
    }

    /// Classify only the two updater outcomes where retaining the installed
    /// signed Home is safe. Install, digest, signer, metadata, and session
    /// failures return nil so the startup task still fails loudly.
    nonisolated static func guestHomeStartupDecision(
        for error: GuestHomeUpdateError
    ) -> GuestHomeStartupDecision? {
        switch error {
        case .installedPackageIsNewer(
            let installedVersionCode,
            let installedVersionName,
            _,
            _
        ):
            return .keptNewerInstalled(
                versionCode: installedVersionCode,
                versionName: installedVersionName
            )
        case .sameVersionDifferentDigest(let versionCode, let versionName):
            return .keptSameVersionInstalled(versionCode: versionCode, versionName: versionName)
        default:
            return nil
        }
    }

    private struct DiskSpaceFailureMatch: Sendable {
        let available: String
        let required: String
        let shortfall: String
    }

    nonisolated private static func diskSpaceFailureMatch(in logTail: String) -> DiskSpaceFailureMatch? {
        let pattern = #"(?i)not enough space to create userdata partition[\s\S]*?available:\s*([0-9]+(?:\.[0-9]+)?)\s*MB[\s\S]*?need\s*([0-9]+(?:\.[0-9]+)?)\s*MB"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: logTail, range: NSRange(logTail.startIndex..., in: logTail)),
              let availableRange = Range(match.range(at: 1), in: logTail),
              let requiredRange = Range(match.range(at: 2), in: logTail),
              let availableValue = Double(logTail[availableRange]),
              let requiredValue = Double(logTail[requiredRange])
        else { return nil }

        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        let shortfall = max(0, requiredValue - availableValue)
        return DiskSpaceFailureMatch(
            available: String(logTail[availableRange]),
            required: String(logTail[requiredRange]),
            shortfall: formatter.string(from: NSNumber(value: shortfall)) ?? String(format: "%.2f", shortfall)
        )
    }

    private func finishStop(
        _ id: UUID,
        expectedSession: RuntimeSession? = nil,
        stopObservation: InstanceStopObservation? = nil
    ) {
        if let expectedSession, sessions[id] != expectedSession {
            return
        }
        if let stopObservation {
            lastStopObservations[id] = stopObservation
        }
        pauseOperationTokens[id] = nil
        pauseOperationTasks[id]?.cancel()
        pauseOperationTasks[id] = nil
        displayReconnectTokens[id] = nil
        displayReconnectTasks[id]?.cancel()
        displayReconnectTasks[id] = nil
        invalidateAPKInstall(id)
        cancelManagedRootControl(id)
        bridges[id]?.stop(); bridges[id] = nil; activeConfigurations[id] = nil; sessions[id] = nil; clients[id] = nil
        remoteADBSerials[id] = nil; remoteFrameFPS[id] = nil
        resolvedSDKByDevice[id] = nil
        verifiedManagedBindingByDevice.remove(id)
        clearDisplayWatcherAutomaticRetry(id)
        removeDisplayWatcherPresentationObserver(id)
        displayWatchers[id] = nil
        displayWatcherEpochs[id] = nil
        displayWatcherTokens[id] = nil
        displayWatcherNeedsRestart.remove(id)
        managedRootStatuses[id] = nil; adbRootStatuses[id] = nil; managedRootSuVerified[id] = nil; managedRootPackages[id] = nil; managedRootMessages[id] = nil
        monitors[id]?.cancel(); monitors[id] = nil
        inputCoordinators[id]?.reset()
        inputCoordinators[id] = nil
        var shouldResumeDeferredExplicitStart = false
        if case .instance(let instanceID) = role {
            instanceAutoStartTask?.cancel()
            instanceAutoStartTask = nil
            instanceAutoStartRequested = false
            let ownsDeferredExplicitStart = InstanceDeferredExplicitStartPolicy.owns(
                pending: deferredExplicitStarts[instanceID],
                activeIntentID: instanceLifecycleFence.activeIntentID,
                currentGeneration: instanceLifecycleFence.generation,
                phase: .stopped
            )
            shouldResumeDeferredExplicitStart = ownsDeferredExplicitStart && !instanceAutoStartSuppressed
            if ownsDeferredExplicitStart {
                // Start B was consumed while Stop A still owned the runtime.
                // Keep B's exact intent and generation through the terminal
                // heartbeat. If settings/controls currently suppress launch,
                // the marker remains valid until that suppression is lifted.
                if shouldResumeDeferredExplicitStart {
                    instanceAutoStartSuppressed = false
                }
            } else {
                deferredExplicitStarts[instanceID] = nil
                instanceLifecycleFence.finishStop()
                instanceLifecycleIntentID = nil
                // A manual Stop remains authoritative after cleanup. Only an
                // explicit Start clears this fence; resetting it here would
                // let a late command or scene reappearance launch the guest.
            }
        }
        phases[id] = .stopped; progress[id] = nil
        publishInstanceStatus(id: id)
        if shouldResumeDeferredExplicitStart {
            startInstanceIfNeeded()
        }
    }

    private func monitor(session: RuntimeSession, client: ADBClient) {
        monitors[session.deviceID]?.cancel()
        monitors[session.deviceID] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, self.sessions[session.deviceID]?.epoch == session.epoch else { return }
                guard self.runtime.isRunning(session: session) else {
                    self.cancelManagedRootControl(session.deviceID)
                    self.invalidateAPKInstall(session.deviceID)
                    let reconnectTask = self.invalidateDisplayReconnect(session.deviceID)
                    let pauseTask = self.invalidatePauseOperation(session.deviceID)
                    _ = await reconnectTask?.value
                    _ = await pauseTask?.value
                    await self.stopDisplayWatcher(session.deviceID, expectedSession: session)
                    guard self.sessions[session.deviceID] == session,
                          self.phases[session.deviceID] != .stopping,
                          !self.runtime.isRunning(session: session) else { return }
                    let stopObservation = self.makeStopObservation(
                        id: session.deviceID,
                        session: session,
                        source: .unexpectedExit
                    )
                    self.bridges[session.deviceID]?.stop(); self.bridges[session.deviceID] = nil
                    self.sessions[session.deviceID] = nil; self.clients[session.deviceID] = nil
                    self.resolvedSDKByDevice[session.deviceID] = nil
                    self.verifiedManagedBindingByDevice.remove(session.deviceID)
                    self.managedRootStatuses[session.deviceID] = nil; self.adbRootStatuses[session.deviceID] = nil; self.managedRootSuVerified[session.deviceID] = nil; self.managedRootPackages[session.deviceID] = nil; self.managedRootMessages[session.deviceID] = nil
                    self.activeConfigurations[session.deviceID] = nil
                    self.phases[session.deviceID] = .failed
                    self.progress[session.deviceID] = "The Android process exited. Open the runtime log for details."
                    self.log(session.deviceID, "Android process exited", level: "error")
                    if let stopObservation {
                        self.lastStopObservations[session.deviceID] = stopObservation
                    }
                    self.publishInstanceStatus(id: session.deviceID)
                    return
                }
                if self.phase(session.deviceID) == .paused || self.pauseOperationTasks[session.deviceID] != nil {
                    // Intentional pause and its bounded transition do not need
                    // periodic ADB observations; avoiding them keeps the
                    // paused guest quiet and prevents a transition timeout
                    // from being mistaken for a runtime failure.
                    continue
                }
                if let observation = try? await client.observation() {
                    self.observations[session.deviceID] = observation
                    if self.phase(session.deviceID) == .booting, !observation.bootID.isEmpty {
                        await client.setSessionFence(.init(runtimeSession: session, bootID: observation.bootID, configRevision: 1))
                        self.phases[session.deviceID] = .running; self.progress[session.deviceID] = nil
                    }
                }
            }
        }
    }
}
