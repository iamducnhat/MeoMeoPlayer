import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct NativeResourceLimits: Codable, Equatable, Sendable {
    public let cpuCount: Int
    public let memoryMiB: Int

    public init(cpuCount: Int, memoryMiB: Int) throws {
        let hostCPUs = max(1, ProcessInfo.processInfo.activeProcessorCount)
        guard (1...hostCPUs).contains(cpuCount) else {
            throw NativeLaunchError.invalidCPUCount(requested: cpuCount, host: hostCPUs)
        }
        guard (256...65_536).contains(memoryMiB) else {
            throw NativeLaunchError.invalidMemoryMiB(memoryMiB)
        }
        let hostMemoryMiB = ProcessInfo.processInfo.physicalMemory / (1024 * 1024)
        if hostMemoryMiB > 0, UInt64(memoryMiB) > hostMemoryMiB {
            throw NativeLaunchError.memoryExceedsHost(requestedMiB: memoryMiB, hostMiB: hostMemoryMiB)
        }
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
    }
}

public struct NativePhysicalMemoryRange: Codable, Equatable, Sendable {
    public let startAddress: UInt64
    public let length: UInt64

    public init(startAddress: UInt64, length: UInt64) throws {
        guard length > 0, startAddress <= UInt64.max - length else {
            throw NativeLaunchError.invalidPhysicalMemoryRange
        }
        self.startAddress = startAddress
        self.length = length
    }

    public var endAddress: UInt64 { startAddress + length }

    public func contains(start: UInt64, length: UInt64) -> Bool {
        guard length > 0,
              start >= startAddress,
              start <= UInt64.max - length else { return false }
        let requestedEnd = start + length
        return requestedEnd <= endAddress
    }
}

public enum NativeLaunchError: Error, LocalizedError, Sendable {
    case invalidCPUCount(requested: Int, host: Int)
    case invalidMemoryMiB(Int)
    case memoryExceedsHost(requestedMiB: Int, hostMiB: UInt64)
    case invalidPhysicalMemoryRange
    case runtimeDirectoryUnavailable(URL)
    case socketPathTooLong(URL, maximumBytes: Int)
    case runtimePathEscapesBase(URL)
    case missingKernel

    public var errorDescription: String? {
        switch self {
        case .invalidCPUCount(let requested, let host):
            return "Native CPU count must be between 1 and \(host) (got \(requested))."
        case .invalidMemoryMiB(let value):
            return "Native memory must be between 256 MiB and 65,536 MiB (got \(value))."
        case .memoryExceedsHost(let requested, let host):
            return "Native memory request \(requested) MiB exceeds host memory \(host) MiB."
        case .invalidPhysicalMemoryRange:
            return "Native physical memory range is empty or overflows."
        case .runtimeDirectoryUnavailable(let url):
            return "Could not create the private native runtime directory: \(url.path)."
        case .socketPathTooLong(let url, let maximum):
            return "QMP Unix socket path is \(url.path.utf8.count) bytes; maximum is \(maximum)."
        case .runtimePathEscapesBase(let url):
            return "Native runtime directory escaped its requested base: \(url.path)."
        case .missingKernel:
            return "A native launch plan needs a verified kernel artifact."
        }
    }
}

/// A fully materialized QEMU command for one native session.  The plan is
/// intentionally generic: it can boot a bare-metal or Linux bring-up image,
/// while the manifest's `kind`, maturity, and evidence remain explicit.
public struct NativeLaunchPlan: Equatable, Sendable {
    public static let unixSocketMaximumBytes = 104

    public let epoch: UUID
    public let limits: NativeResourceLimits
    public let runtimeDirectory: URL
    public let qmpSocket: URL
    public let serialLog: URL
    public let executable: URL
    public let arguments: [String]
    public let startPaused: Bool
    public let artifact: NativeArtifactValidationReport
    public let approvedPhysicalMemory: [NativePhysicalMemoryRange]

    public static func make(
        manifest: NativeArtifactManifest,
        artifactRoot: URL,
        cpuCount: Int,
        memoryMiB: Int,
        runtimeBaseDirectory: URL? = nil,
        epoch: UUID = UUID(),
        startPaused: Bool = false
    ) throws -> NativeLaunchPlan {
        let artifact = try manifest.validate(at: artifactRoot)
        let limits = try NativeResourceLimits(cpuCount: cpuCount, memoryMiB: memoryMiB)
        guard artifact.kernel != nil else {
            throw NativeLaunchError.missingKernel
        }

        let base = (runtimeBaseDirectory ?? FileManager.default.temporaryDirectory)
            .standardizedFileURL
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: base.path, isDirectory: &isDirectory) {
            do {
                try fm.createDirectory(at: base, withIntermediateDirectories: true)
            } catch {
                throw NativeLaunchError.runtimeDirectoryUnavailable(base)
            }
        }
        var verifiedDirectory: ObjCBool = false
        guard fm.fileExists(atPath: base.path, isDirectory: &verifiedDirectory), verifiedDirectory.boolValue else {
            throw NativeLaunchError.runtimeDirectoryUnavailable(base)
        }

        // Keep the names short because macOS sockaddr_un has a 104-byte path
        // limit.  The full UUID still fences the session; the directory name
        // is only a transport location.
        let sessionName = "mmp-" + String(epoch.uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
        let runtime = base.appendingPathComponent(sessionName, isDirectory: true)
            .standardizedFileURL
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard runtime.path.hasPrefix(basePrefix) else {
            throw NativeLaunchError.runtimePathEscapesBase(runtime)
        }
        // mkdir is exclusive: never reuse, chmod or remove an existing
        // session directory, even when the caller supplies the same epoch.
        guard mkdir(runtime.path, 0o700) == 0 else {
            throw NativeLaunchError.runtimeDirectoryUnavailable(runtime)
        }

        let qmp = runtime.appendingPathComponent("q.sock", isDirectory: false)
        let serial = runtime.appendingPathComponent("serial.log", isDirectory: false)
        guard qmp.path.utf8.count < Self.unixSocketMaximumBytes else {
            try? fm.removeItem(at: runtime)
            throw NativeLaunchError.socketPathTooLong(qmp, maximumBytes: Self.unixSocketMaximumBytes - 1)
        }

        var args: [String] = [
            "-machine", "virt,gic-version=3",
            "-accel", "hvf",
            "-cpu", "host",
            "-smp", String(limits.cpuCount),
            "-m", "\(limits.memoryMiB)M",
            "-nodefaults",
            "-display", "none",
            "-qmp", "unix:\(qmp.path),server=on,wait=off",
            "-serial", "file:\(serial.path)",
            "-kernel", artifact.kernel!.path
        ]
        if startPaused {
            args.append("-S")
        }
        if let initrd = artifact.initrd {
            args += ["-initrd", initrd.path]
        }
        for (index, disk) in artifact.disks.enumerated() {
            args += [
                "-drive",
                "file=\(disk.url.path),if=none,format=\(disk.format.rawValue),readonly=on,id=drive\(index)",
                "-device",
                "virtio-blk-pci,drive=drive\(index)"
            ]
        }

        let ramLength = UInt64(limits.memoryMiB) * 1024 * 1024
        // The ARM `virt` board places guest RAM at 0x4000_0000.  Keeping this
        // base explicit prevents a physical read from accidentally targeting
        // the board's MMIO region.
        let ram = try NativePhysicalMemoryRange(startAddress: 0x4000_0000, length: ramLength)
        return NativeLaunchPlan(
            epoch: epoch,
            limits: limits,
            runtimeDirectory: runtime,
            qmpSocket: qmp,
            serialLog: serial,
            executable: artifact.engine,
            arguments: args,
            startPaused: startPaused,
            artifact: artifact,
            approvedPhysicalMemory: [ram]
        )
    }

    private init(
        epoch: UUID,
        limits: NativeResourceLimits,
        runtimeDirectory: URL,
        qmpSocket: URL,
        serialLog: URL,
        executable: URL,
        arguments: [String],
        startPaused: Bool,
        artifact: NativeArtifactValidationReport,
        approvedPhysicalMemory: [NativePhysicalMemoryRange]
    ) {
        self.epoch = epoch
        self.limits = limits
        self.runtimeDirectory = runtimeDirectory
        self.qmpSocket = qmpSocket
        self.serialLog = serialLog
        self.executable = executable
        self.arguments = arguments
        self.startPaused = startPaused
        self.artifact = artifact
        self.approvedPhysicalMemory = approvedPhysicalMemory
    }
}
