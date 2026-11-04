import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum NativeQMPArgument: Codable, Equatable, Sendable {
    case string(String)
    case unsignedInteger(UInt64)
    case integer(Int64)
    case boolean(Bool)

    fileprivate var jsonObject: Any {
        switch self {
        case .string(let value): return value
        case .unsignedInteger(let value): return NSNumber(value: value)
        case .integer(let value): return NSNumber(value: value)
        case .boolean(let value): return value
        }
    }

    private enum CodingKeys: String, CodingKey { case type, value }
    private enum Kind: String, Codable { case string, unsignedInteger, integer, boolean }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .string(let value):
            try container.encode(Kind.string, forKey: .type)
            try container.encode(value, forKey: .value)
        case .unsignedInteger(let value):
            try container.encode(Kind.unsignedInteger, forKey: .type)
            try container.encode(value, forKey: .value)
        case .integer(let value):
            try container.encode(Kind.integer, forKey: .type)
            try container.encode(value, forKey: .value)
        case .boolean(let value):
            try container.encode(Kind.boolean, forKey: .type)
            try container.encode(value, forKey: .value)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .type)
        switch kind {
        case .string: self = .string(try container.decode(String.self, forKey: .value))
        case .unsignedInteger: self = .unsignedInteger(try container.decode(UInt64.self, forKey: .value))
        case .integer: self = .integer(try container.decode(Int64.self, forKey: .value))
        case .boolean: self = .boolean(try container.decode(Bool.self, forKey: .value))
        }
    }
}

public struct NativeQMPEvent: Equatable, Sendable {
    public let name: String
    public let raw: Data

    public init(name: String, raw: Data) {
        self.name = name
        self.raw = raw
    }
}

public struct NativeQMPStatus: Equatable, Sendable {
    public let status: String
    public let running: Bool?
    public let raw: Data

    public init(status: String, running: Bool?, raw: Data) {
        self.status = status
        self.running = running
        self.raw = raw
    }
}

public enum NativeQMPError: Error, LocalizedError, Sendable {
    case invalidSocketPath(String)
    case socketCreationFailed(Int32)
    case connectionFailed(String)
    case closed
    case timedOut(operation: String, timeout: TimeInterval)
    case ioFailed(operation: String, code: Int32)
    case protocolError(String)
    case responseTooLarge(Int)
    case responseIDMissing
    case qmpError(className: String, description: String)
    case invalidStatus
    case memoryReadTooLarge(Int)
    case memoryRangeNotApproved(address: UInt64, length: Int)
    case memoryRangeOverflow
    case memoryFileMissing(URL)
    case memoryFileSizeMismatch(expected: Int, actual: Int)
    case memoryFileReadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSocketPath(let path): return "Invalid QMP Unix socket path: \(path)."
        case .socketCreationFailed(let code): return "Could not create QMP Unix socket (errno \(code))."
        case .connectionFailed(let message): return "Could not connect to QMP: \(message)."
        case .closed: return "QMP connection is closed."
        case .timedOut(let operation, let timeout): return "QMP \(operation) timed out after \(timeout)s."
        case .ioFailed(let operation, let code): return "QMP \(operation) failed (errno \(code))."
        case .protocolError(let message): return "Invalid QMP response: \(message)."
        case .responseTooLarge(let count): return "QMP response exceeded the 1 MiB limit (\(count) bytes)."
        case .responseIDMissing: return "QMP response did not contain a correlation id."
        case .qmpError(let cls, let description): return "QMP command failed [\(cls)]: \(description)."
        case .invalidStatus: return "QMP query-status returned no status string."
        case .memoryReadTooLarge(let length): return "Physical memory reads are limited to 1 MiB (requested \(length) bytes)."
        case .memoryRangeNotApproved(let address, let length): return "Physical memory range 0x\(String(address, radix: 16)) + \(length) is not approved."
        case .memoryRangeOverflow: return "Physical memory address range overflows."
        case .memoryFileMissing(let url): return "QEMU did not create the pmemsave output: \(url.path)."
        case .memoryFileSizeMismatch(let expected, let actual): return "pmemsave length mismatch: expected \(expected), got \(actual)."
        case .memoryFileReadFailed(let message): return "Could not read pmemsave output: \(message)."
        }
    }
}

private final class NativeQMPConnection: @unchecked Sendable {
    static let maximumResponseBytes = 1024 * 1024
    static let maximumSocketPathBytes = 104

    private let descriptor: Int32
    private let closeLock = NSLock()
    private var isShutdown = false
    private var isDescriptorClosed = false
    private var activeIO = 0
    private var buffered = Data()
    /// Offset through `buffered` up to which the newline search has already
    /// been performed. QMP messages are line-delimited; retaining this offset
    /// avoids rescanning a growing partial response on every socket read.
    private var bufferedScanOffset = 0

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        closeDescriptor()
    }

    static func connect(path: String, timeout: TimeInterval) throws -> NativeQMPConnection {
        let pathBytes = Array(path.utf8)
        guard !pathBytes.isEmpty, pathBytes.count < maximumSocketPathBytes else {
            throw NativeQMPError.invalidSocketPath(path)
        }

#if canImport(Darwin)
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
#else
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM), 0)
#endif
        guard descriptor >= 0 else {
#if canImport(Darwin)
            throw NativeQMPError.socketCreationFailed(errno)
#else
            throw NativeQMPError.socketCreationFailed(errno)
#endif
        }
        let connection = NativeQMPConnection(descriptor: descriptor)
        do {
            try connection.disableSIGPIPE()
            try connection.setNonBlocking()
            var address = sockaddr_un()
#if canImport(Darwin)
            address.sun_len = UInt8(min(Int(UInt8.max), pathBytes.count + 2))
#endif
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { bytes in
                bytes.initializeMemory(as: UInt8.self, repeating: 0)
                for (index, byte) in pathBytes.enumerated() where index < bytes.count - 1 {
                    bytes[index] = byte
                }
            }
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rawPointer in
#if canImport(Darwin)
                    Darwin.connect(descriptor, rawPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
#else
                    connect(descriptor, rawPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
#endif
                }
            }
            if result != 0 {
                guard errno == EINPROGRESS else {
                    throw NativeQMPError.connectionFailed(String(cString: strerror(errno)))
                }
                try connection.wait(
                    for: Int16(POLLOUT),
                    operation: "connect",
                    deadline: Date().addingTimeInterval(timeout)
                )
                var socketError: Int32 = 0
                var socketErrorLength = socklen_t(MemoryLayout<Int32>.size)
                let getsockoptResult = withUnsafeMutablePointer(to: &socketError) { pointer in
#if canImport(Darwin)
                    Darwin.getsockopt(descriptor, SOL_SOCKET, SO_ERROR, pointer, &socketErrorLength)
#else
                    getsockopt(descriptor, SOL_SOCKET, SO_ERROR, pointer, &socketErrorLength)
#endif
                }
                guard getsockoptResult == 0, socketError == 0 else {
                    throw NativeQMPError.connectionFailed(String(cString: strerror(socketError == 0 ? errno : socketError)))
                }
            }
            return connection
        } catch {
            connection.close()
            throw error
        }
    }

    func close() {
        closeLock.lock()
        guard !isShutdown else {
            closeLock.unlock()
            return
        }
        isShutdown = true
#if canImport(Darwin)
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
#else
        _ = shutdown(descriptor, Int32(SHUT_RDWR))
#endif
        if activeIO == 0 {
            closeDescriptorLocked()
        }
        closeLock.unlock()
    }

    private func closeDescriptor() {
        closeLock.lock()
        closeDescriptorLocked()
        closeLock.unlock()
    }

    private func closeDescriptorLocked() {
        guard !isDescriptorClosed else { return }
        isDescriptorClosed = true
#if canImport(Darwin)
        _ = Darwin.close(descriptor)
#else
        _ = close(descriptor)
#endif
    }

    private func beginIO() throws {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !isShutdown, !isDescriptorClosed else { throw NativeQMPError.closed }
        activeIO += 1
    }

    private func endIO() {
        closeLock.lock()
        activeIO = max(0, activeIO - 1)
        if isShutdown, activeIO == 0 {
            closeDescriptorLocked()
        }
        closeLock.unlock()
    }

    private func disableSIGPIPE() throws {
#if canImport(Darwin)
        var enabled: Int32 = 1
        let result = withUnsafePointer(to: &enabled) { pointer in
            Darwin.setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                pointer,
                socklen_t(MemoryLayout<Int32>.size)
            )
        }
        guard result == 0 else {
            throw NativeQMPError.ioFailed(operation: "setsockopt", code: errno)
        }
#endif
    }

    func write(_ data: Data, timeout: TimeInterval) throws {
        try write(data, deadline: Date().addingTimeInterval(timeout))
    }

    func write(_ data: Data, deadline: Date) throws {
        try beginIO()
        defer { endIO() }
        guard !data.isEmpty else { return }
        var offset = 0
        while offset < data.count {
            try wait(for: Int16(POLLOUT), operation: "write", deadline: deadline)
            let count: Int = data.withUnsafeBytes { bytes in
#if canImport(Darwin)
                Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), data.count - offset)
#else
                write(descriptor, bytes.baseAddress!.advanced(by: offset), data.count - offset)
#endif
            }
            if count > 0 {
                offset += count
            } else if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            } else if count == 0 {
                throw NativeQMPError.closed
            } else {
                throw NativeQMPError.ioFailed(operation: "write", code: errno)
            }
        }
    }

    func readLine(timeout: TimeInterval) throws -> Data {
        try readLine(deadline: Date().addingTimeInterval(timeout))
    }

    func readLine(deadline: Date) throws -> Data {
        try beginIO()
        defer { endIO() }
        while true {
            if let newline = firstNewline(in: buffered, from: bufferedScanOffset) {
                let line = Data(buffered[..<newline])
                buffered.removeSubrange(...newline)
                bufferedScanOffset = 0
                if line.count > Self.maximumResponseBytes {
                    throw NativeQMPError.responseTooLarge(line.count)
                }
                return line.last == 0x0d ? Data(line.dropLast()) : line
            }
            bufferedScanOffset = buffered.count
            if buffered.count > Self.maximumResponseBytes {
                throw NativeQMPError.responseTooLarge(buffered.count)
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw NativeQMPError.timedOut(operation: "read", timeout: 0)
            }
            try wait(for: Int16(POLLIN), operation: "read", deadline: deadline)
            var bytes = [UInt8](repeating: 0, count: 16 * 1024)
            let count: Int = bytes.withUnsafeMutableBytes { buffer in
#if canImport(Darwin)
                Darwin.read(descriptor, buffer.baseAddress!, buffer.count)
#else
                read(descriptor, buffer.baseAddress!, buffer.count)
#endif
            }
            if count > 0 {
                buffered.append(contentsOf: bytes.prefix(count))
            } else if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            } else if count == 0 {
                throw NativeQMPError.closed
            } else {
                throw NativeQMPError.ioFailed(operation: "read", code: errno)
            }
        }
    }

    /// Search only the bytes appended since the previous read. `Data.firstIndex`
    /// on the full buffer made a large unterminated QMP line increasingly
    /// expensive to parse; `memchr` keeps this bounded by the newly received
    /// chunk while preserving the response-size cap above.
    private func firstNewline(in data: Data, from offset: Int) -> Int? {
        guard offset >= 0, offset < data.count else { return nil }
        return data.withUnsafeBytes { rawBuffer -> Int? in
            guard let baseAddress = rawBuffer.baseAddress else { return nil }
            let searchAddress = baseAddress.advanced(by: offset)
            guard let newlineAddress = memchr(searchAddress, 0x0A, data.count - offset) else {
                return nil
            }
            let base = baseAddress.assumingMemoryBound(to: UInt8.self)
            let newline = newlineAddress.assumingMemoryBound(to: UInt8.self)
            return base.distance(to: UnsafePointer(newline))
        }
    }

    private func setNonBlocking() throws {
#if canImport(Darwin)
        let current = Darwin.fcntl(descriptor, F_GETFL, 0)
        let result = current >= 0 ? Darwin.fcntl(descriptor, F_SETFL, current | O_NONBLOCK) : -1
        let closeOnExec = Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC)
#else
        let current = fcntl(descriptor, F_GETFL, 0)
        let result = current >= 0 ? fcntl(descriptor, F_SETFL, current | O_NONBLOCK) : -1
        let closeOnExec = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
#endif
        guard current >= 0, result == 0, closeOnExec == 0 else {
            throw NativeQMPError.ioFailed(operation: "fcntl", code: errno)
        }
    }

    private func wait(for events: Int16, operation: String, deadline: Date) throws {
        let timeout = deadline.timeIntervalSinceNow
        guard timeout > 0 else {
            throw NativeQMPError.timedOut(operation: operation, timeout: 0)
        }
        let milliseconds = Int32(max(1, min(Double(Int32.max), timeout * 1000)))
        var pollDescriptor = pollfd(fd: descriptor, events: events, revents: 0)
#if canImport(Darwin)
        let result = Darwin.poll(&pollDescriptor, 1, milliseconds)
#else
        let result = poll(&pollDescriptor, 1, milliseconds)
#endif
        if result == 0 {
            throw NativeQMPError.timedOut(operation: operation, timeout: timeout)
        }
        if result < 0 {
            if errno == EINTR { return try wait(for: events, operation: operation, deadline: deadline) }
            throw NativeQMPError.ioFailed(operation: "poll", code: errno)
        }
        if pollDescriptor.revents & Int16(POLLNVAL) != 0 {
            throw NativeQMPError.closed
        }
        if pollDescriptor.revents & Int16(POLLERR | POLLHUP) != 0, pollDescriptor.revents & events == 0 {
            throw NativeQMPError.closed
        }
    }
}

/// A small, real QMP client.  Calls are serialized on a private dispatch
/// queue.  The reader consumes asynchronous event messages and correlates
/// replies by the numeric QMP id, so an event or an out-of-order reply cannot
/// be mistaken for the requested command.
public final class NativeQMPClient: @unchecked Sendable {
    private let connection: NativeQMPConnection
    private let queue = DispatchQueue(label: "dev.meomeoplayer.native-qmp")
    private var nextID: Int64 = 0
    private var pendingReplies: [Int64: Data] = [:]
    private var events: [NativeQMPEvent] = []

    public let socketPath: URL
    public let runtimeDirectory: URL

    private init(connection: NativeQMPConnection, socketPath: URL) {
        self.connection = connection
        self.socketPath = socketPath.standardizedFileURL
        self.runtimeDirectory = socketPath.deletingLastPathComponent()
            .standardizedFileURL
            .resolvingSymlinksInPath()
    }

    public static func connect(socketPath: URL, timeout: TimeInterval = 5) throws -> NativeQMPClient {
        guard timeout > 0, timeout.isFinite else {
            throw NativeQMPError.timedOut(operation: "connect", timeout: timeout)
        }
        let connection = try NativeQMPConnection.connect(path: socketPath.path, timeout: timeout)
        let client = NativeQMPClient(connection: connection, socketPath: socketPath)
        do {
            let greeting = try connection.readLine(timeout: timeout)
            try client.validateGreeting(greeting)
            _ = try client.executeInternal(command: "qmp_capabilities", arguments: [:], timeout: timeout)
            return client
        } catch {
            connection.close()
            throw error
        }
    }

    public func close() {
        connection.close()
    }

    public func execute(
        command: String,
        arguments: [String: NativeQMPArgument] = [:],
        timeout: TimeInterval = 5
    ) throws -> Data {
        try queue.sync {
            do {
                return try executeInternal(command: command, arguments: arguments, timeout: timeout)
            } catch {
                if Self.shouldClose(after: error) { connection.close() }
                throw error
            }
        }
    }

    public func executeAsync(
        command: String,
        arguments: [String: NativeQMPArgument] = [:],
        timeout: TimeInterval = 5
    ) async throws -> Data {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        if Task.isCancelled { throw CancellationError() }
                        let result = try self.executeInternal(command: command, arguments: arguments, timeout: timeout)
                        if Task.isCancelled { throw CancellationError() }
                        continuation.resume(returning: result)
                    } catch {
                        if Self.shouldClose(after: error) { self.connection.close() }
                        continuation.resume(throwing: error)
                    }
                }
            }
        }, onCancel: {
            self.connection.close()
        })
    }

    public func queryStatus(timeout: TimeInterval = 5) throws -> NativeQMPStatus {
        let payload = try execute(command: "query-status", timeout: timeout)
        guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let status = object["status"] as? String else {
            throw NativeQMPError.invalidStatus
        }
        return NativeQMPStatus(status: status, running: object["running"] as? Bool, raw: payload)
    }

    public func stop(timeout: TimeInterval = 5) throws {
        _ = try execute(command: "stop", timeout: timeout)
    }

    public func `continue`(timeout: TimeInterval = 5) throws {
        _ = try execute(command: "cont", timeout: timeout)
    }

    public func quit(timeout: TimeInterval = 5) throws {
        _ = try execute(command: "quit", timeout: timeout)
    }

    public func drainEvents() -> [NativeQMPEvent] {
        queue.sync {
            defer { events.removeAll(keepingCapacity: true) }
            return events
        }
    }

    /// Read guest physical RAM through QMP's pmemsave command.  The address
    /// must be within an explicitly approved RAM range, and the temporary file
    /// is created in this session's runtime directory.  This is physical RAM
    /// introspection; it does not claim to read a guest process's virtual
    /// address space.
    public func readPhysicalMemory(
        address: UInt64,
        length: Int,
        approvedRanges: [NativePhysicalMemoryRange],
        timeout: TimeInterval = 10
    ) throws -> Data {
        guard length > 0, length <= NativeQMPConnection.maximumResponseBytes else {
            throw NativeQMPError.memoryReadTooLarge(length)
        }
        guard address <= UInt64.max - UInt64(length) else {
            throw NativeQMPError.memoryRangeOverflow
        }
        guard approvedRanges.contains(where: { $0.contains(start: address, length: UInt64(length)) }) else {
            throw NativeQMPError.memoryRangeNotApproved(address: address, length: length)
        }

        let filename = "pmem-" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + ".bin"
        let output = runtimeDirectory.appendingPathComponent(filename, isDirectory: false).standardizedFileURL
        let prefix = runtimeDirectory.path.hasSuffix("/") ? runtimeDirectory.path : runtimeDirectory.path + "/"
        guard output.path.hasPrefix(prefix) else {
            throw NativeQMPError.memoryFileReadFailed("temporary path escaped runtime directory")
        }
        defer { try? FileManager.default.removeItem(at: output) }

        _ = try execute(
            command: "pmemsave",
            arguments: [
                "val": .unsignedInteger(address),
                "size": .unsignedInteger(UInt64(length)),
                "filename": .string(output.path)
            ],
            timeout: timeout
        )
        guard FileManager.default.fileExists(atPath: output.path) else {
            throw NativeQMPError.memoryFileMissing(output)
        }
        do {
            let data = try Data(contentsOf: output, options: [.mappedIfSafe])
            guard data.count == length else {
                throw NativeQMPError.memoryFileSizeMismatch(expected: length, actual: data.count)
            }
            return data
        } catch let error as NativeQMPError {
            throw error
        } catch {
            throw NativeQMPError.memoryFileReadFailed(error.localizedDescription)
        }
    }

    private func validateGreeting(_ data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["QMP"] is [String: Any] else {
            throw NativeQMPError.protocolError("missing QMP greeting")
        }
    }

    private static func shouldClose(after error: Error) -> Bool {
        guard let error = error as? NativeQMPError else { return false }
        switch error {
        case .timedOut, .responseTooLarge, .protocolError, .responseIDMissing:
            return true
        default:
            return false
        }
    }

    private func executeInternal(
        command: String,
        arguments: [String: NativeQMPArgument],
        timeout: TimeInterval
    ) throws -> Data {
        guard !command.isEmpty else { throw NativeQMPError.protocolError("empty command") }
        guard timeout > 0, timeout.isFinite else {
            throw NativeQMPError.timedOut(operation: command, timeout: timeout)
        }
        let deadline = Date().addingTimeInterval(timeout)
        nextID += 1
        let requestID = nextID
        let jsonArguments = arguments.mapValues { $0.jsonObject }
        var request: [String: Any] = ["execute": command, "id": requestID]
        if !jsonArguments.isEmpty { request["arguments"] = jsonArguments }
        var requestData = try JSONSerialization.data(withJSONObject: request, options: [])
        requestData.append(0x0a)
        guard requestData.count <= NativeQMPConnection.maximumResponseBytes else {
            throw NativeQMPError.responseTooLarge(requestData.count)
        }
        try connection.write(requestData, deadline: deadline)

        while true {
            let data: Data
            if let pending = pendingReplies.removeValue(forKey: requestID) {
                data = pending
            } else {
                data = try connection.readLine(deadline: deadline)
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NativeQMPError.protocolError("response is not an object")
            }
            if let eventName = object["event"] as? String {
                events.append(NativeQMPEvent(name: eventName, raw: data))
                if events.count > 128 { events.removeFirst(events.count - 128) }
                continue
            }
            guard let responseNumber = object["id"] as? NSNumber else {
                throw NativeQMPError.responseIDMissing
            }
            let responseID = responseNumber.int64Value
            guard responseID == requestID else {
                if pendingReplies.count < 32 { pendingReplies[responseID] = data }
                continue
            }
            if let errorObject = object["error"] as? [String: Any] {
                let className = errorObject["class"] as? String ?? "UnknownError"
                let description = errorObject["desc"] as? String ?? "QMP command failed"
                throw NativeQMPError.qmpError(className: className, description: description)
            }
            if let result = object["return"] {
                return try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])
            }
            throw NativeQMPError.protocolError("response has neither return nor error")
        }
    }
}
