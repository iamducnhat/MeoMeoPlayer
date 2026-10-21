import Foundation

/// The identity of the running guest session used to fence process and memory
/// handles. `sessionEpoch` is host-owned and must advance on every start,
/// restore, or reattach. A guest boot id alone is not sufficient after a
/// snapshot restore.
public struct MemorySessionFence: Codable, Equatable, Hashable, Sendable {
    public let instanceID: UUID
    /// This is the exact host `RuntimeSession.epoch` UUID. It must not be
    /// converted to an integer or hashed: doing so could let two host sessions
    /// compare equal after a restore.
    public let sessionEpoch: UUID
    /// The value reported by `/proc/sys/kernel/random/boot_id` in the guest.
    /// It is kept as text because a development guest can expose a non-UUID
    /// value while still providing a useful reboot fence.
    public let bootID: String?
    public let configRevision: Int

    public init(
        instanceID: UUID,
        sessionEpoch: UUID,
        bootID: String? = nil,
        configRevision: Int = 1
    ) {
        self.instanceID = instanceID
        self.sessionEpoch = sessionEpoch
        self.bootID = bootID
        self.configRevision = configRevision
    }

    /// Bridges the canonical runtime session without deriving a second epoch
    /// representation. The runtime config revision starts at one unless the
    /// caller has a newer acknowledged revision.
    public init(
        runtimeSession: RuntimeSession,
        bootID: String?,
        configRevision: Int = 1
    ) {
        self.init(
            instanceID: runtimeSession.deviceID,
            sessionEpoch: runtimeSession.epoch,
            bootID: bootID,
            configRevision: configRevision
        )
    }

    /// Label-compatible spelling for callers that already use `session` for a
    /// `RuntimeSession` value.
    public init(
        session: RuntimeSession,
        bootID: String?,
        configRevision: Int = 1
    ) {
        self.init(runtimeSession: session, bootID: bootID, configRevision: configRevision)
    }
}

/// A process identity is deliberately stronger than a PID. Linux reuses PIDs,
/// so callers must retain `startTimeTicks` and the session fence when polling
/// or reading a process later.
public struct MemoryProcess: Identifiable, Codable, Equatable, Sendable {
    public var id: Int32 { pid }

    public let pid: Int32
    public let startTimeTicks: UInt64
    public let uid: UInt32?
    public let packageName: String?
    public let commandLine: String?
    public let state: String?
    public let session: MemorySessionFence
    /// Increments whenever the owning reader refreshes `/proc/<pid>/maps`.
    public let mapsGeneration: UInt64

    public init(
        pid: Int32,
        startTimeTicks: UInt64,
        uid: UInt32? = nil,
        packageName: String? = nil,
        commandLine: String? = nil,
        state: String? = nil,
        session: MemorySessionFence,
        mapsGeneration: UInt64 = 0
    ) {
        self.pid = pid
        self.startTimeTicks = startTimeTicks
        self.uid = uid
        self.packageName = packageName
        self.commandLine = commandLine
        self.state = state
        self.session = session
        self.mapsGeneration = mapsGeneration
    }

    /// Returns the same process identity after the caller has attached a
    /// `/proc/<pid>/maps` snapshot generation to it.
    public func withMapsGeneration(_ generation: UInt64) -> MemoryProcess {
        MemoryProcess(
            pid: pid,
            startTimeTicks: startTimeTicks,
            uid: uid,
            packageName: packageName,
            commandLine: commandLine,
            state: state,
            session: session,
            mapsGeneration: generation
        )
    }

    /// Parses one Linux `/proc/<pid>/stat` record. The process name can contain
    /// spaces and `)` characters, so parsing uses the final closing parenthesis
    /// before the state field instead of naïvely splitting the whole line.
    public static func parseProcStat(
        _ text: String,
        session: MemorySessionFence,
        uid: UInt32? = nil,
        packageName: String? = nil,
        commandLine: String? = nil,
        mapsGeneration: UInt64 = 0
    ) throws -> MemoryProcess {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstSpace = line.firstIndex(of: " ") else {
            throw MemoryParsingError.malformedProcStat
        }

        let pidText = String(line[..<firstSpace])
        guard let pid = Int32(pidText), pid > 0 else {
            throw MemoryParsingError.invalidPID
        }

        guard let closeParen = line.lastIndex(of: ")") else {
            throw MemoryParsingError.malformedProcStat
        }
        let fieldsStart = line.index(after: closeParen)
        let fields = line[fieldsStart...]
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
        // After the comm field, field 3 is at index 0 and field 22
        // (starttime) is therefore index 19.
        guard fields.count > 19 else {
            throw MemoryParsingError.malformedProcStat
        }
        let state = String(fields[0])
        guard let startTime = UInt64(fields[19]) else {
            throw MemoryParsingError.malformedProcStat
        }

        return MemoryProcess(
            pid: pid,
            startTimeTicks: startTime,
            uid: uid,
            packageName: packageName,
            commandLine: commandLine,
            state: state,
            session: session,
            mapsGeneration: mapsGeneration
        )
    }
}

/// A single `/proc/<pid>/maps` virtual memory area.
public struct MemoryRegion: Codable, Equatable, Sendable {
    public let startAddress: UInt64
    public let endAddress: UInt64
    /// Linux maps permissions, normally four characters such as `r-xp`.
    public let permissions: String
    public let fileOffset: UInt64
    /// The device is retained verbatim because kernels may format major/minor
    /// values differently. It is useful for diagnostics and stable display.
    public let device: String
    public let inode: UInt64
    public let pathname: String?
    public let mapsGeneration: UInt64

    public var byteCount: UInt64 { endAddress - startAddress }
    public var isReadable: Bool { permissions.first == "r" }
    public var isWritable: Bool { permissions.dropFirst().first == "w" }
    public var isExecutable: Bool { permissions.dropFirst(2).first == "x" }

    public init(
        startAddress: UInt64,
        endAddress: UInt64,
        permissions: String,
        fileOffset: UInt64,
        device: String,
        inode: UInt64,
        pathname: String? = nil,
        mapsGeneration: UInt64 = 0
    ) throws {
        guard endAddress > startAddress else {
            throw MemoryParsingError.invalidRegionRange
        }
        guard permissions.count == 4 else {
            throw MemoryParsingError.invalidPermissions
        }
        self.startAddress = startAddress
        self.endAddress = endAddress
        self.permissions = permissions
        self.fileOffset = fileOffset
        self.device = device
        self.inode = inode
        self.pathname = pathname
        self.mapsGeneration = mapsGeneration
    }

    /// Parses the Linux `/proc/<pid>/maps` text format. The optional pathname
    /// is kept as one field, including spaces, so mapped file names and labels
    /// such as `[anon:dalvik-main space]` remain inspectable.
    public static func parseMaps(
        _ text: String,
        mapsGeneration: UInt64 = 0
    ) throws -> [MemoryRegion] {
        var regions: [MemoryRegion] = []
        for (offset, rawLine) in text.split(whereSeparator: \.isNewline).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let fields = line.split(
                maxSplits: 5,
                omittingEmptySubsequences: true,
                whereSeparator: { $0 == " " || $0 == "\t" }
            )
            guard fields.count >= 5 else {
                throw MemoryParsingError.malformedMapsLine(lineNumber: offset + 1)
            }

            let addressParts = fields[0].split(separator: "-", omittingEmptySubsequences: false)
            guard addressParts.count == 2,
                  let start = UInt64(addressParts[0], radix: 16),
                  let end = UInt64(addressParts[1], radix: 16) else {
                throw MemoryParsingError.malformedMapsLine(lineNumber: offset + 1)
            }
            let permissions = String(fields[1])
            guard let fileOffset = UInt64(fields[2], radix: 16),
                  let inode = UInt64(fields[4]) else {
                throw MemoryParsingError.malformedMapsLine(lineNumber: offset + 1)
            }

            let pathname = fields.count == 6 ? String(fields[5]) : nil
            do {
                regions.append(try MemoryRegion(
                    startAddress: start,
                    endAddress: end,
                    permissions: permissions,
                    fileOffset: fileOffset,
                    device: String(fields[3]),
                    inode: inode,
                    pathname: pathname,
                    mapsGeneration: mapsGeneration
                ))
            } catch {
                throw MemoryParsingError.malformedMapsLine(lineNumber: offset + 1)
            }
        }
        return regions
    }
}

public enum MemoryReadStatus: String, Codable, Sendable {
    case complete
    case partial
    case failed
}

public enum MemoryReadConsistency: String, Codable, Sendable {
    /// The process identity, boot fence, and maps generation were checked by
    /// the reader before issuing the bounded read.
    case fenced
    /// The caller explicitly requested a best-effort result.
    case bestEffort
}

public enum MemoryReadErrorCode: String, Codable, Sendable {
    case invalidRange
    case sessionChanged
    case processChanged
    case mappingChanged
    case permissionDenied
    case unmapped
    case transport
    case outputLimit
    case partial
}

/// A bounded, read-only process-memory result. The data is always limited to
/// `maxBytes`; a short result is represented explicitly rather than padded.
public struct MemoryRead: Codable, Equatable, Sendable {
    public static let maxBytes = 1_048_576

    public let session: MemorySessionFence
    public let process: MemoryProcess
    public let address: UInt64
    public let requestedBytes: Int
    public let data: Data
    public let status: MemoryReadStatus
    public let consistency: MemoryReadConsistency
    public let errorCode: MemoryReadErrorCode?

    public var returnedBytes: Int { data.count }

    public init(
        session: MemorySessionFence,
        process: MemoryProcess,
        address: UInt64,
        requestedBytes: Int,
        data: Data,
        status: MemoryReadStatus? = nil,
        consistency: MemoryReadConsistency = .fenced,
        errorCode: MemoryReadErrorCode? = nil
    ) throws {
        guard process.session == session,
              requestedBytes >= 0,
              requestedBytes <= Self.maxBytes,
              data.count <= requestedBytes else {
            throw MemoryReadValidationError.invalidResult
        }
        let requestedUInt64 = UInt64(requestedBytes)
        guard address <= UInt64.max - requestedUInt64 else {
            throw MemoryReadValidationError.invalidResult
        }
        let derivedStatus: MemoryReadStatus
        if let status {
            derivedStatus = status
        } else if errorCode != nil {
            derivedStatus = data.isEmpty ? .failed : .partial
        } else if data.count == requestedBytes {
            derivedStatus = .complete
        } else {
            derivedStatus = .partial
        }
        if derivedStatus == .complete && data.count != requestedBytes {
            throw MemoryReadValidationError.invalidResult
        }
        self.session = session
        self.process = process
        self.address = address
        self.requestedBytes = requestedBytes
        self.data = data
        self.status = derivedStatus
        self.consistency = consistency
        self.errorCode = errorCode
    }
}

public enum MemoryParsingError: LocalizedError, Equatable, Sendable {
    case invalidPID
    case malformedProcStat
    case malformedMapsLine(lineNumber: Int)
    case invalidRegionRange
    case invalidPermissions

    public var errorDescription: String? {
        switch self {
        case .invalidPID: return "The /proc stat record has an invalid PID."
        case .malformedProcStat: return "The /proc stat record is incomplete or malformed."
        case .malformedMapsLine(let line): return "The /proc maps record is malformed at line \(line)."
        case .invalidRegionRange: return "The memory region end address must be greater than its start address."
        case .invalidPermissions: return "The memory region permissions must contain four characters."
        }
    }
}

public enum MemoryReadValidationError: LocalizedError, Equatable, Sendable {
    case invalidResult

    public var errorDescription: String? {
        "The memory read result violates its session, range, or size fence."
    }
}
