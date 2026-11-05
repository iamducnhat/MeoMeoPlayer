import Foundation
import Combine
import CryptoKit
import EmulatorCore

#if canImport(Darwin)
import Darwin
#endif

/// Host-engine identity captured with one runtime session.  A session keeps
/// this record even when the app is reopened so lifecycle operations cannot
/// silently switch to whichever SDK the global settings currently discover.
public struct AndroidRuntimeEngineIdentity: Codable, Equatable, Sendable {
    public let enginePath: URL
    public let engineSHA256: String?
    public let receiptPath: URL?

    public init(enginePath: URL, engineSHA256: String? = nil, receiptPath: URL? = nil) {
        self.enginePath = enginePath
        self.engineSHA256 = engineSHA256
        self.receiptPath = receiptPath
    }
}

/// A renderer failure emitted by the emulator before Android has finished
/// booting.  These markers are deliberately narrow: ordinary `ERROR` output
/// and informational renderer lines must not tear down a healthy session.
internal struct AndroidRuntimeStartupFailureEvidence: Equatable, Sendable {
    internal enum Kind: String, Sendable {
        case openglInitialization
        case rendererStart
    }

    internal let kind: Kind
    /// Keep the original lines, including their case and punctuation.  The
    /// runtime log is the complete record; this bounded copy is for the
    /// immediate error shown to the caller and for focused tests.
    internal let rawLines: [String]

    internal var rawText: String {
        rawLines.joined(separator: "\n")
    }

    internal var diagnostic: String {
        switch kind {
        case .openglInitialization:
            return "OpenGL ES emulation could not be initialized"
        case .rendererStart:
            return "the Android renderer could not be started"
        }
    }

    internal var userMessage: String {
        "Android couldn’t start the graphics renderer. Open Runtime Log for details, then try again."
    }
}

/// Storage rules shared by the host preflight and the Android emulator's
/// first-boot userdata creation.  The 6 GiB floor and 1.2 safety factor match
/// the upstream emulator's Play Store/API-24 policy; keep this contract here
/// so a requested AVD size cannot pass one check and fail in the child later.
internal enum AndroidRuntimeStoragePolicy {
    internal static let minimumDataPartitionGB = 6
    internal static let dataPartitionSafetyNumerator: UInt64 = 6
    internal static let dataPartitionSafetyDenominator: UInt64 = 5
    internal static let bytesPerGiB: UInt64 = 1_073_741_824
    internal static let bytesPerMiB: Double = 1_048_576

    internal static func minimumDataPartitionGB(
        apiLevel: Int,
        imagePackage: String,
        imageVariant: String
    ) -> Int? {
        // This mirrors android-qemu2-glue/main.cpp: API >= 24 or a Play Store
        // image receives the upstream 6 GiB first-boot floor.
        guard apiLevel >= 24 ||
                imagePackage == ManagedAndroidSystem.packageID ||
                imageVariant.localizedCaseInsensitiveContains("playstore") else {
            return nil
        }
        return Self.minimumDataPartitionGB
    }

    internal static func requiredFreeBytes(dataPartitionGB: Int) -> UInt64 {
        guard dataPartitionGB > 0 else { return 0 }
        let partitionBytes = UInt64(dataPartitionGB) * Self.bytesPerGiB
        // Ceil(partitionBytes * 1.2) without floating-point rounding.
        return (partitionBytes * Self.dataPartitionSafetyNumerator +
                Self.dataPartitionSafetyDenominator - 1) /
            Self.dataPartitionSafetyDenominator
    }

    internal static func requiredFreeMB(dataPartitionGB: Int) -> Double {
        Double(requiredFreeBytes(dataPartitionGB: dataPartitionGB)) / Self.bytesPerMiB
    }

    internal static func formattedMB(_ bytes: UInt64) -> String {
        String(
            format: "%.2f",
            locale: Locale(identifier: "en_US_POSIX"),
            Double(bytes) / Self.bytesPerMiB
        )
    }

    internal static func unsupportedRequestMessage(
        requestedGB: Int,
        minimumGB: Int
    ) -> String {
        "Android needs at least \(minimumGB) GB of storage to set up. The current \(requestedGB) GB setting is too small; choose 8 GB or more, then try again."
    }

    /// Convert the emulator's known userdata-space fatal into short product
    /// copy. The complete line, including the path and surrounding startup
    /// output, remains in Runtime Log.
    internal static func startupFailureMessage(from output: String) -> String? {
        let pattern = #"(?i)not enough space to create userdata partition[\s\S]*?available:\s*([0-9]+(?:\.[0-9]+)?)\s*MB[\s\S]*?need\s*([0-9]+(?:\.[0-9]+)?)\s*MB"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                in: output,
                range: NSRange(output.startIndex..., in: output)
              ),
              let availableRange = Range(match.range(at: 1), in: output),
              let requiredRange = Range(match.range(at: 2), in: output),
              let available = Double(output[availableRange]),
              let required = Double(output[requiredRange]) else {
            return nil
        }

        let shortfall = max(0, required - available)
        let shortfallText = String(
            format: "%.2f",
            locale: Locale(identifier: "en_US_POSIX"),
            shortfall
        )
        return "Not enough space to start Android. Available: \(output[availableRange]) MB; required: \(output[requiredRange]) MB. Free at least \(shortfallText) MB, then try again. Open Runtime Log for details."
    }
}

/// Incremental scanner for the emulator process output.  `RunningProcess`
/// exposes bounded snapshots rather than a stream, so the cursor retains only
/// the current incomplete line and advances each stream independently.  That
/// prevents an old fatal line from being rediscovered on every poll while
/// still matching a marker split over two snapshots.
internal struct AndroidRuntimeStartupLogCursor: Equatable, Sendable {
    internal private(set) var stdoutOffset = 0
    internal private(set) var stderrOffset = 0

    private var stdoutPartialLine = ""
    private var stderrPartialLine = ""

    /// Keep each incremental scan bounded even if a child floods its pipe
    /// between monitor polls. The process capture itself is bounded too.
    private static let scanLimit = 256 * 1024

    internal init() {}

    internal mutating func scan(_ result: ProcessResult) -> AndroidRuntimeStartupFailureEvidence? {
        let stdoutEvidence = Self.scan(
            result.stdout,
            offset: &stdoutOffset,
            partialLine: &stdoutPartialLine
        )
        let stderrEvidence = Self.scan(
            result.stderr,
            offset: &stderrOffset,
            partialLine: &stderrPartialLine
        )
        return stdoutEvidence ?? stderrEvidence
    }

    private static func scan(
        _ data: Data,
        offset: inout Int,
        partialLine: inout String
    ) -> AndroidRuntimeStartupFailureEvidence? {
        if data.count < offset {
            // A capture reset is not expected from RunningProcess, but
            // treating it as a new stream is safer than using a stale offset.
            offset = 0
            partialLine = ""
        }
        guard data.count > offset else { return nil }

        let delta = Data(data.dropFirst(offset))
        offset = data.count
        let boundedDelta = delta.count > Self.scanLimit
            ? Data(delta.suffix(Self.scanLimit))
            : delta
        if delta.count > Self.scanLimit {
            // The retained suffix cannot safely be joined to a partial line
            // from before the bounded window.
            partialLine = ""
        }

        let text = partialLine + String(decoding: boundedDelta, as: UTF8.self)
        let lines = text
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
        if text.last?.isNewline == true {
            partialLine = ""
        } else {
            partialLine = lines.last ?? ""
        }
        return Self.detect(in: lines)
    }

    private static func detect(in lines: [String]) -> AndroidRuntimeStartupFailureEvidence? {
        let normalized = lines.map { $0.lowercased() }
        let marker: (Int, AndroidRuntimeStartupFailureEvidence.Kind)? = normalized.enumerated().compactMap { index, line in
            if line.contains("could not initialize opengl es emulation") {
                return (index, .openglInitialization)
            }
            if line.contains("could not start renderer") {
                return (index, .rendererStart)
            }
            return nil
        }.first
        guard let (markerIndex, kind) = marker else { return nil }

        // The emulator normally emits the dlopen cause immediately before
        // the two summary errors. Keep a small exact context window so the
        // raw symbol/path remains visible without returning an unbounded log.
        let lowerBound = max(0, markerIndex - 2)
        let upperBound = min(lines.count, markerIndex + 3)
        let context = Array(lines[lowerBound..<upperBound])
        return AndroidRuntimeStartupFailureEvidence(kind: kind, rawLines: context)
    }
}

/// Snapshot identity helpers are kept pure so the profile/Quick Boot contract
/// can be exercised without launching a VM.
internal enum AndroidRuntimeGPUProfilePolicy {
    internal static func fingerprint(for profile: GuestGPUProfile) throws -> String {
        // Package order is a presentation/detail difference, not a different
        // identity scope. Validate first and hash the canonical package order
        // so reordering an equivalent target list does not unnecessarily fence
        // Quick Boot or rewrite the applied runtime receipt.
        let activation = try profile.validatedActivation()
        var canonicalProfile = profile
        switch activation {
        case let .targeted(packages, _):
            canonicalProfile.targetPackages = packages
        case .automatic, .inactiveNoTargets:
            canonicalProfile.targetPackages = []
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(canonicalProfile)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    internal static func shouldBlockSnapshotLoad(
        appliedFingerprint: String?,
        requestedFingerprint: String,
        profile: GuestGPUProfile
    ) -> Bool {
        if let appliedFingerprint {
            return appliedFingerprint != requestedFingerprint
        }
        // Legacy receipts predate GPU profile persistence. Automatic and an
        // untargeted legacy profile both preserve native Quick Boot behavior;
        // only an actually targeted identity must cold boot until a trusted
        // receipt exists.
        return (try? profile.validatedActivation().isTargeted) ?? true
    }

    /// Runtime preflight diagnostics use the same validated model as launch.
    /// In particular, a decoded legacy explicit profile is reported as
    /// `inactive_no_targets`, rather than being mistaken for an active global
    /// Qualcomm override. A `.targeted` result is only a requested state; it
    /// is not native activation evidence until the scoped engine marker and
    /// its runtime observation are verified.
    internal static func identityStatus(
        for profile: GuestGPUProfile
    ) throws -> GuestGPUProfile.IdentityActivationStatus {
        try profile.validatedActivation().status
    }

    internal static func snapshotArguments(
        profile: GuestGPUProfile,
        quickBoot: Bool,
        snapshotLoadBlocked: Bool
    ) -> [String] {
        // Only a targeted guest identity gets its own cold-boot fence. An
        // explicit profile with no target packages is a legacy inactive
        // profile and must keep the native Automatic snapshot behavior.
        let isTargeted = (try? profile.validatedActivation().isTargeted) ?? true
        guard !isTargeted else { return ["-no-snapshot"] }
        guard quickBoot else { return ["-no-snapshot"] }
        return snapshotLoadBlocked ? ["-no-snapshot-load"] : []
    }
}

/// A session-local QEMU memory-floor experiment for matched QA runs.
///
/// The emulator's `-lowram` option is deliberately not a product setting:
/// it removes QEMU's API/large-screen minimum RAM guard and can change the
/// effective `-m` value without changing the saved AVD configuration. Keep
/// the opt-in bound to one exact device UUID and compile it out of release
/// builds. The UUID is read by the host argument builder only; the child
/// launch environment is left unchanged and the selector is not exposed to
/// SwiftUI. `ProcessRunner` may still carry ambient process environment
/// values into a child, so this policy makes no environment-stripping claim.
internal enum AndroidRuntimeQALowRAMPolicy {
    internal static let environmentKey = "MEOMEOPLAYER_QA_EXACT_MEMORY_DEVICE_ID"

    internal static func launchArguments(
        for deviceID: UUID,
        environment: [String: String]
    ) -> [String] {
#if DEBUG
        guard let rawID = environment[environmentKey],
              let selectedID = UUID(uuidString: rawID),
              selectedID == deviceID else {
            return []
        }
        return ["-lowram"]
#else
        return []
#endif
    }
}

/// The Android Emulator's `-android-serialno` contract.  This is deliberately
/// separate from the ADB transport serial (`emulator-<console port>`): the
/// former becomes a guest boot property, while the latter selects the private
/// ADB endpoint for a running session.
internal enum AndroidRuntimeSerialNumberPolicy {
    private static let allowedASCII = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-,".utf8
    )

    /// Build the pinned emulator's launch arguments for a saved Android serial.
    /// An empty profile field means the emulator's normal serial policy.  A
    /// non-empty value must match the engine's documented 7-bit ASCII
    /// `^[a-zA-Z0-9._-,]+$` contract before any AVD is created or rewritten.
    internal static func launchArguments(for serial: String) throws -> [String] {
        guard !serial.isEmpty else { return [] }
        guard serial.utf8.allSatisfy({ allowedASCII.contains($0) }) else {
            throw OrbitError.message(
                "The Android serial number must use 7-bit ASCII characters matching ^[a-zA-Z0-9._-,]+$."
            )
        }
        return ["-android-serialno", serial]
    }
}

/// Rejects only display sizes that are provably too large for the native
/// IOSurface producer's initial pool.  This is deliberately a lower-bound
/// check: the native allocator still remains authoritative because
/// IOSurfaceGetAllocSize can include row-stride and platform alignment.
internal enum AndroidRuntimeIOSurfacePreflight {
    /// Keep these values aligned with
    /// NativeRuntime/AndroidEngine/patches/new0011-iosurface-transport.md and
    /// meomeo_iosurface_capture.cpp.  This guard must not become a generic
    /// Android display-size limit.
    internal static let producerSlotCount: UInt64 = 3
    internal static let producerResidentBudgetBytes: UInt64 = 128 * 1024 * 1024

    internal static func validate(
        width: Int,
        height: Int,
        nativeTransportSelected: Bool
    ) throws {
        guard nativeTransportSelected else { return }
        guard width > 0, height > 0 else {
            throw OrbitError.message(
                "Native IOSurface display cannot start at \(width)×\(height): the requested dimensions are invalid."
            )
        }

        let (pixelCount, pixelOverflow) = UInt64(width).multipliedReportingOverflow(
            by: UInt64(height)
        )
        let (frameBytes, frameOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        let (requestedBytes, poolOverflow) = frameBytes.multipliedReportingOverflow(
            by: producerSlotCount
        )
        guard !pixelOverflow, !frameOverflow, !poolOverflow else {
            throw OrbitError.message(
                "Native IOSurface display cannot start at \(width)×\(height): the initial \(producerSlotCount)-slot RGBA allocation exceeds the checked integer range."
            )
        }

        guard requestedBytes <= producerResidentBudgetBytes else {
            throw OrbitError.message(
                "Native IOSurface display cannot start at \(width)×\(height): the initial \(producerSlotCount)-slot RGBA allocation requests \(requestedBytes) bytes, above the \(producerResidentBudgetBytes)-byte resident budget."
            )
        }
    }
}

/// A termination record bound to the exact runtime epoch that produced it.
/// Keeping this binding next to the observation prevents a late callback from
/// a previous process from being mistaken for the current device's stop.
/// It describes the owned Android engine PID; the separately hosted player
/// process has no safe lifecycle handle in this runtime path and remains an
/// explicit external-join input for native promotion evidence.
public struct RuntimeProcessTerminationObservation: Sendable, Equatable {
    public let sessionEpoch: UUID
    public let observation: ProcessTerminationObservation

    public init(sessionEpoch: UUID, observation: ProcessTerminationObservation) {
        self.sessionEpoch = sessionEpoch
        self.observation = observation
    }
}

/// Result of a fresh, read-only ownership scan for one generated AVD.  A
/// process match is a conflict even when its `session.json` is missing; an
/// empty result is safe only when the complete process listing was validated.
public enum AndroidRuntimeAVDOwnershipCheck: Sendable, Equatable {
    case absent
    case conflict(processID: Int32)
}

@MainActor
public final class AndroidRuntime: ObservableObject {
    public let baseDirectory: URL

    /// `adb emu kill` asks the emulator to stop through its own control
    /// channel.  Give QEMU enough bounded time to flush guest state and close
    /// emulator service/callback state before escalating to a host signal.  These values
    /// are deliberately finite so a broken emulator cannot leave the host
    /// lifecycle operation waiting forever.
    private static let emulatorGracefulShutdownTimeout: TimeInterval = 20
    private static let processTerminationGrace: TimeInterval = 4
    private static let processReapTimeout: TimeInterval = 3
    /// Guest package metadata and filesystem flushes have their own deadline.
    /// A failed barrier is diagnostic only: the host must still be able to
    /// stop a hung or partially booted emulator.
    private static let guestDurabilityBarrierTimeout = AndroidGuestDurabilityBarrier.hostTimeout
    /// Process discovery is deliberately bounded. A truncated `ps` result is
    /// unusable for ownership decisions, so callers fail closed when this
    /// cap is reached instead of treating a partial scan as empty.
    private static let processScanOutputLimit = 8 * 1024 * 1024
    private static let processRecordOutputLimit = 64 * 1024
    private static let processInspectionTimeout: TimeInterval = 3
    /// Renderer setup is reported on the emulator's own stdout/stderr before
    /// Android boot completes. Observe that bounded startup window so a QEMU
    /// process that is alive but unusable cannot hold AppModel in Booting for
    /// the full Android boot timeout.
    private static let startupRendererObservationTimeout: TimeInterval = 30
    private static let startupRendererObservationPollNanoseconds: UInt64 = 100_000_000
    /// A known renderer fatal does not need the normal 20-second graceful
    /// shutdown window. We still use the normal lifecycle path, but bound the
    /// orderly request before terminating the exact owned process.
    private static let startupRendererShutdownTimeout: TimeInterval = 1
    /// Managed launchers can briefly remain the process image before they
    /// exec the package-contained QEMU binary. Resolve that transition before
    /// publishing session metadata so observers and relaunch recovery retain
    /// the actual manifest-bound image. Unmanaged launchers keep the original
    /// single observation path below.
    /// Cold managed launches can spend several seconds in the SDK launcher
    /// before the package-contained QEMU image becomes visible to proc_pidpath.
    /// Keep this observation window finite, but long enough to cover that
    /// transition without weakening any ownership fence.
    /// With the interval below this gives the transition a 10-second
    /// observation window before the launch fails closed.
    private static let managedExecutableTransitionPolls = 100
    private static let managedExecutableTransitionPollIntervalNanoseconds: UInt64 = 100_000_000
    /// The SDK `emulator` launcher normally replaces itself with the selected
    /// QEMU binary.  Keep the additional executable fence deliberately small:
    /// only these two names may be accepted, and only when their exact regular
    /// files and hashes occur in the selected managed package inventory.
    private static let managedProcessExecutableRelativePaths: Set<String> = [
        "emulator/qemu/darwin-aarch64/qemu-system-aarch64",
        "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
    ]

    /// Netsim does not use the emulator controller's gRPC port as a namespace
    /// boundary.  The Android emulator and its child `netsimd` therefore get
    /// a fresh, instance-owned temporary directory for every launch.  Keep
    /// this below the instance runtime directory so it cannot collide with a
    /// second MeoMeoPlayer device or the user's global `/tmp` namespace.
    static let privateValidationWorkDirectoryName = "privatevalidationwork"

    @Published public private(set) var activeSessions: [UUID: RuntimeSession] = [:]
    @Published public private(set) var lingeringSessions: [RuntimeSession] = []
    /// Adoption publication is fail-closed across relaunches. A journal left
    /// between the two canonical instance moves is surfaced here so ordinary
    /// prepare/start cannot silently operate with a missing or ambiguous
    /// canonical instance.
    public private(set) var unresolvedManagedGuestUpgradeTransactions: [URL]
    public private(set) var lastProcessExitStatuses: [UUID: Int32] = [:]
    /// The latest actual termination observation for each device. This is
    /// intentionally bounded to one record per device; the instance
    /// heartbeat copies it into its durable terminal status before clearing
    /// the live session. The mode comes from RunningProcess' lifecycle path,
    /// never from the numeric exit status.
    public private(set) var lastProcessTerminationObservations: [UUID: RuntimeProcessTerminationObservation] = [:]
    /// Latest persisted guest durability evidence, bounded to one record per
    /// device. A pending/unverified receipt intentionally blocks safe cloning.
    public private(set) var guestDurabilityReceipts: [UUID: AndroidGuestDurabilityReceipt] = [:]
    /// The complete raw evidence remains in `emulator.log`; this bounded
    /// message lets a host observer explain a renderer startup teardown even
    /// when the process stayed alive long enough to outlive `start()`.
    @Published public private(set) var lastStartupFailureMessages: [UUID: String] = [:]

    private var preparedDevices: [UUID: PreparedDevice] = [:]
    /// A recovered emulator has no `PreparedDevice`, but it still needs the
    /// per-AVD kernel lease while the app owns the process. Keeping this map
    /// separate avoids reconstructing a fake `RunningProcess` during adopt.
    private var adoptedLaunchLeases: [UUID: AVDLaunchLease] = [:]
    /// Synchronous status APIs must never launch a blocking `ps` child on the
    /// main actor. This cache is populated only by the bounded async scan or
    /// by the just-verified launch path; an app-relaunch recovery therefore
    /// always performs the async scan before adoption.
    private var verifiedProcessOwnership: [UUID: ProcessOwnershipSignature] = [:]
    /// Netsimd is launched by QEMU and can outlive it. Keep the captured
    /// daemon bound to the exact session epoch so a late monitor callback can
    /// never clean up a replacement launch for the same device.
    private var ownedNetsimDaemons: [UUID: OwnedNetsimBinding] = [:]
    /// A failed capture/cleanup must retain the original launch namespace and
    /// epoch for a later, exact retry.  `prepare()` creates a fresh namespace
    /// before `start()` is called again, so this state must not live only on
    /// `PreparedDevice`.
    private var pendingNetsimCleanups: [UUID: PendingNetsimCleanup] = [:]
    /// Actor reentrancy permits another `start()` to enter while the bounded
    /// retry is awaiting `ps` or netsimd cleanup.  Serialize that retry per
    /// device before allowing a new launch to inspect the guard.
    private var pendingNetsimCleanupOperations: [UUID: UUID] = [:]
    /// Exactly one lifecycle owner may perform the asynchronous shutdown and
    /// netsimd cleanup for a session.  The process monitor and an explicit
    /// stop both resume on this actor after their awaits, so this token is the
    /// serialization fence that keeps the duplicate callback from touching a
    /// binding, metadata, or a newly published epoch.
    private var sessionLifecycleOperations: [UUID: SessionLifecycleOperation] = [:]
    public private(set) var lastNetsimCleanupReports: [UUID: OwnedNetsimDaemon.CleanupReport] = [:]
    public private(set) var lastNetsimCleanupErrors: [UUID: String] = [:]

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory.standardizedFileURL
        // Persisted session metadata is only a recovery candidate until the
        // bounded async ownership scan has verified its PID, UID, start time,
        // engine path, and AVD home. Do not publish it as a live session while
        // an app-relaunch scan is still pending.
        self.lingeringSessions = []
        self.unresolvedManagedGuestUpgradeTransactions = Self.scanUnresolvedAdoptionTransactions(
            at: self.baseDirectory
        )
    }

    /// Create a private netsim namespace for one launch.  The directory is
    /// deliberately created before QEMU starts; the child `netsimd` inherits
    /// `TMPDIR` from the emulator process.  A new leaf is used for every
    /// launch so a daemon left behind by a crashed emulator cannot be
    /// mistaken for the next session's namespace.
    static func makePrivateValidationTemporaryDirectory(
        runtimeDirectory: URL,
        sessionID: UUID = UUID()
    ) throws -> URL {
        let manager = FileManager.default
        let runtime = runtimeDirectory.standardizedFileURL
        guard Self.isOwnedDirectory(runtime) else {
            throw OrbitError.message("Android runtime directory is missing or is a symbolic link: \(runtime.path)")
        }

        let namespaceRoot = runtime.appendingPathComponent(
            Self.privateValidationWorkDirectoryName,
            isDirectory: true
        ).standardizedFileURL
        if manager.fileExists(atPath: namespaceRoot.path) {
            guard Self.isOwnedDirectory(namespaceRoot) else {
                throw OrbitError.message("Private netsim work directory is not a real directory: \(namespaceRoot.path)")
            }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: namespaceRoot.path)
        } else {
            try manager.createDirectory(
                at: namespaceRoot,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard Self.isOwnedDirectory(namespaceRoot) else {
            throw OrbitError.message("Private netsim work directory failed ownership validation: \(namespaceRoot.path)")
        }

        let namespace = namespaceRoot.appendingPathComponent(
            "netsim-\(sessionID.uuidString.lowercased())",
            isDirectory: true
        ).standardizedFileURL
        guard !manager.fileExists(atPath: namespace.path), !Self.isSymbolicLink(namespace) else {
            throw OrbitError.message("Private netsim namespace already exists or is a symbolic link: \(namespace.path)")
        }
        try manager.createDirectory(
            at: namespace,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: namespace.path)
        guard Self.isOwnedDirectory(namespace) else {
            throw OrbitError.message("Private netsim namespace failed ownership validation: \(namespace.path)")
        }
        return namespace
    }

    /// Validate a previously created namespace immediately before a launch.
    /// This catches an unexpected replacement or symlink race after prepare.
    static func validatedPrivateValidationTemporaryDirectory(_ directory: URL) throws -> URL {
        let value = directory.standardizedFileURL
        guard Self.isOwnedDirectory(value) else {
            throw OrbitError.message("Private netsim TMPDIR must be a real 0700 directory: \(value.path)")
        }
        let permissions = try FileManager.default.attributesOfItem(atPath: value.path)[.posixPermissions] as? NSNumber
        guard ((permissions?.intValue ?? 0) & 0o777) == 0o700 else {
            throw OrbitError.message("Private netsim TMPDIR must have mode 0700: \(value.path)")
        }
        return value
    }

    /// The emulator expects the POSIX temporary-directory value to end in a
    /// separator.  Keep the trailing slash in one place for QEMU and all
    /// inherited children, including `netsimd`.
    static func privateValidationTemporaryDirectoryEnvironmentValue(_ directory: URL) throws -> String {
        let value = try validatedPrivateValidationTemporaryDirectory(directory)
        return value.path.hasSuffix("/") ? value.path : value.path + "/"
    }

    private static func isOwnedDirectory(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeDirectory else {
            return false
        }
        return true
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    /// Return the only directory that belongs to one Orbit device.  Device
    /// identity/store files live elsewhere; resetting this directory removes
    /// only this runtime's AVD, userdata, snapshots, logs and session state.
    public func dataDirectory(for instance: DeviceInstance) -> URL {
        baseDirectory.appendingPathComponent("instances/\(instance.id.uuidString)", isDirectory: true)
    }

    /// The one system-package destination coordinated with the managed-system
    /// installer. Adoption never accepts an arbitrary current-system path:
    /// the receipt and staged transaction must both bind this canonical
    /// location so the external install phase has an unambiguous target.
    private func canonicalManagedSystemURL() -> URL {
        baseDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("Systems/MeoMeoAndroid.meomeosystem", isDirectory: true)
            .standardizedFileURL
    }

    /// The SDK publishes discovery in the macOS user cache, independently of
    /// ANDROID_EMULATOR_HOME. Restrict the reader to this process's exact PID
    /// file; never scan the tokens of unrelated emulators.
    public func discoveryDirectory(session: RuntimeSession) -> URL? {
        guard session.processID > 0 else { return nil }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent("TemporaryItems/avd/running/pid_\(session.processID).ini")
    }

    /// Perform a fresh, read-only process ownership scan for one generated
    /// AVD. This is intentionally separate from the cache-only status APIs:
    /// an engine can exist after its child app loses `session.json`, and that
    /// engine must still block a manager from declaring the instance stopped.
    /// `processSnapshotsAsync()` throws on timeout, truncation, or malformed
    /// output, so callers fail closed instead of treating an indeterminate
    /// scan as proof of absence.
    public func checkAVDOwnership(for instance: DeviceInstance) async throws -> AndroidRuntimeAVDOwnershipCheck {
        let paths = paths(for: instance)
        guard let collision = try await existingAVDProcess(
            avdName: paths.avdName,
            avdHome: paths.avdHome,
            avdDirectory: paths.avdDirectory
        ) else {
            return .absent
        }
        return .conflict(processID: collision.pid)
    }

    /// Compatibility spelling for the two-argument display bridge API.  The
    /// bridge accepts either a token file or this discovery directory and
    /// resolves `pid_*_info.ini` itself.
    public func grpcTokenFile(session: RuntimeSession) -> URL? {
        discoveryDirectory(session: session)
    }

    /// Return the last complete ownership result without launching a child
    /// process. App-relaunch callers must prime this cache with
    /// `discoverLingeringSessionsAsync()` before adoption. Keeping this
    /// compatibility surface nonblocking is essential because it is called
    /// from synchronous main-actor status and reset paths.
    @discardableResult
    public func discoverLingeringSessions() -> [RuntimeSession] {
        let sessions = lingeringSessions.filter {
            $0.processID > 0 && processIsAlive($0.processID)
        }
        lingeringSessions = sessions
        return sessions
    }

    /// Perform the fresh, bounded ownership scan used during app-relaunch
    /// recovery. The scan drains both output streams concurrently through
    /// `ProcessRunner`, has a finite timeout, and refuses to adopt a session
    /// unless the complete PID/UID/start-time/engine/AVD fence matches. A
    /// failed or incomplete process listing is thrown so callers cannot
    /// interpret it as an empty orphan set and launch blindly.
    @discardableResult
    public func discoverLingeringSessionsAsync() async throws -> [RuntimeSession] {
        let snapshots = try await processSnapshotsAsync()
        var sessions: [RuntimeSession] = []
        var verified: [UUID: ProcessOwnershipSignature] = [:]
        for record in Self.readPersistedSessionRecords(from: baseDirectory) {
            guard record.session.processID > 0,
                  processIsAlive(record.session.processID),
                  let scanned = snapshots.first(where: { $0.pid == record.session.processID }) else {
                continue
            }
            guard let executablePath = Self.processExecutablePath(pid: scanned.pid) else {
                throw OrbitError.message(
                    "Could not verify Android process \(scanned.pid): executable path inspection failed; refusing recovery."
                )
            }
            let snapshot = ProcessSnapshot(
                pid: scanned.pid,
                uid: scanned.uid,
                startSignature: scanned.startSignature,
                executablePath: executablePath,
                arguments: scanned.arguments
            )
            guard ownsProcess(record, snapshot: snapshot) else { continue }
            sessions.append(record.session)
            verified[record.session.deviceID] = ProcessOwnershipSignature(
                pid: snapshot.pid,
                uid: snapshot.uid,
                startSignature: snapshot.startSignature,
                enginePath: snapshot.executablePath.standardizedFileURL,
                avdHome: record.avdHome.standardizedFileURL
            )
        }
        verifiedProcessOwnership = verified
        lingeringSessions = sessions
        return sessions
    }

    public func isRunning(session: RuntimeSession) -> Bool {
        if let active = activeSessions[session.deviceID] {
            guard active == session else { return false }
            if let process = preparedDevices[session.deviceID]?.process {
                return process.processID == session.processID && process.isRunning
            }
            guard let record = persistedSession(for: session.deviceID), record.session == session else {
                return false
            }
            return ownsProcessFromCache(record)
        }
        guard let record = persistedSession(for: session.deviceID), record.session == session else {
            return false
        }
        return ownsProcessFromCache(record)
    }

    /// Return the engine captured when this session was started.  Old session
    /// metadata has no engine fields and intentionally returns nil, allowing
    /// the official SDK path to remain backward compatible.
    public func engineIdentity(for session: RuntimeSession) -> AndroidRuntimeEngineIdentity? {
        if let active = activeSessions[session.deviceID], active == session,
           let prepared = preparedDevices[session.deviceID] {
            return prepared.engineIdentity
        }
        guard let record = persistedSession(for: session.deviceID), record.session == session else {
            return nil
        }
        return record.engineIdentity
    }

    /// Return the managed distribution identity captured for a session.  A
    /// legacy SDK session has no binding and deliberately returns nil.
    public func distributionIdentity(for session: RuntimeSession) -> AndroidRuntimeDistributionIdentity? {
        if let active = activeSessions[session.deviceID], active == session,
           let prepared = preparedDevices[session.deviceID] {
            return prepared.distributionIdentity
        }
        guard let record = persistedSession(for: session.deviceID), record.session == session else {
            return nil
        }
        return record.distributionIdentity
    }

    /// Resolve the exact verified toolchain captured by a managed session for
    /// recovery.  This returns nil for old SDK metadata rather than guessing a
    /// current global SDK.  Before returning a binding, validate the persisted
    /// paths, private package root, executable types, and both tool hashes so
    /// recovery never executes an arbitrary path recorded in JSON.
    public func runtimeBinding(for session: RuntimeSession) throws -> SDKInstallation? {
        if let active = activeSessions[session.deviceID], active == session,
           let prepared = preparedDevices[session.deviceID],
           let distribution = prepared.distributionIdentity {
            try validateRuntimeBinding(
                sdk: prepared.sdk,
                distribution: distribution,
                image: prepared.image
            )
            return prepared.sdk
        }
        guard let record = persistedSession(for: session.deviceID), record.session == session,
              let distribution = record.distributionIdentity,
              let sdkRoot = record.sdkRoot,
              let enginePath = record.enginePath,
              let adbPath = record.adbPath,
              let imagePackage = record.imagePackage else {
            return nil
        }
        let imageDirectory = record.imageDirectory
        let sdk = SDKInstallation(root: sdkRoot, emulator: enginePath, adb: adbPath)
        let image = AndroidSystemImage(
            package: imagePackage,
            apiLevel: ManagedAndroidSystem.apiLevel,
            variant: "managed",
            abi: "arm64-v8a",
            directory: imageDirectory
        )
        try validateRuntimeBinding(sdk: sdk, distribution: distribution, image: image)
        return sdk
    }

    /// Reattach the app to an emulator that survived an app crash or reopen.
    /// This adopts only the exact persisted Orbit record and process; it does
    /// not create a fake RunningProcess or an exit monitor, because the host
    /// process that launched the emulator is already gone.  The new epoch
    /// invalidates stale ADB/display handles while keeping the guest running.
    @discardableResult
    public func adoptLingeringSession(session: RuntimeSession) async throws -> RuntimeSession {
        guard sessionLifecycleOperations[session.deviceID] == nil else {
            throw OrbitError.message("The runtime session is still completing a lifecycle operation")
        }
        guard activeSessions[session.deviceID] == nil else {
            guard activeSessions[session.deviceID] == session else {
                throw OrbitError.message("A different runtime session is already active for this device")
            }
            return session
        }
        guard let record = persistedSession(for: session.deviceID), record.session == session else {
            throw OrbitError.message("No matching persisted MeoMeoPlayer runtime session was found")
        }
        guard record.adbServerPort > 5037 else {
            throw OrbitError.message("The persisted runtime has no private ADB server port; refusing recovery")
        }
        guard let snapshot = try await processSnapshotAsync(pid: record.session.processID),
              ownsPersistedSession(record, snapshot: snapshot) else {
            throw OrbitError.message("The recorded PID or AVD no longer matches this MeoMeoPlayer runtime")
        }

        let launchLease = try acquireAVDLaunchLease(
            avdHome: record.avdHome,
            runtimeDirectory: record.runtimeDirectory,
            avdName: record.avdName
        )

        var adopted = record.session
        adopted.epoch = UUID()
        adopted.startedAt = Date()
        var updated = record
        updated.session = adopted
        do {
            try writePersistedSession(updated)
        } catch {
            launchLease.release()
            throw error
        }
        adoptedLaunchLeases[adopted.deviceID] = launchLease
        verifiedProcessOwnership[adopted.deviceID] = ProcessOwnershipSignature(
            pid: snapshot.pid,
            uid: snapshot.uid,
            startSignature: snapshot.startSignature,
            enginePath: snapshot.executablePath.standardizedFileURL,
            avdHome: record.avdHome.standardizedFileURL
        )
        activeSessions[adopted.deviceID] = adopted
        lingeringSessions.removeAll { $0.deviceID == adopted.deviceID }
        return adopted
    }

    /// Async variant that verifies the recorded PID and AVD through `/bin/ps`
    /// without using a shell.  It is useful to the app's boot/reopen poller.
    public func isRunning(session: RuntimeSession, sdk: SDKInstallation) async -> Bool {
        if let active = activeSessions[session.deviceID] {
            guard active == session else { return false }
            if let process = preparedDevices[session.deviceID]?.process {
                return process.processID == session.processID && process.isRunning
            }
            guard let record = persistedSession(for: session.deviceID), record.session == session else {
                return false
            }
            guard processIsAlive(record.session.processID) else { return false }
            return await ownsProcessAsync(record)
        }
        guard let record = persistedSession(for: session.deviceID), record.session == session else {
            return false
        }
        guard processIsAlive(record.session.processID) else { return false }
        return await ownsProcessAsync(record)
    }

    /// Remove one stopped Orbit device's runtime data.  This never traverses
    /// outside `dataDirectory(for:)` and refuses to reset a live process.
    public func reset(instance: DeviceInstance) throws {
        if sessionLifecycleOperations[instance.id] != nil {
            throw OrbitError.message("The private netsimd cleanup is still in progress; preserve the runtime data for inspection")
        }
        if pendingNetsimCleanupOperations[instance.id] != nil {
            throw OrbitError.message("The private netsimd cleanup is still in progress; preserve the runtime data for inspection")
        }
        if activeSessions[instance.id] != nil || discoverLingeringSessions().contains(where: { $0.deviceID == instance.id }) {
            throw OrbitError.message("Stop the device before resetting its runtime data")
        }
        try verifyPersistedSessionIsStopped(for: instance.id)
        let resetLease = try acquireResetLease(for: instance)
        defer { resetLease.release() }
        if pendingNetsimCleanups[instance.id] != nil ||
            ownedNetsimDaemons[instance.id] != nil ||
            lastNetsimCleanupErrors[instance.id] != nil {
            throw OrbitError.message("The private netsimd cleanup has not been verified; preserve the runtime data for inspection")
        }
        lingeringSessions.removeAll { $0.deviceID == instance.id }
        let directory = dataDirectory(for: instance).standardizedFileURL
        let expectedPrefix = baseDirectory.appendingPathComponent("instances", isDirectory: true).standardizedFileURL.path + "/"
        guard directory.path.hasPrefix(expectedPrefix) else {
            throw OrbitError.message("Refusing to reset a path outside MeoMeoPlayer runtime data")
        }
        if FileManager.default.fileExists(atPath: directory.path) {
            // Rename the instance tree while the lock is still held. Removing
            // the lock file in place would let a new launcher recreate the
            // path and observe a partially deleted AVD.
            let tombstone = baseDirectory
                .appendingPathComponent("reset-" + UUID().uuidString, isDirectory: true)
                .standardizedFileURL
            try FileManager.default.moveItem(at: directory, to: tombstone)
            try FileManager.default.removeItem(at: tombstone)
        }
        preparedDevices.removeValue(forKey: instance.id)
        adoptedLaunchLeases.removeValue(forKey: instance.id)?.release()
    }

    /// A fresh runtime actor has no in-memory lingering-session cache. Keep a
    /// persisted session record from becoming permission to delete its AVD:
    /// a live PID is enough to refuse the reset, while an unreadable record or
    /// an indeterminate liveness result fails closed as well. A dead recorded
    /// PID is safe to clear, even when the old process ownership fence cannot
    /// be reconstructed after a relaunch.
    private func verifyPersistedSessionIsStopped(for deviceID: UUID) throws {
        let metadataURL = sessionMetadataURL(for: deviceID)
        guard !Self.isSymbolicLink(metadataURL) else {
            throw OrbitError.message(
                "Could not verify the persisted Android session metadata; reopen the device and stop it before resetting its runtime data."
            )
        }
        guard FileManager.default.fileExists(atPath: metadataURL.path) else { return }
        guard let record = persistedSession(for: deviceID), record.session.deviceID == deviceID else {
            throw OrbitError.message(
                "Could not verify the persisted Android session metadata; reopen the device and stop it before resetting its runtime data."
            )
        }

        switch processLiveness(record.session.processID) {
        case .alive:
            throw OrbitError.message(
                "A persisted Android runtime session still references live process \(record.session.processID); reopen the device and stop it before resetting its runtime data."
            )
        case .unknown:
            throw OrbitError.message(
                "Could not verify whether persisted Android process \(record.session.processID) is still running; reopen the device and stop it before resetting its runtime data."
            )
        case .exited:
            return
        }
    }

    /// Keep the per-instance kernel lease while deleting the runtime tree so
    /// another process cannot start the same AVD between the persisted PID
    /// check and the removal. A lease already owned by this actor's prepared
    /// device is retained by that object and does not need a second lock.
    private func acquireResetLease(for instance: DeviceInstance) throws -> AVDLaunchLease {
        if let existingLease = preparedDevices[instance.id]?.launchLease {
            return existingLease
        }
        if let existingLease = adoptedLaunchLeases[instance.id] {
            return existingLease
        }
        let paths = paths(for: instance)
        do {
            return try acquireAVDLaunchLease(
                avdHome: paths.avdHome,
                runtimeDirectory: paths.runtimeDirectory,
                avdName: paths.avdName
            )
        } catch {
            throw OrbitError.message(
                "Could not acquire the Android AVD ownership lease; reopen the device and stop it before resetting its runtime data: \(error.localizedDescription)"
            )
        }
    }

#if DEBUG
    // Focused lifecycle tests use these internal hooks to exercise the same
    // kernel lease and metadata fences without launching a real Android guest.
    // They are intentionally unavailable to release builds and do not expose
    // a process-kill or arbitrary-path API.
    internal func testAcquireAVDLaunchLease(at url: URL) throws -> AVDLaunchLease {
        try AVDLaunchLease(url: url)
    }

    internal func testWritePersistedSession(_ metadata: PersistedSession) throws {
        try writePersistedSession(metadata)
    }

    @discardableResult
    internal func testRemoveSessionMetadataIfMatches(session: RuntimeSession) -> Bool {
        removeSessionMetadataIfMatches(session: session)
    }

    internal func testPersistedSession(for deviceID: UUID) -> PersistedSession? {
        persistedSession(for: deviceID)
    }

    internal func testVerifiedProcessExecutablePaths(
        sdk: SDKInstallation,
        image: AndroidSystemImage,
        distribution: AndroidRuntimeDistributionIdentity?
    ) throws -> Set<URL> {
        try verifiedProcessExecutablePaths(sdk: sdk, image: image, distribution: distribution)
    }

    internal func testManagedLaunchEnvironment(
        sdk: SDKInstallation,
        instance: DeviceInstance,
        adbServerPort: Int
    ) throws -> [String: String] {
        guard let prepared = preparedDevices[instance.id] else {
            throw OrbitError.message("No prepared Android runtime exists for the test instance")
        }
        guard (1...65_535).contains(adbServerPort) else {
            throw OrbitError.message("The test ADB server port is invalid")
        }
        let previousPort = prepared.adbServerPort
        prepared.adbServerPort = adbServerPort
        defer { prepared.adbServerPort = previousPort }
        return try launchEnvironment(for: prepared, sdk: sdk)
    }

    internal static func testManagedExecutableTransitionRequired(
        distribution: AndroidRuntimeDistributionIdentity?,
        launcher: URL,
        observed: URL
    ) -> Bool {
        shouldReobserveManagedExecutable(
            distribution: distribution,
            launcher: launcher,
            observed: observed
        )
    }

    internal static func testProcessOwnershipIdentityMatchesAcrossExecutableTransition(
        initialPID: Int32,
        initialUID: Int32,
        initialStartSignature: String,
        initialAVDHome: URL,
        currentPID: Int32,
        currentUID: Int32,
        currentStartSignature: String,
        currentAVDHome: URL
    ) -> Bool {
        processOwnershipIdentityMatches(
            initialPID: initialPID,
            initialUID: initialUID,
            initialStartSignature: initialStartSignature,
            initialAVDHome: initialAVDHome,
            currentPID: currentPID,
            currentUID: currentUID,
            currentStartSignature: currentStartSignature,
            currentAVDHome: currentAVDHome
        )
    }

    internal func testRecordPendingNetsimCleanup(
        deviceID: UUID,
        sessionEpoch: UUID,
        namespace: URL,
        expectedExecutable: URL,
        recordedPID: Int32?,
        canReconcileAbsentRecord: Bool,
        message: String
    ) {
        guard pendingNetsimCleanups[deviceID] == nil else { return }
        pendingNetsimCleanups[deviceID] = PendingNetsimCleanup(
            sessionEpoch: sessionEpoch,
            namespace: namespace,
            expectedExecutable: expectedExecutable,
            recordedPID: recordedPID,
            canReconcileAbsentRecord: canReconcileAbsentRecord,
            message: message
        )
        lastNetsimCleanupErrors[deviceID] = message
        writeNetsimCleanupDiagnostic(for: deviceID)
    }

    @discardableResult
    internal func testReconcilePendingNetsimCleanup(deviceID: UUID) async -> Bool {
        await reconcilePendingNetsimCleanup(for: deviceID)
        return pendingNetsimCleanups[deviceID] == nil &&
            ownedNetsimDaemons[deviceID] == nil &&
            lastNetsimCleanupErrors[deviceID] == nil
    }

    internal func testPendingNetsimCleanupEpoch(for deviceID: UUID) -> UUID? {
        pendingNetsimCleanups[deviceID]?.sessionEpoch
    }

    internal func testNetsimCleanupDiagnosticURL(for deviceID: UUID) -> URL {
        netsimCleanupDiagnosticURL(for: deviceID)
    }

    internal func testCaptureNetsimUncancelled(
        namespace: URL,
        expectedExecutable: URL
    ) async -> OwnedNetsimDaemon? {
        switch await captureNetsimUncancelled(
            namespace: namespace,
            expectedExecutable: expectedExecutable
        ) {
        case .success(let daemon):
            return daemon
        case .failure:
            return nil
        }
    }

    internal func testCleanupNetsimUncancelled(
        _ daemon: OwnedNetsimDaemon
    ) async -> OwnedNetsimDaemon.CleanupReport {
        await cleanupNetsimUncancelled(daemon)
    }
#endif

    /// Create an Orbit-owned AVD directory and configuration for an installed
    /// ARM64 system image.  Existing AVDs and MuMu data are never consulted or
    /// modified; all files are below this runtime's base directory.
    public func prepare(
        instance: DeviceInstance,
        sdk: SDKInstallation,
        image: AndroidSystemImage,
        engineIdentity: AndroidRuntimeEngineIdentity? = nil,
        distribution: AndroidRuntimeDistributionIdentity? = nil
    ) async throws {
        // Keep the runtime entry point safe for callers that do not pass
        // through AppModel/Settings.  This is a derived MeoMeo layout policy,
        // so fail before creating or mutating an AVD when the logical display
        // workspace is too small for the guest's native controls.
        try instance.configuration.validate()
        // Validate the guest serial against the pinned emulator's exact
        // -android-serialno contract before creating or rewriting any AVD
        // directory. The ADB transport serial remains console-port based.
        _ = try AndroidRuntimeSerialNumberPolicy.launchArguments(for: instance.identity.serial)
        // Preflight the selected guest GPU identity before creating an AVD or
        // allocating its data partition.  The same policy is evaluated again
        // immediately before Process launch so an engine replaced in between
        // cannot silently ignore an explicit profile.
        _ = try HostGraphicsPolicy.environment(
            renderer: instance.configuration.graphics,
            gpuProfile: instance.configuration.gpuProfile,
            engineDirectory: sdk.emulator.deletingLastPathComponent(),
            managedSystemRoot: sdk.root,
            imageDirectory: image.directory
        )
        try AndroidRuntimeIOSurfacePreflight.validate(
            width: instance.configuration.displayWidth,
            height: instance.configuration.displayHeight,
            nativeTransportSelected: Self.nativeIOSurfaceTransportEnabled(
                explicitOverride: ProcessInfo.processInfo.environment["MEOMEOPLAYER_IOSURFACE"],
                verifiedCapability: distribution?.nativeIOSurfaceTransportVerified == true
            )
        )
        guard sessionLifecycleOperations[instance.id] == nil else {
            throw OrbitError.message("The runtime session is still completing a lifecycle operation")
        }
        guard pendingNetsimCleanupOperations[instance.id] == nil else {
            throw OrbitError.message("The private netsimd cleanup is still in progress; preserve the runtime data for inspection")
        }
        refreshUnresolvedAdoptionTransactions()
        guard unresolvedManagedGuestUpgradeTransactions.isEmpty else {
            let paths = unresolvedManagedGuestUpgradeTransactions.map(\.path).joined(separator: ", ")
            throw OrbitError.message("A managed guest upgrade publication is unresolved; run guest-upgrade-adopt recover before preparing this runtime: \(paths)")
        }
        if let prepared = preparedDevices[instance.id], prepared.process != nil {
            throw OrbitError.message("Cannot prepare a running device")
        }
        if activeSessions[instance.id] != nil || adoptedLaunchLeases[instance.id] != nil {
            throw OrbitError.message("A MeoMeoPlayer emulator process for this device is still running; stop it before preparing")
        }
        let paths = paths(for: instance)

        // The upstream emulator raises API-24+/Play Store userdata to a
        // 6 GiB first-boot floor. Reject a smaller requested value before any
        // AVD directory or config file is created instead of letting the
        // child silently rewrite the config and fail later on free space.
        try validateDataPartitionRequest(instance: instance, image: image)

        try FileManager.default.createDirectory(at: paths.avdHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.userHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.avdDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.runtimeDirectory, withIntermediateDirectories: true)

        let previous = preparedDevices[instance.id]
        let launchLease: AVDLaunchLease
        let acquiredNewLaunchLease: Bool
        if let existingLease = previous?.launchLease {
            launchLease = existingLease
            acquiredNewLaunchLease = false
        } else {
            launchLease = try acquireAVDLaunchLease(
                avdHome: paths.avdHome,
                runtimeDirectory: paths.runtimeDirectory,
                avdName: paths.avdName
            )
            acquiredNewLaunchLease = true
        }
        var retainedLaunchLease = false
        defer {
            if acquiredNewLaunchLease && !retainedLaunchLease {
                launchLease.release()
            }
        }

        // A previous app process can die after the JSON record is lost. The
        // kernel lease is then gone with that process, so also inspect the
        // exact engine/AVD command line before touching this AVD. An
        // ambiguous orphan is refused; this path never kills an unknown PID.
        if let collision = try await existingAVDProcess(
            avdName: paths.avdName,
            avdHome: paths.avdHome,
            avdDirectory: paths.avdDirectory
        ) {
            throw OrbitError.message(
                "An emulator using this exact AVD is already running without a valid session record (PID \(collision.pid)); refusing a duplicate launch."
            )
        }

        try validateImage(image, for: instance, sdk: sdk, managed: distribution != nil)
        if let distribution {
            try validateRuntimeBinding(sdk: sdk, distribution: distribution, image: image)
        }

        let configURL = paths.avdDirectory.appendingPathComponent("config.ini")
        let appliedConfigURL = paths.runtimeDirectory.appendingPathComponent("applied-config.json")
        let requestedGPUIdentityStatus = try AndroidRuntimeGPUProfilePolicy.identityStatus(
            for: instance.configuration.gpuProfile
        )
        let requestedGPUProfileFingerprint = try AndroidRuntimeGPUProfilePolicy.fingerprint(
            for: instance.configuration.gpuProfile
        )
        let existingHasUserData = hasUserData(in: paths.avdDirectory)
        if let existing = try? String(contentsOf: configURL, encoding: .utf8),
           let existingImagePath = imagePath(from: existing),
           existingImagePath != relativePath(image.directory, from: sdk.root),
           existingHasUserData {
            throw OrbitError.message("Installed image changed for this AVD; call reset(instance:) before preparing it again")
        }

        var hostMigration: HostOnlyMigrationPlan?
        var snapshotLoadBlocked = false
        if existingHasUserData {
            let applied = try readAppliedConfiguration(at: appliedConfigURL, requested: distribution)
            snapshotLoadBlocked = AndroidRuntimeGPUProfilePolicy.shouldBlockSnapshotLoad(
                appliedFingerprint: applied?.gpuProfileFingerprint,
                requestedFingerprint: requestedGPUProfileFingerprint,
                profile: instance.configuration.gpuProfile
            )
            if let requested = distribution,
               let applied,
               let existing = applied.distributionIdentity,
               !Self.distributionBindingMatchesForUserdata(existing, requested) {
                hostMigration = try await makeHostOnlyMigrationPlan(
                    applied: applied,
                    appliedURL: appliedConfigURL,
                    requested: requested,
                    sdk: sdk,
                    paths: paths
                )
            } else {
                try validateExistingDistributionBinding(
                    at: appliedConfigURL,
                    requested: distribution
                )
            }
        }

        // Full package verification yields the main actor. A second caller
        // or an adopted engine may have started this device in the meantime.
        guard activeSessions[instance.id] == nil else {
            throw OrbitError.message("The device started while its Android package was being verified; stop it before preparing again.")
        }
        if let collision = try await existingAVDProcess(
            avdName: paths.avdName,
            avdHome: paths.avdHome,
            avdDirectory: paths.avdDirectory
        ) {
            throw OrbitError.message(
                "An emulator using this exact AVD is already running without a valid session record (PID \(collision.pid)); refusing a duplicate launch."
            )
        }

        var configInstance = instance
        if hostMigration != nil {
            // Existing quick-boot snapshots were created by the old host
            // renderer. Archive them and force one cold boot for this update.
            configInstance.configuration.quickBoot = false
        }
        let config = makeAVDConfig(instance: configInstance, image: image, sdk: sdk, avdName: paths.avdName)
        let iniURL = paths.avdHome.appendingPathComponent("\(paths.avdName).ini")

        guard previous?.process == nil || previous == nil else {
            throw OrbitError.message("Cannot prepare a running device")
        }

        var rollback: HostOnlyMigrationRollback?
        do {
            if let hostMigration {
                rollback = try beginHostOnlyMigration(
                    plan: hostMigration,
                    configURL: configURL,
                    iniURL: iniURL,
                    appliedURL: appliedConfigURL,
                    avdDirectory: paths.avdDirectory
                )
            }

            // A host migration reaches this point only after the detached
            // package full-hash review and its applied metadata recheck.
            try writeAtomically(config, to: configURL)
            if !FileManager.default.fileExists(atPath: iniURL.path) {
                let ini = "avd.ini.encoding=UTF-8\npath=\(paths.avdDirectory.path)\ntarget=android-\(apiDirectoryName(for: image))\n"
                try writeAtomically(ini, to: iniURL)
            }
            try writeAppliedConfiguration(
                image: image,
                config: config,
                distribution: distribution,
                gpuProfile: instance.configuration.gpuProfile,
                to: appliedConfigURL
            )
            if let hostMigration {
                try writeHostOnlyMigrationReceipt(
                    plan: hostMigration,
                    rollback: rollback,
                    appliedURL: appliedConfigURL
                )
            }

            preparedDevices[instance.id] = PreparedDevice(
                deviceID: instance.id,
                avdName: paths.avdName,
                avdDirectory: paths.avdDirectory,
                avdHome: paths.avdHome,
                userHome: paths.userHome,
                runtimeDirectory: paths.runtimeDirectory,
                sdk: sdk,
                image: image,
                adbServerPort: previous?.adbServerPort ?? 0,
                consolePort: previous?.consolePort ?? 0,
                grpcPort: previous?.grpcPort ?? 0,
                process: nil,
                processOwnership: previous?.processOwnership,
                engineIdentity: engineIdentity,
                distributionIdentity: distribution,
                launchLease: launchLease,
                privateValidationTemporaryDirectory: try Self.makePrivateValidationTemporaryDirectory(
                    runtimeDirectory: paths.runtimeDirectory
                ),
                logURL: paths.runtimeDirectory.appendingPathComponent("emulator.log"),
                sessionURL: paths.runtimeDirectory.appendingPathComponent("session.json"),
                appliedConfigURL: appliedConfigURL,
                snapshotLoadBlocked: snapshotLoadBlocked,
                gpuProfileFingerprint: requestedGPUProfileFingerprint,
                gpuIdentityStatus: requestedGPUIdentityStatus
            )
            retainedLaunchLease = true
        } catch {
            if let rollback {
                do {
                    try rollbackHostOnlyMigration(rollback)
                } catch let rollbackError {
                    throw OrbitError.message("Android host migration failed and rollback was incomplete: \(rollbackError.localizedDescription). Original error: \(error.localizedDescription)")
                }
            }
            throw error
        }
    }

    /// Build an adoption transaction from a passed, hash-bound guest-upgrade
    /// validation report. This is deliberately separate from prepare: the
    /// ordinary path keeps rejecting an unknown guest while this method stages
    /// only a full offline backup and never writes the canonical instance.
    public func stageManagedGuestUpgrade(
        instance: DeviceInstance,
        receiptURL: URL,
        fullBackupURL: URL,
        currentSystemURL: URL,
        candidateSystemURL: URL
    ) async throws -> ManagedGuestUpgradeStagedTransaction {
        refreshUnresolvedAdoptionTransactions()
        guard unresolvedManagedGuestUpgradeTransactions.isEmpty else {
            let paths = unresolvedManagedGuestUpgradeTransactions.map(\.path).joined(separator: ", ")
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                "another adoption publication is unresolved; recover it before staging: \(paths)"
            )
        }
        let lingering = try await discoverLingeringSessionsAsync()
        if activeSessions[instance.id] != nil ||
            lingering.contains(where: { $0.deviceID == instance.id }) {
            throw OrbitError.message("Stop the device before staging a managed guest upgrade")
        }

        let receipt = try ManagedGuestUpgradeValidationReceipt.load(from: receiptURL)
        try receipt.validateInputPaths(
            fullBackupURL: fullBackupURL,
            currentSystemURL: currentSystemURL,
            candidateSystemURL: candidateSystemURL
        )
        let canonicalSystemURL = canonicalManagedSystemURL()
        guard currentSystemURL.standardizedFileURL.path == canonicalSystemURL.path,
              receipt.currentSystemURL.standardizedFileURL.path == canonicalSystemURL.path else {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch(
                "current system must be the fixed managed destination (canonicalSystemURL.path)"
            )
        }
        guard receipt.sourceInstanceStopped else {
            throw ManagedGuestUpgradeAdoptionError.sourceNotStopped
        }

        let backup = try ManagedGuestUpgradeAdoptionBackend.realDirectory(fullBackupURL, field: "full APFS backup")
        let current = try ManagedAndroidSystem.load(from: currentSystemURL.standardizedFileURL)
        let candidate = try ManagedAndroidSystem.load(from: candidateSystemURL.standardizedFileURL)
        guard current.root.standardizedFileURL.path == receipt.currentSystemURL.standardizedFileURL.path else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("current system root changed after validation")
        }
        guard candidate.root.standardizedFileURL.path == receipt.candidateSystemURL.standardizedFileURL.path else {
            throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch("candidate system root changed after validation")
        }
        guard current.manifestSHA256 == receipt.baseManifestSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("current system manifest does not match the validated base")
        }
        guard candidate.manifestSHA256 == receipt.candidateManifestSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch("candidate system manifest does not match the validated target")
        }
        guard current.manifest.product == candidate.manifest.product,
              current.manifest.productID == candidate.manifest.productID,
              current.manifest.variant == candidate.manifest.variant,
              current.manifest.abi == candidate.manifest.abi,
              current.manifest.apiLevel == candidate.manifest.apiLevel else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("current and candidate managed packages are not the same guest family")
        }
        let actualFamily = [
            "product": current.manifest.product,
            "product_id": current.manifest.productID,
            "variant": current.manifest.variant,
            "abi": current.manifest.abi,
            "api_level": String(current.manifest.apiLevel)
        ]
        guard receipt.compatibility.family.allSatisfy({ actualFamily[$0.key] == $0.value }) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("current package identity does not match the validated family proof")
        }
        try ManagedGuestUpgradeAdoptionBackend.verifyGuestImageContinuity(
            receipt,
            current: current,
            candidate: candidate
        )

        // The full source digest is checked before any clone operation. No
        // source userdata or source metadata is opened for writing below.
        try ManagedGuestUpgradeAdoptionBackend.verifySourceTree(receipt, at: backup)

        let canonical = dataDirectory(for: instance).standardizedFileURL
        let transactionID = UUID()
        let transactionRoot = baseDirectory
            .appendingPathComponent("guest-upgrade", isDirectory: true)
            .appendingPathComponent("transactions", isDirectory: true)
            .appendingPathComponent(transactionID.uuidString, isDirectory: true)
        let staged = transactionRoot.appendingPathComponent("staged-instance", isDirectory: true)
        let rollback = transactionRoot.appendingPathComponent("rollback-instance", isDirectory: true)
        let journal = transactionRoot.appendingPathComponent("rollback-journal.json")

        guard receipt.sourceInstanceURL.standardizedFileURL.path == canonical.path else {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("validation receipt instance does not match the selected canonical instance")
        }

        guard !isWithin(transactionRoot, root: backup),
              !isWithin(transactionRoot, root: canonical),
              !isWithin(transactionRoot, root: candidate.root),
              !isWithin(backup, root: transactionRoot),
              !isWithin(canonical, root: transactionRoot) else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("transaction paths overlap a protected input")
        }
        try ManagedGuestUpgradeAdoptionBackend.cloneAPFS(source: backup, destination: staged)
        do {
            guard try ManagedGuestUpgradeAdoptionBackend.fullTreeDigest(of: staged) == receipt.sourceTreeDigest else {
                throw ManagedGuestUpgradeAdoptionError.stageFailed("APFS clone does not match the validated full source tree")
            }
            try ManagedGuestUpgradeAdoptionBackend.verifyUserData(receipt.sourceUserData, below: staged)

            let sourceAVD = try ManagedGuestUpgradeAdoptionBackend.avdDirectory(in: backup, preferredName: instance.avdName)
            let expectedSourceAVD = backup.appendingPathComponent(receipt.sourceUserData.avdRelativePath, isDirectory: true).standardizedFileURL
            guard sourceAVD.standardizedFileURL.path == expectedSourceAVD.path else {
                throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("backup AVD does not match the content-hashed userdata proof")
            }
            let sourceAVDRelative = sourceAVD.path.replacingOccurrences(of: backup.path + "/", with: "", options: .anchored)
            let stagedAVD = staged.appendingPathComponent(sourceAVDRelative, isDirectory: true)
            guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(stagedAVD) else {
                throw ManagedGuestUpgradeAdoptionError.stageFailed("staged AVD is a symbolic link")
            }
            try FileManager.default.createDirectory(
                at: stagedAVD,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            var stagedInstance = instance
            // A guest upgrade cannot boot an old quick-boot snapshot. The
            // old snapshot tree is archived inside the clone only.
            stagedInstance.configuration.quickBoot = false
            // The candidate was validated at its transfer path, but the
            // external installer will publish it at the pre-install canonical
            // system destination. Bind every generated absolute path to that
            // planned destination now; otherwise applied-config.json would
            // retain a private transfer path that becomes invalid after the
            // atomic package move.
            let plannedCandidate = try plannedCandidateBinding(
                candidate,
                at: current.root.standardizedFileURL
            )
            let config = makeAVDConfig(
                instance: stagedInstance,
                image: plannedCandidate.image,
                sdk: plannedCandidate.sdk,
                avdName: sourceAVD.lastPathComponent
            )
            try writeAtomically(config, to: stagedAVD.appendingPathComponent("config.ini"))
            let ini = "avd.ini.encoding=UTF-8\npath=\(canonical.appendingPathComponent("avd-home", isDirectory: true).appendingPathComponent(sourceAVD.lastPathComponent, isDirectory: true).path)\ntarget=android-\(apiDirectoryName(for: plannedCandidate.image))\n"
            try writeAtomically(
                ini,
                to: staged.appendingPathComponent("avd-home", isDirectory: true)
                    .appendingPathComponent(sourceAVD.lastPathComponent + ".ini")
            )
            let stagedRuntime = staged.appendingPathComponent("runtime", isDirectory: true)
            try FileManager.default.createDirectory(at: stagedRuntime, withIntermediateDirectories: true)
            let stagedAppliedURL = stagedRuntime.appendingPathComponent("applied-config.json")
            try writeAppliedConfiguration(
                image: plannedCandidate.image,
                config: config,
                distribution: plannedCandidate.distribution,
                gpuProfile: stagedInstance.configuration.gpuProfile,
                to: stagedAppliedURL
            )

            let snapshots = stagedAVD.appendingPathComponent("snapshots", isDirectory: true)
            if FileManager.default.fileExists(atPath: snapshots.path) {
                guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(snapshots) else {
                    throw ManagedGuestUpgradeAdoptionError.stageFailed("staged snapshots path is a symbolic link")
                }
                let archive = stagedRuntime
                    .appendingPathComponent("guest-upgrade-archives", isDirectory: true)
                    .appendingPathComponent(transactionID.uuidString, isDirectory: true)
                    .appendingPathComponent("snapshots", isDirectory: true)
                try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: snapshots, to: archive)
            }

            try ManagedGuestUpgradeAdoptionBackend.verifyUserData(receipt.sourceUserData, below: staged)
            let journalValue = ManagedGuestUpgradeRollbackJournal(
                transactionID: transactionID,
                instanceID: instance.id,
                state: "staged",
                sourceBackupURL: backup,
                canonicalInstanceURL: canonical,
                preinstallBaseSystemURL: current.root.standardizedFileURL,
                candidateSourceSystemURL: candidate.root.standardizedFileURL,
                installedCandidateSystemURL: current.root.standardizedFileURL,
                stagedInstanceURL: staged,
                rollbackInstanceURL: rollback,
                receiptURL: receipt.receiptURL,
                receiptSHA256: receipt.receiptSHA256,
                sourceTreeDigest: receipt.sourceTreeDigest,
                candidateManifestSHA256: receipt.candidateManifestSHA256
            )
            try ManagedGuestUpgradeAdoptionBackend.writeJSON(journalValue, to: journal)
            return ManagedGuestUpgradeStagedTransaction(
                transactionID: transactionID,
                instanceID: instance.id,
                receiptURL: receipt.receiptURL,
                receiptSHA256: receipt.receiptSHA256,
                sourceBackupURL: backup,
                canonicalInstanceURL: canonical,
                preinstallBaseSystemURL: current.root.standardizedFileURL,
                candidateSourceSystemURL: candidate.root.standardizedFileURL,
                installedCandidateSystemURL: current.root.standardizedFileURL,
                stagedInstanceURL: staged,
                rollbackInstanceURL: rollback,
                journalURL: journal,
                sourceTreeDigest: receipt.sourceTreeDigest,
                baseManifestSHA256: receipt.baseManifestSHA256,
                candidateManifestSHA256: receipt.candidateManifestSHA256
            )
        } catch {
            try? FileManager.default.removeItem(at: transactionRoot)
            throw error
        }
    }

    /// Publish one previously staged adoption transaction after the external
    /// managed-system installer has completed. The installer moves the
    /// pre-install base package to `preservedBaseSystemURL` and publishes the
    /// candidate at the destination captured in the transaction. Commit reads
    /// those two packages afresh; the candidate transfer path from stage is
    /// provenance only and cannot masquerade as an installed package.
    ///
    /// The existing canonical instance is moved aside first and retained for
    /// rollback. A failed package, config, or final qcow2 validation restores
    /// that old folder and leaves both the APFS backup and failed stage for
    /// review. Package rollback remains the installer coordinator's
    /// responsibility because this method never guesses or mutates the
    /// external system-package transaction.
    public func commitManagedGuestUpgrade(
        instance: DeviceInstance,
        transaction: ManagedGuestUpgradeStagedTransaction,
        preservedBaseSystemURL: URL
    ) async throws -> ManagedGuestUpgradeCommitResult {
        refreshUnresolvedAdoptionTransactions()
        guard unresolvedManagedGuestUpgradeTransactions.isEmpty ||
                unresolvedManagedGuestUpgradeTransactions.contains(where: { $0.path == transaction.journalURL.deletingLastPathComponent().standardizedFileURL.path }) else {
            let paths = unresolvedManagedGuestUpgradeTransactions.map(\.path).joined(separator: ", ")
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                "an unrelated adoption publication is unresolved; recover it before commit: \(paths)"
            )
        }
        let lingering = try await discoverLingeringSessionsAsync()
        if activeSessions[instance.id] != nil ||
            lingering.contains(where: { $0.deviceID == instance.id }) {
            throw OrbitError.message("Stop the device before committing a managed guest upgrade")
        }
        guard transaction.instanceID == instance.id,
              transaction.canonicalInstanceURL.standardizedFileURL.path == dataDirectory(for: instance).standardizedFileURL.path else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("transaction is for a different instance")
        }
        let receipt = try ManagedGuestUpgradeValidationReceipt.load(from: transaction.receiptURL)
        guard transaction.sourceTreeDigest == receipt.sourceTreeDigest,
              transaction.receiptSHA256 == receipt.receiptSHA256,
              transaction.baseManifestSHA256 == receipt.baseManifestSHA256,
              transaction.candidateManifestSHA256 == receipt.candidateManifestSHA256,
              transaction.preinstallBaseSystemURL.standardizedFileURL.path == receipt.currentSystemURL.standardizedFileURL.path,
              transaction.candidateSourceSystemURL.standardizedFileURL.path == receipt.candidateSystemURL.standardizedFileURL.path,
              transaction.installedCandidateSystemURL.standardizedFileURL.path == transaction.preinstallBaseSystemURL.standardizedFileURL.path,
              transaction.installedCandidateSystemURL.standardizedFileURL.path == canonicalManagedSystemURL().path,
              transaction.preinstallBaseSystemURL.standardizedFileURL.path == canonicalManagedSystemURL().path else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("transaction hashes do not match its receipt")
        }
        let backup = try ManagedGuestUpgradeAdoptionBackend.realDirectory(transaction.sourceBackupURL, field: "full APFS backup")
        let preservedBaseURL = preservedBaseSystemURL.standardizedFileURL
        guard preservedBaseURL.path != transaction.installedCandidateSystemURL.standardizedFileURL.path else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("preserved base package was not moved aside before commit")
        }
        guard preservedBaseURL.deletingLastPathComponent().standardizedFileURL.path ==
                transaction.installedCandidateSystemURL.deletingLastPathComponent().standardizedFileURL.path,
              preservedBaseURL.lastPathComponent.hasPrefix("MeoMeoAndroid.previous-"),
              preservedBaseURL.pathExtension.caseInsensitiveCompare("meomeosystem") == .orderedSame else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("preserved base package is not the installer-created sibling of the candidate destination")
        }
        guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(preservedBaseURL) else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("preserved base package is a symbolic link")
        }
        let current = try ManagedAndroidSystem.load(from: preservedBaseURL)
        guard current.root.standardizedFileURL.path == preservedBaseURL.path,
              current.manifestSHA256 == receipt.baseManifestSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("preserved base system does not match the validated pre-install package")
        }
        let installedCandidateURL = transaction.installedCandidateSystemURL.standardizedFileURL
        let candidate: VerifiedManagedAndroidSystem
        do {
            candidate = try ManagedAndroidSystem.load(from: installedCandidateURL)
        } catch {
            throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch(
                "candidate is not installed at the staged canonical destination: \(error.localizedDescription)"
            )
        }
        guard candidate.root.standardizedFileURL.path == installedCandidateURL.path,
              candidate.manifestSHA256 == receipt.candidateManifestSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch("installed canonical candidate does not match the validated target")
        }
        try ManagedGuestUpgradeAdoptionBackend.verifyGuestImageContinuity(
            receipt,
            current: current,
            candidate: candidate
        )
        let canonical = transaction.canonicalInstanceURL.standardizedFileURL
        let staged = transaction.stagedInstanceURL.standardizedFileURL
        let rollback = transaction.rollbackInstanceURL.standardizedFileURL
        let persistedJournalURL = transaction.journalURL.standardizedFileURL
        guard receipt.sourceInstanceURL.standardizedFileURL.path == canonical.path else {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("validation receipt instance does not match the selected canonical instance")
        }
        let transactionRoot = baseDirectory
            .appendingPathComponent("guest-upgrade/transactions", isDirectory: true)
            .appendingPathComponent(transaction.transactionID.uuidString, isDirectory: true)
        let journalURL = try ManagedGuestUpgradeAdoptionBackend.validatePrivateTransactionJournalPath(
            persistedJournalURL,
            transactionRoot: transactionRoot
        )
        guard isWithin(staged, root: transactionRoot),
              isWithin(rollback, root: transactionRoot),
              !isWithin(backup, root: transactionRoot) else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("transaction paths are outside its private rollback directory")
        }
        guard try ManagedGuestUpgradeAdoptionBackend.realDirectory(staged, field: "staged instance").path == staged.path else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("staged instance is unavailable")
        }
        guard !FileManager.default.fileExists(atPath: rollback.path) else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("rollback destination already exists")
        }
        guard FileManager.default.fileExists(atPath: canonical.path), !ManagedGuestUpgradeAdoptionBackend.isSymlink(canonical) else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("canonical instance is missing or is a symlink")
        }
        try ManagedGuestUpgradeAdoptionBackend.verifySourceTree(receipt, at: backup)
        let canonicalDigest = try ManagedGuestUpgradeAdoptionBackend.fullTreeDigest(of: canonical)
        guard canonicalDigest == receipt.sourceTreeDigest else {
            throw ManagedGuestUpgradeAdoptionError.sourceChanged(expected: receipt.sourceTreeDigest, actual: canonicalDigest)
        }
        // The staged tree contains intentionally rewritten config and archived
        // snapshots, so its complete digest is different.  Recheck the
        // protected userdata bytes before moving it into the canonical path.
        try ManagedGuestUpgradeAdoptionBackend.verifyUserData(receipt.sourceUserData, below: staged)

        var journal = try decodeAdoptionJournal(at: journalURL)
        guard journal.transactionID == transaction.transactionID,
              journal.instanceID == transaction.instanceID,
              journal.state == "staged",
              journal.schema == ManagedGuestUpgradeRollbackJournal.schema,
              journal.sourceBackupURL.standardizedFileURL.path == backup.standardizedFileURL.path,
              journal.canonicalInstanceURL.standardizedFileURL.path == canonical.path,
              journal.preinstallBaseSystemURL.standardizedFileURL.path == transaction.preinstallBaseSystemURL.standardizedFileURL.path,
              journal.candidateSourceSystemURL.standardizedFileURL.path == transaction.candidateSourceSystemURL.standardizedFileURL.path,
              journal.installedCandidateSystemURL.standardizedFileURL.path == transaction.installedCandidateSystemURL.standardizedFileURL.path,
              journal.stagedInstanceURL.standardizedFileURL.path == staged.path,
              journal.rollbackInstanceURL.standardizedFileURL.path == rollback.path,
              journal.receiptURL.standardizedFileURL.path == receipt.receiptURL.standardizedFileURL.path,
              journal.receiptSHA256 == receipt.receiptSHA256,
              journal.sourceTreeDigest == receipt.sourceTreeDigest,
              journal.candidateManifestSHA256 == receipt.candidateManifestSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("rollback journal does not match the staged transaction")
        }
        journal.state = "publishing"
        try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)

        var canonicalMovedToRollback = false
        var stagedMovedToCanonical = false
        do {
            try FileManager.default.moveItem(at: canonical, to: rollback)
            canonicalMovedToRollback = true
            try FileManager.default.moveItem(at: staged, to: canonical)
            stagedMovedToCanonical = true
            journal.state = "published"
            try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)

            // Re-load the package after the external installer swap and check
            // the final metadata before declaring the instance adopted.
            let installedCandidate = try ManagedAndroidSystem.load(from: installedCandidateURL)
            guard installedCandidate.root.standardizedFileURL.path == installedCandidateURL.path,
                  installedCandidate.manifestSHA256 == receipt.candidateManifestSHA256 else {
                throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch("candidate manifest changed during publication")
            }
            try ManagedGuestUpgradeAdoptionBackend.verifyGuestImageContinuity(
                receipt,
                current: current,
                candidate: installedCandidate
            )
            let finalAVD = try ManagedGuestUpgradeAdoptionBackend.avdDirectory(in: canonical, preferredName: instance.avdName)
            let finalConfigURL = finalAVD.appendingPathComponent("config.ini")
            let finalConfig = try String(contentsOf: finalConfigURL, encoding: .utf8)
            guard imagePath(from: finalConfig) == relativePath(installedCandidate.image.directory, from: installedCandidate.sdk.root) else {
                throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch("published AVD config is not bound to the candidate image")
            }
            let finalAppliedURL = canonical.appendingPathComponent("runtime/applied-config.json")
            guard let applied = try readAppliedConfiguration(at: finalAppliedURL, requested: installedCandidate.runtimeDistributionIdentity),
                  applied.distributionIdentity == installedCandidate.runtimeDistributionIdentity,
                  applied.imageDirectory.standardizedFileURL.path == installedCandidate.image.directory.standardizedFileURL.path else {
                throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch("published applied-config is not bound to the installed candidate")
            }
            try ManagedGuestUpgradeAdoptionBackend.validatePublishedHardwareConfiguration(
                instance: canonical,
                candidate: installedCandidate
            )

            // This is intentionally after the atomic move: a backing header
            // that names a temporary stage would be invalid once published.
            let qemu = try ManagedGuestUpgradeAdoptionBackend.validatedQEMUImageURL(for: installedCandidate)
            let qcowRepairs = try await ManagedGuestUpgradeAdoptionBackend.repairPublishedAbsoluteBackings(
                instance: canonical,
                proof: receipt.sourceBackingChains,
                qemu: qemu
            )
            journal.qcowHeaderRepairs = qcowRepairs
            try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)
            try await ManagedGuestUpgradeAdoptionBackend.validatePublishedBackingChains(
                instance: canonical,
                proof: receipt.sourceBackingChains,
                qemu: qemu
            )
            try ManagedGuestUpgradeAdoptionBackend.validatePublishedUserData(
                instance: canonical,
                proof: receipt.sourceUserData,
                allowedHeaderRepairs: qcowRepairs
            )
            journal.state = "committed"
            try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)
            return ManagedGuestUpgradeCommitResult(
                transactionID: transaction.transactionID,
                canonicalInstanceURL: canonical,
                retainedRollbackInstanceURL: rollback,
                journalURL: journalURL,
                candidateManifestSHA256: receipt.candidateManifestSHA256
            )
        } catch {
            do {
                if stagedMovedToCanonical && FileManager.default.fileExists(atPath: canonical.path) {
                    let failed = transactionRoot.appendingPathComponent("failed-published-instance", isDirectory: true)
                    guard !FileManager.default.fileExists(atPath: failed.path),
                          !ManagedGuestUpgradeAdoptionBackend.isSymlink(failed) else {
                        throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                            "failed published instance path is already occupied"
                        )
                    }
                    try FileManager.default.moveItem(at: canonical, to: failed)
                }
                if canonicalMovedToRollback,
                   FileManager.default.fileExists(atPath: rollback.path),
                   !FileManager.default.fileExists(atPath: canonical.path) {
                    try FileManager.default.moveItem(at: rollback, to: canonical)
                }
                journal.state = "rolled_back"
                try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)
            } catch {
                throw ManagedGuestUpgradeAdoptionError.rollbackFailed(error.localizedDescription)
            }
            throw error
        }
    }

    /// Resolve a journal left by a crash during the two folder moves in
    /// adoption publication. Recovery is explicit and conservative: it only
    /// restores the pre-publication instance when the on-disk layout proves
    /// which move completed. Ambiguous layouts remain unresolved and keep the
    /// runtime fail-closed for ordinary prepare/start operations.
    public func recoverManagedGuestUpgrade(
        instance: DeviceInstance,
        transaction: ManagedGuestUpgradeStagedTransaction
    ) throws -> ManagedGuestUpgradeRecoveryResult {
        guard activeSessions[instance.id] == nil,
              !discoverLingeringSessions().contains(where: { $0.deviceID == instance.id }) else {
            throw OrbitError.message("Stop the device before recovering a managed guest upgrade")
        }
        guard transaction.instanceID == instance.id,
              transaction.canonicalInstanceURL.standardizedFileURL.path == dataDirectory(for: instance).standardizedFileURL.path,
              transaction.installedCandidateSystemURL.standardizedFileURL.path == canonicalManagedSystemURL().path,
              transaction.preinstallBaseSystemURL.standardizedFileURL.path == canonicalManagedSystemURL().path else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("recovery transaction is not bound to this instance and canonical system")
        }
        let transactionRoot = baseDirectory
            .appendingPathComponent("guest-upgrade/transactions", isDirectory: true)
            .appendingPathComponent(transaction.transactionID.uuidString, isDirectory: true)
        let journalURL = try ManagedGuestUpgradeAdoptionBackend.validatePrivateTransactionJournalPath(
            transaction.journalURL,
            transactionRoot: transactionRoot
        )
        guard isWithin(journalURL, root: transactionRoot),
              isWithin(transaction.stagedInstanceURL, root: transactionRoot),
              isWithin(transaction.rollbackInstanceURL, root: transactionRoot),
              !isWithin(transaction.sourceBackupURL, root: transactionRoot) else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("recovery journal is outside its transaction directory")
        }
        var journal = try decodeAdoptionJournal(at: journalURL)
        guard journal.transactionID == transaction.transactionID,
              journal.instanceID == transaction.instanceID,
              journal.canonicalInstanceURL.standardizedFileURL.path == transaction.canonicalInstanceURL.standardizedFileURL.path,
              journal.rollbackInstanceURL.standardizedFileURL.path == transaction.rollbackInstanceURL.standardizedFileURL.path,
              journal.stagedInstanceURL.standardizedFileURL.path == transaction.stagedInstanceURL.standardizedFileURL.path,
              journal.receiptURL.standardizedFileURL.path == transaction.receiptURL.standardizedFileURL.path,
              journal.receiptSHA256 == transaction.receiptSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("recovery journal does not match the persisted transaction")
        }

        let canonical = transaction.canonicalInstanceURL.standardizedFileURL
        let staged = transaction.stagedInstanceURL.standardizedFileURL
        let rollback = transaction.rollbackInstanceURL.standardizedFileURL
        let failed = transactionRoot.appendingPathComponent("failed-published-instance", isDirectory: true)
        let manager = FileManager.default
        let exists: (URL) -> Bool = { manager.fileExists(atPath: $0.path) }
        let failedExists = exists(failed)
        if exists(rollback) {
            _ = try ManagedGuestUpgradeAdoptionBackend.realDirectory(rollback, field: "rollback instance")
        }
        if failedExists {
            var isDirectory = ObjCBool(false)
            guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(failed),
                  manager.fileExists(atPath: failed.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                    "failed published instance path is not a regular private directory"
                )
            }
        }

        func writeState(_ state: String) throws {
            journal.state = state
            try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)
        }

        func restoreOldInstance() throws {
            guard exists(rollback) else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction("rollback instance is missing; publication layout is ambiguous")
            }
            try manager.createDirectory(
                at: canonical.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if exists(canonical) {
                guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(canonical),
                      !failedExists else {
                    throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                        "canonical or failed published instance path is unsafe during recovery"
                    )
                }
                try manager.moveItem(at: canonical, to: failed)
            }
            try manager.moveItem(at: rollback, to: canonical)
        }

        switch journal.state {
        case "staged":
            guard exists(canonical), exists(staged), !exists(rollback), !failedExists else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction("staged transaction has an unexpected instance layout")
            }
            return ManagedGuestUpgradeRecoveryResult(
                transactionID: transaction.transactionID,
                status: "staged",
                canonicalInstanceURL: canonical,
                journalURL: journalURL
            )
        case "committed":
            guard exists(canonical), !exists(staged), !failedExists else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction("committed transaction has no stable canonical instance")
            }
            return ManagedGuestUpgradeRecoveryResult(
                transactionID: transaction.transactionID,
                status: "committed",
                canonicalInstanceURL: canonical,
                journalURL: journalURL
            )
        case "rolled_back":
            guard exists(canonical) else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction("rolled-back transaction has no stable canonical instance")
            }
            return ManagedGuestUpgradeRecoveryResult(
                transactionID: transaction.transactionID,
                status: "rolled_back",
                canonicalInstanceURL: canonical,
                journalURL: journalURL
            )
        case "publishing", "published", "recovering":
            let canonicalExists = exists(canonical)
            let stagedExists = exists(staged)
            let rollbackExists = exists(rollback)
            // The journal is durable before the first move.  If a crash
            // happened at that point, the old canonical and the private staged
            // clone are both still present and there is no rollback folder.
            // Preserve the staged transaction so the explicit commit/rollback
            // workflow can continue; treating this as ambiguous would leave a
            // recoverable transaction blocked forever.
            if canonicalExists && stagedExists && !rollbackExists {
                try writeState("staged")
                refreshUnresolvedAdoptionTransactions()
                return ManagedGuestUpgradeRecoveryResult(
                    transactionID: transaction.transactionID,
                    status: "staged",
                    canonicalInstanceURL: canonical,
                    journalURL: journalURL
                )
            // A crash after the first move leaves old data at rollback and
            // the staged candidate in its private directory.
            } else if !canonicalExists && rollbackExists && stagedExists {
                try writeState("recovering")
                try manager.createDirectory(
                    at: canonical.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try manager.moveItem(at: rollback, to: canonical)
                try writeState("rolled_back")
            // A commit failure can move the candidate out of canonical and
            // crash before restoring the old instance.  The failed candidate
            // is deliberately retained at its exact private path; restore
            // only the rollback folder and leave that evidence untouched.
            } else if !canonicalExists && rollbackExists && !stagedExists && failedExists {
                try writeState("recovering")
                try manager.createDirectory(
                    at: canonical.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try manager.moveItem(at: rollback, to: canonical)
                try writeState("rolled_back")
            // A crash after the second move leaves the candidate at canonical
            // and the old instance at rollback. Move the candidate aside and
            // restore the old instance before allowing runtime startup.
            } else if canonicalExists && rollbackExists && !stagedExists {
                guard !failedExists else {
                    throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                        "publication layout has both a retained failed candidate and a live canonical candidate"
                    )
                }
                try writeState("recovering")
                try restoreOldInstance()
                try writeState("rolled_back")
            // If recovery itself completed the folder moves before a crash,
            // the old canonical is present and the rollback path is gone.
            } else if canonicalExists && !rollbackExists && !stagedExists {
                try writeState("rolled_back")
            } else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                    "publication layout is ambiguous; canonical=\(canonicalExists), staged=\(stagedExists), rollback=\(rollbackExists)"
                )
            }
            refreshUnresolvedAdoptionTransactions()
            return ManagedGuestUpgradeRecoveryResult(
                transactionID: transaction.transactionID,
                status: "rolled_back",
                canonicalInstanceURL: canonical,
                journalURL: journalURL
            )
        default:
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("journal state \(journal.state) cannot be recovered")
        }
    }

    /// Roll the managed system package back after a guest commit failure. The
    /// command is intentionally separate from instance recovery because the
    /// package installer owns this outer swap. It accepts only the exact
    /// installer-created preserved sibling recorded by the staged descriptor,
    /// and writes a durable package journal before moving either package.
    public func rollbackInstalledManagedGuestSystem(
        instance: DeviceInstance,
        transaction: ManagedGuestUpgradeStagedTransaction,
        preservedBaseSystemURL: URL
    ) throws -> ManagedGuestUpgradePackageRollbackResult {
        guard activeSessions[instance.id] == nil,
              !discoverLingeringSessions().contains(where: { $0.deviceID == instance.id }) else {
            throw OrbitError.message("Stop the device before rolling back a managed guest package")
        }
        guard transaction.instanceID == instance.id,
              transaction.canonicalInstanceURL.standardizedFileURL.path == dataDirectory(for: instance).standardizedFileURL.path,
              transaction.installedCandidateSystemURL.standardizedFileURL.path == canonicalManagedSystemURL().path,
              transaction.preinstallBaseSystemURL.standardizedFileURL.path == canonicalManagedSystemURL().path else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("package rollback transaction is not bound to this instance and canonical system")
        }
        let transactionRoot = baseDirectory
            .appendingPathComponent("guest-upgrade/transactions", isDirectory: true)
            .appendingPathComponent(transaction.transactionID.uuidString, isDirectory: true)
        let journalURL = try ManagedGuestUpgradeAdoptionBackend.validatePrivateTransactionJournalPath(
            transaction.journalURL,
            transactionRoot: transactionRoot
        )
        let packageJournalURL = transactionRoot.appendingPathComponent("package-rollback-journal.json")
        guard transaction.journalURL.standardizedFileURL.path == journalURL.path,
              isWithin(packageJournalURL, root: transactionRoot) else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("package rollback journal is outside its transaction directory")
        }
        let adoptionJournal = try decodeAdoptionJournal(at: journalURL)
        guard adoptionJournal.transactionID == transaction.transactionID,
              adoptionJournal.receiptSHA256 == transaction.receiptSHA256,
              adoptionJournal.state == "staged" || adoptionJournal.state == "rolled_back" else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                "package rollback is allowed only before a successful guest adoption commit"
            )
        }
        let candidateURL = transaction.installedCandidateSystemURL.standardizedFileURL
        let preservedURL = preservedBaseSystemURL.standardizedFileURL
        let parent = candidateURL.deletingLastPathComponent().standardizedFileURL
        guard preservedURL.path != candidateURL.path,
              preservedURL.deletingLastPathComponent().standardizedFileURL.path == parent.path,
              preservedURL.lastPathComponent.hasPrefix("MeoMeoAndroid.previous-"),
              preservedURL.pathExtension.caseInsensitiveCompare("meomeosystem") == .orderedSame,
              !ManagedGuestUpgradeAdoptionBackend.isSymlink(candidateURL),
              !ManagedGuestUpgradeAdoptionBackend.isSymlink(preservedURL) else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("package rollback path is not the canonical candidate and its installer-preserved sibling")
        }

        let receipt = try ManagedGuestUpgradeValidationReceipt.load(from: transaction.receiptURL)
        guard receipt.receiptSHA256 == transaction.receiptSHA256,
              receipt.baseManifestSHA256 == transaction.baseManifestSHA256,
              receipt.candidateManifestSHA256 == transaction.candidateManifestSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("package rollback receipt binding changed")
        }
        var packageJournal: ManagedGuestUpgradePackageRollbackJournal
        if FileManager.default.fileExists(atPath: packageJournalURL.path) {
            guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(packageJournalURL),
                  let data = try? Data(contentsOf: packageJournalURL, options: [.mappedIfSafe]),
                  let restored = try? JSONDecoder().decode(ManagedGuestUpgradePackageRollbackJournal.self, from: data),
                  restored.schema == ManagedGuestUpgradePackageRollbackJournal.schema,
                  restored.transactionID == transaction.transactionID else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction("package rollback journal is invalid")
            }
            packageJournal = restored
        } else {
            packageJournal = ManagedGuestUpgradePackageRollbackJournal(
                transactionID: transaction.transactionID,
                state: "prepared",
                candidateSystemURL: candidateURL,
                preservedBaseSystemURL: preservedURL,
                failedCandidateSystemURL: transactionRoot.appendingPathComponent(
                    "failed-candidate-\(transaction.transactionID.uuidString).meomeosystem",
                    isDirectory: true
                ),
                candidateManifestSHA256: transaction.candidateManifestSHA256,
                baseManifestSHA256: transaction.baseManifestSHA256
            )
            try ManagedGuestUpgradeAdoptionBackend.writeJSON(packageJournal, to: packageJournalURL)
        }

        guard packageJournal.candidateSystemURL.standardizedFileURL.path == candidateURL.path,
              packageJournal.preservedBaseSystemURL.standardizedFileURL.path == preservedURL.path,
              packageJournal.candidateManifestSHA256 == transaction.candidateManifestSHA256,
              packageJournal.baseManifestSHA256 == transaction.baseManifestSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("package rollback journal does not match the staged transaction")
        }
        let manager = FileManager.default
        // The journal is operator-persisted state.  Validate the retained
        // candidate path before checking its layout or attempting any move.
        let failedURL = try ManagedGuestUpgradeAdoptionBackend.validatePrivatePackageRollbackPath(
            packageJournal.failedCandidateSystemURL,
            transactionRoot: transactionRoot,
            transactionID: transaction.transactionID
        )
        func writePackageState(_ state: String) throws {
            packageJournal.state = state
            try ManagedGuestUpgradeAdoptionBackend.writeJSON(packageJournal, to: packageJournalURL)
        }
        if packageJournal.state == "rolled_back" {
            guard manager.fileExists(atPath: candidateURL.path),
                  manager.fileExists(atPath: preservedURL.path) == false,
                  manager.fileExists(atPath: failedURL.path) else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction("completed package rollback has an unexpected on-disk layout")
            }
            let restored = try ManagedAndroidSystem.load(from: candidateURL)
            guard restored.manifestSHA256 == transaction.baseManifestSHA256 else {
                throw ManagedGuestUpgradeAdoptionError.packageMismatch("completed package rollback does not contain the validated base manifest")
            }
            return ManagedGuestUpgradePackageRollbackResult(
                transactionID: transaction.transactionID,
                status: "rolled_back",
                restoredBaseSystemURL: candidateURL,
                failedCandidateSystemURL: failedURL,
                journalURL: packageJournalURL
            )
        }
        guard packageJournal.state == "prepared" || packageJournal.state == "publishing" else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("package rollback journal state \(packageJournal.state) is unresolved")
        }

        let candidateExists = manager.fileExists(atPath: candidateURL.path)
        let preservedExists = manager.fileExists(atPath: preservedURL.path)
        let failedExists = manager.fileExists(atPath: failedURL.path)
        if !candidateExists && preservedExists && failedExists {
            // The candidate move completed before a crash. Finish the
            // restore without touching the failed candidate.
            let base = try ManagedAndroidSystem.load(from: preservedURL)
            guard base.manifestSHA256 == transaction.baseManifestSHA256 else {
                throw ManagedGuestUpgradeAdoptionError.packageMismatch("preserved package does not match the validated base manifest")
            }
            try writePackageState("publishing")
            try manager.moveItem(at: preservedURL, to: candidateURL)
            try writePackageState("rolled_back")
        } else if candidateExists && preservedExists && !failedExists {
            let candidate = try ManagedAndroidSystem.load(from: candidateURL)
            let base = try ManagedAndroidSystem.load(from: preservedURL)
            guard candidate.manifestSHA256 == transaction.candidateManifestSHA256,
                  base.manifestSHA256 == transaction.baseManifestSHA256 else {
                throw ManagedGuestUpgradeAdoptionError.packageMismatch("installed package manifests do not match the rollback transaction")
            }
            try writePackageState("publishing")
            try manager.moveItem(at: candidateURL, to: failedURL)
            do {
                try manager.moveItem(at: preservedURL, to: candidateURL)
            } catch {
                try? manager.moveItem(at: failedURL, to: candidateURL)
                throw ManagedGuestUpgradeAdoptionError.rollbackFailed(
                    "managed system package rollback could not publish the preserved base: \(error.localizedDescription)"
                )
            }
            try writePackageState("rolled_back")
        } else if !candidateExists && preservedExists && !failedExists {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("candidate package is missing before package rollback")
        } else if candidateExists && !preservedExists && failedExists {
            // A crash after both moves but before the final journal write.
            let restored = try ManagedAndroidSystem.load(from: candidateURL)
            guard restored.manifestSHA256 == transaction.baseManifestSHA256 else {
                throw ManagedGuestUpgradeAdoptionError.packageMismatch("package rollback candidate is not the validated base manifest")
            }
            try writePackageState("rolled_back")
        } else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                "package rollback layout is ambiguous; candidate=\(candidateExists), preserved=\(preservedExists), failed=\(failedExists)"
            )
        }
        refreshUnresolvedAdoptionTransactions()
        return ManagedGuestUpgradePackageRollbackResult(
            transactionID: transaction.transactionID,
            status: "rolled_back",
            restoredBaseSystemURL: candidateURL,
            failedCandidateSystemURL: failedURL,
            journalURL: packageJournalURL
        )
    }

    /// Start the prepared AVD headlessly.  The returned session means that the
    /// emulator process and its isolated ports were allocated; callers can use
    /// ADB to poll Android boot completion independently.
    public func start(
        instance: DeviceInstance,
        sdk: SDKInstallation,
        image: AndroidSystemImage,
        engineIdentity: AndroidRuntimeEngineIdentity? = nil,
        distribution: AndroidRuntimeDistributionIdentity? = nil
    ) async throws -> RuntimeSession {
        // A stopped prepared runtime can be started directly without calling
        // prepare again. Revalidate here as well so every public launch path
        // applies the same logical-workspace policy.
        try instance.configuration.validate()
        guard sessionLifecycleOperations[instance.id] == nil else {
            throw OrbitError.message("The runtime session is still completing its prior lifecycle operation")
        }
        guard pendingNetsimCleanupOperations[instance.id] == nil else {
            throw OrbitError.message("The runtime session is still completing its prior lifecycle operation")
        }
        if let active = activeSessions[instance.id] {
            throw OrbitError.message("Device is already running: \(active.adbSerial)")
        }
        await reconcilePendingNetsimCleanup(for: instance.id)
        // `reconcilePendingNetsimCleanup` awaits bounded process/file work and
        // releases its retry token before returning. Recheck the lifecycle
        // fences at this suspension boundary so another start/stop cannot
        // publish a session while this caller resumes with stale pre-retry
        // state.
        guard sessionLifecycleOperations[instance.id] == nil,
              activeSessions[instance.id] == nil,
              pendingNetsimCleanupOperations[instance.id] == nil else {
            throw OrbitError.message("The runtime session changed while reconciling its prior private netsimd cleanup")
        }
        guard pendingNetsimCleanups[instance.id] == nil,
              ownedNetsimDaemons[instance.id] == nil,
              lastNetsimCleanupErrors[instance.id] == nil else {
            writeNetsimCleanupDiagnostic(for: instance.id)
            throw OrbitError.message("The prior private netsimd cleanup has not been verified; preserve the runtime data for inspection")
        }
        lastProcessExitStatuses.removeValue(forKey: instance.id)
        lastProcessTerminationObservations.removeValue(forKey: instance.id)
        lastStartupFailureMessages.removeValue(forKey: instance.id)
        ownedNetsimDaemons.removeValue(forKey: instance.id)
        lastNetsimCleanupReports.removeValue(forKey: instance.id)
        lastNetsimCleanupErrors.removeValue(forKey: instance.id)

        let requestedGPUProfileFingerprint = try AndroidRuntimeGPUProfilePolicy.fingerprint(
            for: instance.configuration.gpuProfile
        )
        if let prepared = preparedDevices[instance.id],
           prepared.process == nil,
           prepared.gpuProfileFingerprint != requestedGPUProfileFingerprint {
            // A settings edit can arrive between prepare and start. Rebuild
            // only the AVD metadata and snapshot fence; userdata is retained.
            try await prepare(
                instance: instance,
                sdk: sdk,
                image: image,
                engineIdentity: engineIdentity,
                distribution: distribution
            )
        } else if preparedDevices[instance.id] == nil {
            try await prepare(
                instance: instance,
                sdk: sdk,
                image: image,
                engineIdentity: engineIdentity,
                distribution: distribution
            )
        }
        guard let prepared = preparedDevices[instance.id] else {
            throw OrbitError.message("Device preparation did not produce an AVD")
        }
        guard prepared.process == nil else {
            throw OrbitError.message("Device is already running")
        }
        guard prepared.sdk.root.standardizedFileURL.path == sdk.root.standardizedFileURL.path,
              prepared.sdk.emulator.standardizedFileURL.path == sdk.emulator.standardizedFileURL.path,
              prepared.sdk.adb.standardizedFileURL.path == sdk.adb.standardizedFileURL.path,
              prepared.image == image else {
            throw OrbitError.message("The prepared Android runtime binding does not match the requested SDK or system image")
        }
        try validateDataPartitionRequest(instance: instance, image: image)
        if let requested = distribution {
            guard let preparedDistribution = prepared.distributionIdentity,
                  Self.distributionBindingMatchesForUserdata(preparedDistribution, requested) else {
                throw OrbitError.message("The prepared Android distribution does not match the requested release")
            }
            // Input topology is a launch-only host capability. Keep the
            // prepared binding in sync so the launch hook selects the
            // requested contract without a userdata migration.
            prepared.distributionIdentity = requested
        } else if prepared.distributionIdentity != nil {
            throw OrbitError.message("The prepared managed Android distribution must be supplied to start")
        }
        try validateAvailableDataPartitionSpace(instance: instance, prepared: prepared)
        let effectiveEngineIdentity = engineIdentity ?? prepared.engineIdentity
        if let requested = engineIdentity,
           let existing = prepared.engineIdentity,
           requested != existing {
            throw OrbitError.message("The prepared Android engine does not match the requested session engine")
        }
        prepared.engineIdentity = effectiveEngineIdentity
        prepared.guestConfigurationFingerprint = try AndroidGuestDurabilityReceipt.configurationFingerprint(of: instance.configuration)
        preparedDevices[instance.id] = prepared

        // A stopped PreparedDevice retains its configuration but releases its
        // kernel lease. Reacquire it before probing ports or launching QEMU.
        // The lease remains held until session metadata has been written and
        // the session is published to this actor.
        let launchLease: AVDLaunchLease
        if let existingLease = prepared.launchLease {
            launchLease = existingLease
        } else {
            launchLease = try acquireAVDLaunchLease(
                avdHome: prepared.avdHome,
                runtimeDirectory: prepared.runtimeDirectory,
                avdName: prepared.avdName
            )
            prepared.launchLease = launchLease
        }
        var sessionPublished = false
        defer {
            if !sessionPublished {
                if prepared.launchLease === launchLease {
                    prepared.launchLease = nil
                }
                launchLease.release()
            }
        }

        // Each device application owns a separate AndroidRuntime actor.  The
        // actor isolation therefore cannot protect the port probe when two
        // child apps start at the same time.  Hold one cross-process lock from
        // probing through QEMU/ADB launch so the next instance cannot select
        // the same still-unbound localhost ports.
        let portLock = try acquirePortAllocationLock()
        defer { releasePortAllocationLock(portLock) }
        let ports = try allocatePorts()
        prepared.consolePort = ports.console
        prepared.grpcPort = ports.grpc
        prepared.adbServerPort = ports.adbServer
        preparedDevices[instance.id] = prepared

        let sessionEpoch = UUID()
        let pendingDurabilityReceipt = AndroidGuestDurabilityReceipt(
            deviceID: instance.id,
            sessionEpoch: sessionEpoch,
            status: .pending,
            diagnostic: "Android has not yet completed a verified guest shutdown for this session.",
            avdName: prepared.avdName,
            runtimeDirectory: prepared.runtimeDirectory,
            configurationFingerprint: prepared.guestConfigurationFingerprint
        )
        // Replace a previous verified stop record before any new QEMU process
        // can touch the persistent disks. A crash during this run therefore
        // leaves a fail-closed pending receipt for clone operations.
        try writeGuestDurabilityReceipt(pendingDurabilityReceipt, runtimeDirectory: prepared.runtimeDirectory)
        let arguments = try emulatorArguments(instance: instance, prepared: prepared)
        var launchEnvironment = try launchEnvironment(for: prepared, sdk: sdk)
        launchEnvironment["MEOMEOPLAYER_INSTANCE_ID"] = instance.id.uuidString
        launchEnvironment["MEOMEOPLAYER_SESSION_EPOCH"] = sessionEpoch.uuidString
        launchEnvironment["MEOMEOPLAYER_AVD_HOME"] = prepared.avdHome.path
        launchEnvironment.merge(try HostGraphicsPolicy.environment(
            renderer: instance.configuration.graphics,
            gpuProfile: instance.configuration.gpuProfile,
            engineDirectory: sdk.emulator.deletingLastPathComponent(),
            managedSystemRoot: sdk.root,
            imageDirectory: image.directory
        )) { _, graphicsValue in graphicsValue }
        try AndroidRuntimeIOSurfacePreflight.validate(
            width: instance.configuration.displayWidth,
            height: instance.configuration.displayHeight,
            nativeTransportSelected: launchEnvironment[
                "MEOMEOPLAYER_IOSURFACE_SERVICE"
            ]?.isEmpty == false
        )
        do {
            try await startADBServer(sdk: sdk, port: ports.adbServer, environment: launchEnvironment)
        } catch {
            markGuestDurabilityUnverified(
                deviceID: instance.id,
                sessionEpoch: sessionEpoch,
                runtimeDirectory: prepared.runtimeDirectory,
                avdName: prepared.avdName,
                configurationFingerprint: prepared.guestConfigurationFingerprint,
                diagnostic: "The private ADB server did not start; guest durability was not verified."
            )
            throw error
        }
        let process: RunningProcess
        do {
            process = try ProcessRunner.launch(
                executable: sdk.emulator,
                arguments: arguments,
                environment: launchEnvironment,
                outputLimit: 2 * 1024 * 1024
            )
        } catch {
            await stopADBServer(sdk: sdk, port: ports.adbServer, environment: launchEnvironment)
            markGuestDurabilityUnverified(
                deviceID: instance.id,
                sessionEpoch: sessionEpoch,
                runtimeDirectory: prepared.runtimeDirectory,
                avdName: prepared.avdName,
                configurationFingerprint: prepared.guestConfigurationFingerprint,
                diagnostic: "The Android emulator process did not launch; guest durability was not verified."
            )
            throw error
        }

        // A launch can fail before Process.run returns to us (for example when
        // an image is incomplete).  Surface that failure instead of returning
        // a session that cannot ever boot.
        if !process.isRunning {
            let result = await process.result()
            writeLog(result, to: prepared.logURL)
            await stopADBServer(sdk: sdk, port: ports.adbServer, environment: launchEnvironment)
            markGuestDurabilityUnverified(
                deviceID: instance.id,
                sessionEpoch: sessionEpoch,
                runtimeDirectory: prepared.runtimeDirectory,
                avdName: prepared.avdName,
                configurationFingerprint: prepared.guestConfigurationFingerprint,
                diagnostic: "The emulator exited during launch with status \(result.status); guest durability was not verified."
            )
            if let message = AndroidRuntimeStoragePolicy.startupFailureMessage(from: result.text) {
                throw OrbitError.message(message)
            }
            throw OrbitError.message("Android emulator exited during launch (\(result.status)): \(result.text)")
        }

        let allowedExecutablePaths = try verifiedProcessExecutablePaths(
            sdk: sdk,
            image: image,
            distribution: distribution
        )
        let initialOwnershipCheck = await processOwnershipSignature(
            pid: process.processID,
            enginePath: sdk.emulator,
            avdName: prepared.avdName,
            avdHome: prepared.avdHome,
            allowedExecutablePaths: allowedExecutablePaths
        )
        let ownershipCheck = await reobserveManagedExecutableIfNeeded(
            initial: initialOwnershipCheck,
            pid: process.processID,
            enginePath: sdk.emulator,
            avdName: prepared.avdName,
            avdHome: prepared.avdHome,
            distribution: distribution,
            allowedExecutablePaths: allowedExecutablePaths
        )
        guard let ownership = ownershipCheck.signature else {
            let result = await process.terminateAndDrain(grace: Self.processTerminationGrace)
            writeLog(result, to: prepared.logURL)
            await stopADBServer(sdk: sdk, port: ports.adbServer, environment: launchEnvironment)
            throw OrbitError.message(
                "Android emulator launched without a verifiable engine/AVD ownership signature (\(ownershipCheck.diagnostic), status \(result.status)); refusing to publish it."
            )
        }

        prepared.process = process
        prepared.processOwnership = ownership
        verifiedProcessOwnership[instance.id] = ownership
        preparedDevices[instance.id] = prepared
        let session = RuntimeSession(
            deviceID: instance.id,
            processID: process.processID,
            consolePort: ports.console,
            grpcPort: ports.grpc,
            adbServerPort: ports.adbServer,
            epoch: sessionEpoch,
            surfaceServiceName: launchEnvironment["MEOMEOPLAYER_IOSURFACE_SERVICE"].flatMap { $0.isEmpty ? nil : $0 }
        )
        do {
            try writeSessionMetadata(session: session, prepared: prepared)
        } catch {
            // Metadata is the recovery fence. If it cannot be persisted, no
            // caller may receive a live session that a later process cannot
            // identify. Only this exact newly launched RunningProcess is
            // drained; no PID scan or broad process kill is attempted.
            let result = await process.terminateAndDrain(grace: Self.processTerminationGrace)
            _ = removeSessionMetadataIfMatches(session: session, prepared: prepared)
            prepared.process = nil
            prepared.processOwnership = nil
            await stopADBServer(sdk: sdk, port: ports.adbServer, environment: launchEnvironment)
            throw OrbitError.message(
                "Could not publish Android session metadata; the new emulator was stopped (status \(result.status)): \(error.localizedDescription)"
            )
        }
        activeSessions[instance.id] = session
        lingeringSessions.removeAll { $0.deviceID == session.deviceID }
        lingeringSessions.append(session)
        sessionPublished = true

        let logURL = prepared.logURL
        // A renderer failure can leave QEMU alive with no usable Android
        // display. Observe the bounded early output before returning a
        // session so callers receive the actual Host GPU diagnosis instead of
        // waiting for AndroidStartupPolicy's ten-minute boot timeout.
        try await observeStartupRenderer(
            process: process,
            session: session,
            sdk: sdk,
            logURL: logURL
        )
        Task { [weak self, process] in
            var startupCursor = AndroidRuntimeStartupLogCursor()
            var lastOutput: ProcessResult?
            while process.isRunning {
                let output = process.outputSnapshot()
                if output != lastOutput {
                    self?.writeLog(output, to: logURL)
                    lastOutput = output
                }
                if let failure = startupCursor.scan(output) {
                    await self?.handleStartupRendererFailure(
                        deviceID: instance.id,
                        session: session,
                        process: process,
                        sdk: sdk,
                        logURL: logURL,
                        evidence: failure
                    )
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
            let result = await process.result()
            await self?.handleProcessExit(
                deviceID: instance.id,
                session: session,
                process: process,
                result: result,
                sdk: sdk,
                logURL: logURL
            )
        }
        return session
    }

    private func observeStartupRenderer(
        process: RunningProcess,
        session: RuntimeSession,
        sdk: SDKInstallation,
        logURL: URL
    ) async throws {
        var cursor = AndroidRuntimeStartupLogCursor()
        var lastOutput: ProcessResult?
        let deadline = ProcessInfo.processInfo.systemUptime + Self.startupRendererObservationTimeout

        while true {
            let output = process.outputSnapshot()
            if output != lastOutput {
                writeLog(output, to: logURL)
                lastOutput = output
            }
            if let failure = cursor.scan(output) {
                let message = await teardownStartupRendererFailure(
                    session: session,
                    sdk: sdk,
                    evidence: failure,
                    logURL: logURL
                )
                throw OrbitError.message(message)
            }

            if !process.isRunning {
                let result = await process.result()
                writeLog(result, to: logURL)
                if let failure = cursor.scan(result) {
                    let message = await teardownStartupRendererFailure(
                        session: session,
                        sdk: sdk,
                        evidence: failure,
                        logURL: logURL
                    )
                    throw OrbitError.message(message)
                }
                if let message = AndroidRuntimeStoragePolicy.startupFailureMessage(from: result.text) {
                    let userMessage = await teardownStartupStorageFailure(
                        session: session,
                        sdk: sdk,
                        message: message
                    )
                    throw OrbitError.message(userMessage)
                }
                // `stop` still owns and removes the exact published session
                // record even when the child has already exited. This keeps
                // the ADB server, lease, metadata, and private netsim cleanup
                // on one lifecycle path.
                let cleanupMessage: String?
                do {
                    try await stop(
                        session: session,
                        sdk: sdk,
                        gracefulShutdownTimeout: Self.startupRendererShutdownTimeout
                    )
                    cleanupMessage = nil
                } catch {
                    cleanupMessage = error.localizedDescription
                }
                var message = "Android emulator exited during startup (status \(result.status)): \(result.text)"
                if let cleanupMessage {
                    message += " Cleanup could not be fully verified: \(cleanupMessage)"
                }
                throw OrbitError.message(message)
            }

            // A successful Host GPU launch reports the selected graphics
            // adapter before Android boot begins. A missing adapter is not a
            // reason to select software rendering; the bounded deadline only
            // prevents a future emulator release with different wording from
            // blocking launch forever.
            if Self.startupRendererReadinessObserved(in: output) {
                return
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return }
            try? await Task.sleep(nanoseconds: Self.startupRendererObservationPollNanoseconds)
        }
    }

    private func handleStartupRendererFailure(
        deviceID: UUID,
        session: RuntimeSession,
        process: RunningProcess,
        sdk: SDKInstallation,
        logURL: URL,
        evidence: AndroidRuntimeStartupFailureEvidence
    ) async {
        guard activeSessions[deviceID] == session,
              preparedDevices[deviceID]?.process === process else {
            return
        }
        _ = await teardownStartupRendererFailure(
            session: session,
            sdk: sdk,
            evidence: evidence,
            logURL: logURL
        )
    }

    @discardableResult
    private func teardownStartupRendererFailure(
        session: RuntimeSession,
        sdk: SDKInstallation,
        evidence: AndroidRuntimeStartupFailureEvidence,
        logURL: URL? = nil
    ) async -> String {
        let message = evidence.userMessage
        lastStartupFailureMessages[session.deviceID] = message
        // Stop first because the exact lifecycle path writes the final
        // stdout/stderr snapshot atomically. Append the bounded marker
        // context afterward so that explicit evidence cannot be replaced by
        // that final write.
        let cleanupMessage: String?
        do {
            try await stop(
                session: session,
                sdk: sdk,
                gracefulShutdownTimeout: Self.startupRendererShutdownTimeout
            )
            cleanupMessage = nil
        } catch {
            cleanupMessage = error.localizedDescription
        }
        if let logURL {
            // Preserve the exact evidence even if the process exits between
            // the monitor snapshot and the lifecycle teardown.
            let evidenceData = Data(("\n--- startup fatal evidence ---\n" + evidence.rawText + "\n").utf8)
            if let handle = try? FileHandle(forWritingTo: logURL) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: evidenceData)
                try? handle.close()
            }
        }
        if let cleanupMessage {
            return "\(message) Cleanup could not be fully verified: \(cleanupMessage)"
        }
        return message
    }

    private func teardownStartupStorageFailure(
        session: RuntimeSession,
        sdk: SDKInstallation,
        message: String
    ) async -> String {
        lastStartupFailureMessages[session.deviceID] = message
        let cleanupMessage: String?
        do {
            try await stop(
                session: session,
                sdk: sdk,
                gracefulShutdownTimeout: Self.startupRendererShutdownTimeout
            )
            cleanupMessage = nil
        } catch {
            cleanupMessage = error.localizedDescription
        }
        if let cleanupMessage {
            return "\(message) Cleanup could not be fully verified: \(cleanupMessage)"
        }
        return message
    }

    private static func startupRendererReadinessObserved(in result: ProcessResult) -> Bool {
        let text = result.stdoutText + "\n" + result.stderrText
        return text.range(of: "graphics adapter", options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    public func stop(session: RuntimeSession, sdk: SDKInstallation) async throws {
        try await stop(
            session: session,
            sdk: sdk,
            gracefulShutdownTimeout: Self.emulatorGracefulShutdownTimeout
        )
    }

    private func stop(
        session: RuntimeSession,
        sdk: SDKInstallation,
        gracefulShutdownTimeout: TimeInterval
    ) async throws {
        guard sessionLifecycleOperations[session.deviceID] == nil else {
            throw OrbitError.message("The runtime session is still completing a lifecycle operation")
        }
        if let active = activeSessions[session.deviceID], active != session {
            throw OrbitError.message("Refusing to stop a stale Android runtime session epoch")
        }
        guard let prepared = preparedDevices[session.deviceID], let process = prepared.process else {
            guard let record = persistedSession(for: session.deviceID), record.session == session else {
                activeSessions.removeValue(forKey: session.deviceID)
                return
            }
            guard record.adbServerPort > 5037 else {
                throw OrbitError.message("Refusing to stop a runtime without its recorded private ADB server port")
            }
            let operation = SessionLifecycleOperation.stopping(session.epoch)
            guard beginSessionLifecycleOperation(operation, session: session) else {
                throw OrbitError.message("Refusing to stop a runtime whose session identity changed")
            }
            defer { endSessionLifecycleOperation(operation, session: session) }
            guard await ownsProcessAsync(record) else {
                throw OrbitError.message("Refusing to stop a process that does not match MeoMeoPlayer's recorded AVD")
            }
            let pendingReceipt = AndroidGuestDurabilityReceipt(
                deviceID: session.deviceID,
                sessionEpoch: session.epoch,
                status: .pending,
                diagnostic: "Android shutdown is in progress; guest durability has not been verified yet.",
                avdName: record.avdName,
                runtimeDirectory: record.runtimeDirectory,
                configurationFingerprint: record.guestConfigurationFingerprint
            )
            let pendingReceiptError: String?
            do {
                try writeGuestDurabilityReceipt(pendingReceipt, runtimeDirectory: record.runtimeDirectory)
                pendingReceiptError = nil
            } catch {
                guestDurabilityReceipts[session.deviceID] = AndroidGuestDurabilityReceipt(
                    deviceID: session.deviceID,
                    sessionEpoch: session.epoch,
                    status: .unverified,
                    diagnostic: "Could not persist the pending guest durability receipt: \(String(error.localizedDescription.prefix(300)))",
                    avdName: record.avdName,
                    runtimeDirectory: record.runtimeDirectory,
                    configurationFingerprint: record.guestConfigurationFingerprint
                )
                pendingReceiptError = String(error.localizedDescription.prefix(300))
            }

            let environment = orphanEnvironment(record: record, sdk: sdk)
            if let namespace = record.privateValidationTemporaryDirectory {
                // The adopted path has no RunningProcess, but it still owns
                // the same per-session netsim namespace. Capture before the
                // ADB shutdown request while QEMU can still be observed.
                await captureOwnedNetsimDaemon(
                    session: session,
                    namespace: namespace,
                    sdk: sdk
                )
                guard ownsSessionLifecycleOperation(session) else {
                    throw OrbitError.message("The runtime session changed during netsimd capture")
                }
            }
            let durability = await runGuestDurabilityBarrier(
                session: session,
                sdk: sdk,
                prepared: nil,
                adoptedRecord: record
            )
            guard ownsSessionLifecycleOperation(session) else {
                throw OrbitError.message("The runtime session changed during the guest durability barrier")
            }
            var exitedWithoutEscalation = true
            var terminationMode: ProcessTerminationMode = .graceful
            var stopDiagnostic: String? = pendingReceiptError.map { "Could not persist the pending guest durability receipt: \($0)" }
            if let diagnostic = durability.diagnostic {
                stopDiagnostic = [stopDiagnostic, diagnostic].compactMap { $0 }.joined(separator: " ")
            }
            _ = try? await ProcessRunner.run(
                executable: sdk.adb,
                arguments: ["-H", "127.0.0.1", "-P", String(record.adbServerPort), "-s", session.adbSerial, "emu", "kill"],
                environment: environment,
                timeout: 5
            )
            guard ownsSessionLifecycleOperation(session) else {
                throw OrbitError.message("The runtime session changed during shutdown request")
            }
            // Let the emulator complete its own shutdown first.  This path
            // has no RunningProcess instance after app relaunch, so use the
            // same bounded, cancellation-safe polling policy as the active
            // session path below.
            if !(await waitForProcessExit(
                record.session.processID,
                timeout: gracefulShutdownTimeout
            )) {
                exitedWithoutEscalation = false
                terminationMode = .sigtermEscalated
                guard ownsSessionLifecycleOperation(session) else {
                    throw OrbitError.message("The runtime session changed during graceful shutdown")
                }
                // The 20-second graceful window is long enough for the PID to
                // disappear and be reused. Revalidate the complete ownership
                // fence immediately before signalling so a replacement process
                // can never receive a signal intended for this runtime.
                guard await ownsProcessAsync(record),
                      ownsSessionLifecycleOperation(session) else {
                    throw OrbitError.message("The recorded emulator process changed during graceful shutdown; refusing to signal it")
                }
#if canImport(Darwin)
                _ = Darwin.kill(record.session.processID, SIGTERM)
#else
                _ = kill(record.session.processID, SIGTERM)
#endif
                _ = await waitForProcessExit(
                    record.session.processID,
                    timeout: Self.processTerminationGrace
                )
            }
            guard ownsSessionLifecycleOperation(session) else {
                throw OrbitError.message("The runtime session changed during process termination")
            }
            if processIsAlive(record.session.processID) {
                terminationMode = .sigkillEscalated
                guard await ownsProcessAsync(record),
                      ownsSessionLifecycleOperation(session) else {
                    throw OrbitError.message("The recorded emulator process changed during termination; refusing to kill it")
                }
#if canImport(Darwin)
                _ = Darwin.kill(record.session.processID, SIGKILL)
#else
                _ = kill(record.session.processID, SIGKILL)
#endif
            }
            // SIGKILL is asynchronous: give the kernel time to reap the
            // process before deciding that an adopted runtime cannot stop.
            guard await waitForProcessExit(
                record.session.processID,
                timeout: Self.processReapTimeout
            ) else {
                throw OrbitError.message("The owned emulator process did not exit; its private ADB server was left running")
            }
            guard ownsSessionLifecycleOperation(session) else {
                throw OrbitError.message("The runtime session changed before netsimd cleanup")
            }
            await cleanupOwnedNetsimDaemon(for: session)
            guard ownsSessionLifecycleOperation(session) else {
                throw OrbitError.message("The runtime session changed during netsimd cleanup")
            }
            let completeGuestBinding = hasCompleteGuestDurabilityBinding(
                avdName: record.avdName,
                expectedAVDName: expectedAVDName(for: session.deviceID),
                runtimeDirectory: record.runtimeDirectory,
                configurationFingerprint: record.guestConfigurationFingerprint,
                expectedRuntimeDirectory: paths(for: session.deviceID).runtimeDirectory
            )
            let adoptedStopVerified = durability.bootID != nil && durability.diagnostic == nil &&
                exitedWithoutEscalation && pendingReceiptError == nil && completeGuestBinding
            let adoptedStopDiagnostic = adoptedStopVerified ? nil :
                (stopDiagnostic ?? (!completeGuestBinding
                    ? "The adopted session did not contain a complete AVD, runtime, and configuration binding for guest durability."
                    : "The emulator required host termination escalation."))
            let adoptedReceipt = AndroidGuestDurabilityReceipt(
                deviceID: session.deviceID,
                sessionEpoch: session.epoch,
                status: adoptedStopVerified ? .verified : .unverified,
                guestBootID: durability.bootID,
                updatedAt: Date(),
                diagnostic: adoptedStopDiagnostic,
                processTerminationMode: terminationMode,
                avdName: record.avdName,
                runtimeDirectory: record.runtimeDirectory,
                configurationFingerprint: record.guestConfigurationFingerprint
            )
            recordGuestDurabilityReceipt(adoptedReceipt, runtimeDirectory: record.runtimeDirectory)
            // Remove the ownership record before shutting down only the ADB
            // server that this record allocated. Never fall back to 5037.
            _ = removeSessionMetadataIfMatches(session: session)
            lingeringSessions.removeAll { $0 == session }
            activeSessions.removeValue(forKey: session.deviceID)
            adoptedLaunchLeases.removeValue(forKey: session.deviceID)?.release()
            await stopADBServer(sdk: sdk, port: record.adbServerPort, environment: environment)
            return
        }
        guard process.processID == session.processID else {
            throw OrbitError.message("Runtime session process does not match the active process")
        }
        let operation = SessionLifecycleOperation.stopping(session.epoch)
        guard beginSessionLifecycleOperation(operation, session: session, process: process) else {
            throw OrbitError.message("Refusing to stop a runtime whose session identity changed")
        }
        defer { endSessionLifecycleOperation(operation, session: session) }

        let pendingReceipt = AndroidGuestDurabilityReceipt(
            deviceID: session.deviceID,
            sessionEpoch: session.epoch,
            status: .pending,
            diagnostic: "Android shutdown is in progress; guest durability has not been verified yet.",
            avdName: prepared.avdName,
            runtimeDirectory: prepared.runtimeDirectory,
            configurationFingerprint: prepared.guestConfigurationFingerprint
        )
        let pendingReceiptError: String?
        do {
            try writeGuestDurabilityReceipt(pendingReceipt, runtimeDirectory: prepared.runtimeDirectory)
            pendingReceiptError = nil
        } catch {
            guestDurabilityReceipts[session.deviceID] = AndroidGuestDurabilityReceipt(
                deviceID: session.deviceID,
                sessionEpoch: session.epoch,
                status: .unverified,
                diagnostic: "Could not persist the pending guest durability receipt: \(String(error.localizedDescription.prefix(300)))",
                avdName: prepared.avdName,
                runtimeDirectory: prepared.runtimeDirectory,
                configurationFingerprint: prepared.guestConfigurationFingerprint
            )
            pendingReceiptError = String(error.localizedDescription.prefix(300))
        }

        // Capture the exact netsimd record before asking QEMU to stop. The
        // child can outlive QEMU, so the namespace/ini/PID fence must be
        // observed while the launch is still intact.
        await captureOwnedNetsimDaemon(
            session: session,
            namespace: prepared.privateValidationTemporaryDirectory,
            sdk: sdk
        )
        guard ownsSessionLifecycleOperation(session, process: process) else {
            throw OrbitError.message("The runtime session changed during netsimd capture")
        }

        let durability = await runGuestDurabilityBarrier(
            session: session,
            sdk: sdk,
            prepared: prepared,
            adoptedRecord: nil
        )
        guard ownsSessionLifecycleOperation(session, process: process) else {
            throw OrbitError.message("The runtime session changed during the guest durability barrier")
        }
        var stopDiagnostic = pendingReceiptError.map { "Could not persist the pending guest durability receipt: \($0)" }
        if let diagnostic = durability.diagnostic {
            stopDiagnostic = [stopDiagnostic, diagnostic].compactMap { $0 }.joined(separator: " ")
        }

        // Ask the emulator through its own ADB console first, then terminate
        // only the process ID that belongs to this Orbit session.
        _ = try? await adb(
            session: session,
            sdk: sdk,
            arguments: ["emu", "kill"],
            timeout: 5
        )
        guard ownsSessionLifecycleOperation(session, process: process) else {
            throw OrbitError.message("The runtime session changed during shutdown request")
        }
        // `adb emu kill` above is the emulator's orderly shutdown request.
        // Do not race it with SIGTERM: QEMU needs time to flush guest state
        // and complete emulator service/callback cleanup involved in the
        // observed long-session exit failures.
        let result = await process.terminateAfterGracefulRequest(
            gracefulTimeout: gracefulShutdownTimeout,
            terminateGrace: Self.processTerminationGrace
        )
        guard ownsSessionLifecycleOperation(session, process: process) else {
            throw OrbitError.message("The runtime session changed during process termination")
        }
        recordProcessTermination(
            deviceID: session.deviceID,
            sessionEpoch: session.epoch,
            process: process,
            result: result
        )
        writeLog(result, to: prepared.logURL)
        let termination = process.terminationObservation
        let gracefulTerminationVerified = termination?.mode == .graceful &&
            termination?.reason == .exit &&
            termination?.waitedForExit == true &&
            termination?.status == 0
        let completeGuestBinding = hasCompleteGuestDurabilityBinding(
            avdName: prepared.avdName,
            expectedAVDName: expectedAVDName(for: session.deviceID),
            runtimeDirectory: prepared.runtimeDirectory,
            configurationFingerprint: prepared.guestConfigurationFingerprint,
            expectedRuntimeDirectory: paths(for: session.deviceID).runtimeDirectory
        )
        let activeStopVerified = durability.bootID != nil && durability.diagnostic == nil &&
            gracefulTerminationVerified && pendingReceiptError == nil && completeGuestBinding
        let activeStopDiagnostic = activeStopVerified ? nil :
            (stopDiagnostic ?? (!completeGuestBinding
                ? "The runtime did not contain a complete AVD, runtime, and configuration binding for guest durability."
                : "The emulator did not exit cleanly without host termination escalation."))
        let activeReceipt = AndroidGuestDurabilityReceipt(
            deviceID: session.deviceID,
            sessionEpoch: session.epoch,
            status: activeStopVerified ? .verified : .unverified,
            guestBootID: durability.bootID,
            updatedAt: Date(),
            diagnostic: activeStopDiagnostic,
            processTerminationMode: termination?.mode,
            processExitStatus: termination?.status,
            avdName: prepared.avdName,
            runtimeDirectory: prepared.runtimeDirectory,
            configurationFingerprint: prepared.guestConfigurationFingerprint
        )
        recordGuestDurabilityReceipt(activeReceipt, runtimeDirectory: prepared.runtimeDirectory)
        await cleanupOwnedNetsimDaemon(for: session)
        guard ownsSessionLifecycleOperation(session, process: process) else {
            throw OrbitError.message("The runtime session changed during netsimd cleanup")
        }
        _ = removeSessionMetadataIfMatches(session: session, prepared: prepared)
        preparedDevices[session.deviceID]?.process = nil
        preparedDevices[session.deviceID]?.processOwnership = nil
        preparedDevices[session.deviceID]?.launchLease?.release()
        preparedDevices[session.deviceID]?.launchLease = nil
        activeSessions.removeValue(forKey: session.deviceID)
        lingeringSessions.removeAll { $0 == session }
        await stopADBServer(
            sdk: sdk,
            port: prepared.adbServerPort,
            environment: environment(for: prepared, sdk: sdk)
        )
    }

    private func runGuestDurabilityBarrier(
        session: RuntimeSession,
        sdk: SDKInstallation,
        prepared: PreparedDevice?,
        adoptedRecord: PersistedSession?
    ) async -> (bootID: String?, diagnostic: String?) {
        let result: ProcessResult
        do {
            if prepared != nil {
                result = try await adb(
                    session: session,
                    sdk: sdk,
                    arguments: ["shell", "sh", "-c", AndroidGuestDurabilityBarrier.shellScript],
                    timeout: Self.guestDurabilityBarrierTimeout
                )
            } else if let record = adoptedRecord,
                      record.session == session,
                      record.adbServerPort > 5037 {
                result = try await ProcessRunner.run(
                    executable: sdk.adb,
                    arguments: [
                        "-H", "127.0.0.1", "-P", String(record.adbServerPort),
                        "-s", session.adbSerial,
                        "shell", "sh", "-c", AndroidGuestDurabilityBarrier.shellScript
                    ],
                    environment: orphanEnvironment(record: record, sdk: sdk),
                    timeout: Self.guestDurabilityBarrierTimeout,
                    outputLimit: 16 * 1024
                )
            } else {
                return (nil, "No session-bound private ADB transport was available for the guest durability barrier.")
            }
        } catch {
            return (nil, "Guest durability barrier could not complete: \(String(error.localizedDescription.prefix(400)))")
        }

        guard let bootID = AndroidGuestDurabilityBarrier.verifiedBootID(from: result) else {
            return (nil, AndroidGuestDurabilityBarrier.failureDiagnostic(for: result))
        }
        return (bootID, nil)
    }

    private func writeGuestDurabilityReceipt(
        _ receipt: AndroidGuestDurabilityReceipt,
        runtimeDirectory: URL
    ) throws {
        let expectedRuntimeDirectory = baseDirectory
            .appendingPathComponent("instances", isDirectory: true)
            .appendingPathComponent(receipt.deviceID.uuidString, isDirectory: true)
            .appendingPathComponent("runtime", isDirectory: true)
            .standardizedFileURL
        let directory = runtimeDirectory.standardizedFileURL
        guard directory.path == expectedRuntimeDirectory.path,
              !isSymlink(directory),
              Self.isOwnedDirectory(directory) else {
            throw OrbitError.message("Guest durability receipt path is not the device's private runtime directory")
        }
        let url = directory.appendingPathComponent(AndroidGuestDurabilityReceipt.filename, isDirectory: false)
        guard !isSymlink(url) else {
            throw OrbitError.message("Guest durability receipt path is a symbolic link")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            try encoder.encode(receipt).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            guestDurabilityReceipts[receipt.deviceID] = receipt
        } catch {
            throw OrbitError.message("Could not persist guest durability evidence: \(error.localizedDescription)")
        }
    }

    private func hasCompleteGuestDurabilityBinding(
        avdName: String,
        expectedAVDName: String,
        runtimeDirectory: URL,
        configurationFingerprint: String?,
        expectedRuntimeDirectory: URL
    ) -> Bool {
        guard avdName == expectedAVDName,
              runtimeDirectory.standardizedFileURL.path == expectedRuntimeDirectory.standardizedFileURL.path,
              !isSymlink(runtimeDirectory),
              let configurationFingerprint,
              configurationFingerprint.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil else {
            return false
        }
        return true
    }

    private func recordGuestDurabilityReceipt(
        _ receipt: AndroidGuestDurabilityReceipt,
        runtimeDirectory: URL
    ) {
        do {
            try writeGuestDurabilityReceipt(receipt, runtimeDirectory: runtimeDirectory)
        } catch {
            let failed = AndroidGuestDurabilityReceipt(
                deviceID: receipt.deviceID,
                sessionEpoch: receipt.sessionEpoch,
                status: .unverified,
                guestBootID: receipt.guestBootID,
                updatedAt: Date(),
                diagnostic: "\(receipt.diagnostic ?? "Guest durability receipt could not be persisted.") \(String(error.localizedDescription.prefix(300)))",
                processTerminationMode: receipt.processTerminationMode,
                processExitStatus: receipt.processExitStatus,
                inheritedFromDeviceID: receipt.inheritedFromDeviceID,
                inheritedFromSessionEpoch: receipt.inheritedFromSessionEpoch,
                avdName: receipt.avdName,
                runtimeDirectory: receipt.runtimeDirectory,
                configurationFingerprint: receipt.configurationFingerprint
            )
            guestDurabilityReceipts[receipt.deviceID] = failed
        }
    }

    private func markGuestDurabilityUnverified(
        deviceID: UUID,
        sessionEpoch: UUID,
        runtimeDirectory: URL,
        avdName: String,
        configurationFingerprint: String?,
        diagnostic: String
    ) {
        recordGuestDurabilityReceipt(
            AndroidGuestDurabilityReceipt(
                deviceID: deviceID,
                sessionEpoch: sessionEpoch,
                status: .unverified,
                diagnostic: String(diagnostic.prefix(500)),
                avdName: avdName,
                runtimeDirectory: runtimeDirectory,
                configurationFingerprint: configurationFingerprint
            ),
            runtimeDirectory: runtimeDirectory
        )
    }

    public func pause(session: RuntimeSession, sdk: SDKInstallation) async throws {
        _ = try await adb(session: session, sdk: sdk, arguments: ["emu", "avd", "pause"], timeout: 10)
    }

    public func resume(session: RuntimeSession, sdk: SDKInstallation) async throws {
        _ = try await adb(session: session, sdk: sdk, arguments: ["emu", "avd", "resume"], timeout: 10)
    }

    public func snapshots(session: RuntimeSession, sdk: SDKInstallation) async throws -> [String] {
        let result = try await adb(session: session, sdk: sdk, arguments: ["emu", "avd", "snapshot", "list"], timeout: 10)
        return Self.parseSnapshotNames(result.text)
    }

    public func saveSnapshot(session: RuntimeSession, name: String, sdk: SDKInstallation) async throws {
        try validateSnapshotName(name)
        _ = try await adb(session: session, sdk: sdk, arguments: ["emu", "avd", "snapshot", "save", name], timeout: 30)
    }

    @discardableResult
    public func loadSnapshot(session: RuntimeSession, name: String, sdk: SDKInstallation) async throws -> RuntimeSession {
        guard sessionLifecycleOperations[session.deviceID] == nil else {
            throw OrbitError.message("The runtime session is still completing a lifecycle operation")
        }
        try validateSnapshotName(name)
        _ = try await adb(session: session, sdk: sdk, arguments: ["emu", "avd", "snapshot", "load", name], timeout: 30)
        guard sessionLifecycleOperations[session.deviceID] == nil else {
            throw OrbitError.message("The runtime session changed while loading the snapshot")
        }
        guard var preparedSession = activeSessions[session.deviceID], preparedSession.processID == session.processID else {
            throw OrbitError.message("Snapshot loaded but the active runtime session disappeared")
        }
        preparedSession.epoch = UUID()
        preparedSession.startedAt = Date()
        if let prepared = preparedDevices[session.deviceID] {
            try writeSessionMetadata(session: preparedSession, prepared: prepared)
        } else if var record = persistedSession(for: session.deviceID) {
            record.session = preparedSession
            try writePersistedSession(record)
        }
        activeSessions[session.deviceID] = preparedSession
        return preparedSession
    }

    public func deleteSnapshot(session: RuntimeSession, name: String, sdk: SDKInstallation) async throws {
        try validateSnapshotName(name)
        _ = try await adb(session: session, sdk: sdk, arguments: ["emu", "avd", "snapshot", "delete", name], timeout: 30)
    }

    // MARK: - Prepared AVD

    private struct AVDPaths {
        let avdName: String
        let avdHome: URL
        let userHome: URL
        let avdDirectory: URL
        let runtimeDirectory: URL
    }

    /// Cross-process ownership lease for one generated AVD. `flock` is held
    /// by the open descriptor, so it survives all path/JSON races and is
    /// released by the kernel if the owning app dies. The lease is acquired
    /// non-blocking: a second instance gets a deterministic refusal instead
    /// of blocking the main actor or deadlocking a re-entrant prepare.
    internal final class AVDLaunchLease: @unchecked Sendable {
        let url: URL
#if canImport(Darwin)
        private let descriptor: Int32
#else
        private let descriptor: Int32 = -1
#endif
        private let stateLock = NSLock()
        private var isReleased = false

        init(url: URL) throws {
            self.url = url.standardizedFileURL
            try FileManager.default.createDirectory(
                at: self.url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
#if canImport(Darwin)
            let descriptor = Darwin.open(
                self.url.path,
                O_CREAT | O_RDWR,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else {
                throw OrbitError.message("Could not open the Android AVD ownership lease.")
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                let error = errno
                _ = Darwin.close(descriptor)
                if error == EWOULDBLOCK || error == EAGAIN {
                    throw OrbitError.message("Another MeoMeoPlayer process is preparing or running this Android AVD.")
                }
                throw OrbitError.message("Could not reserve the Android AVD ownership lease (errno \(error)).")
            }
            self.descriptor = descriptor
#endif
        }

        func release() {
            stateLock.lock()
            guard !isReleased else {
                stateLock.unlock()
                return
            }
            isReleased = true
            stateLock.unlock()
#if canImport(Darwin)
            _ = flock(descriptor, LOCK_UN)
            _ = Darwin.close(descriptor)
#endif
        }

        deinit { release() }
    }

    private final class PreparedDevice {
        let deviceID: UUID
        let avdName: String
        let avdDirectory: URL
        let avdHome: URL
        let userHome: URL
        let runtimeDirectory: URL
        let sdk: SDKInstallation
        let image: AndroidSystemImage
        var adbServerPort: Int
        var consolePort: Int
        var grpcPort: Int
        var process: RunningProcess?
        var processOwnership: ProcessOwnershipSignature?
        var engineIdentity: AndroidRuntimeEngineIdentity?
        var distributionIdentity: AndroidRuntimeDistributionIdentity?
        var guestConfigurationFingerprint: String?
        var launchLease: AVDLaunchLease?
        let privateValidationTemporaryDirectory: URL
        let logURL: URL
        let sessionURL: URL
        let appliedConfigURL: URL
        /// True when the saved graphics state was created under a different
        /// guest GPU identity, or when an explicit profile has no trusted
        /// prior fingerprint. Userdata remains intact; only snapshot loading
        /// is fenced.
        let snapshotLoadBlocked: Bool
        let gpuProfileFingerprint: String
        /// Requested host activation state persisted for diagnostics. This is
        /// not proof that native code applied a targeted identity; that claim
        /// requires the scoped engine marker and runtime observation.
        let gpuIdentityStatus: GuestGPUProfile.IdentityActivationStatus

        init(
            deviceID: UUID,
            avdName: String,
            avdDirectory: URL,
            avdHome: URL,
            userHome: URL,
            runtimeDirectory: URL,
            sdk: SDKInstallation,
            image: AndroidSystemImage,
            adbServerPort: Int,
            consolePort: Int,
            grpcPort: Int,
            process: RunningProcess?,
            processOwnership: ProcessOwnershipSignature?,
            engineIdentity: AndroidRuntimeEngineIdentity?,
            distributionIdentity: AndroidRuntimeDistributionIdentity?,
            launchLease: AVDLaunchLease?,
            privateValidationTemporaryDirectory: URL,
            logURL: URL,
            sessionURL: URL,
            appliedConfigURL: URL,
            snapshotLoadBlocked: Bool,
            gpuProfileFingerprint: String,
            gpuIdentityStatus: GuestGPUProfile.IdentityActivationStatus,
            guestConfigurationFingerprint: String? = nil
        ) {
            self.deviceID = deviceID
            self.avdName = avdName
            self.avdDirectory = avdDirectory
            self.avdHome = avdHome
            self.userHome = userHome
            self.runtimeDirectory = runtimeDirectory
            self.sdk = sdk
            self.image = image
            self.adbServerPort = adbServerPort
            self.consolePort = consolePort
            self.grpcPort = grpcPort
            self.process = process
            self.processOwnership = processOwnership
            self.engineIdentity = engineIdentity
            self.distributionIdentity = distributionIdentity
            self.launchLease = launchLease
            self.privateValidationTemporaryDirectory = privateValidationTemporaryDirectory
            self.logURL = logURL
            self.sessionURL = sessionURL
            self.appliedConfigURL = appliedConfigURL
            self.snapshotLoadBlocked = snapshotLoadBlocked
            self.gpuProfileFingerprint = gpuProfileFingerprint
            self.gpuIdentityStatus = gpuIdentityStatus
            self.guestConfigurationFingerprint = guestConfigurationFingerprint
        }

        deinit {
            launchLease?.release()
        }
    }

    /// The fields below form the process ownership fence. A PID alone is not
    /// an identity: the PID can be reused after the emulator exits. Every
    /// newly published session records all of these values and recovery
    /// requires them to match again.
    private struct ProcessOwnershipSignature: Equatable, Sendable {
        let pid: Int32
        let uid: Int32
        let startSignature: String
        /// The executable observed for the owned PID.  For managed Android
        /// this can be the SDK launcher or one of the exact inventory-bound
        /// QEMU binaries it replaces itself with.
        let enginePath: URL
        let avdHome: URL
    }

    internal struct ProcessSnapshot: Equatable, Sendable {
        let pid: Int32
        let uid: Int32
        let startSignature: String
        let executablePath: URL
        let arguments: String
    }

    private struct PendingNetsimCleanup: Equatable {
        let sessionEpoch: UUID
        let namespace: URL
        let expectedExecutable: URL
        let recordedPID: Int32?
        let canReconcileAbsentRecord: Bool
        let message: String

        func with(message: String) -> PendingNetsimCleanup {
            PendingNetsimCleanup(
                sessionEpoch: sessionEpoch,
                namespace: namespace,
                expectedExecutable: expectedExecutable,
                recordedPID: recordedPID,
                canReconcileAbsentRecord: canReconcileAbsentRecord,
                message: message
            )
        }
    }

    /// A small runtime-owned journal for a pending netsimd cleanup. This is
    /// diagnostic state only; recovery remains in-memory and keeps the same
    /// namespace, PID, executable, and epoch fences above.
    private struct NetsimCleanupDiagnostic: Codable {
        let schema: Int
        let deviceID: UUID
        let sessionEpoch: UUID
        let namespace: URL
        let expectedExecutable: URL
        let recordedPID: Int32?
        let canReconcileAbsentRecord: Bool
        let message: String
        let lastReport: NetsimCleanupDiagnosticReport?
        let updatedAt: Date

        enum CodingKeys: String, CodingKey {
            case schema
            case deviceID = "device_id"
            case sessionEpoch = "session_epoch"
            case namespace
            case expectedExecutable = "expected_executable"
            case recordedPID = "recorded_pid"
            case canReconcileAbsentRecord = "can_reconcile_absent_record"
            case message
            case lastReport = "last_report"
            case updatedAt = "updated_at"
        }
    }

    private struct NetsimCleanupDiagnosticReport: Codable {
        let pid: Int32
        let grpcPort: Int
        let iniURL: URL
        let processGone: Bool
        let iniRemoved: Bool
        let forced: Bool
        let signalAttempted: Bool
        let error: String?

        enum CodingKeys: String, CodingKey {
            case pid
            case grpcPort = "grpc_port"
            case iniURL = "ini_path"
            case processGone = "process_gone"
            case iniRemoved = "ini_removed"
            case forced
            case signalAttempted = "signal_attempted"
            case error
        }

        init(_ report: OwnedNetsimDaemon.CleanupReport) {
            pid = report.pid
            grpcPort = report.grpcPort
            iniURL = report.iniURL
            processGone = report.processGone
            iniRemoved = report.iniRemoved
            forced = report.forced
            signalAttempted = report.signalAttempted
            error = report.error
        }
    }

    private struct OwnedNetsimBinding {
        let sessionEpoch: UUID
        let expectedExecutable: URL
        let daemon: OwnedNetsimDaemon
    }

    private enum SessionLifecycleOperation: Equatable {
        case stopping(UUID)
        case handlingProcessExit(UUID)

        var sessionEpoch: UUID {
            switch self {
            case let .stopping(epoch), let .handlingProcessExit(epoch):
                return epoch
            }
        }
    }

    internal struct PersistedSession: Codable, Sendable {
        var session: RuntimeSession
        var avdName: String
        var avdDirectory: URL
        var avdHome: URL
        var userHome: URL
        var runtimeDirectory: URL
        var adbServerPort: Int
        var imageDirectory: URL
        var imagePackage: String? = nil
        var sdkRoot: URL? = nil
        var adbPath: URL? = nil
        var distributionIdentity: AndroidRuntimeDistributionIdentity? = nil
        /// Fingerprint of the saved device settings used for this AVD session.
        /// Missing on legacy session records so adopted stops fail closed.
        var guestConfigurationFingerprint: String? = nil
        /// Requested GPU identity state captured for diagnostics. It is
        /// optional so session records written before scoped identity remain
        /// readable, and it never asserts native activation by itself.
        var gpuIdentityStatus: GuestGPUProfile.IdentityActivationStatus? = nil
        var privateValidationTemporaryDirectory: URL? = nil
        var processUID: Int32? = nil
        var processStartSignature: String? = nil
        /// The exact executable returned by `proc_pidpath` for the owned PID.
        /// The SDK launcher may replace itself with a package-contained QEMU
        /// binary, so this is kept separately from `enginePath`, which remains
        /// the selected launcher used to start and recover the runtime.
        var processExecutablePath: URL? = nil
        // Optional fields preserve decoding of session metadata written by
        // earlier MeoMeoPlayer versions.  They are only populated for new
        // sessions whose host engine was explicitly selected.
        var enginePath: URL? = nil
        var engineSHA256: String? = nil
        var receiptPath: URL? = nil

        private enum CodingKeys: String, CodingKey {
            case session
            case avdName
            case avdDirectory
            case avdHome
            case userHome
            case runtimeDirectory
            case adbServerPort
            case imageDirectory
            case imagePackage = "image_package"
            case sdkRoot = "sdk_root"
            case adbPath = "adb_path"
            case distributionIdentity = "distribution_identity"
            case guestConfigurationFingerprint = "guest_configuration_fingerprint"
            case gpuIdentityStatus = "gpu_identity_status"
            case privateValidationTemporaryDirectory = "private_validation_temporary_directory"
            case processUID = "process_uid"
            case processStartSignature = "process_start_signature"
            case processExecutablePath = "process_executable_path"
            case enginePath = "engine_path"
            case engineSHA256 = "engine_sha256"
            case receiptPath = "receipt_path"
        }

        private enum LegacyEngineKeys: String, CodingKey {
            case enginePath
            case engineSHA256
            case receiptPath
        }

        init(
            session: RuntimeSession,
            avdName: String,
            avdDirectory: URL,
            avdHome: URL,
            userHome: URL,
            runtimeDirectory: URL,
            adbServerPort: Int,
            imageDirectory: URL,
            imagePackage: String? = nil,
            sdkRoot: URL? = nil,
            adbPath: URL? = nil,
            distributionIdentity: AndroidRuntimeDistributionIdentity? = nil,
            guestConfigurationFingerprint: String? = nil,
            gpuIdentityStatus: GuestGPUProfile.IdentityActivationStatus? = nil,
            privateValidationTemporaryDirectory: URL? = nil,
            processUID: Int32? = nil,
            processStartSignature: String? = nil,
            processExecutablePath: URL? = nil,
            enginePath: URL? = nil,
            engineSHA256: String? = nil,
            receiptPath: URL? = nil
        ) {
            self.session = session
            self.avdName = avdName
            self.avdDirectory = avdDirectory
            self.avdHome = avdHome
            self.userHome = userHome
            self.runtimeDirectory = runtimeDirectory
            self.adbServerPort = adbServerPort
            self.imageDirectory = imageDirectory
            self.imagePackage = imagePackage
            self.sdkRoot = sdkRoot
            self.adbPath = adbPath
            self.distributionIdentity = distributionIdentity
            self.guestConfigurationFingerprint = guestConfigurationFingerprint
            self.gpuIdentityStatus = gpuIdentityStatus
            self.privateValidationTemporaryDirectory = privateValidationTemporaryDirectory
            self.processUID = processUID
            self.processStartSignature = processStartSignature
            self.processExecutablePath = processExecutablePath
            self.enginePath = enginePath
            self.engineSHA256 = engineSHA256
            self.receiptPath = receiptPath
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            session = try container.decode(RuntimeSession.self, forKey: .session)
            avdName = try container.decode(String.self, forKey: .avdName)
            avdDirectory = try container.decode(URL.self, forKey: .avdDirectory)
            avdHome = try container.decode(URL.self, forKey: .avdHome)
            userHome = try container.decode(URL.self, forKey: .userHome)
            runtimeDirectory = try container.decode(URL.self, forKey: .runtimeDirectory)
            adbServerPort = try container.decode(Int.self, forKey: .adbServerPort)
            imageDirectory = try container.decode(URL.self, forKey: .imageDirectory)
            imagePackage = try container.decodeIfPresent(String.self, forKey: .imagePackage)
            sdkRoot = try container.decodeIfPresent(URL.self, forKey: .sdkRoot)
            adbPath = try container.decodeIfPresent(URL.self, forKey: .adbPath)
            distributionIdentity = try container.decodeIfPresent(AndroidRuntimeDistributionIdentity.self, forKey: .distributionIdentity)
            guestConfigurationFingerprint = try container.decodeIfPresent(String.self, forKey: .guestConfigurationFingerprint)
            gpuIdentityStatus = try container.decodeIfPresent(GuestGPUProfile.IdentityActivationStatus.self, forKey: .gpuIdentityStatus)
            privateValidationTemporaryDirectory = try container.decodeIfPresent(URL.self, forKey: .privateValidationTemporaryDirectory)
            processUID = try container.decodeIfPresent(Int32.self, forKey: .processUID)
            processStartSignature = try container.decodeIfPresent(String.self, forKey: .processStartSignature)
            processExecutablePath = try container.decodeIfPresent(URL.self, forKey: .processExecutablePath)

            let legacy = try decoder.container(keyedBy: LegacyEngineKeys.self)
            if let value = try container.decodeIfPresent(URL.self, forKey: .enginePath) {
                enginePath = value
            } else {
                enginePath = try legacy.decodeIfPresent(URL.self, forKey: .enginePath)
            }
            if let value = try container.decodeIfPresent(String.self, forKey: .engineSHA256) {
                engineSHA256 = value
            } else {
                engineSHA256 = try legacy.decodeIfPresent(String.self, forKey: .engineSHA256)
            }
            if let value = try container.decodeIfPresent(URL.self, forKey: .receiptPath) {
                receiptPath = value
            } else {
                receiptPath = try legacy.decodeIfPresent(URL.self, forKey: .receiptPath)
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(session, forKey: .session)
            try container.encode(avdName, forKey: .avdName)
            try container.encode(avdDirectory, forKey: .avdDirectory)
            try container.encode(avdHome, forKey: .avdHome)
            try container.encode(userHome, forKey: .userHome)
            try container.encode(runtimeDirectory, forKey: .runtimeDirectory)
            try container.encode(adbServerPort, forKey: .adbServerPort)
            try container.encode(imageDirectory, forKey: .imageDirectory)
            try container.encodeIfPresent(imagePackage, forKey: .imagePackage)
            try container.encodeIfPresent(sdkRoot, forKey: .sdkRoot)
            try container.encodeIfPresent(adbPath, forKey: .adbPath)
            try container.encodeIfPresent(distributionIdentity, forKey: .distributionIdentity)
            try container.encodeIfPresent(guestConfigurationFingerprint, forKey: .guestConfigurationFingerprint)
            try container.encodeIfPresent(gpuIdentityStatus, forKey: .gpuIdentityStatus)
            try container.encodeIfPresent(privateValidationTemporaryDirectory, forKey: .privateValidationTemporaryDirectory)
            try container.encodeIfPresent(processUID, forKey: .processUID)
            try container.encodeIfPresent(processStartSignature, forKey: .processStartSignature)
            try container.encodeIfPresent(processExecutablePath, forKey: .processExecutablePath)
            try container.encodeIfPresent(enginePath, forKey: .enginePath)
            try container.encodeIfPresent(engineSHA256, forKey: .engineSHA256)
            try container.encodeIfPresent(receiptPath, forKey: .receiptPath)
        }

        var engineIdentity: AndroidRuntimeEngineIdentity? {
            guard let enginePath else { return nil }
            return AndroidRuntimeEngineIdentity(
                enginePath: enginePath,
                engineSHA256: engineSHA256,
                receiptPath: receiptPath
            )
        }

    }

    private struct AppliedConfiguration: Codable, Sendable {
        var revision: String
        var imagePackage: String
        var imageDirectory: URL
        var appliedAt: Date
        var distributionIdentity: AndroidRuntimeDistributionIdentity? = nil
        /// Canonical fingerprint of the requested guest GPU profile. It is
        /// optional for metadata written by older builds; an explicit profile
        /// then takes a cold boot until a trusted receipt is written.
        var gpuProfileFingerprint: String? = nil
        /// Requested profile state for diagnostics. This optional field keeps
        /// older applied-config receipts readable and does not claim native
        /// process-scoped activation.
        var gpuIdentityStatus: GuestGPUProfile.IdentityActivationStatus? = nil
    }

    private struct HostOnlyMigrationPlan: Sendable {
        let review: AndroidHostUpdateCompatibility.Review
        let previousIdentity: AndroidRuntimeDistributionIdentity
        let relocatedBaseRoot: URL
        let candidateRoot: URL
        let receiptURL: URL
        let appliedBefore: Data
        let configBefore: Data?
    }

    private struct HostOnlyMigrationVerification: Sendable {
        let review: AndroidHostUpdateCompatibility.Review
        let relocatedBaseRoot: URL
    }

    private struct HostOnlyMigrationRollback {
        let snapshotsSourceURL: URL
        let snapshotsArchiveURL: URL?
        let archiveRootURL: URL?
        let configURL: URL
        let configBefore: Data?
        let iniURL: URL
        let iniBefore: Data?
        let appliedURL: URL
        let appliedBefore: Data
        let receiptURL: URL
    }

    private struct HostOnlyMigrationReceipt: Codable, Sendable {
        static let schema = "meomeoplayer.android-host-only-migration.v1"

        let schema: String
        let migratedAt: Date
        let previousIdentity: AndroidRuntimeDistributionIdentity
        let relocatedBasePackageRoot: URL
        let candidateIdentity: AndroidRuntimeDistributionIdentity
        let review: AndroidHostUpdateCompatibility.Review
        let snapshotArchive: URL?
        let quickBootDisabled: Bool
        let appliedConfigurationBeforeSHA256: String
        let appliedConfigurationAfterSHA256: String
    }

    private func refreshUnresolvedAdoptionTransactions() {
        unresolvedManagedGuestUpgradeTransactions = Self.scanUnresolvedAdoptionTransactions(at: baseDirectory)
    }

    private static func scanUnresolvedAdoptionTransactions(at baseDirectory: URL) -> [URL] {
        let transactions = baseDirectory
            .appendingPathComponent("guest-upgrade/transactions", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: transactions,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var unresolved: [URL] = []
        for entry in entries where !ManagedGuestUpgradeAdoptionBackend.isSymlink(entry) {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let journalURL = entry.appendingPathComponent("rollback-journal.json")
            guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(journalURL),
                  let data = try? Data(contentsOf: journalURL, options: [.mappedIfSafe]),
                  let journal = try? JSONDecoder().decode(ManagedGuestUpgradeRollbackJournal.self, from: data),
                  journal.schema == ManagedGuestUpgradeRollbackJournal.schema else {
                unresolved.append(entry.standardizedFileURL)
                continue
            }
            let canonicalExists = FileManager.default.fileExists(atPath: journal.canonicalInstanceURL.path)
            let stagedExists = FileManager.default.fileExists(atPath: journal.stagedInstanceURL.path)
            let rollbackExists = FileManager.default.fileExists(atPath: journal.rollbackInstanceURL.path)
            let failedURL = entry.appendingPathComponent("failed-published-instance", isDirectory: true)
            let failedExists = FileManager.default.fileExists(atPath: failedURL.path)
            if failedExists {
                var failedIsDirectory = ObjCBool(false)
                guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(failedURL),
                      FileManager.default.fileExists(atPath: failedURL.path, isDirectory: &failedIsDirectory),
                      failedIsDirectory.boolValue else {
                    unresolved.append(entry.standardizedFileURL)
                    continue
                }
            }
            switch journal.state {
            case "staged":
                if !canonicalExists || !stagedExists || rollbackExists || failedExists { unresolved.append(entry.standardizedFileURL) }
            case "committed", "rolled_back":
                if !canonicalExists { unresolved.append(entry.standardizedFileURL) }
            case "publishing", "published":
                unresolved.append(entry.standardizedFileURL)
            default:
                unresolved.append(entry.standardizedFileURL)
            }
            let packageJournalURL = entry.appendingPathComponent("package-rollback-journal.json")
            if FileManager.default.fileExists(atPath: packageJournalURL.path) {
                guard !ManagedGuestUpgradeAdoptionBackend.isSymlink(packageJournalURL),
                      let packageData = try? Data(contentsOf: packageJournalURL, options: [.mappedIfSafe]),
                      let packageJournal = try? JSONDecoder().decode(ManagedGuestUpgradePackageRollbackJournal.self, from: packageData),
                      packageJournal.schema == ManagedGuestUpgradePackageRollbackJournal.schema,
                      packageJournal.state == "rolled_back" else {
                    unresolved.append(entry.standardizedFileURL)
                    continue
                }
            }
        }
        return unresolved.sorted { $0.path < $1.path }
    }

    private func decodeAdoptionJournal(at url: URL) throws -> ManagedGuestUpgradeRollbackJournal {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("rollback journal is unreadable")
        }
        do {
            let journal = try JSONDecoder().decode(ManagedGuestUpgradeRollbackJournal.self, from: data)
            guard journal.schema == ManagedGuestUpgradeRollbackJournal.schema else {
                throw ManagedGuestUpgradeAdoptionError.invalidTransaction("rollback journal schema is unsupported")
            }
            return journal
        } catch let error as ManagedGuestUpgradeAdoptionError {
            throw error
        } catch {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction("rollback journal is invalid: \(error.localizedDescription)")
        }
    }

    private func paths(for instance: DeviceInstance) -> AVDPaths {
        paths(for: instance.id)
    }

    private func paths(for deviceID: UUID) -> AVDPaths {
        let avdName = expectedAVDName(for: deviceID)
        let deviceDirectory = baseDirectory.appendingPathComponent("instances/\(deviceID.uuidString)", isDirectory: true)
        let avdHome = deviceDirectory.appendingPathComponent("avd-home", isDirectory: true)
        let userHome = deviceDirectory.appendingPathComponent("user-home", isDirectory: true)
        let avdDirectory = avdHome.appendingPathComponent("\(avdName).avd", isDirectory: true)
        let runtimeDirectory = deviceDirectory.appendingPathComponent("runtime", isDirectory: true)
        return AVDPaths(
            avdName: avdName,
            avdHome: avdHome,
            userHome: userHome,
            avdDirectory: avdDirectory,
            runtimeDirectory: runtimeDirectory
        )
    }

    private func validateImage(
        _ image: AndroidSystemImage,
        for instance: DeviceInstance,
        sdk: SDKInstallation,
        managed: Bool
    ) throws {
        guard image.package == instance.configuration.imagePackage else {
            throw OrbitError.message(
                "The selected Android image package (\(image.package)) does not match the device configuration (\(instance.configuration.imagePackage))."
            )
        }
        guard image.abi == "arm64-v8a" else {
            throw OrbitError.message("MeoMeoPlayer requires an ARM64 Android system image.")
        }
        let sdkRoot = sdk.root.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        let imageDirectory = image.directory.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(imageDirectory, root: sdkRoot) else {
            throw OrbitError.message("The selected Android image is outside the SDK/distribution root.")
        }
        guard imageDirectory.lastPathComponent == image.abi else {
            throw OrbitError.message("The selected Android image path does not match its ABI.")
        }
        let requiredFiles = ["source.properties", "kernel-ranchu", "ramdisk.img", "system.img"] + (managed ? ["vendor.img", "userdata.img"] : [])
        guard requiredFiles.allSatisfy({
            let url = imageDirectory.appendingPathComponent($0)
            return FileManager.default.fileExists(atPath: url.path) && !isSymlink(url)
        }) else {
            throw OrbitError.message("The selected Android image is incomplete: \(image.directory.path)")
        }

        if managed {
            let expected = sdkRoot.appendingPathComponent("system-images/android-36/meomeo/arm64-v8a", isDirectory: true)
            guard image.package == ManagedAndroidSystem.packageID,
                  imageDirectory.path == expected.path else {
                throw OrbitError.message("The image does not belong to the MeoMeo Android system.")
            }
            // The managed manifest binds this image and its full inventory.
            // SDK package enumeration belongs only to explicit legacy tests.
            return
        }

        // A caller cannot smuggle an arbitrary directory under the SDK with a
        // copied package string.  Match the package and canonical directory
        // against the read-only SDK inventory when it is available.
        guard let discovered = SDKDiscovery.images(in: sdk).first(where: {
            $0.package == image.package &&
            $0.directory.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path == imageDirectory.path
        }) else {
            throw OrbitError.message("The selected Android image is not an installed, complete image under the requested root.")
        }
        guard discovered.abi == image.abi else {
            throw OrbitError.message("The selected Android image inventory has an ABI mismatch.")
        }
    }

    private func validateRuntimeBinding(
        sdk: SDKInstallation,
        distribution: AndroidRuntimeDistributionIdentity,
        image: AndroidSystemImage
    ) throws {
        guard !distribution.releaseID.isEmpty,
              isSHA256(distribution.manifestSHA256),
              isSHA256(distribution.engineSHA256),
              isSHA256(distribution.adbSHA256),
              isSHA256(distribution.imageSHA256) else {
            throw OrbitError.message("The managed Android distribution identity is incomplete.")
        }
        let root = sdk.root.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        if let packageRoot = distribution.packageRoot {
            let expected = packageRoot.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            guard root.path == expected.path else {
                throw OrbitError.message("The selected SDK root does not match the managed Android package root.")
            }
        }
        let engine = sdk.emulator.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        let adb = sdk.adb.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(engine, root: root), isWithin(adb, root: root),
              relativePath(engine, from: root) == "emulator/emulator",
              relativePath(adb, from: root) == "platform-tools/adb",
              FileManager.default.isExecutableFile(atPath: engine.path),
              FileManager.default.isExecutableFile(atPath: adb.path) else {
            throw OrbitError.message("The managed Android runtime tools are outside their verified package or are not executable.")
        }
        guard streamedSHA256(of: engine) == distribution.engineSHA256.lowercased(),
              streamedSHA256(of: adb) == distribution.adbSHA256.lowercased() else {
            throw OrbitError.message("The managed Android runtime tool hash no longer matches its verified distribution.")
        }
        let manifestURL = root.appendingPathComponent(ManagedAndroidSystem.manifestFilename)
        guard streamedSHA256(of: manifestURL) == distribution.manifestSHA256.lowercased(),
              let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(ManagedAndroidSystemManifest.self, from: manifestData) else {
            throw OrbitError.message("The managed Android manifest no longer matches its verified distribution.")
        }
        let imageDirectory = image.directory.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(imageDirectory, root: root) else {
            throw OrbitError.message("The managed Android system image is outside its verified package.")
        }
        guard imageInventorySHA256(manifest: manifest, imageDirectory: imageDirectory, root: root) == distribution.imageSHA256.lowercased() else {
            throw OrbitError.message("The managed Android system image inventory no longer matches its verified distribution.")
        }
    }

    private func validateExistingDistributionBinding(
        at url: URL,
        requested: AndroidRuntimeDistributionIdentity?
    ) throws {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            if requested != nil {
                throw OrbitError.message("Existing Android userdata has no verified distribution binding; reset it before selecting a managed package.")
            }
            return
        }
        let decoder = JSONDecoder()
        guard let applied = try? decoder.decode(AppliedConfiguration.self, from: data) else {
            if requested != nil {
                throw OrbitError.message("Existing Android userdata has unreadable runtime metadata; reset it before selecting a managed package.")
            }
            return
        }
        guard let existing = applied.distributionIdentity else {
            if requested != nil {
                throw OrbitError.message("Existing Android userdata was created without a verified distribution binding; reset it before using the managed Android package.")
            }
            return
        }
        guard let requested, Self.distributionBindingMatchesForUserdata(existing, requested) else {
            throw OrbitError.message("The managed Android distribution changed for this userdata; reset the device before preparing it again.")
        }
    }

    private func isWithin(_ candidate: URL, root: URL) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
    }

    private func isSymlink(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeSymbolicLink
    }

    private func isSHA256(_ value: String) -> Bool {
        value.range(of: "^[0-9a-fA-F]{64}$", options: .regularExpression) != nil
    }

    private func streamedSHA256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            return try BoundedFileSHA256.hexDigest(from: handle)
        } catch {
            return nil
        }
    }

    private func imageInventorySHA256(
        manifest: ManagedAndroidSystemManifest,
        imageDirectory: URL,
        root: URL
    ) -> String {
        let rootPath = root.standardizedFileURL.path
        let imagePath = imageDirectory.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let relative = imagePath.hasPrefix(rootPrefix) ? String(imagePath.dropFirst(rootPrefix.count)) : imagePath
        let prefix = relative.hasSuffix("/") ? relative : relative + "/"
        let records = manifest.files
            .filter { $0.path == relative || $0.path.hasPrefix(prefix) }
            .sorted { $0.path < $1.path }
            .map { entry in
                [entry.path, entry.kind.rawValue, String(entry.size), entry.sha256.lowercased(), entry.target ?? ""].joined(separator: "\u{1f}")
            }
            .joined(separator: "\n")
        return SHA256.hash(data: Data(records.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func readAppliedConfiguration(
        at url: URL,
        requested: AndroidRuntimeDistributionIdentity?
    ) throws -> AppliedConfiguration? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            if requested != nil {
                throw OrbitError.message("Existing Android userdata has no verified distribution binding; reset it before selecting a managed package.")
            }
            return nil
        }
        guard let applied = try? JSONDecoder().decode(AppliedConfiguration.self, from: data) else {
            if requested != nil {
                throw OrbitError.message("Existing Android userdata has unreadable runtime metadata; reset it before selecting a managed package.")
            }
            return nil
        }
        guard applied.distributionIdentity != nil || requested == nil else {
            throw OrbitError.message("Existing Android userdata was created without a verified distribution binding; reset it before using the managed Android package.")
        }
        return applied
    }

    private func makeHostOnlyMigrationPlan(
        applied: AppliedConfiguration,
        appliedURL: URL,
        requested: AndroidRuntimeDistributionIdentity,
        sdk: SDKInstallation,
        paths: AVDPaths
    ) async throws -> HostOnlyMigrationPlan {
        guard let previousIdentity = applied.distributionIdentity else {
            throw OrbitError.message("Existing Android userdata has no verified distribution binding; reset it before selecting a managed package.")
        }
        let canonicalCandidateRoot = sdk.root.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard let recordedRoot = previousIdentity.packageRoot,
              recordedRoot.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path == canonicalCandidateRoot.path else {
            throw OrbitError.message("The existing managed package binding is not the installed MeoMeo Android package; reset the device before migrating it.")
        }
        let appliedBefore = try Data(contentsOf: appliedURL)
        let configURL = paths.avdDirectory.appendingPathComponent("config.ini")
        let configBefore = try? Data(contentsOf: configURL)
        let previousRoots = previousManagedSystemPackages(in: canonicalCandidateRoot.deletingLastPathComponent())
        guard !previousRoots.isEmpty else {
            throw OrbitError.message("The previous managed Android package was not preserved, so this userdata cannot be migrated safely. Reset the device or restore its previous package backup.")
        }
        let verification = try await Task.detached(priority: .utility) {
            let candidate = try ManagedAndroidSystem.loadInstalled(from: canonicalCandidateRoot)
            let candidateIdentity = candidate.runtimeDistributionIdentity
            guard candidateIdentity == requested else {
                throw OrbitError.message("The requested managed Android package changed while it was being verified.")
            }

            var matches: [(URL, VerifiedManagedAndroidSystem, AndroidHostUpdateCompatibility.Review)] = []
            for root in previousRoots {
                guard let base = try? ManagedAndroidSystem.loadInstalled(from: root) else { continue }
                let baseIdentity = base.runtimeDistributionIdentity
                guard AndroidRuntime.distributionPayloadMatches(baseIdentity, previousIdentity) else { continue }
                let relocatedExisting = AndroidRuntimeDistributionIdentity(
                    releaseID: previousIdentity.releaseID,
                    manifestSHA256: previousIdentity.manifestSHA256,
                    engineSHA256: previousIdentity.engineSHA256,
                    adbSHA256: previousIdentity.adbSHA256,
                    imageSHA256: previousIdentity.imageSHA256,
                    packageRoot: base.root,
                    nativeIOSurfaceTransportVerified: previousIdentity.nativeIOSurfaceTransportVerified,
                    inputDeviceContract: previousIdentity.inputDeviceContract
                )
                let review = try AndroidHostUpdateCompatibility.review(
                    existing: relocatedExisting,
                    base: base,
                    candidate: candidate
                )
                matches.append((root, base, review))
            }
            guard matches.count == 1, let match = matches.first else {
                if matches.isEmpty {
                    throw OrbitError.message("No preserved managed Android package matches the userdata distribution binding; refusing a guest reset.")
                }
                throw OrbitError.message("Multiple preserved managed Android packages match the userdata binding; refusing an ambiguous host migration.")
            }
            return HostOnlyMigrationVerification(review: match.2, relocatedBaseRoot: match.0)
        }.value

        guard let requestedRoot = requested.packageRoot,
              requestedRoot.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path == canonicalCandidateRoot.path else {
            throw OrbitError.message("The requested managed Android package root does not match the installed package.")
        }
        let currentApplied = try Data(contentsOf: appliedURL)
        guard currentApplied == appliedBefore else {
            throw OrbitError.message("Android userdata metadata changed while the managed package was being verified; try again.")
        }
        return HostOnlyMigrationPlan(
            review: verification.review,
            previousIdentity: previousIdentity,
            relocatedBaseRoot: verification.relocatedBaseRoot,
            candidateRoot: canonicalCandidateRoot,
            receiptURL: paths.runtimeDirectory.appendingPathComponent("host-update-migration-\(UUID().uuidString).json"),
            appliedBefore: appliedBefore,
            configBefore: configBefore
        )
    }

    private func previousManagedSystemPackages(in directory: URL) -> [URL] {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter { entry in
            guard entry.lastPathComponent.hasPrefix("MeoMeoAndroid.previous-"),
                  entry.pathExtension.caseInsensitiveCompare("meomeosystem") == .orderedSame,
                  let values = try? entry.resourceValues(forKeys: [.isDirectoryKey]),
                  values.isDirectory == true else { return false }
            return !isSymlink(entry)
        }.sorted { $0.path < $1.path }
    }

    nonisolated private static func distributionPayloadMatches(
        _ lhs: AndroidRuntimeDistributionIdentity,
        _ rhs: AndroidRuntimeDistributionIdentity
    ) -> Bool {
        lhs.releaseID == rhs.releaseID &&
        lhs.manifestSHA256 == rhs.manifestSHA256 &&
        lhs.engineSHA256 == rhs.engineSHA256 &&
        lhs.adbSHA256 == rhs.adbSHA256 &&
        lhs.imageSHA256 == rhs.imageSHA256
    }

    /// The input-device contract only changes host launch arguments. It does
    /// not alter the guest userdata ABI, so a stock-to-explicit promotion must
    /// not enter the managed package migration path. Keep package content,
    /// package root, and native transport bound so actual distribution changes
    /// still fail closed.
    nonisolated private static func distributionBindingMatchesForUserdata(
        _ lhs: AndroidRuntimeDistributionIdentity,
        _ rhs: AndroidRuntimeDistributionIdentity
    ) -> Bool {
        distributionPayloadMatches(lhs, rhs) &&
        lhs.packageRoot == rhs.packageRoot &&
        lhs.nativeIOSurfaceTransportVerified == rhs.nativeIOSurfaceTransportVerified
    }

    private func beginHostOnlyMigration(
        plan: HostOnlyMigrationPlan,
        configURL: URL,
        iniURL: URL,
        appliedURL: URL,
        avdDirectory: URL
    ) throws -> HostOnlyMigrationRollback {
        let manager = FileManager.default
        let currentApplied = try Data(contentsOf: appliedURL)
        guard currentApplied == plan.appliedBefore else {
            throw OrbitError.message("Android userdata metadata changed before the host migration could be applied; try again.")
        }
        let currentConfig = try? Data(contentsOf: configURL)
        guard currentConfig == plan.configBefore else {
            throw OrbitError.message("The AVD configuration changed before the host migration could be applied; try again.")
        }
        let snapshotsSourceURL = avdDirectory.appendingPathComponent("snapshots", isDirectory: true)
        // The archive location is deliberately derived from this runtime's
        // own directory rather than the package path.
        let runtimeDirectory = appliedURL.deletingLastPathComponent()
        let migrationArchiveRoot = runtimeDirectory
            .appendingPathComponent("host-migrations", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        var snapshotsArchiveURL: URL?
        var movedSnapshots = false
        do {
            if manager.fileExists(atPath: snapshotsSourceURL.path) {
                guard !isSymlink(snapshotsSourceURL) else {
                    throw OrbitError.message("The AVD snapshots path is a symbolic link; refusing host migration.")
                }
                try manager.createDirectory(at: migrationArchiveRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let archive = migrationArchiveRoot.appendingPathComponent("snapshots", isDirectory: true)
                try manager.moveItem(at: snapshotsSourceURL, to: archive)
                snapshotsArchiveURL = archive
                movedSnapshots = true
            }
            return HostOnlyMigrationRollback(
                snapshotsSourceURL: snapshotsSourceURL,
                snapshotsArchiveURL: snapshotsArchiveURL,
                archiveRootURL: movedSnapshots ? migrationArchiveRoot : nil,
                configURL: configURL,
                configBefore: currentConfig,
                iniURL: iniURL,
                iniBefore: try? Data(contentsOf: iniURL),
                appliedURL: appliedURL,
                appliedBefore: currentApplied,
                receiptURL: plan.receiptURL
            )
        } catch {
            if movedSnapshots, let snapshotsArchiveURL, !manager.fileExists(atPath: snapshotsSourceURL.path) {
                try? manager.moveItem(at: snapshotsArchiveURL, to: snapshotsSourceURL)
            }
            if manager.fileExists(atPath: migrationArchiveRoot.path) {
                try? manager.removeItem(at: migrationArchiveRoot)
            }
            throw error
        }
    }

    private func writeHostOnlyMigrationReceipt(
        plan: HostOnlyMigrationPlan,
        rollback: HostOnlyMigrationRollback?,
        appliedURL: URL
    ) throws {
        let appliedAfter = try Data(contentsOf: appliedURL)
        let receipt = HostOnlyMigrationReceipt(
            schema: HostOnlyMigrationReceipt.schema,
            migratedAt: Date(),
            previousIdentity: plan.previousIdentity,
            relocatedBasePackageRoot: plan.relocatedBaseRoot,
            candidateIdentity: plan.review.to,
            review: plan.review,
            snapshotArchive: rollback?.snapshotsArchiveURL,
            quickBootDisabled: true,
            appliedConfigurationBeforeSHA256: digest(plan.appliedBefore),
            appliedConfigurationAfterSHA256: digest(appliedAfter)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(receipt).write(to: plan.receiptURL, options: [.atomic])
    }

    private func rollbackHostOnlyMigration(_ rollback: HostOnlyMigrationRollback) throws {
        let manager = FileManager.default
        try restoreFile(rollback.appliedBefore, to: rollback.appliedURL)
        try restoreFile(rollback.configBefore, to: rollback.configURL)
        try restoreFile(rollback.iniBefore, to: rollback.iniURL)
        if let archive = rollback.snapshotsArchiveURL {
            guard !manager.fileExists(atPath: rollback.snapshotsSourceURL.path) else {
                throw OrbitError.message("The original AVD snapshots path reappeared during rollback.")
            }
            try manager.moveItem(at: archive, to: rollback.snapshotsSourceURL)
        }
        if let archiveRoot = rollback.archiveRootURL, manager.fileExists(atPath: archiveRoot.path) {
            try? manager.removeItem(at: archiveRoot)
        }
        if manager.fileExists(atPath: rollback.receiptURL.path) {
            try manager.removeItem(at: rollback.receiptURL)
        }
    }

    private func restoreFile(_ data: Data?, to url: URL) throws {
        let manager = FileManager.default
        if let data {
            try data.write(to: url, options: [.atomic])
        } else if manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func apiLevel(from package: String) -> Int {
        let components = package.split(separator: ";")
        guard components.count > 1,
              let value = components[1].split(separator: "-").last,
              let api = Int(value) else { return 0 }
        return api
    }

    private func hasUserData(in avdDirectory: URL) -> Bool {
        let names = ["userdata-qemu.img", "userdata-qemu.img.qcow2", "snapshots"]
        return names.contains { FileManager.default.fileExists(atPath: avdDirectory.appendingPathComponent($0).path) }
    }

    private func validateDataPartitionRequest(
        instance: DeviceInstance,
        image: AndroidSystemImage
    ) throws {
        guard let minimum = AndroidRuntimeStoragePolicy.minimumDataPartitionGB(
            apiLevel: image.apiLevel,
            imagePackage: image.package,
            imageVariant: image.variant
        ) else { return }
        guard instance.configuration.diskGB >= minimum else {
            throw OrbitError.message(
                AndroidRuntimeStoragePolicy.unsupportedRequestMessage(
                    requestedGB: instance.configuration.diskGB,
                    minimumGB: minimum
                )
            )
        }
    }

    /// Match the emulator's first-boot check before starting ADB or QEMU.
    /// Existing userdata is handled by the emulator's resize path, so the
    /// free-space reservation is needed only when a new userdata image will be
    /// created. The same requested partition size is written to config.ini;
    /// no host-side clamping is performed.
    private func validateAvailableDataPartitionSpace(
        instance: DeviceInstance,
        prepared: PreparedDevice
    ) throws {
        guard !hasUserData(in: prepared.avdDirectory) else { return }
        let requiredBytes = AndroidRuntimeStoragePolicy.requiredFreeBytes(
            dataPartitionGB: instance.configuration.diskGB
        )
        guard requiredBytes > 0 else { return }

        var volumeURL = prepared.avdDirectory.standardizedFileURL
        while !FileManager.default.fileExists(atPath: volumeURL.path) {
            let parent = volumeURL.deletingLastPathComponent()
            guard parent.path != volumeURL.path else {
                throw OrbitError.message("Could not verify free disk space before starting Android. Open Runtime Log for details, then try again.")
            }
            volumeURL = parent
        }

        let values: URLResourceValues
        do {
            values = try volumeURL.resourceValues(
                forKeys: [
                    .volumeAvailableCapacityKey,
                    .volumeAvailableCapacityForImportantUsageKey,
                ]
            )
        } catch {
            throw OrbitError.message("Could not verify free disk space before starting Android. Open Runtime Log for details, then try again.")
        }

        // `volumeAvailableCapacity` is the closest Foundation equivalent to
        // the emulator's pathFreeSpace() check. Important-usage capacity is a
        // safe fallback for volumes that do not publish the general value.
        let availableBytes = values.volumeAvailableCapacity.flatMap { $0 >= 0 ? UInt64($0) : nil }
            ?? values.volumeAvailableCapacityForImportantUsage.flatMap { $0 >= 0 ? UInt64($0) : nil }
        guard let availableBytes else {
            throw OrbitError.message("Could not verify free disk space before starting Android. Open Runtime Log for details, then try again.")
        }
        guard availableBytes < requiredBytes else { return }

        let available = AndroidRuntimeStoragePolicy.formattedMB(availableBytes)
        let required = AndroidRuntimeStoragePolicy.formattedMB(requiredBytes)
        let shortfall = AndroidRuntimeStoragePolicy.formattedMB(requiredBytes - availableBytes)
        throw OrbitError.message(
            "Not enough space to start Android. Available: \(available) MB; required: \(required) MB. Free at least \(shortfall) MB, then try again. Open Runtime Log for details."
        )
    }

    private func imagePath(from config: String) -> String? {
        for line in config.split(whereSeparator: \.isNewline) {
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("image.sysdir.1=") else { continue }
            return String(value.dropFirst("image.sysdir.1=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return nil
    }

    private func writeAppliedConfiguration(
        image: AndroidSystemImage,
        config: String,
        distribution: AndroidRuntimeDistributionIdentity?,
        gpuProfile: GuestGPUProfile,
        to url: URL
    ) throws {
        let digest = SHA256.hash(data: Data(config.utf8)).map { String(format: "%02x", $0) }.joined()
        let gpuProfileFingerprint = try AndroidRuntimeGPUProfilePolicy.fingerprint(for: gpuProfile)
        let gpuIdentityStatus = try AndroidRuntimeGPUProfilePolicy.identityStatus(for: gpuProfile)
        let applied = AppliedConfiguration(
            revision: digest,
            imagePackage: image.package,
            imageDirectory: image.directory,
            appliedAt: Date(),
            distributionIdentity: distribution,
            gpuProfileFingerprint: gpuProfileFingerprint,
            gpuIdentityStatus: gpuIdentityStatus
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(applied).write(to: url, options: [.atomic])
    }

    private func writeSessionMetadata(session: RuntimeSession, prepared: PreparedDevice) throws {
        guard let ownership = prepared.processOwnership else {
            throw OrbitError.message("The Android emulator has no process ownership signature to publish")
        }
        let hasExplicitBinding = prepared.distributionIdentity != nil || prepared.engineIdentity != nil
        let metadata = PersistedSession(
            session: session,
            avdName: prepared.avdName,
            avdDirectory: prepared.avdDirectory,
            avdHome: prepared.avdHome,
            userHome: prepared.userHome,
            runtimeDirectory: prepared.runtimeDirectory,
            adbServerPort: prepared.adbServerPort,
            imageDirectory: prepared.image.directory,
            imagePackage: prepared.image.package,
            sdkRoot: hasExplicitBinding ? prepared.sdk.root : nil,
            adbPath: hasExplicitBinding ? prepared.sdk.adb : nil,
            distributionIdentity: prepared.distributionIdentity,
            guestConfigurationFingerprint: prepared.guestConfigurationFingerprint,
            gpuIdentityStatus: prepared.gpuIdentityStatus,
            privateValidationTemporaryDirectory: prepared.privateValidationTemporaryDirectory,
            processUID: ownership.uid,
            processStartSignature: ownership.startSignature,
            processExecutablePath: ownership.enginePath,
            // The actual executable launched by ProcessRunner is always the
            // selected SDK engine. Keep this launcher path separate from the
            // observed process executable above: the SDK launcher can replace
            // itself with an inventory-bound QEMU binary.
            enginePath: prepared.sdk.emulator,
            engineSHA256: prepared.distributionIdentity?.engineSHA256 ?? prepared.engineIdentity?.engineSHA256,
            receiptPath: prepared.engineIdentity?.receiptPath
        )
        try writePersistedSession(metadata)
        guard let persisted = persistedSession(for: session.deviceID),
              persisted.session == session,
              persisted.processUID == metadata.processUID,
              persisted.processStartSignature == metadata.processStartSignature,
              persisted.processExecutablePath?.standardizedFileURL.path == metadata.processExecutablePath?.standardizedFileURL.path,
              persisted.enginePath?.standardizedFileURL.path == metadata.enginePath?.standardizedFileURL.path,
              persisted.avdHome.standardizedFileURL.path == metadata.avdHome.standardizedFileURL.path else {
            throw OrbitError.message("Android session metadata did not round-trip its ownership fence")
        }
    }

    private func writePersistedSession(_ metadata: PersistedSession) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(metadata).write(to: sessionMetadataURL(for: metadata.session.deviceID), options: [.atomic])
    }

    /// Remove only the JSON record for this exact session epoch and process
    /// identity. A stale exit callback must never delete a newer epoch's
    /// record, and a failed duplicate launch must never delete an unrelated
    /// running process's metadata.
    @discardableResult
    private func removeSessionMetadataIfMatches(
        session: RuntimeSession,
        prepared: PreparedDevice? = nil
    ) -> Bool {
        let url = sessionMetadataURL(for: session.deviceID)
        guard let record = persistedSession(for: session.deviceID),
              record.session == session else {
            return false
        }
        if let prepared {
            guard record.avdName == prepared.avdName,
                  record.avdHome.standardizedFileURL.path == prepared.avdHome.standardizedFileURL.path,
                  record.runtimeDirectory.standardizedFileURL.path == prepared.runtimeDirectory.standardizedFileURL.path,
                  record.enginePath?.standardizedFileURL.path == prepared.sdk.emulator.standardizedFileURL.path,
                  record.processUID == prepared.processOwnership?.uid,
                  record.processStartSignature == prepared.processOwnership?.startSignature,
                  record.processExecutablePath?.standardizedFileURL.path == prepared.processOwnership?.enginePath.standardizedFileURL.path else {
                return false
            }
        }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    private func sessionMetadataURL(for deviceID: UUID) -> URL {
        baseDirectory
            .appendingPathComponent("instances", isDirectory: true)
            .appendingPathComponent(deviceID.uuidString, isDirectory: true)
            .appendingPathComponent("runtime/session.json")
    }

    private func persistedSession(for deviceID: UUID) -> PersistedSession? {
        guard let data = try? Data(contentsOf: sessionMetadataURL(for: deviceID)) else { return nil }
        return try? JSONDecoder().decode(PersistedSession.self, from: data)
    }

    private static func readPersistedSessions(from baseDirectory: URL) -> [RuntimeSession] {
        readPersistedSessionRecords(from: baseDirectory).map(\.session)
    }

    private static func readPersistedSessionRecords(from baseDirectory: URL) -> [PersistedSession] {
        let instancesDirectory = baseDirectory.appendingPathComponent("instances", isDirectory: true)
        guard let instanceDirectories = try? FileManager.default.contentsOfDirectory(
            at: instancesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let decoder = JSONDecoder()
        return instanceDirectories.compactMap { directory in
            let url = directory.appendingPathComponent("runtime/session.json")
            guard let data = try? Data(contentsOf: url), let record = try? decoder.decode(PersistedSession.self, from: data) else {
                return nil
            }
            return record
        }
    }

    /// Poll one owned emulator PID for a bounded interval.  The detached
    /// sleeper intentionally ignores cancellation: a cancelled stop still
    /// has to finish the current graceful/TERM window, and should not turn a
    /// cancellation into a tight loop that repeatedly probes the PID.
    private func waitForProcessExit(_ pid: Int32, timeout: TimeInterval) async -> Bool {
        guard pid > 0 else { return true }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while processIsAlive(pid) {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            await Self.sleepIgnoringCancellation(
                nanoseconds: UInt64(max(1, min(remaining, 0.05) * 1_000_000_000))
            )
        }
        return true
    }

    private static func sleepIgnoringCancellation(nanoseconds: UInt64) async {
        _ = await Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: nanoseconds)
        }.value
    }

    private enum ProcessLiveness {
        case alive
        case exited
        case unknown
    }

    /// `kill(pid, 0)` is the only synchronous probe used by reset. Preserve
    /// the distinction between a confirmed exit and an inaccessible or
    /// otherwise indeterminate PID so reset never treats uncertainty as proof
    /// that persisted runtime data is safe to delete.
    private func processLiveness(_ pid: Int32) -> ProcessLiveness {
        guard pid > 0 else { return .unknown }
#if canImport(Darwin)
        guard Darwin.kill(pid, 0) != 0 else { return .alive }
        return errno == ESRCH ? .exited : .unknown
#else
        guard kill(pid, 0) != 0 else { return .alive }
        return .unknown
#endif
    }

    private func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
#if canImport(Darwin)
        return Darwin.kill(pid, 0) == 0
#else
        return kill(pid, 0) == 0
#endif
    }

    /// Check the last complete ownership observation without starting a
    /// process. This is used only by synchronous status surfaces; a missing
    /// cache entry fails closed and never becomes permission to launch or
    /// signal a PID.
    private func ownsProcessFromCache(_ record: PersistedSession) -> Bool {
        guard processIsAlive(record.session.processID),
              let ownership = verifiedProcessOwnership[record.session.deviceID] else {
            return false
        }
        return ownsProcess(record, ownership: ownership)
    }

    /// Per-PID identity checks are bounded and asynchronous. A failed,
    /// timed-out, truncated, or malformed `ps` result is indistinguishable
    /// from an unowned process to callers, so recovery and signalling refuse
    /// to proceed.
    private func ownsProcessAsync(_ record: PersistedSession) async -> Bool {
        guard processIsAlive(record.session.processID),
              let snapshot = try? await processSnapshotAsync(pid: record.session.processID) else {
            return false
        }
        return ownsProcess(record, snapshot: snapshot)
    }

    private func ownsProcess(_ record: PersistedSession, snapshot: ProcessSnapshot) -> Bool {
        guard let processUID = record.processUID,
              let processStartSignature = record.processStartSignature,
              let enginePath = record.enginePath else {
            // Metadata from an older release has no complete ownership fence.
            // It may be displayed as stale data, but it is never adopted or
            // signalled by the new lifecycle code.
            return false
        }
        guard snapshot.uid == processUID,
              processUID == Self.currentUserID,
              snapshot.startSignature == processStartSignature,
              Self.persistedProcessExecutablePath(record, fallback: enginePath).path == snapshot.executablePath.standardizedFileURL.path,
              snapshot.arguments.contains("-avd \(record.avdName)"),
              snapshot.arguments.contains("meomeoplayer.avd.home=\(record.avdHome.standardizedFileURL.path)"),
              ownsAVD(record) else {
            return false
        }
        return true
    }

    private func ownsProcess(
        _ record: PersistedSession,
        ownership: ProcessOwnershipSignature
    ) -> Bool {
        guard let processUID = record.processUID,
              let processStartSignature = record.processStartSignature,
              let enginePath = record.enginePath else {
            return false
        }
        return ownership.pid == record.session.processID &&
               ownership.uid == processUID &&
               processUID == Self.currentUserID &&
               ownership.startSignature == processStartSignature &&
               Self.persistedProcessExecutablePath(record, fallback: enginePath).path == ownership.enginePath.standardizedFileURL.path &&
               ownership.avdHome.standardizedFileURL.path == record.avdHome.standardizedFileURL.path &&
               ownsAVD(record)
    }

    private nonisolated static func persistedProcessExecutablePath(
        _ record: PersistedSession,
        fallback: URL
    ) -> URL {
        (record.processExecutablePath ?? fallback).standardizedFileURL
    }

    private func ownsPersistedSession(_ record: PersistedSession) -> Bool {
        guard record.session.processID > 0,
              record.session.adbSerial == "emulator-\(record.session.consolePort)",
              record.adbServerPort > 0,
              record.avdName == expectedAVDName(for: record.session.deviceID),
              record.avdDirectory.standardizedFileURL.path == paths(for: record.session.deviceID).avdDirectory.standardizedFileURL.path,
              record.avdHome.standardizedFileURL.path == paths(for: record.session.deviceID).avdHome.standardizedFileURL.path,
              record.userHome.standardizedFileURL.path == paths(for: record.session.deviceID).userHome.standardizedFileURL.path,
              record.runtimeDirectory.standardizedFileURL.path == paths(for: record.session.deviceID).runtimeDirectory.standardizedFileURL.path
        else { return false }
        return ownsProcessFromCache(record)
    }

    private func ownsPersistedSession(
        _ record: PersistedSession,
        snapshot: ProcessSnapshot
    ) -> Bool {
        guard record.session.processID > 0,
              record.session.adbSerial == "emulator-\(record.session.consolePort)",
              record.adbServerPort > 0,
              record.avdName == expectedAVDName(for: record.session.deviceID),
              record.avdDirectory.standardizedFileURL.path == paths(for: record.session.deviceID).avdDirectory.standardizedFileURL.path,
              record.avdHome.standardizedFileURL.path == paths(for: record.session.deviceID).avdHome.standardizedFileURL.path,
              record.userHome.standardizedFileURL.path == paths(for: record.session.deviceID).userHome.standardizedFileURL.path,
              record.runtimeDirectory.standardizedFileURL.path == paths(for: record.session.deviceID).runtimeDirectory.standardizedFileURL.path
        else { return false }
        return ownsProcess(record, snapshot: snapshot)
    }

    private func ownsAVD(_ record: PersistedSession) -> Bool {
        let expectedPrefix = baseDirectory.appendingPathComponent("instances", isDirectory: true).standardizedFileURL.path + "/"
        guard record.avdDirectory.standardizedFileURL.path.hasPrefix(expectedPrefix),
              FileManager.default.fileExists(atPath: record.avdDirectory.path)
        else { return false }
        let configURL = record.avdDirectory.appendingPathComponent("config.ini")
        guard let config = try? String(contentsOf: configURL, encoding: .utf8) else { return false }
        return config.split(whereSeparator: \.isNewline).contains { line in
            line.trimmingCharacters(in: .whitespacesAndNewlines) == "AvdId=\(record.avdName)"
        }
    }

    private func expectedAVDName(for deviceID: UUID) -> String {
        "orbit_\(deviceID.uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
    }

    private func processSnapshotAsync(pid: Int32) async throws -> ProcessSnapshot? {
        guard pid > 0 else { return nil }
        let ps = URL(fileURLWithPath: "/bin/ps")
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(
                executable: ps,
                arguments: ["-ww", "-p", String(pid), "-o", "pid=,uid=,lstart=,args="],
                timeout: Self.processInspectionTimeout,
                outputLimit: Self.processRecordOutputLimit
            )
        } catch ProcessRunnerError.timedOut {
            throw OrbitError.message(
                "Could not verify Android process \(pid): process inspection timed out after \(Int(Self.processInspectionTimeout)) seconds; refusing to adopt or signal it."
            )
        } catch {
            throw OrbitError.message(
                "Could not verify Android process \(pid): process inspection failed; refusing to adopt or signal it."
            )
        }
        guard result.status == 0 else {
            // A process can disappear between kill(pid, 0) and this lookup.
            // That is a safe no-op; a still-live process with a failed ps
            // result remains an explicit verification failure.
            guard !processIsAlive(pid) else {
                throw OrbitError.message(
                    "Could not verify Android process \(pid): process inspection exited with status \(result.status); refusing to adopt or signal it."
                )
            }
            return nil
        }
        guard !result.stdout.isEmpty,
              result.stderr.isEmpty,
              !result.stdoutTruncated,
              !result.stderrTruncated else {
            throw OrbitError.message(
                "Could not verify Android process \(pid): process inspection output was incomplete; refusing to adopt or signal it."
            )
        }
        guard let executablePath = Self.processExecutablePath(pid: pid),
              let snapshot = Self.parseProcessSnapshot(
                  result.stdoutText,
                  executablePath: executablePath
              ),
              snapshot.pid == pid else {
            throw OrbitError.message(
                "Could not verify Android process \(pid): executable or process inspection returned an unreadable record; refusing to adopt or signal it."
            )
        }
        return snapshot
    }

    /// Run the complete process scan off the main actor and fail closed on
    /// every incomplete result. In particular, an empty or truncated output
    /// is never interpreted as "no orphan" before a new emulator launch.
    private func processSnapshotsAsync() async throws -> [ProcessSnapshot] {
        let ps = URL(fileURLWithPath: "/bin/ps")
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(
                executable: ps,
                arguments: ["-ww", "-axo", "pid=,uid=,lstart=,comm=,args="],
                timeout: Self.processInspectionTimeout,
                outputLimit: Self.processScanOutputLimit
            )
        } catch ProcessRunnerError.timedOut {
            throw OrbitError.message(
                "Could not verify existing Android processes: process inspection timed out after \(Int(Self.processInspectionTimeout)) seconds; refusing to launch."
            )
        } catch {
            throw OrbitError.message(
                "Could not verify existing Android processes: process inspection failed; refusing to launch."
            )
        }

        guard result.status == 0 else {
            throw OrbitError.message(
                "Could not verify existing Android processes: process inspection exited with status \(result.status); refusing to launch."
            )
        }
        guard !result.stdout.isEmpty else {
            throw OrbitError.message(
                "Could not verify existing Android processes: process inspection returned no records; refusing to launch."
            )
        }
        guard result.stderr.isEmpty,
              !result.stdoutTruncated,
              !result.stderrTruncated else {
            throw OrbitError.message(
                "Could not verify existing Android processes: process inspection output was incomplete; refusing to launch."
            )
        }

        let lines = result.stdoutText
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        let snapshots = lines.compactMap { Self.parseProcessSnapshot($0) }
        guard snapshots.count == lines.count else {
            throw OrbitError.message(
                "Could not verify existing Android processes: process inspection returned an unreadable record; refusing to launch."
            )
        }
        // Do this before ownership matching so an unrelated user's emulator
        // can never be selected as an Orbit collision candidate.
        return snapshots.filter { $0.uid == Self.currentUserID }
    }

    private struct ProcessOwnershipCheck: Sendable {
        let signature: ProcessOwnershipSignature?
        let diagnostic: String
    }

    /// Return the exact executable paths that may own a newly launched
    /// process.  The SDK launcher is always the selected executable.  A
    /// managed launcher may `exec` one of the package's QEMU binaries, but a
    /// basename match is never sufficient: every accepted QEMU path must be
    /// explicitly present in the selected package's verified manifest and its
    /// bytes must still match that inventory entry.
    private func verifiedProcessExecutablePaths(
        sdk: SDKInstallation,
        image: AndroidSystemImage,
        distribution: AndroidRuntimeDistributionIdentity?
    ) throws -> Set<URL> {
        let launcher = sdk.emulator.standardizedFileURL
        guard let distribution else {
            return [launcher]
        }

        // Recheck the package binding immediately before launch. This keeps
        // the exec fence tied to the same root, launcher, manifest, and image
        // identity that prepare() validated, even if the package changed in
        // between those two lifecycle calls.
        try validateRuntimeBinding(sdk: sdk, distribution: distribution, image: image)
        let root = sdk.root.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        let manifestURL = root.appendingPathComponent(ManagedAndroidSystem.manifestFilename)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(ManagedAndroidSystemManifest.self, from: data) else {
            throw OrbitError.message("The managed Android manifest could not be read while binding the emulator process.")
        }

        var allowed: Set<URL> = [launcher]
        for relativePath in Self.managedProcessExecutableRelativePaths.sorted() {
            guard let entry = manifest.files.first(where: { $0.path == relativePath }) else {
                continue
            }
            guard entry.kind == .regular else {
                throw OrbitError.message("The managed Android process executable inventory entry is not a regular file: \(relativePath)")
            }
            let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
            guard isWithin(candidate, root: root),
                  !isSymlink(candidate),
                  FileManager.default.isExecutableFile(atPath: candidate.path),
                  streamedSHA256(of: candidate)?.caseInsensitiveCompare(entry.sha256) == .orderedSame else {
                throw OrbitError.message("The managed Android process executable no longer matches its verified package inventory: \(relativePath)")
            }
            allowed.insert(candidate)
        }
        return allowed
    }

    private func processOwnershipSignature(
        pid: Int32,
        enginePath: URL,
        avdName: String,
        avdHome: URL,
        allowedExecutablePaths: Set<URL>
    ) async -> ProcessOwnershipCheck {
        let snapshot: ProcessSnapshot
        do {
            guard let inspected = try await processSnapshotAsync(pid: pid) else {
                return ProcessOwnershipCheck(
                    signature: nil,
                    diagnostic: "inspection=process_gone"
                )
            }
            snapshot = inspected
        } catch {
            return ProcessOwnershipCheck(
                signature: nil,
                diagnostic: "inspection=\(Self.processInspectionFailureCode(error))"
            )
        }

        let expectedPath = enginePath.standardizedFileURL.path
        let actualPath = snapshot.executablePath.standardizedFileURL.path
        let uidMatches = snapshot.uid == Self.currentUserID
        let allowedPaths = Set(allowedExecutablePaths.map { $0.standardizedFileURL.path })
        let engineMatches = allowedPaths.contains(actualPath)
        let avdMarkerPresent = snapshot.arguments.contains("-avd \(avdName)")
        let homeMarkerPresent = snapshot.arguments.contains(
            "meomeoplayer.avd.home=\(avdHome.standardizedFileURL.path)"
        )
        guard uidMatches, engineMatches, avdMarkerPresent, homeMarkerPresent else {
            return ProcessOwnershipCheck(
                signature: nil,
                diagnostic: Self.ownershipDiagnostic(
                    expectedPath: expectedPath,
                    allowedExecutablePaths: allowedPaths,
                    actualPath: actualPath,
                    actualUID: snapshot.uid,
                    avdMarkerPresent: avdMarkerPresent,
                    homeMarkerPresent: homeMarkerPresent
                )
            )
        }
        return ProcessOwnershipCheck(
            signature: ProcessOwnershipSignature(
                pid: snapshot.pid,
                uid: snapshot.uid,
                startSignature: snapshot.startSignature,
                enginePath: snapshot.executablePath.standardizedFileURL,
                avdHome: avdHome.standardizedFileURL
            ),
            diagnostic: "verified"
        )
    }

    /// A managed SDK launcher may still be the observed image for the first
    /// ownership check while it is about to `exec` QEMU. Resolve that one
    /// transition before publishing metadata. Every re-observation repeats
    /// the complete PID, UID, start signature, executable, AVD, and home
    /// marker fence; only an exact executable already validated from the
    /// selected package inventory can complete this path.
    private func reobserveManagedExecutableIfNeeded(
        initial: ProcessOwnershipCheck,
        pid: Int32,
        enginePath: URL,
        avdName: String,
        avdHome: URL,
        distribution: AndroidRuntimeDistributionIdentity?,
        allowedExecutablePaths: Set<URL>
    ) async -> ProcessOwnershipCheck {
        let launcher = enginePath.standardizedFileURL
        guard let initialSignature = initial.signature else {
            return initial
        }
        guard Self.shouldReobserveManagedExecutable(
            distribution: distribution,
            launcher: launcher,
            observed: initialSignature.enginePath
        ) else {
            return initial
        }

        let launcherPath = launcher.path
        let manifestExecutablePaths = Set(
            allowedExecutablePaths
                .map { $0.standardizedFileURL.path }
                .filter { $0 != launcherPath }
        )
        guard !manifestExecutablePaths.isEmpty else {
            return ProcessOwnershipCheck(
                signature: nil,
                diagnostic: "managed launcher was observed but the selected manifest contains no allowed QEMU executable; refusing to publish"
            )
        }

        for _ in 0..<Self.managedExecutableTransitionPolls {
            do {
                try await Task.sleep(
                    nanoseconds: Self.managedExecutableTransitionPollIntervalNanoseconds
                )
            } catch {
                return ProcessOwnershipCheck(
                    signature: nil,
                    diagnostic: "managed launcher-to-QEMU ownership observation was cancelled; refusing to publish"
                )
            }

            let reobserved = await processOwnershipSignature(
                pid: pid,
                enginePath: enginePath,
                avdName: avdName,
                avdHome: avdHome,
                allowedExecutablePaths: allowedExecutablePaths
            )
            guard let signature = reobserved.signature else {
                // A foreign, mutated, unreadable, or disappeared process is
                // never a reason to keep polling or publish the launcher
                // observation. The original process fence remains closed.
                return reobserved
            }
            guard Self.processOwnershipIdentityMatches(
                initial: initialSignature,
                current: signature
            ) else {
                return ProcessOwnershipCheck(
                    signature: nil,
                    diagnostic: "the Android process identity changed during managed launcher-to-QEMU transition; refusing to publish"
                )
            }
            let observedPath = signature.enginePath.standardizedFileURL.path
            if manifestExecutablePaths.contains(observedPath) {
                return reobserved
            }
            guard observedPath == launcherPath else {
                return ProcessOwnershipCheck(
                    signature: nil,
                    diagnostic: "managed process executable is not an exact selected-package QEMU path; refusing to publish"
                )
            }
        }

        return ProcessOwnershipCheck(
            signature: nil,
            diagnostic: "managed launcher did not transition to an exact manifest-bound QEMU executable within the bounded observation window; refusing to publish"
        )
    }

    private nonisolated static func processOwnershipIdentityMatches(
        initial: ProcessOwnershipSignature,
        current: ProcessOwnershipSignature
    ) -> Bool {
        processOwnershipIdentityMatches(
            initialPID: initial.pid,
            initialUID: initial.uid,
            initialStartSignature: initial.startSignature,
            initialAVDHome: initial.avdHome,
            currentPID: current.pid,
            currentUID: current.uid,
            currentStartSignature: current.startSignature,
            currentAVDHome: current.avdHome
        )
    }

    private nonisolated static func processOwnershipIdentityMatches(
        initialPID: Int32,
        initialUID: Int32,
        initialStartSignature: String,
        initialAVDHome: URL,
        currentPID: Int32,
        currentUID: Int32,
        currentStartSignature: String,
        currentAVDHome: URL
    ) -> Bool {
        initialPID == currentPID &&
            initialUID == currentUID &&
            initialStartSignature == currentStartSignature &&
            initialAVDHome.standardizedFileURL.path == currentAVDHome.standardizedFileURL.path
    }

    private nonisolated static func shouldReobserveManagedExecutable(
        distribution: AndroidRuntimeDistributionIdentity?,
        launcher: URL,
        observed: URL
    ) -> Bool {
        guard distribution != nil else { return false }
        let launcherPath = launcher.standardizedFileURL.path
        let observedPath = observed.standardizedFileURL.path
        guard observedPath == launcherPath else { return false }
        // The caller separately rejects a managed package whose verified
        // inventory exposes no QEMU candidate. Reaching that branch is still
        // a required re-observation decision, rather than permission to
        // publish the launcher's transient image.
        return true
    }

    private nonisolated static func processInspectionFailureCode(_ error: Error) -> String {
        guard let orbitError = error as? OrbitError,
              case let .message(message) = orbitError else {
            return "failed"
        }
        if message.contains("timed out") { return "timeout" }
        if message.contains("exited with status") { return "nonzero_exit" }
        if message.contains("incomplete") { return "incomplete_output" }
        if message.contains("unreadable") { return "unreadable_record" }
        if message.contains("executable path") { return "executable_path" }
        return "failed"
    }

    private nonisolated static func ownershipDiagnostic(
        expectedPath: String,
        allowedExecutablePaths: Set<String>,
        actualPath: String,
        actualUID: Int32,
        avdMarkerPresent: Bool,
        homeMarkerPresent: Bool
    ) -> String {
        let expected = boundedDiagnosticPath(expectedPath)
        let actual = boundedDiagnosticPath(actualPath)
        let pathState = allowedExecutablePaths.contains(actualPath) ? "allowed" : "mismatch"
        let uidState = actualUID == currentUserID ? "match" : "mismatch"
        let allowed = allowedExecutablePaths
            .sorted()
            .map(boundedDiagnosticPath)
            .joined(separator: "|")
        return "path=\(pathState) expected=\(expected) allowed_exec=\(allowed) actual=\(actual), uid=\(uidState) actual=\(actualUID) expected=\(currentUserID), avd_marker=\(avdMarkerPresent ? "present" : "missing"), avd_home_marker=\(homeMarkerPresent ? "present" : "missing")"
    }

    private nonisolated static func boundedDiagnosticPath(_ path: String) -> String {
        let maximumBytes = 512
        guard path.utf8.count > maximumBytes else { return path }
        let prefix = String(path.prefix(maximumBytes - 3))
        return prefix + "..."
    }

    /// Find a process that has this exact generated AVD identity but has no
    /// usable session.json. The caller refuses launch/adopts only through a
    /// separately verified persisted record; it never broad-kills a match.
    private func existingAVDProcess(
        avdName: String,
        avdHome: URL,
        avdDirectory: URL
    ) async throws -> ProcessSnapshot? {
        let snapshots = try await processSnapshotsAsync()
        return snapshots.first {
            Self.matchesGeneratedAVDProcess(
                $0,
                avdName: avdName,
                avdHome: avdHome,
                avdDirectory: avdDirectory
            )
        }
    }

    /// Match only the generated AVD markers used by `existingAVDProcess`.
    /// This deliberately does not inspect a PID, executable basename, or
    /// session metadata: a QEMU process with missing metadata is still a
    /// conflict, while an unrelated process with a similar executable name
    /// is not. Kept internal so ownership tests can exercise this exact
    /// predicate without launching or mutating an emulator.
    nonisolated static func matchesGeneratedAVDProcess(
        _ snapshot: ProcessSnapshot,
        avdName: String,
        avdHome: URL,
        avdDirectory: URL
    ) -> Bool {
        snapshot.arguments.contains("-avd \(avdName)") ||
            snapshot.arguments.contains(avdHome.standardizedFileURL.path) ||
            snapshot.arguments.contains(avdDirectory.standardizedFileURL.path)
    }

    private nonisolated static var currentUserID: Int32 {
#if canImport(Darwin)
        Int32(Darwin.getuid())
#else
        0
#endif
    }

    private nonisolated static func processExecutablePath(pid: Int32) -> URL? {
#if canImport(Darwin)
        guard pid > 0 else { return nil }
        // Keep this bounded.  The Darwin macro is unavailable to Swift, and
        // the managed engine path is comfortably below this limit.
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = buffer.withUnsafeMutableBytes { bytes in
            Darwin.proc_pidpath(
                pid,
                bytes.baseAddress,
                UInt32(bytes.count)
            )
        }
        guard length > 0 else { return nil }
        let pathBytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return URL(
            fileURLWithPath: String(decoding: pathBytes, as: UTF8.self)
        ).standardizedFileURL
#else
        return nil
#endif
    }

    nonisolated static func parseProcessSnapshot(
        _ line: String,
        executablePath: URL? = nil
    ) -> ProcessSnapshot? {
        // lstart is the five-field date between uid and the command
        // columns. Keep the remainder as one field so spaces in the
        // canonical executable path survive parsing.
        let fields = line.split(
            maxSplits: 7,
            omittingEmptySubsequences: true,
            whereSeparator: \.isWhitespace
        ).map(String.init)
        guard fields.count == 8,
              let pid = Int32(fields[0]),
              let uid = Int32(fields[1]) else {
            return nil
        }
        let startSignature = fields[2...6].joined(separator: " ")
        let commandColumns = fields[7].trimmingCharacters(in: .whitespacesAndNewlines)
        let executable: String
        let arguments: String
        if let executablePath {
            executable = executablePath.path
            arguments = commandColumns
        } else {
            guard let columns = splitProcessCommandColumns(commandColumns) else {
                return nil
            }
            executable = columns.executable
            arguments = columns.arguments
        }
        return ProcessSnapshot(
            pid: pid,
            uid: uid,
            startSignature: startSignature,
            executablePath: URL(fileURLWithPath: executable).standardizedFileURL,
            arguments: arguments
        )
    }

    private nonisolated static func splitProcessCommandColumns(
        _ columns: String
    ) -> (executable: String, arguments: String)? {
        let value = columns.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        // BSD ps prints the executable path twice when comm= is followed by
        // args=: once for comm and again as argv[0]. Find the first
        // whitespace boundary where the remainder starts with that same path.
        let characters = Array(value)
        guard characters.count > 1 else {
            return (value, value)
        }
        for boundary in 1..<characters.count {
            guard characters[boundary].isWhitespace,
                  !characters[boundary - 1].isWhitespace else {
                continue
            }
            var remainderStart = boundary
            while remainderStart < characters.count,
                  characters[remainderStart].isWhitespace {
                remainderStart += 1
            }
            guard remainderStart < characters.count else { continue }
            let executable = String(characters[..<boundary])
            let arguments = String(characters[remainderStart...])
            guard arguments.hasPrefix(executable) else { continue }
            return (executable, arguments)
        }

        // A command with no argv beyond argv[0] has no duplicated suffix.
        // Preserve the complete comm value rather than splitting its path.
        return (value, value)
    }

    private func plannedCandidateBinding(
        _ candidate: VerifiedManagedAndroidSystem,
        at destination: URL
    ) throws -> (
        sdk: SDKInstallation,
        image: AndroidSystemImage,
        distribution: AndroidRuntimeDistributionIdentity
    ) {
        let sourceRoot = candidate.root.standardizedFileURL
        let destinationRoot = destination.standardizedFileURL
        func relocate(_ url: URL, field: String) throws -> URL {
            let sourcePath = sourceRoot.path
            let path = url.standardizedFileURL.path
            let prefix = sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/"
            guard path == sourcePath || path.hasPrefix(prefix) else {
                throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch(
                    "candidate \(field) is outside its verified package root"
                )
            }
            guard path != sourcePath else { return destinationRoot }
            let relative = String(path.dropFirst(prefix.count))
            return destinationRoot.appendingPathComponent(
                relative,
                isDirectory: url.hasDirectoryPath
            ).standardizedFileURL
        }

        let plannedSDK = SDKInstallation(
            root: destinationRoot,
            emulator: try relocate(candidate.sdk.emulator, field: "emulator"),
            adb: try relocate(candidate.sdk.adb, field: "adb"),
            avdmanager: try candidate.sdk.avdmanager.map { try relocate($0, field: "avdmanager") },
            sdkmanager: try candidate.sdk.sdkmanager.map { try relocate($0, field: "sdkmanager") }
        )
        let plannedImage = AndroidSystemImage(
            package: candidate.image.package,
            apiLevel: candidate.image.apiLevel,
            variant: candidate.image.variant,
            abi: candidate.image.abi,
            directory: try relocate(candidate.image.directory, field: "image directory")
        )
        let binding = candidate.runtimeDistributionIdentity
        let plannedDistribution = AndroidRuntimeDistributionIdentity(
            releaseID: binding.releaseID,
            manifestSHA256: binding.manifestSHA256,
            engineSHA256: binding.engineSHA256,
            adbSHA256: binding.adbSHA256,
            imageSHA256: binding.imageSHA256,
            packageRoot: destinationRoot,
            nativeIOSurfaceTransportVerified: binding.nativeIOSurfaceTransportVerified,
            inputDeviceContract: binding.inputDeviceContract
        )
        return (plannedSDK, plannedImage, plannedDistribution)
    }

    private func makeAVDConfig(
        instance: DeviceInstance,
        image: AndroidSystemImage,
        sdk: SDKInstallation,
        avdName: String
    ) -> String {
        let configuration = instance.configuration
        let imageDirectory = relativePath(image.directory, from: sdk.root)
        let apiName = apiDirectoryName(for: image)

        let lines: [String] = [
            "AvdId=\(avdName)",
            "PlayStore.enabled=\((image.package == ManagedAndroidSystem.packageID || image.variant.localizedCaseInsensitiveContains("playstore")) ? "true" : "false")",
            "abi.type=arm64-v8a",
            "avd.ini.displayname=\(instance.name)",
            "avd.ini.encoding=UTF-8",
            "disk.dataPartition.size=\(max(2, configuration.diskGB))G",
            "fastboot.forceColdBoot=\(configuration.quickBoot ? "no" : "yes")",
            "fastboot.forceFastBoot=\(configuration.quickBoot ? "yes" : "no")",
            "hw.accelerometer=yes",
            "hw.audioInput=\(configuration.microphoneEnabled ? "yes" : "no")",
            "hw.audioOutput=\(configuration.audioEnabled ? "yes" : "no")",
            "hw.battery=yes",
            "hw.camera.back=\(configuration.cameraEnabled ? "virtualscene" : "none")",
            "hw.camera.front=\(configuration.cameraEnabled ? "emulated" : "none")",
            "hw.cpu.arch=arm64",
            "hw.cpu.ncore=\(max(1, configuration.cpuCount))",
            "hw.device.manufacturer=\(instance.identity.manufacturer)",
            // Host skin selection is independent of the selected Android
            // identity. Pixel skin assets install camera-cutout overlays even
            // with _no_skin; the managed guest has a rectangular display.
            "hw.device.name=\(image.package == ManagedAndroidSystem.packageID ? "meomeo_rectangular" : configuration.devicePreset)",
            "hw.gps=yes",
            "hw.gpu.enabled=yes",
            "hw.gpu.mode=\(configuration.graphics == "auto" ? "auto" : configuration.graphics)",
            "hw.initialOrientation=\(configuration.displayWidth >= configuration.displayHeight ? "landscape" : "portrait")",
            "hw.keyboard=yes",
            "hw.lcd.density=\(max(72, min(640, configuration.displayDPI)))",
            "hw.lcd.height=\(max(240, configuration.displayHeight))",
            "hw.lcd.width=\(max(320, configuration.displayWidth))",
            // The managed engine reads this AVD field through its native
            // vsync configuration path. Keep it equal to the normalized
            // Android target; host capture limits belong to DisplayBridge.
            "hw.lcd.vsync=\(DisplayFrameRatePolicy.normalizedAndroidTargetFPS(requested: configuration.maxFPS))",
            "hw.mainKeys=\(image.package == ManagedAndroidSystem.packageID ? "yes" : "no")",
            "hw.ramSize=\(configuration.memoryMB)",
            "hw.sdCard=yes",
            "image.sysdir.1=\(imageDirectory)/",
            "runtime.network.latency=\(configuration.networkLatency)",
            "runtime.network.speed=\(configuration.networkSpeed)",
            "sdcard.size=512M",
            "showDeviceFrame=\(configuration.showDeviceFrame ? "yes" : "no")",
            "skin.dynamic=no",
            "skin.name=\(configuration.displayWidth)x\(configuration.displayHeight)",
            "skin.path=_no_skin",
            "target=android-\(apiName)",
            "vm.heapSize=512"
        ]

        return lines.joined(separator: "\n") + "\n"
    }

    private func emulatorArguments(instance: DeviceInstance, prepared: PreparedDevice) throws -> [String] {
        let configuration = instance.configuration
        // The engine target is an Android-side rendering request. Keep it
        // independent from the host display/capture cadence, which is
        // bounded at the DisplayBridge call site.
        let androidTargetFPS = DisplayFrameRatePolicy.normalizedAndroidTargetFPS(requested: configuration.maxFPS)
        var arguments = [
            "-avd", prepared.avdName,
            "-port", String(prepared.consolePort),
            "-grpc", String(prepared.grpcPort),
            "-grpc-use-token",
            "-idle-grpc-timeout", String(AndroidStartupPolicy.grpcIdleTimeoutSeconds),
            "-vsync-rate", String(androidTargetFPS),
            "-no-window",
            "-no-boot-anim",
            "-skin", "\(configuration.displayWidth)x\(configuration.displayHeight)"
        ]
        // The generated property makes the AVD home part of the running
        // engine's command-line identity. This lets recovery distinguish an
        // exact MeoMeoPlayer AVD from an unrelated emulator with a reused PID
        // or a stale/missing session.json.
        arguments += ["-prop", "meomeoplayer.avd.home=\(prepared.avdHome.path)"]
        // This is the Android-visible serial. It is intentionally independent
        // from RuntimeSession.adbSerial, which selects the private ADB server
        // endpoint and remains `emulator-<consolePort>`.
        arguments += try AndroidRuntimeSerialNumberPolicy.launchArguments(
            for: instance.identity.serial
        )

        if prepared.distributionIdentity != nil {
            // Native player controls provide Back, Home and Recents. Android's
            // DisplayPolicy consumes this property, rather than the AVD key.
            arguments += ["-prop", "qemu.hw.mainkeys=1"]
            // Hardware skin RROs can create a simulated Pixel camera cutout.
            // The managed guest uses a rectangular native display surface.
            arguments += ["-feature", "-DeviceSkinOverlay"]
        }
        if !configuration.audioEnabled {
            arguments.append("-no-audio")
        }
        arguments += AndroidRuntimeGPUProfilePolicy.snapshotArguments(
            profile: configuration.gpuProfile,
            quickBoot: configuration.quickBoot,
            snapshotLoadBlocked: prepared.snapshotLoadBlocked
        )
        if configuration.writableSystem {
            arguments.append("-writable-system")
        }
        if configuration.graphics != "auto" {
            arguments += ["-gpu", configuration.graphics]
        }
        if !configuration.proxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            arguments += ["-http-proxy", configuration.proxy]
        }
        if !configuration.dnsServers.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            arguments += ["-dns-server", configuration.dnsServers]
        }
        if !configuration.timeZone.isEmpty {
            guard TimeZone(identifier: configuration.timeZone) != nil else { throw OrbitError.message("Choose a valid time-zone identifier.") }
            arguments += ["-timezone", configuration.timeZone]
        }
        if let profile = try VirtualSIMCompiler.prepare(identity: instance.identity, image: prepared.image, outputDirectory: prepared.runtimeDirectory.appendingPathComponent("telephony", isDirectory: true)) {
            arguments += ["-icc-profile", profile.path]
        }
        if !instance.identity.phoneNumber.isEmpty {
            let phone = instance.identity.phoneNumber.hasPrefix("+") ? String(instance.identity.phoneNumber.dropFirst()) : instance.identity.phoneNumber
            guard (3...16).contains(phone.count), phone.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw OrbitError.message("The virtual modem phone number needs 3–16 decimal digits.") }
            arguments += ["-phone-number", phone]
        }
        if configuration.networkSpeed != "full" {
            arguments += ["-netspeed", configuration.networkSpeed]
        }
        if configuration.networkLatency != "none" {
            arguments += ["-netdelay", configuration.networkLatency]
        }
        // QA-only memory-floor A/B. Read the selector in the host process and
        // append only the QEMU flag. Do not add the selector to the explicit
        // child launch environment; ProcessRunner owns ambient inheritance.
        arguments += AndroidRuntimeQALowRAMPolicy.launchArguments(
            for: instance.id,
            environment: ProcessInfo.processInfo.environment
        )
        // The pointer/touch mixed-input contract is deliberately appended
        // last: `-qemu` switches the remaining arguments to the QEMU parser.
        // A normal launch receives only a loader-verified contract; legacy
        // packages remain stock unless the explicit QA selector is present.
        arguments += AndroidRuntimeInputDevicePolicy.launchArguments(
            contract: prepared.distributionIdentity?.inputDeviceContract ?? .stock,
            isManagedDistribution: prepared.distributionIdentity != nil,
            environment: ProcessInfo.processInfo.environment
        )
        return arguments
    }

    private func environment(for prepared: PreparedDevice, sdk: SDKInstallation) -> [String: String] {
        var values: [String: String] = [
            "ANDROID_AVD_HOME": prepared.avdHome.path,
            "ANDROID_USER_HOME": prepared.userHome.path,
            "ANDROID_EMULATOR_HOME": prepared.userHome.path,
            "ANDROID_HOME": sdk.root.path,
            "ANDROID_SDK_ROOT": sdk.root.path
        ]
        values.merge(Self.privateADBEnvironment(port: prepared.adbServerPort)) { _, selected in selected }
        return values
    }

    private func launchEnvironment(for prepared: PreparedDevice, sdk: SDKInstallation) throws -> [String: String] {
        var values = environment(for: prepared, sdk: sdk)
        let temporaryDirectory = try Self.privateValidationTemporaryDirectoryEnvironmentValue(
            prepared.privateValidationTemporaryDirectory
        )
        values["TMPDIR"] = temporaryDirectory
        // netsimd keeps its own artifact/log root under ANDROID_TMP, separate
        // from the POSIX TMPDIR used for discovery and locks.  Bind both to
        // the same fresh per-launch namespace.
        values["ANDROID_TMP"] = temporaryDirectory
        // The packet-streamer client uses the primary instance (1).  Do not
        // let a shell-wide override select a different netsim.ini, and do
        // not append inherited NETSIM_ARGS to the app-owned launch.
        values["NETSIM_INSTANCE"] = "1"
        values["NETSIM_ARGS"] = ""
        // The emulator launches its own adb maintenance helpers with
        // ProcessRunner. Re-assert the selected private endpoint after the
        // graphics environment is merged so a future helper cannot inherit a
        // shell/default ADB server by accident. These values belong only to
        // this child environment; the host process environment is untouched.
        values.merge(Self.privateADBEnvironment(port: prepared.adbServerPort)) { _, selected in selected }
        // `1` and `0` remain explicit A/B and rollback controls. With no
        // override, only a freshly verified managed package whose host
        // provenance has been promoted for production may select native
        // IOSurface transport. Never inherit a caller-supplied service name;
        // the namespace below is generated for this exact launch.
        let iosurfaceOverride = ProcessInfo.processInfo.environment["MEOMEOPLAYER_IOSURFACE"]
        if Self.nativeIOSurfaceTransportEnabled(
            explicitOverride: iosurfaceOverride,
            verifiedCapability: prepared.distributionIdentity?.nativeIOSurfaceTransportVerified == true
        ) {
            values["MEOMEOPLAYER_IOSURFACE_SERVICE"] = "dev.meomeoplayer.surface."
                + prepared.privateValidationTemporaryDirectory.lastPathComponent
        } else {
            values["MEOMEOPLAYER_IOSURFACE_SERVICE"] = ""
        }
        return values
    }

    private static func privateADBEnvironment(port: Int) -> [String: String] {
        guard port > 0 else { return [:] }
        return [
            "ANDROID_ADB_SERVER_PORT": String(port),
            "ANDROID_ADB_SERVER_ADDRESS": "127.0.0.1",
            "ADB_SERVER_SOCKET": "tcp:127.0.0.1:\(port)",
            // Use ADB's native macOS USB backend for this child server. The
            // emulator transport still uses the private loopback endpoint.
            // Cold Mach-O loading is handled separately by the executable
            // preflight; selecting a USB backend is not a loader fix.
            "ADB_LIBUSB": "0"
        ]
    }

    /// Resolve the native display capability without conflating an explicit
    /// test override with package provenance. Invalid/unset values follow the
    /// verified package bit and therefore fail closed for legacy packages.
    static func nativeIOSurfaceTransportEnabled(
        explicitOverride: String?,
        verifiedCapability: Bool
    ) -> Bool {
        switch explicitOverride {
        case "1":
            return true
        case "0":
            return false
        default:
            return verifiedCapability
        }
    }

    private func orphanEnvironment(record: PersistedSession, sdk: SDKInstallation) -> [String: String] {
        var values: [String: String] = [
            "ANDROID_AVD_HOME": record.avdHome.path,
            "ANDROID_USER_HOME": record.userHome.path,
            "ANDROID_EMULATOR_HOME": record.userHome.path,
            "ANDROID_HOME": sdk.root.path,
            "ANDROID_SDK_ROOT": sdk.root.path
        ]
        values.merge(Self.privateADBEnvironment(port: record.adbServerPort)) { _, selected in selected }
        // Legacy session metadata predates the netsim namespace field.  Do
        // not invent a global TMPDIR for those sessions; a newly launched
        // session always carries the validated per-launch directory above.
        if let directory = record.privateValidationTemporaryDirectory {
            let temporaryDirectory = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
            values["TMPDIR"] = temporaryDirectory
            values["ANDROID_TMP"] = temporaryDirectory
        }
        // Keep a recovered child aligned with the C++ packet-streamer
        // client's primary instance even when the app was launched from a
        // shell that exported netsim overrides.
        values["NETSIM_INSTANCE"] = "1"
        values["NETSIM_ARGS"] = ""
        return values
    }

    private func startADBServer(sdk: SDKInstallation, port: Int, environment: [String: String]) async throws {
        // A fresh source-built package can spend several seconds mapping its
        // Mach-O dependency closure before reaching ADB main. Validate and
        // load this exact executable separately from the server ACK deadline.
        try await ADBStartupPolicy.validateExecutable(adb: sdk.adb, environment: environment)
        let result = try await ProcessRunner.run(
            executable: sdk.adb,
            // A host-qualified socket is treated as a remote server by ADB,
            // even for 127.0.0.1, and cannot bootstrap a missing daemon.
            // An explicit local listen socket also takes precedence over
            // inherited ADB_SERVER_SOCKET / ANDROID_ADB_SERVER_ADDRESS.
            // Without -a, tcp:<port> listens only on loopback.
            arguments: ["-L", "tcp:\(port)", "start-server"],
            environment: environment,
            timeout: 10
        )
        guard result.status == 0 else {
            throw OrbitError.message("ADB server failed to start on port \(port): \(result.text)")
        }
    }

    private func stopADBServer(sdk: SDKInstallation, port: Int, environment: [String: String]) async {
        guard port > 5037 else { return }
        _ = try? await ProcessRunner.run(
            executable: sdk.adb,
            arguments: ["-H", "127.0.0.1", "-P", String(port), "kill-server"],
            environment: environment,
            timeout: 5
        )
    }

    private func adb(
        session: RuntimeSession,
        sdk: SDKInstallation,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessResult {
        let serverPort: Int
        let environment: [String: String]
        if let prepared = preparedDevices[session.deviceID], let process = prepared.process {
            guard process.processID == session.processID else {
                throw OrbitError.message("Stale runtime session for \(session.adbSerial)")
            }
            serverPort = prepared.adbServerPort
            environment = self.environment(for: prepared, sdk: sdk)
        } else {
            guard let record = persistedSession(for: session.deviceID),
                  record.session == session,
                  record.adbServerPort > 0,
                  await ownsProcessAsync(record)
            else {
                throw OrbitError.message("No adopted MeoMeoPlayer runtime for \(session.adbSerial)")
            }
            serverPort = record.adbServerPort
            environment = orphanEnvironment(record: record, sdk: sdk)
        }

        let result = try await ProcessRunner.run(
            executable: sdk.adb,
            arguments: ["-H", "127.0.0.1", "-P", String(serverPort), "-s", session.adbSerial] + arguments,
            environment: environment,
            timeout: timeout
        )
        let consoleFailure = arguments.first == "emu" && result.text.split(whereSeparator: \.isNewline).contains { line in
            let normalized = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return normalized == "KO" || normalized.hasPrefix("KO:") || normalized.hasPrefix("KO ")
        }
        guard result.status == 0, !consoleFailure else {
            throw OrbitError.message("ADB command failed (\(result.status)): \(result.text)")
        }
        return result
    }

    /// Match the lifecycle record that an operation started with.  An active
    /// in-memory session is preferred, while an adopted session may still be
    /// represented only by its exact persisted epoch until the stop finishes.
    private func sessionMatchesCurrentLifecycle(
        _ session: RuntimeSession,
        process: RunningProcess? = nil
    ) -> Bool {
        if let active = activeSessions[session.deviceID] {
            guard active == session else { return false }
        } else {
            guard let record = persistedSession(for: session.deviceID),
                  record.session == session else {
                return false
            }
        }
        if let process {
            guard let currentProcess = preparedDevices[session.deviceID]?.process,
                  currentProcess === process else {
                return false
            }
        }
        return true
    }

    /// Claim one exact session epoch before the first asynchronous lifecycle
    /// step.  The actor resumes explicit stop and process-exit callbacks in
    /// serialized sections, so a late callback sees this token and returns.
    private func beginSessionLifecycleOperation(
        _ operation: SessionLifecycleOperation,
        session: RuntimeSession,
        process: RunningProcess? = nil
    ) -> Bool {
        guard sessionLifecycleOperations[session.deviceID] == nil,
              operation.sessionEpoch == session.epoch,
              sessionMatchesCurrentLifecycle(session, process: process) else {
            return false
        }
        sessionLifecycleOperations[session.deviceID] = operation
        return true
    }

    /// Revalidate both the operation token and the exact session identity
    /// after every await that precedes a host-side mutation.
    private func ownsSessionLifecycleOperation(
        _ session: RuntimeSession,
        process: RunningProcess? = nil
    ) -> Bool {
        guard let operation = sessionLifecycleOperations[session.deviceID],
              operation.sessionEpoch == session.epoch else {
            return false
        }
        return sessionMatchesCurrentLifecycle(session, process: process)
    }

    private func endSessionLifecycleOperation(
        _ operation: SessionLifecycleOperation,
        session: RuntimeSession
    ) {
        guard sessionLifecycleOperations[session.deviceID] == operation else { return }
        sessionLifecycleOperations.removeValue(forKey: session.deviceID)
    }

    private func netsimExecutable(for sdk: SDKInstallation) -> URL {
        sdk.emulator
            .deletingLastPathComponent()
            .appendingPathComponent("netsimd", isDirectory: false)
            .standardizedFileURL
    }

    private func netsimCleanupDiagnosticURL(for deviceID: UUID) -> URL {
        paths(for: deviceID).runtimeDirectory
            .appendingPathComponent("netsim-cleanup-pending.json", isDirectory: false)
            .standardizedFileURL
    }

    /// Best-effort persistence for cleanup diagnostics. The journal is below
    /// the derived instance runtime directory and never participates in the
    /// ownership decision; a write failure therefore cannot weaken or change
    /// the existing cleanup fence.
    private func writeNetsimCleanupDiagnostic(for deviceID: UUID) {
        guard let pending = pendingNetsimCleanups[deviceID] else { return }
        let runtimeDirectory = paths(for: deviceID).runtimeDirectory.standardizedFileURL
        let expectedRuntimeDirectory = baseDirectory
            .appendingPathComponent("instances", isDirectory: true)
            .appendingPathComponent(deviceID.uuidString, isDirectory: true)
            .appendingPathComponent("runtime", isDirectory: true)
            .standardizedFileURL
        guard runtimeDirectory.path == expectedRuntimeDirectory.path,
              !isSymlink(runtimeDirectory) else { return }

        do {
            let manager = FileManager.default
            if !manager.fileExists(atPath: runtimeDirectory.path) {
                try manager.createDirectory(
                    at: runtimeDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            guard !isSymlink(runtimeDirectory),
                  let attributes = try? manager.attributesOfItem(atPath: runtimeDirectory.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory else {
                return
            }

            let diagnostic = NetsimCleanupDiagnostic(
                schema: 1,
                deviceID: deviceID,
                sessionEpoch: pending.sessionEpoch,
                namespace: pending.namespace.standardizedFileURL,
                expectedExecutable: pending.expectedExecutable.standardizedFileURL,
                recordedPID: pending.recordedPID,
                canReconcileAbsentRecord: pending.canReconcileAbsentRecord,
                message: lastNetsimCleanupErrors[deviceID] ?? pending.message,
                lastReport: lastNetsimCleanupReports[deviceID].map(NetsimCleanupDiagnosticReport.init),
                updatedAt: Date()
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let url = netsimCleanupDiagnosticURL(for: deviceID)
            try encoder.encode(diagnostic).write(to: url, options: [.atomic])
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Diagnostics are intentionally non-authoritative. Keep the
            // pending in-memory record and its fail-closed behavior intact.
        }
    }

    private func removeNetsimCleanupDiagnostic(for deviceID: UUID) {
        let url = netsimCleanupDiagnosticURL(for: deviceID)
        guard !isSymlink(url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private enum NetsimCaptureOutcome: Sendable {
        case success(OwnedNetsimDaemon?)
        case failure(OwnedNetsimDaemon.CaptureError)
    }

    /// ProcessRunner intentionally responds to task cancellation by stopping
    /// its child. Runtime shutdown still owns the netsimd PID/ini fence, so
    /// these bounded capture and cleanup operations run under the macOS 27
    /// cancellation shield. The caller revalidates its session epoch after
    /// each await; the shield only lets ownership-critical observation finish
    /// and does not change any signal or file-removal fence.
    private func captureNetsimUncancelled(
        namespace: URL,
        expectedExecutable: URL
    ) async -> NetsimCaptureOutcome {
        do {
            return .success(try await withTaskCancellationShield {
                try await OwnedNetsimDaemon.capture(
                    namespaceURL: namespace,
                    expectedExecutableURL: expectedExecutable
                )
            })
        } catch let error as OwnedNetsimDaemon.CaptureError {
            return .failure(error)
        } catch {
            return .failure(.processInspection(error.localizedDescription))
        }
    }

    private func cleanupNetsimUncancelled(
        _ daemon: OwnedNetsimDaemon
    ) async -> OwnedNetsimDaemon.CleanupReport {
        await withTaskCancellationShield {
            await daemon.cleanup()
        }
    }

    /// Verify that one previously recorded PID is no longer present. This is
    /// deliberately a single-PID ownership probe rather than a process-name
    /// scan. A retry may clear a pending cleanup record only after the exact
    /// recorded PID has disappeared; any inspection failure remains
    /// unverified.
    private func isRecordedNetsimProcessGone(_ pid: Int32) async -> Bool {
        guard pid > 0 else { return false }
        do {
            return try await processSnapshotAsync(pid: pid) == nil
        } catch {
            return false
        }
    }

    /// Retry a failed private netsim cleanup before a new launch is allowed.
    /// The retry is bound to the original namespace and epoch retained by the
    /// failed stop; a newly prepared namespace is never used to prove an old
    /// cleanup.  A missing `netsim.ini` is sufficient only when the original
    /// recorded PID was a known-gone capture candidate.  Otherwise the guard
    /// remains closed because the host has not proved ownership completion.
    private func reconcilePendingNetsimCleanup(for deviceID: UUID) async {
        guard let pending = pendingNetsimCleanups[deviceID],
              sessionLifecycleOperations[deviceID] == nil,
              activeSessions[deviceID] == nil,
              pendingNetsimCleanupOperations[deviceID] == nil else {
            return
        }
        pendingNetsimCleanupOperations[deviceID] = pending.sessionEpoch
        defer {
            if pendingNetsimCleanupOperations[deviceID] == pending.sessionEpoch {
                pendingNetsimCleanupOperations.removeValue(forKey: deviceID)
            }
        }

        guard pendingNetsimCleanups[deviceID] == pending else { return }

        if let binding = ownedNetsimDaemons[deviceID] {
            guard binding.sessionEpoch == pending.sessionEpoch,
                  binding.daemon.namespaceURL.standardizedFileURL.path == pending.namespace.standardizedFileURL.path,
                  binding.expectedExecutable.standardizedFileURL.path == pending.expectedExecutable.standardizedFileURL.path else {
                lastNetsimCleanupErrors[deviceID] =
                    "refusing to reconcile a private netsimd binding from another session epoch"
                return
            }

            let report = await cleanupNetsimUncancelled(binding.daemon)
            guard pendingNetsimCleanups[deviceID] == pending,
                  let current = ownedNetsimDaemons[deviceID],
                  current.sessionEpoch == binding.sessionEpoch,
                  current.daemon == binding.daemon else {
                return
            }
            lastNetsimCleanupReports[deviceID] = report
            ownedNetsimDaemons.removeValue(forKey: deviceID)
            applyPendingNetsimCleanupResult(
                report,
                deviceID: deviceID,
                pending: pending
            )
            return
        }

        do {
            let captureOutcome = await captureNetsimUncancelled(
                namespace: pending.namespace,
                expectedExecutable: pending.expectedExecutable
            )
            switch captureOutcome {
            case .success(let daemon?):
                let report = await cleanupNetsimUncancelled(daemon)
                guard pendingNetsimCleanups[deviceID] == pending else { return }
                lastNetsimCleanupReports[deviceID] = report
                applyPendingNetsimCleanupResult(
                    report,
                    deviceID: deviceID,
                    pending: pending
                )
                return
            case .success(nil):
                break
            case .failure(let error):
                throw error
            }

            // `capture` validated the exact 0700 namespace and observed that
            // its exact ini is absent. Only a capture that already proved its
            // recorded PID was gone may complete on this path; a foreign or
            // ambiguous PID must continue to fail closed.
            guard pending.canReconcileAbsentRecord,
                  let pid = pending.recordedPID,
                  await isRecordedNetsimProcessGone(pid) else {
                if lastNetsimCleanupErrors[deviceID] == nil {
                    lastNetsimCleanupErrors[deviceID] = pending.message
                }
                return
            }
            guard pendingNetsimCleanups[deviceID] == pending else { return }
            pendingNetsimCleanups.removeValue(forKey: deviceID)
            lastNetsimCleanupErrors.removeValue(forKey: deviceID)
            removeNetsimCleanupDiagnostic(for: deviceID)
        } catch {
            guard pendingNetsimCleanups[deviceID] == pending else { return }
            let message = "capture: \(error.localizedDescription)"
            pendingNetsimCleanups[deviceID] = pending.with(message: message)
            lastNetsimCleanupErrors[deviceID] = message
            writeNetsimCleanupDiagnostic(for: deviceID)
        }
    }

    private func applyPendingNetsimCleanupResult(
        _ report: OwnedNetsimDaemon.CleanupReport,
        deviceID: UUID,
        pending: PendingNetsimCleanup
    ) {
        guard pendingNetsimCleanups[deviceID] == pending else { return }
        if report.error == nil, report.processGone, report.iniRemoved {
            pendingNetsimCleanups.removeValue(forKey: deviceID)
            lastNetsimCleanupErrors.removeValue(forKey: deviceID)
            removeNetsimCleanupDiagnostic(for: deviceID)
            return
        }
        let message = report.error ??
            "netsimd cleanup proof incomplete (process_gone=\(report.processGone), ini_removed=\(report.iniRemoved), forced=\(report.forced))"
        pendingNetsimCleanups[deviceID] = pending.with(message: message)
        lastNetsimCleanupErrors[deviceID] = message
        writeNetsimCleanupDiagnostic(for: deviceID)
    }

    private func captureOwnedNetsimDaemon(
        session: RuntimeSession,
        namespace: URL,
        sdk: SDKInstallation
    ) async {
        guard ownsSessionLifecycleOperation(session) else { return }

        // A duplicate callback for this exact epoch must preserve the first
        // valid capture. Removing it before an asynchronous recapture could
        // lose the only signal target after netsimd has already disappeared.
        if let existing = ownedNetsimDaemons[session.deviceID] {
            if existing.sessionEpoch == session.epoch {
                return
            }
            // A binding from another epoch is never a safe target for this
            // session. Keep it intact for the owner that captured it and fail
            // closed rather than replacing it with a cross-epoch binding.
            lastNetsimCleanupErrors[session.deviceID] =
                "refusing to replace a private netsimd binding from another session epoch"
            return
        }
        let expectedExecutable = netsimExecutable(for: sdk)
        do {
            let daemon: OwnedNetsimDaemon
            switch await captureNetsimUncancelled(
                namespace: namespace,
                expectedExecutable: expectedExecutable
            ) {
            case .success(let captured):
                guard let captured else { return }
                daemon = captured
            case .failure(let error):
                throw error
            }
            guard ownsSessionLifecycleOperation(session),
                  ownedNetsimDaemons[session.deviceID] == nil,
                  pendingNetsimCleanups[session.deviceID] == nil ||
                    pendingNetsimCleanups[session.deviceID]?.sessionEpoch == session.epoch else {
                if let existing = pendingNetsimCleanups[session.deviceID],
                   existing.sessionEpoch != session.epoch {
                    lastNetsimCleanupErrors[session.deviceID] =
                        "refusing to replace a pending private netsimd cleanup from another session epoch"
                }
                return
            }
            ownedNetsimDaemons[session.deviceID] = OwnedNetsimBinding(
                sessionEpoch: session.epoch,
                expectedExecutable: expectedExecutable,
                daemon: daemon
            )
            pendingNetsimCleanups[session.deviceID] = PendingNetsimCleanup(
                sessionEpoch: session.epoch,
                namespace: daemon.namespaceURL,
                expectedExecutable: expectedExecutable,
                recordedPID: daemon.pid,
                canReconcileAbsentRecord: true,
                message: "netsimd cleanup is pending for session epoch \(session.epoch.uuidString)"
            )
            lastNetsimCleanupErrors.removeValue(forKey: session.deviceID)
            writeNetsimCleanupDiagnostic(for: session.deviceID)
        } catch {
            guard ownsSessionLifecycleOperation(session) else { return }
            // Preserve a binding if a duplicate capture became visible while
            // the bounded ownership scan was in flight.
            if let existing = ownedNetsimDaemons[session.deviceID],
               existing.sessionEpoch == session.epoch {
                return
            }
            if let existing = pendingNetsimCleanups[session.deviceID],
               existing.sessionEpoch != session.epoch {
                lastNetsimCleanupErrors[session.deviceID] =
                    "refusing to replace a pending private netsimd cleanup from another session epoch"
                return
            }
            let captureMessage = "capture: \(error.localizedDescription)"
            let recordedPID: Int32?
            let canReconcileAbsentRecord: Bool
            if case let OwnedNetsimDaemon.CaptureError.invalidProcess(pid, reason) = error {
                recordedPID = pid
                canReconcileAbsentRecord = reason.contains("no longer running")
            } else {
                recordedPID = nil
                canReconcileAbsentRecord = false
            }
            pendingNetsimCleanups[session.deviceID] = PendingNetsimCleanup(
                sessionEpoch: session.epoch,
                namespace: namespace.standardizedFileURL,
                expectedExecutable: expectedExecutable,
                recordedPID: recordedPID,
                canReconcileAbsentRecord: canReconcileAbsentRecord,
                message: captureMessage
            )
            lastNetsimCleanupErrors[session.deviceID] = captureMessage
            writeNetsimCleanupDiagnostic(for: session.deviceID)
        }
    }

    private func cleanupOwnedNetsimDaemon(for session: RuntimeSession) async {
        guard let binding = ownedNetsimDaemons[session.deviceID] else { return }
        guard binding.sessionEpoch == session.epoch else {
            // A late callback must not clean a daemon captured by another
            // launch for this device.
            return
        }
        if let pending = pendingNetsimCleanups[session.deviceID] {
            guard pending.sessionEpoch == binding.sessionEpoch,
                  pending.namespace.standardizedFileURL.path == binding.daemon.namespaceURL.standardizedFileURL.path,
                  pending.expectedExecutable.standardizedFileURL.path == binding.expectedExecutable.standardizedFileURL.path else {
                lastNetsimCleanupErrors[session.deviceID] =
                    "refusing to reconcile a private netsimd cleanup from another session epoch"
                return
            }
        }
        guard ownsSessionLifecycleOperation(session) else { return }
        let report = await cleanupNetsimUncancelled(binding.daemon)
        // `cleanup()` performs bounded process/file checks off the actor. Do
        // not publish its report or remove the binding if the session record
        // changed while that work was in flight.
        guard ownsSessionLifecycleOperation(session),
              let currentBinding = ownedNetsimDaemons[session.deviceID],
              currentBinding.sessionEpoch == binding.sessionEpoch,
              currentBinding.daemon == binding.daemon else {
            return
        }
        lastNetsimCleanupReports[session.deviceID] = report
        let pending = pendingNetsimCleanups[session.deviceID] ?? PendingNetsimCleanup(
            sessionEpoch: session.epoch,
            namespace: binding.daemon.namespaceURL,
            expectedExecutable: binding.expectedExecutable,
            recordedPID: binding.daemon.pid,
            canReconcileAbsentRecord: true,
            message: "netsimd cleanup is pending for session epoch \(session.epoch.uuidString)"
        )
        if pendingNetsimCleanups[session.deviceID] == nil {
            pendingNetsimCleanups[session.deviceID] = pending
        }
        ownedNetsimDaemons.removeValue(forKey: session.deviceID)
        applyPendingNetsimCleanupResult(
            report,
            deviceID: session.deviceID,
            pending: pending
        )
    }

    private func handleProcessExit(
        deviceID: UUID,
        session: RuntimeSession,
        process: RunningProcess,
        result: ProcessResult,
        sdk: SDKInstallation,
        logURL: URL
    ) async {
        // A monitor for an older epoch can finish after snapshot restore or a
        // replacement launch. Require the exact RunningProcess before
        // touching ADB, metadata, or leases. A snapshot load may rotate the
        // session epoch while retaining this process; in that case use the
        // currently published epoch for cleanup rather than abandoning it.
        guard let currentSession = activeSessions[deviceID],
              currentSession.processID == session.processID,
              let currentProcess = preparedDevices[deviceID]?.process,
              currentProcess === process else { return }
        let operation = SessionLifecycleOperation.handlingProcessExit(currentSession.epoch)
        guard beginSessionLifecycleOperation(operation, session: currentSession, process: process) else {
            // An explicit stop owns this epoch already. It captured the
            // daemon before asking QEMU to exit and will publish the one
            // authoritative cleanup report when its await resumes.
            return
        }
        defer { endSessionLifecycleOperation(operation, session: currentSession) }
        recordProcessTermination(
            deviceID: deviceID,
            sessionEpoch: currentSession.epoch,
            process: process,
            result: result
        )
        writeLog(result, to: logURL)
        if let prepared = preparedDevices[deviceID] {
            // QEMU has already exited on this path, but netsimd may still be
            // alive. The session/namespace fence remains valid until this
            // exact monitor callback completes.
            await captureOwnedNetsimDaemon(
                session: currentSession,
                namespace: prepared.privateValidationTemporaryDirectory,
                sdk: sdk
            )
            guard ownsSessionLifecycleOperation(currentSession, process: process) else { return }
            await cleanupOwnedNetsimDaemon(for: currentSession)
            guard ownsSessionLifecycleOperation(currentSession, process: process) else { return }
            await stopADBServer(
                sdk: sdk,
                port: prepared.adbServerPort,
                environment: environment(for: prepared, sdk: sdk)
            )
            guard ownsSessionLifecycleOperation(currentSession, process: process) else { return }
            _ = removeSessionMetadataIfMatches(session: currentSession, prepared: prepared)
        }
        guard ownsSessionLifecycleOperation(currentSession, process: process) else { return }
        preparedDevices[deviceID]?.process = nil
        preparedDevices[deviceID]?.processOwnership = nil
        preparedDevices[deviceID]?.launchLease?.release()
        preparedDevices[deviceID]?.launchLease = nil
        activeSessions.removeValue(forKey: deviceID)
        lingeringSessions.removeAll { $0.deviceID == deviceID }
    }

    private func writeLog(_ result: ProcessResult, to url: URL) {
        var data = Data()
        data.append(result.stdout)
        if !result.stderr.isEmpty {
            if !data.isEmpty { data.append(contentsOf: "\n--- stderr ---\n".data(using: .utf8)!) }
            data.append(result.stderr)
        }
        try? data.write(to: url, options: [.atomic])
    }

    /// Publish a process result only together with the observation produced by
    /// `RunningProcess` after its termination handler fired. Keeping the
    /// legacy status dictionary populated preserves existing diagnostics and
    /// callers while the structured observation carries the lifecycle mode.
    private func recordProcessTermination(
        deviceID: UUID,
        sessionEpoch: UUID,
        process: RunningProcess,
        result: ProcessResult
    ) {
        lastProcessExitStatuses[deviceID] = result.status
        guard let observation = process.terminationObservation,
              observation.waitedForExit,
              observation.status == result.status else {
            lastProcessTerminationObservations.removeValue(forKey: deviceID)
            return
        }
        guard observation.processID == process.processID else {
            lastProcessTerminationObservations.removeValue(forKey: deviceID)
            return
        }
        lastProcessTerminationObservations[deviceID] = RuntimeProcessTerminationObservation(
            sessionEpoch: sessionEpoch,
            observation: observation
        )
    }

    private func allocatePorts() throws -> (console: Int, grpc: Int, adbServer: Int) {
        for console in stride(from: 5554, through: 65000, by: 2) {
            guard portIsAvailable(console), portIsAvailable(console + 1) else { continue }
            guard let grpc = stride(from: 8554, through: 65000, by: 1).first(where: portIsAvailable), grpc != console, grpc != console + 1 else { continue }
            guard let adbServer = stride(from: 5038, through: 65000, by: 1).first(where: {
                $0 != console && $0 != console + 1 && $0 != grpc && portIsAvailable($0)
            }) else { continue }
            return (console, grpc, adbServer)
        }
        throw OrbitError.message("No free localhost ports for Android emulator")
    }

    private func acquireAVDLaunchLease(
        avdHome: URL,
        runtimeDirectory: URL,
        avdName: String
    ) throws -> AVDLaunchLease {
        let expectedRoot = baseDirectory
            .appendingPathComponent("instances", isDirectory: true)
            .standardizedFileURL
            .path + "/"
        let normalizedHome = avdHome.standardizedFileURL
        guard normalizedHome.path.hasPrefix(expectedRoot) else {
            throw OrbitError.message("Refusing an Android AVD home outside MeoMeoPlayer runtime data")
        }
        let normalizedRuntime = runtimeDirectory.standardizedFileURL
        guard normalizedRuntime.path.hasPrefix(expectedRoot) else {
            throw OrbitError.message("Refusing an Android runtime lease outside MeoMeoPlayer runtime data")
        }
        let lockURL = normalizedRuntime.appendingPathComponent("avd-\(avdName).launch.lock")
        return try AVDLaunchLease(url: lockURL)
    }

    private func acquirePortAllocationLock() throws -> Int32 {
        let lockURL = baseDirectory.appendingPathComponent("ports.lock", isDirectory: false)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
#if canImport(Darwin)
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw OrbitError.message("Could not open the MeoMeoPlayer port reservation lock.")
        }
        guard flock(descriptor, LOCK_EX) == 0 else {
            close(descriptor)
            throw OrbitError.message("Could not reserve localhost ports for this Android instance.")
        }
        return descriptor
#else
        return -1
#endif
    }

    private func releasePortAllocationLock(_ descriptor: Int32) {
#if canImport(Darwin)
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
#else
        _ = descriptor
#endif
    }

    private func portIsAvailable(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
#if canImport(Darwin)
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
#else
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM), 0)
#endif
        guard descriptor >= 0 else { return false }
        defer {
#if canImport(Darwin)
            _ = Darwin.close(descriptor)
#else
            _ = close(descriptor)
#endif
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rawPointer in
#if canImport(Darwin)
                Darwin.bind(descriptor, rawPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
#else
                bind(descriptor, rawPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
#endif
            }
        }
        return bound == 0
    }

    private func writeAtomically(_ string: String, to url: URL) throws {
        guard let data = string.data(using: .utf8) else {
            throw OrbitError.message("Could not encode AVD configuration")
        }
        try data.write(to: url, options: [.atomic])
    }

    private func apiDirectoryName(for image: AndroidSystemImage) -> String {
        let components = image.directory.pathComponents
        if let component = components.reversed().dropFirst(2).first, component.hasPrefix("android-") {
            return String(component.dropFirst("android-".count))
        }
        return String(image.apiLevel)
    }

    private func relativePath(_ url: URL, from root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == rootPath { return "." }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    nonisolated static func parseSnapshotNames(_ text: String) -> [String] {
        var names: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let columns = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let first = columns.first else { continue }
            let lower = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard lower != "ok", !lower.hasPrefix("ko"), !lower.hasPrefix("list of"),
                  !lower.hasPrefix("there is"), first != "ID", first != "Name" else { continue }
            let candidate: String
            if first == "--" || Int(first) != nil {
                guard columns.count > 1 else { continue }
                candidate = columns[1]
            } else { candidate = first }
            guard candidate.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else { continue }
            if !names.contains(candidate) { names.append(candidate) }
        }
        return names
    }

    private func validateSnapshotName(_ name: String) throws {
        guard !name.isEmpty, name.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else {
            throw OrbitError.message("Invalid snapshot name")
        }
    }
}
