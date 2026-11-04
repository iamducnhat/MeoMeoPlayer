import AppKit
import Foundation
import SwiftUI
import EmulatorCore

/// Marker used to reproduce SwiftPM's resource-bundle search without calling
/// the generated `Bundle.module` accessor. That accessor traps when a copied
/// per-instance app intentionally has no copied SwiftPM resource bundle.
private final class InstanceAppBundleResourceMarker {}

/// The same executable is used for the library manager and for a running
/// device.  The bundle metadata is the source of truth in a packaged app;
/// environment variables are kept as a development/test escape hatch.
enum OrbitAppRole: Equatable, Sendable {
    case manager
    case instance(UUID)

    static var current: OrbitAppRole {
        let info = Bundle.main.infoDictionary ?? [:]
        let role = (info["MeoMeoPlayerRole"] as? String) ?? ProcessInfo.processInfo.environment["MEOMEOPLAYER_ROLE"]
        guard role == "instance" else { return .manager }
        let value = (info["MeoMeoPlayerInstanceID"] as? String)
            ?? ProcessInfo.processInfo.environment["MEOMEOPLAYER_INSTANCE_ID"]
        guard let value, let id = UUID(uuidString: value) else { return .manager }
        return .instance(id)
    }

    var instanceID: UUID? {
        if case .instance(let id) = self { return id }
        return nil
    }

    var isManager: Bool {
        if case .manager = self { return true }
        return false
    }
}

enum InstanceCommand: String, Codable, Sendable, Equatable {
    case start
    case stop
    case pause
    case resume
    case open
    case settings
    case controls

    var requiresRuntimeEpoch: Bool {
        switch self {
        case .stop, .pause, .resume:
            return true
        case .start, .open, .settings, .controls:
            return false
        }
    }
}

/// Fences the child instance's implicit launch intent from a manual Stop.
///
/// The manager's start command intentionally has no runtime epoch because it
/// is also valid while the device is stopped.  A local stop therefore needs a
/// separate, process-local ordering fence: an older queued start must not
/// become an implicit restart, while a newly issued explicit Start must still
/// be able to resume the device.
struct InstanceLifecycleFence: Sendable, Equatable {
    private(set) var generation: UInt64 = 0
    private(set) var lastManualStopIssuedAt: Date?
    private(set) var activeIntentID: UUID?

    mutating func markManualStop(at issuedAt: Date) {
        generation &+= 1
        if lastManualStopIssuedAt.map({ issuedAt > $0 }) ?? true {
            lastManualStopIssuedAt = issuedAt
        }
    }

    @discardableResult
    mutating func beginExplicitStart(intentID: UUID = UUID()) -> UUID {
        generation &+= 1
        activeIntentID = intentID
        return intentID
    }

    @discardableResult
    mutating func beginImplicitStart() -> UUID {
        if let activeIntentID { return activeIntentID }
        let intentID = UUID()
        activeIntentID = intentID
        return intentID
    }

    mutating func finishStop() {
        activeIntentID = nil
    }

    func acceptsStartCommand(issuedAt: Date) -> Bool {
        guard let lastManualStopIssuedAt else { return true }
        return issuedAt > lastManualStopIssuedAt
    }

    func acceptsStopCommand(intentID: UUID?) -> Bool {
        guard let intentID else { return true }
        return activeIntentID == intentID
    }

    /// A Stop written for a Start that has not produced a runtime may arrive
    /// before the child has consumed that Start.  With no active intent yet,
    /// the only safe identity available is the lifecycle command's ordering
    /// relative to the child's manual-stop fence.  Once another intent is
    /// active, keep the normal exact-identity rule; a pre-runtime tombstone
    /// must never stop an unrelated implicit or replacement start.
    func acceptsPreRuntimeStopCommand(intentID: UUID, issuedAt: Date) -> Bool {
        if let activeIntentID {
            return activeIntentID == intentID
        }
        return acceptsStartCommand(issuedAt: issuedAt)
    }

    func acceptsDeferredLaunch(
        generation: UInt64,
        suppressed: Bool,
        phaseIsActive: Bool
    ) -> Bool {
        self.generation == generation && !suppressed && !phaseIsActive
    }
}

/// Manager-owned identity for a start command that may still be waiting for
/// the child process to publish its first matching heartbeat.  The record is
/// deliberately per-instance and keeps the command acknowledgement separate
/// from whatever stale process happens to be reporting in the meantime.
struct InstanceStartIntentRecord: Sendable, Equatable {
    let id: UUID
    let issuedAt: Date
    var commandPublished = false
    var observedActive = false
}

/// Decides whether a manager Stop may retire a Start that never reached a
/// child runtime.  This is deliberately narrower than accepting any terminal
/// heartbeat: the exact pending intent must still be unobserved, the status
/// must be an actual stopped record with no runtime or lifecycle identity, and
/// the per-instance child process must be absent.  Stale active records are
/// handled by the ordinary status fence instead of being reinterpreted here.
enum InstancePendingStartCancellationPolicy {
    static func shouldCancel(
        pendingIntent: InstanceStartIntentRecord?,
        statusPhase: DevicePhase?,
        statusRuntimeEpoch: UUID?,
        statusLifecycleIntentID: UUID?,
        childIsRunning: Bool
    ) -> Bool {
        guard let pendingIntent,
              !pendingIntent.observedActive,
              statusPhase == .stopped,
              statusRuntimeEpoch == nil,
              statusLifecycleIntentID == nil,
              !childIsRunning else {
            return false
        }
        return true
    }
}

/// An explicit Start that arrived while the previous runtime was still
/// stopping. The intent and lifecycle generation stay bound to that exact
/// command until the old runtime reaches its terminal state.
struct InstanceDeferredExplicitStart: Sendable, Equatable {
    let intentID: UUID
    let generation: UInt64
}

enum InstanceDeferredExplicitStartPolicy {
    static func owns(
        pending: InstanceDeferredExplicitStart?,
        activeIntentID: UUID?,
        currentGeneration: UInt64,
        phase: DevicePhase
    ) -> Bool {
        guard let pending,
              pending.intentID == activeIntentID,
              pending.generation == currentGeneration,
              phase == .stopped else {
            return false
        }
        return true
    }

    static func canResume(
        pending: InstanceDeferredExplicitStart?,
        activeIntentID: UUID?,
        currentGeneration: UInt64,
        phase: DevicePhase,
        autoStartSuppressed: Bool
    ) -> Bool {
        owns(
            pending: pending,
            activeIntentID: activeIntentID,
            currentGeneration: currentGeneration,
            phase: phase
        ) && !autoStartSuppressed
    }
}

/// A heartbeat may update the manager only when it belongs to the pending
/// start, an accepted observation, or a stop acknowledgement. This prevents
/// an older child (A) from replacing a newer explicit start intent (B), or
/// from clearing B with a terminal heartbeat that carries no matching
/// identity. A child-initiated
/// terminal heartbeat may use the legacy nil lifecycle shape only after the
/// manager has observed the exact pending intent and runtime epoch.
enum InstanceLifecycleStatusFence {
    /// Accept an observed status only when it belongs to the manager's exact
    /// pending intent. A stopped child clears its runtime/lifecycle fields
    /// before its terminal heartbeat. That legacy shape is accepted either
    /// when the manager's stop acknowledgement identifies the pending intent
    /// and runtime epoch, or when the manager has already observed the
    /// pending lifecycle intent and matching runtime epoch from the child.
    static func accepts(
        statusLifecycleIntentID: UUID?,
        statusRuntimeEpoch: UUID? = nil,
        statusStopObservationSessionEpoch: UUID? = nil,
        statusIsTerminal: Bool = false,
        pendingIntentID: UUID?,
        acknowledgedIntentID: UUID?,
        acknowledgedRuntimeEpoch: UUID? = nil,
        observedIntentID: UUID? = nil,
        observedRuntimeEpoch: UUID? = nil
    ) -> Bool {
        if let pendingIntentID {
            if statusLifecycleIntentID == pendingIntentID { return true }
            guard statusIsTerminal, statusLifecycleIntentID == nil else { return false }

            // A manager stop acknowledgement takes precedence over the
            // child-observation marker. A foreign acknowledgement must not
            // fall through to an otherwise matching observation marker.
            if let acknowledgedIntentID {
                guard acknowledgedIntentID == pendingIntentID else { return false }
                return terminalIdentityMatches(
                    statusRuntimeEpoch: statusRuntimeEpoch,
                    statusStopObservationSessionEpoch: statusStopObservationSessionEpoch,
                    expectedRuntimeEpoch: acknowledgedRuntimeEpoch
                )
            }

            // A child may clear its lifecycle fields before publishing its
            // terminal heartbeat. Accept that legacy shape only when the
            // manager's accepted active heartbeat proves both the pending
            // intent and the same runtime epoch.
            guard observedIntentID == pendingIntentID else { return false }
            return terminalIdentityMatches(
                statusRuntimeEpoch: statusRuntimeEpoch,
                statusStopObservationSessionEpoch: statusStopObservationSessionEpoch,
                expectedRuntimeEpoch: observedRuntimeEpoch
            )
        }
        if let acknowledgedIntentID {
            if statusLifecycleIntentID == acknowledgedIntentID { return true }
            guard statusIsTerminal, statusLifecycleIntentID == nil else { return false }
            return terminalIdentityMatches(
                statusRuntimeEpoch: statusRuntimeEpoch,
                statusStopObservationSessionEpoch: statusStopObservationSessionEpoch,
                expectedRuntimeEpoch: acknowledgedRuntimeEpoch
            )
        }
        if let observedIntentID {
            if statusLifecycleIntentID == observedIntentID { return true }
            guard statusIsTerminal, statusLifecycleIntentID == nil else { return false }
            return terminalIdentityMatches(
                statusRuntimeEpoch: statusRuntimeEpoch,
                statusStopObservationSessionEpoch: statusStopObservationSessionEpoch,
                expectedRuntimeEpoch: observedRuntimeEpoch
            )
        }
        return true
    }

    private static func terminalIdentityMatches(
        statusRuntimeEpoch: UUID?,
        statusStopObservationSessionEpoch: UUID?,
        expectedRuntimeEpoch: UUID?
    ) -> Bool {
        guard let expectedRuntimeEpoch else { return false }
        return statusRuntimeEpoch == expectedRuntimeEpoch
            || statusStopObservationSessionEpoch == expectedRuntimeEpoch
    }
}

/// The bounded terminal process observation written with the instance
/// heartbeat. It is deliberately one latest record, bound to the exact
/// runtime session epoch and engine PID, so a manager can distinguish an
/// actual waited exit from a stale status file or a vanished child app.
struct InstanceStopObservation: Codable, Sendable, Equatable {
    enum Source: String, Codable, Sendable {
        case orderlyStop
        case unexpectedExit
    }

    enum TerminationMode: String, Codable, Sendable {
        case graceful
        case sigtermEscalated
        case sigkillEscalated
        case observedUnexpectedExit
    }

    enum TerminationReason: String, Codable, Sendable {
        case exit
        case uncaughtSignal
    }

    let sessionEpoch: UUID
    let processID: Int32
    let exitStatus: Int32
    let observedAt: Date
    let source: Source
    let waitedForExit: Bool
    let terminationMode: TerminationMode
    /// Optional only for backward-compatible decoding of older heartbeats.
    /// Newly produced records always carry the Foundation termination reason.
    let terminationReason: TerminationReason?
}

struct InstanceCommandEnvelope: Codable, Sendable {
    let id: UUID
    let command: InstanceCommand
    let nonce: String
    let issuedAt: Date
    let runtimeEpoch: UUID?
    /// Binds a Stop to the Start intent that created the runtime. It is
    /// optional for backwards-compatible commands from older manager builds.
    let lifecycleIntentID: UUID?

    init(
        id: UUID,
        command: InstanceCommand,
        nonce: String,
        issuedAt: Date,
        runtimeEpoch: UUID? = nil,
        lifecycleIntentID: UUID? = nil
    ) {
        self.id = id
        self.command = command
        self.nonce = nonce
        self.issuedAt = issuedAt
        self.runtimeEpoch = runtimeEpoch
        self.lifecycleIntentID = lifecycleIntentID
    }
}

struct InstanceStatusEnvelope: Codable, Sendable {
    let id: UUID
    let phase: DevicePhase
    let processID: Int32?
    let runtimeEpoch: UUID?
    /// The current start/recovery intent. A manager can use this identity to
    /// stop a child before it has published a runtime epoch.
    let lifecycleIntentID: UUID?
    let updatedAt: Date
    let message: String?
    /// Optional fields were added after the original status protocol. Keep
    /// them optional so a manager can read a heartbeat written by an older
    /// child and still use its phase/process information.
    let remoteObservation: RuntimeObservation?
    let adbSerial: String?
    let frameFPS: Double?
    let stopObservation: InstanceStopObservation?

    init(
        id: UUID,
        phase: DevicePhase,
        processID: Int32?,
        runtimeEpoch: UUID?,
        updatedAt: Date,
        message: String?,
        lifecycleIntentID: UUID? = nil,
        remoteObservation: RuntimeObservation? = nil,
        adbSerial: String? = nil,
        frameFPS: Double? = nil,
        stopObservation: InstanceStopObservation? = nil
    ) {
        self.id = id
        self.phase = phase
        self.processID = processID
        self.runtimeEpoch = runtimeEpoch
        self.lifecycleIntentID = lifecycleIntentID
        self.updatedAt = updatedAt
        self.message = message
        self.remoteObservation = remoteObservation
        self.adbSerial = adbSerial
        self.frameFPS = frameFPS
        self.stopObservation = stopObservation
    }
}

/// A small, private, same-user control channel.  Each message is an atomic
/// file in a 0700 directory.  The manifest nonce prevents a stale command
/// from a previous generated bundle from controlling a newly-created app.
struct InstanceControlChannel: Sendable {
    let directory: URL
    let instanceID: UUID
    let nonce: String

    init(storeBase: URL, instanceID: UUID, nonce: String) throws {
        self.instanceID = instanceID
        self.nonce = nonce
        let root = storeBase
            .appendingPathComponent("Instances", isDirectory: true)
            .appendingPathComponent(instanceID.uuidString.lowercased(), isDirectory: true)
        self.directory = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    }

    var statusURL: URL { directory.appendingPathComponent("status.json") }
    var manifestURL: URL { directory.appendingPathComponent("manifest.json") }

    func write(
        _ command: InstanceCommand,
        issuedAt: Date = Date(),
        runtimeEpoch: UUID? = nil,
        lifecycleIntentID: UUID? = nil
    ) throws {
        let envelope = InstanceCommandEnvelope(
            id: instanceID,
            command: command,
            nonce: nonce,
            issuedAt: issuedAt,
            runtimeEpoch: runtimeEpoch,
            lifecycleIntentID: lifecycleIntentID
        )
        let data = try JSONEncoder.meoMeo.encode(envelope)
        let file = directory.appendingPathComponent("command-\(UUID().uuidString).json")
        try data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func readCommands() -> [InstanceCommandEnvelope] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        let now = Date()
        return names
            .filter { $0.hasPrefix("command-") && $0.hasSuffix(".json") }
            .compactMap { name -> (String, InstanceCommandEnvelope)? in
                let url = directory.appendingPathComponent(name)
                defer { try? fm.removeItem(at: url) }
                guard let data = try? Data(contentsOf: url),
                      let envelope = try? JSONDecoder.meoMeo.decode(InstanceCommandEnvelope.self, from: data),
                      envelope.id == instanceID,
                      envelope.nonce == nonce,
                      envelope.issuedAt <= now.addingTimeInterval(5),
                      envelope.issuedAt >= now.addingTimeInterval(-120)
                else { return nil }
                return (name, envelope)
            }
            .sorted {
                if $0.1.issuedAt != $1.1.issuedAt { return $0.1.issuedAt < $1.1.issuedAt }
                return $0.0 < $1.0
            }
            .map(\.1)
    }

    func write(status: InstanceStatusEnvelope) throws {
        let data = try JSONEncoder.meoMeo.encode(status)
        let temporary = directory.appendingPathComponent("status-\(UUID().uuidString).tmp")
        try data.write(to: temporary, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        let fm = FileManager.default
        if fm.fileExists(atPath: statusURL.path) {
            _ = try fm.replaceItemAt(statusURL, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: statusURL)
        }
    }

    func readStatus() -> InstanceStatusEnvelope? {
        guard let data = try? Data(contentsOf: statusURL),
              let status = try? JSONDecoder.meoMeo.decode(InstanceStatusEnvelope.self, from: data),
              status.id == instanceID
        else { return nil }
        return status
    }
}

/// Serializes command-directory I/O away from the instance app's main actor.
///
/// The channel still owns message validation and ordering. This actor only
/// schedules one filesystem drain at a time; command epoch checks and all
/// resulting UI/runtime actions remain on `AppModel`'s main actor.
actor InstanceCommandPoller {
    private let channel: InstanceControlChannel

    init(channel: InstanceControlChannel) {
        self.channel = channel
    }

    func poll() -> [InstanceCommandEnvelope] {
        guard !Task.isCancelled else { return [] }
        return channel.readCommands()
    }
}

/// Serializes child heartbeat writes away from the main actor.
///
/// The instance UI samples its state on `@MainActor`, but replacing the
/// heartbeat file is filesystem work and can briefly block AppKit/SwiftUI
/// presentation.  Only the newest not-yet-written snapshot is retained.  A
/// process-local generation makes the ordering explicit: a status from an
/// older runtime can never be written after a newer snapshot, even when a
/// stop/restart races with the 400 ms publisher tick.  `flush` is a barrier,
/// so the terminal stopped snapshot is committed before an orderly instance
/// shutdown returns.
final class InstanceStatusWriter: @unchecked Sendable {
    private struct Pending: Sendable {
        let generation: UInt64
        let status: InstanceStatusEnvelope
    }

    private let channel: InstanceControlChannel
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: Pending?
    private var draining = false
    private var nextGeneration: UInt64 = 0
    private var committedGeneration: UInt64 = 0
    private var waiters: [(generation: UInt64, continuation: CheckedContinuation<Void, Never>)] = []

    init(channel: InstanceControlChannel, label: String = "dev.meomeoplayer.instance-status-writer") {
        self.channel = channel
        queue = DispatchQueue(label: label, qos: .utility, autoreleaseFrequency: .workItem)
    }

    /// Enqueue a snapshot and return its monotonically increasing sequence.
    /// Intermediate heartbeats may be coalesced while a filesystem write is
    /// in progress; the newest state always replaces the older pending state.
    @discardableResult
    func enqueue(_ status: InstanceStatusEnvelope) -> UInt64 {
        lock.lock()
        nextGeneration &+= 1
        let generation = nextGeneration
        pending = Pending(generation: generation, status: status)
        let shouldStart = !draining
        if shouldStart { draining = true }
        lock.unlock()

        if shouldStart {
            queue.async { [weak self] in self?.drain() }
        }
        return generation
    }

    /// Enqueue a snapshot and suspend until that generation, or a newer
    /// generation which supersedes it, has completed its write attempt.
    /// Write errors preserve the existing heartbeat behavior (`try?` at the
    /// call site) while still releasing the shutdown barrier.
    func flush(_ status: InstanceStatusEnvelope) async {
        let generation = enqueue(status)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if committedGeneration >= generation {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append((generation: generation, continuation: continuation))
                lock.unlock()
            }
        }
    }

    private func drain() {
        while true {
            let item: Pending
            lock.lock()
            if let next = pending {
                pending = nil
                item = next
                lock.unlock()
            } else {
                draining = false
                let ready = takeReadyWaitersLocked()
                lock.unlock()
                resume(ready)
                return
            }

            // The dispatch queue is serial, and `committedGeneration` is
            // advanced only after a completed write attempt. Keep the guard
            // here as a second line of defense if this implementation is
            // changed to use more than one draining worker in the future.
            lock.lock()
            let shouldWrite = item.generation >= committedGeneration
            lock.unlock()
            if shouldWrite { try? channel.write(status: item.status) }

            lock.lock()
            if item.generation > committedGeneration {
                committedGeneration = item.generation
            }
            let ready = takeReadyWaitersLocked()
            lock.unlock()
            resume(ready)
        }
    }

    /// Must be called with `lock` held.  A newer committed generation also
    /// satisfies every older barrier because it supersedes that snapshot.
    private func takeReadyWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        guard !waiters.isEmpty else { return [] }
        var ready: [CheckedContinuation<Void, Never>] = []
        var pendingWaiters: [(generation: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
        pendingWaiters.reserveCapacity(waiters.count)
        for waiter in waiters {
            if waiter.generation <= committedGeneration {
                ready.append(waiter.continuation)
            } else {
                pendingWaiters.append(waiter)
            }
        }
        waiters = pendingWaiters
        return ready
    }

    private func resume(_ continuations: [CheckedContinuation<Void, Never>]) {
        for continuation in continuations { continuation.resume() }
    }
}

private enum MeoMeoDateCoding {
    private static func formatter(includeFractionalSeconds: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        var options: ISO8601DateFormatter.Options = [
            .withInternetDateTime,
            .withDashSeparatorInDate,
            .withColonSeparatorInTime,
        ]
        if includeFractionalSeconds {
            options.insert(.withFractionalSeconds)
        }
        formatter.formatOptions = options
        return formatter
    }

    static func encode(_ date: Date, into encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(formatter(includeFractionalSeconds: true).string(from: date))
    }

    static func decode(from decoder: Decoder) throws -> Date {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        if let date = formatter(includeFractionalSeconds: true).date(from: value)
            ?? formatter(includeFractionalSeconds: false).date(from: value) {
            return date
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Expected an ISO-8601 date with or without fractional seconds."
        )
    }
}

extension JSONEncoder {
    static var meoMeo: JSONEncoder {
        let encoder = JSONEncoder()
        // Foundation's shorthand `.iso8601` drops subsecond precision on
        // some SDKs. Lifecycle fences use Date ordering, so that can turn a
        // Stop followed by a Start in the same wall-clock second into an
        // ambiguous pair. Emit fractional seconds while retaining the
        // decoder's legacy no-fraction compatibility below.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            try MeoMeoDateCoding.encode(date, into: encoder)
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var meoMeo: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try MeoMeoDateCoding.decode(from: decoder)
        }
        return decoder
    }
}

/// Creates the lightweight child application used for one device. The child
/// contains its own executable and metadata, while the large runtime payload
/// remains in the validated manager bundle and is resolved explicitly at
/// runtime. This gives every instance a separate Dock identity without
/// duplicating the bundled Python/Android bridge.
enum InstanceAppBundle {
    static let roleKey = "MeoMeoPlayerRole"
    static let idKey = "MeoMeoPlayerInstanceID"
    static let nonceKey = "MeoMeoPlayerInstanceNonce"
    static let managerPathKey = "MeoMeoPlayerManagerPath"

    /// The manager build compiles the user-supplied Device.icon with actool.
    /// Keep this directory deliberately small: a child needs only the compiled
    /// icon payload, while all runtime resources continue to resolve from the
    /// validated manager bundle.
    private static let instanceIconDirectoryName = "InstanceAppIcon"
    private static let instanceIconResourceNames = ["Assets.car", "Device.icns"]

    /// LaunchServices uses this identifier for the Dock/process identity. It
    /// is deliberately derived only from the UUID, so two devices with the
    /// same display name still get separate applications.
    static func bundleIdentifier(for id: UUID) -> String {
        "dev.meomeoplayer.instance.\(id.uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
    }

    /// A child app contains only its executable and metadata. Its large
    /// runtime payload stays in the manager bundle and is resolved through a
    /// validated, same-build path recorded in the child Info.plist. Symlinks
    /// out of an app bundle are rejected by `codesign`, so this explicit
    /// resolver keeps each child signable without copying 100+ MB of Python.
    static var managerBundleURL: URL? {
        guard case .instance = OrbitAppRole.current,
              let path = Bundle.main.infoDictionary?[managerPathKey] as? String
        else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let executable = url.appendingPathComponent("Contents/MacOS/MeoMeoPlayer")
        let info = url.appendingPathComponent("Contents/Info.plist")
        guard url.pathExtension.lowercased() == "app",
              FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.fileExists(atPath: info.path),
              let data = try? Data(contentsOf: info),
              let values = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              values["CFBundleIdentifier"] as? String == "dev.meomeoplayer.emulator"
        else { return nil }
        return url
    }

    /// Resolve a resource only inside a validated manager app. Keeping this
    /// path construction here lets both AppModel and DisplayBridge use the
    /// same trust boundary instead of falling back to a checkout or a host
    /// Python installation in a generated child app.
    static func managerResourceURL(relativePath: String, managerBundle: URL? = nil) -> URL? {
        let root: URL
        if let managerBundle {
            root = managerBundle.standardizedFileURL
        } else if let managerBundleURL {
            root = managerBundleURL
        } else {
            root = Bundle.main.bundleURL.standardizedFileURL
        }
        let infoURL = root.appendingPathComponent("Contents/Info.plist")
        let executable = root.appendingPathComponent("Contents/MacOS/MeoMeoPlayer")
        guard root.pathExtension.lowercased() == "app",
              FileManager.default.isExecutableFile(atPath: executable.path),
              let data = try? Data(contentsOf: infoURL),
              let values = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              values["CFBundleIdentifier"] as? String == "dev.meomeoplayer.emulator"
        else { return nil }
        let candidate = root.appendingPathComponent("Contents/Resources", isDirectory: true)
            .appendingPathComponent(relativePath)
        return FileManager.default.isReadableFile(atPath: candidate.path) ? candidate : nil
    }

    static var runtimeBridgeScriptURL: URL? {
        runtimeBridgeScriptURL(from: nil)
    }

    static var runtimePythonURL: URL? {
        runtimePythonURL(from: nil)
    }

    static func runtimeBridgeScriptURL(from managerBundle: URL?) -> URL? {
        managerResourceURL(relativePath: "RuntimeBridge/runtime_bridge.py", managerBundle: managerBundle)
    }

    static func runtimePythonURL(from managerBundle: URL?) -> URL? {
        let candidates = [
            "RuntimeBridge/python/bin/python3.13",
            "RuntimeBridge/python/bin/python3",
            "RuntimeBridge/python/bin/python",
        ]
        return candidates.lazy.compactMap { managerResourceURL(relativePath: $0, managerBundle: managerBundle) }.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }

    /// Validate the optional compiled child icon payload before touching the
    /// generated child. A missing directory is the compatibility path for
    /// older manager fixtures and means the child keeps no private Resources
    /// directory. A present directory must be the exact two-file output of the
    /// macOS 27 icon compiler; silently accepting a partial payload would leave
    /// LaunchServices with a broken or inherited icon reference.
    private static func compiledInstanceIconDirectory(
        in managerBundle: URL,
        fileManager: FileManager = .default
    ) throws -> URL? {
        let directory = managerBundle
            .appendingPathComponent("Contents/Resources", isDirectory: true)
            .appendingPathComponent(instanceIconDirectoryName, isDirectory: true)
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            return nil
        }
        guard isDirectory.boolValue else {
            throw OrbitError.message(
                "The manager's \(instanceIconDirectoryName) resource is not a directory. "
                    + "Rebuild the app icons before creating an instance."
            )
        }

        let names = try fileManager.contentsOfDirectory(atPath: directory.path).sorted()
        let expectedNames = instanceIconResourceNames.sorted()
        guard names == expectedNames else {
            throw OrbitError.message(
                "The manager's \(instanceIconDirectoryName) resource is incomplete or contains unexpected files. "
                    + "Expected Assets.car and Device.icns; found \(names.joined(separator: ", "))."
            )
        }
        for name in expectedNames {
            let url = directory.appendingPathComponent(name)
            var isDirectory = ObjCBool(false)
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                throw OrbitError.message(
                    "The manager's \(instanceIconDirectoryName)/\(name) is not a regular icon file. "
                        + "Rebuild the app icons before creating an instance."
                )
            }
        }
        return directory
    }

    /// Install only the small compiled icon payload in the child bundle. The
    /// staged directory is moved into place after both files copy so a failed
    /// copy cannot leave a half-populated Resources directory. `nil` removes
    /// any stale icon payload from an older child and preserves the legacy
    /// no-Resources fixture behavior.
    private static func installCompiledInstanceIcon(
        from sourceDirectory: URL?,
        into contents: URL,
        fileManager: FileManager = .default
    ) throws -> Bool {
        let destination = contents.appendingPathComponent("Resources", isDirectory: true)
        if let sourceDirectory {
            let staging = contents.appendingPathComponent(".InstanceAppIcon-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: staging) }

            for name in instanceIconResourceNames {
                try fileManager.copyItem(
                    at: sourceDirectory.appendingPathComponent(name),
                    to: staging.appendingPathComponent(name)
                )
            }
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: staging, to: destination)
            return true
        }

        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        return false
    }

    /// Resolve a resource from an app's explicit Resources tree. Generated
    /// children may contain only their compiled icon files, so shared runtime
    /// resources are searched in the validated manager URL first.
    static func resourceURL(
        forResource name: String,
        withExtension suffix: String,
        subdirectory: String,
        managerBundle: URL? = nil
    ) -> URL? {
        var roots: [URL] = []
        if let managerBundle {
            roots.append(managerBundle.standardizedFileURL)
        } else if let managerBundleURL {
            roots.append(managerBundleURL)
        }
        roots.append(Bundle.main.bundleURL.standardizedFileURL)
        for root in roots {
            let candidate = root
                .appendingPathComponent("Contents/Resources", isDirectory: true)
                .appendingPathComponent(subdirectory, isDirectory: true)
                .appendingPathComponent("\(name).\(suffix)")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// Return the SwiftPM resource bundle when it is actually present.
    ///
    /// SwiftPM's generated `Bundle.module` accessor has a fatal-error branch
    /// for a missing bundle. A generated child app deliberately has no copied
    /// SwiftPM resource bundle, so this resolver mirrors the accessor's
    /// candidate paths while returning nil instead of evaluating that trap.
    static func swiftPackageResourceBundle(
        managerBundle: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bundle? {
        let bundleName = "MeoMeoPlayer_OrbitApp.bundle"
        var candidates: [URL] = []
        var seen: Set<String> = []

        func append(_ url: URL) {
            let standardized = url.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { return }
            candidates.append(standardized)
        }

        // SwiftPM supports this override for debug/test launches.  It points
        // directly at the resource bundle rather than at its parent.
        if let override = environment["PACKAGE_RESOURCE_BUNDLE_PATH"]
            ?? environment["PACKAGE_RESOURCE_BUNDLE_URL"] {
            append(URL(fileURLWithPath: override))
        }

        if let managerBundle {
            append(managerBundle.appendingPathComponent("Contents/Resources", isDirectory: true)
                .appendingPathComponent(bundleName, isDirectory: true))
        } else if let managerBundleURL {
            append(managerBundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
                .appendingPathComponent(bundleName, isDirectory: true))
        }

        if let resourceURL = Bundle.main.resourceURL {
            append(resourceURL.appendingPathComponent(bundleName, isDirectory: true))
        }
        if let markerResourceURL = Bundle(for: InstanceAppBundleResourceMarker.self).resourceURL {
            append(markerResourceURL.appendingPathComponent(bundleName, isDirectory: true))
        }
        // Direct `swift run` / command-line launches place the bundle beside
        // the executable rather than under a Contents/Resources directory.
        append(Bundle.main.bundleURL.appendingPathComponent(bundleName, isDirectory: true))

        for candidate in candidates {
            guard FileManager.default.fileExists(atPath: candidate.path),
                  let bundle = Bundle(url: candidate)
            else { continue }
            return bundle
        }
        return nil
    }

    static func swiftPackageResourceURL(
        forResource name: String,
        withExtension suffix: String,
        subdirectory: String,
        managerBundle: URL? = nil
    ) -> URL? {
        swiftPackageResourceBundle(managerBundle: managerBundle)?.url(
            forResource: name,
            withExtension: suffix,
            subdirectory: subdirectory
        )
    }

    /// Load the validated app resource before asking for development-only
    /// fallbacks.  The fallback closure is deliberately lazy because a
    /// generated SwiftPM accessor can trap when its bundle is not packaged.
    static func firstAvailableResource<Value>(
        preferred: URL?,
        fallback: () -> [URL],
        load: (URL) -> Value?
    ) -> Value? {
        if let preferred, let value = load(preferred) {
            return value
        }
        for url in fallback() {
            if let value = load(url) {
                return value
            }
        }
        return nil
    }

    /// Reconstruct an already-created child path without creating, signing or
    /// modifying the app. Manager relaunch uses the manifest as the source of
    /// truth so a device name change cannot make it select another UUID's app.
    static func existingURL(storeBase: URL, instanceID: UUID, deviceName: String? = nil) -> URL? {
        let channelDirectory = storeBase
            .appendingPathComponent("Instances", isDirectory: true)
            .appendingPathComponent(instanceID.uuidString.lowercased(), isDirectory: true)
        let manifestURL = channelDirectory.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: manifestURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = object["bundlePath"] as? String {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            if isChildBundle(url, inside: channelDirectory, instanceID: instanceID) { return url }
        }
        if let names = try? FileManager.default.contentsOfDirectory(at: channelDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]),
           let url = names.first(where: { isChildBundle($0, inside: channelDirectory, instanceID: instanceID) }) {
            return url
        }
        guard let deviceName else { return nil }
        let fallback = channelDirectory.appendingPathComponent("\(sanitizedName(deviceName)).app", isDirectory: true)
        return isChildBundle(fallback, inside: channelDirectory, instanceID: instanceID) ? fallback : nil
    }

    private static func isChildBundle(_ url: URL, inside directory: URL, instanceID: UUID) -> Bool {
        let directoryPath = directory.standardizedFileURL.path
        let urlPath = url.standardizedFileURL.path
        guard url.pathExtension.lowercased() == "app",
              urlPath.hasPrefix(directoryPath + "/"),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path)
        else { return false }
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let values = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return false }
        return values[idKey] as? String == instanceID.uuidString
    }

    static func make(
        device: DeviceInstance,
        storeBase: URL,
        managerBundle: URL = Bundle.main.bundleURL
    ) throws -> (url: URL, channel: InstanceControlChannel) {
        let id = device.id
        let instancesRoot = storeBase.appendingPathComponent("Instances", isDirectory: true)
        try FileManager.default.createDirectory(at: instancesRoot, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: instancesRoot.path)

        let channelDirectory = instancesRoot.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        let existingBundleURL = existingURL(storeBase: storeBase, instanceID: id, deviceName: device.name)
        // Keep the on-disk child name stable and independent from the user's
        // display name.  The UUID directory is the ownership boundary; the
        // Dock/window labels come from the generated Info.plist instead.
        let url = existingBundleURL ?? channelDirectory.appendingPathComponent("MeoMeo Android Device.app", isDirectory: true)
        let manifestURL = channelDirectory.appendingPathComponent("manifest.json")
        let existingNonce: String? = {
            guard let data = try? Data(contentsOf: manifestURL),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let value = object["nonce"] as? String
            else { return nil }
            return value
        }()
        let nonce = existingNonce ?? UUID().uuidString
        let channel = try InstanceControlChannel(storeBase: storeBase, instanceID: id, nonce: nonce)

        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)

        let bundleIdentifier = bundleIdentifier(for: id)
        let childIsRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).contains { !$0.isTerminated }

        // A manager relaunch may discover an existing running child. Never
        // rewrite its Info.plist, executable or signature while it is alive;
        // doing so invalidates the code signature of the running bundle.
        if childIsRunning {
            guard fm.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path) else {
                throw OrbitError.message("The running instance app for \(device.name) has no valid bundle metadata.")
            }
            return (url, channel)
        }

        // Validate the manager icon before mutating the child. Older manager
        // fixtures may omit this directory; a partial directory is an error
        // because it must never produce an apparently valid but broken Dock
        // icon.
        let compiledIconSource = try compiledInstanceIconDirectory(in: managerBundle, fileManager: fm)

        let executableSource = managerBundle.appendingPathComponent("Contents/MacOS/MeoMeoPlayer")
        let executableFallback = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
        let source = fm.isExecutableFile(atPath: executableSource.path) ? executableSource : executableFallback
        guard fm.isExecutableFile(atPath: source.path) else {
            throw OrbitError.message("MeoMeoPlayer's executable could not be located for the instance app.")
        }
        let executableDestination = macOS.appendingPathComponent("MeoMeoPlayer")
        if !childIsRunning, fm.fileExists(atPath: executableDestination.path) {
            try? fm.removeItem(at: executableDestination)
        }
        if !fm.fileExists(atPath: executableDestination.path) {
            try fm.copyItem(at: source, to: executableDestination)
        }

        // Copy only the compiled Device icon payload. Shared runtime
        // resources remain in the validated manager bundle and are resolved
        // explicitly at launch time.
        let hasPrivateInstanceIcon = try installCompiledInstanceIcon(
            from: compiledIconSource,
            into: contents,
            fileManager: fm
        )

        var info: [String: Any] = [:]
        let sourceInfo = managerBundle.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: sourceInfo),
           let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            info = object
        }
        // The Dock identity follows the emulator family name, while the
        // window title continues to use the user's device name. This keeps
        // several instances recognizable in the Dock without collapsing
        // their LaunchServices identities (the UUID bundle ID is unique).
        let dockDisplayName = dockDisplayName(for: device.name)
        info["CFBundleDisplayName"] = dockDisplayName
        info["CFBundleName"] = dockDisplayName
        info["CFBundleIdentifier"] = bundleIdentifier
        info["CFBundleExecutable"] = "MeoMeoPlayer"
        info["CFBundlePackageType"] = "APPL"
        info["LSMinimumSystemVersion"] = "27.0"
        // Only the manager owns the .meomeosystem document association. A
        // running device app must not become a second installer/handler in
        // LaunchServices when each instance is registered as its own app.
        info.removeValue(forKey: "CFBundleDocumentTypes")
        info.removeValue(forKey: "UTExportedTypeDeclarations")
        info[roleKey] = "instance"
        info[idKey] = id.uuidString
        info[nonceKey] = nonce
        info[managerPathKey] = managerBundle.standardizedFileURL.path
        // Never inherit the manager's Player icon. The child either declares
        // its private compiled Device icon or has no icon keys when using an
        // older manager fixture without InstanceAppIcon.
        info.removeValue(forKey: "CFBundleIconName")
        info.removeValue(forKey: "CFBundleIconFile")
        info.removeValue(forKey: "CFBundleIconFiles")
        if hasPrivateInstanceIcon {
            info["CFBundleIconName"] = "Device"
            info["CFBundleIconFile"] = "Device"
        }
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)

        let manifest: [String: Any] = [
            "instanceID": id.uuidString,
            "name": device.name,
            "displayName": dockDisplayName,
            "nonce": nonce,
            "managerBundle": managerBundle.standardizedFileURL.path,
            "bundlePath": url.standardizedFileURL.path,
            "bundleID": info["CFBundleIdentifier"] as? String ?? "",
            "createdAt": ISO8601DateFormatter().string(from: Date())
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try manifestData.write(to: channel.manifestURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: channel.manifestURL.path)

        // Ad-hoc signing keeps LaunchServices from treating the generated
        // child as a foreign binary. The child does not duplicate the
        // manager's large Python/bridge payload.
        try sign(url: url)
        try markBundleUpdated(url: url, fileManager: fm)
        return (url, channel)
    }

    private static func sign(url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", "--timestamp=none", url.path]
        let pipe = Pipe()
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "codesign failed"
            throw OrbitError.message(detail.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Refresh the outer bundle directory after all child contents and its
    /// signature are final. LaunchServices and Finder use this filesystem
    /// metadata when deciding whether to refresh a cached application icon.
    /// This is reached only after the stopped-child path above; a live child
    /// returns before any bundle mutation.
    private static func markBundleUpdated(url: URL, fileManager: FileManager = .default) throws {
        try fileManager.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
    }

    private static func sanitizedName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Android Device" : trimmed
        let allowed = base.map { character in
            character.isLetter || character.isNumber || character == " " || character == "-" || character == "_" ? character : "-"
        }
        let result = String(allowed).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "Android Device" : String(result.prefix(80))
    }

    static func dockDisplayName(for value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "MeoMeo Android Device"
        guard !trimmed.isEmpty else { return prefix }
        if trimmed.lowercased().hasPrefix(prefix.lowercased()) {
            return trimmed
        }
        if trimmed.lowercased() == "android device" {
            return prefix
        }
        // The managed system's default display name is "MeoMeo Android".
        // Keep the Dock label in the same family as generated devices without
        // repeating the prefix ("MeoMeo Android Device MeoMeo Android").
        if trimmed.lowercased() == "meomeo android" {
            return prefix
        }
        if trimmed.lowercased().hasPrefix("android device ") {
            return prefix + String(trimmed.dropFirst("Android Device".count))
        }
        return "\(prefix) \(trimmed)"
    }
}

struct InstanceAppView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    private func consumeControlsRequestIfNeeded() {
        guard model.pendingInstanceControlsID == id else { return }
        model.pendingInstanceControlsID = nil
        openWindow(id: "controls-editor", value: id)
    }

    private func consumeSettingsRequestIfNeeded() {
        guard model.pendingInstanceSettingsID == id else { return }
        model.pendingInstanceSettingsID = nil
        openWindow(id: "device-settings", value: id)
    }

    var body: some View {
        PlayerView(id: id, workspace: model.controlsWorkspace(id))
            .environmentObject(model)
            .onAppear {
                model.startInstanceIfNeeded()
                consumeSettingsRequestIfNeeded()
                consumeControlsRequestIfNeeded()
            }
            .onChange(of: model.pendingInstanceSettingsID) { _, _ in
                consumeSettingsRequestIfNeeded()
            }
            .onChange(of: model.pendingInstanceControlsID) { _, _ in
                consumeControlsRequestIfNeeded()
            }
            .navigationTitle(model.device(id)?.name ?? "MeoMeo Android Device")
    }
}
