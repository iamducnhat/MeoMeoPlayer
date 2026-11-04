import Foundation
import EmulatorCore

#if canImport(Darwin)
import Darwin
#endif

/// Reports atomic replacements of the shared device-store document without
/// polling the filesystem. The parent directory is watched because
/// `DeviceStore` replaces `devices.json` with a sibling temporary file.
///
/// The monitor owns only the directory descriptor and a bounded coalescing
/// work item. Every start/cancel cycle advances a generation so an event that
/// was already queued for an old source cannot notify a new owner.
public final class DeviceStoreFileMonitor: @unchecked Sendable {
    public typealias ChangeHandler = @Sendable (_ generation: UInt64) -> Void

    public enum MonitorError: Error, LocalizedError, Equatable, Sendable {
        case directoryCreationFailed(path: String, reason: String)
        case openFailed(path: String, reason: String)

        public var errorDescription: String? {
            switch self {
            case let .directoryCreationFailed(path, reason):
                return "Could not watch the MeoMeoPlayer device directory at \(path): \(reason)"
            case let .openFailed(path, reason):
                return "Could not watch the MeoMeoPlayer device directory at \(path): \(reason)"
            }
        }
    }

    public let directory: URL
    public let fileName: String

    private let targetURL: URL
    private let queue: DispatchQueue
    private let coalescingInterval: DispatchTimeInterval
    private let handler: ChangeHandler
    private let stateLock = NSLock()

    private var source: DispatchSourceFileSystemObject?
    private var pendingWork: DispatchWorkItem?
    private var pendingToken: UUID?
    private var lastSignature: FileSignature?
    private var generation: UInt64 = 0
    private var running = false

    /// The current source generation. A caller can use this to reject a
    /// callback that was queued before `cancel()` or a later `start()`.
    public var currentGeneration: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    public init(
        directory: URL,
        fileName: String = DeviceStore.storeFileName,
        queue: DispatchQueue? = nil,
        coalescingInterval: DispatchTimeInterval = .milliseconds(75),
        handler: @escaping ChangeHandler
    ) {
        self.directory = directory.standardizedFileURL
        self.fileName = fileName
        self.targetURL = directory
            .appendingPathComponent(fileName, isDirectory: false)
            .standardizedFileURL
        self.queue = queue ?? DispatchQueue(
            label: "dev.meomeoplayer.device-store-monitor",
            qos: .utility
        )
        self.coalescingInterval = coalescingInterval
        self.handler = handler
    }

    deinit {
        cancel()
    }

    /// Starts one directory source. Repeated starts while running are
    /// idempotent and do not create a second descriptor or callback stream.
    public func start() throws {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            throw MonitorError.directoryCreationFailed(
                path: directory.path,
                reason: error.localizedDescription
            )
        }

        stateLock.lock()
        guard !running else {
            stateLock.unlock()
            return
        }

        let descriptor = openDirectory(at: directory.path)
        guard descriptor >= 0 else {
            let reason = String(cString: strerror(errno))
            stateLock.unlock()
            throw MonitorError.openFailed(path: directory.path, reason: reason)
        }

        generation &+= 1
        let sourceGeneration = generation
        lastSignature = fileSignature(at: targetURL)
        running = true

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .extend, .attrib, .link, .revoke],
            queue: queue
        )
        self.source = source
        source.setEventHandler { [weak self] in
            self?.scheduleDelivery(for: sourceGeneration)
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        stateLock.unlock()
    }

    /// Stops the source and invalidates all already queued callbacks. The
    /// descriptor is closed by the dispatch source's cancel handler.
    public func cancel() {
        stateLock.lock()
        guard running || source != nil else {
            stateLock.unlock()
            return
        }
        running = false
        generation &+= 1
        pendingWork?.cancel()
        pendingWork = nil
        pendingToken = nil
        let source = self.source
        self.source = nil
        stateLock.unlock()

        source?.cancel()
    }

    private func scheduleDelivery(for sourceGeneration: UInt64) {
        stateLock.lock()
        guard running, generation == sourceGeneration, pendingWork == nil else {
            stateLock.unlock()
            return
        }
        let token = UUID()
        let work = DispatchWorkItem { [weak self] in
            self?.deliverIfCurrent(generation: sourceGeneration, token: token)
        }
        pendingToken = token
        pendingWork = work
        stateLock.unlock()

        queue.asyncAfter(
            deadline: .now() + coalescingInterval,
            execute: work
        )
    }

    private func deliverIfCurrent(generation sourceGeneration: UInt64, token: UUID) {
        stateLock.lock()
        guard running,
              generation == sourceGeneration,
              pendingToken == token else {
            stateLock.unlock()
            return
        }
        pendingWork = nil
        pendingToken = nil
        let signature = fileSignature(at: targetURL)
        guard signature != lastSignature else {
            stateLock.unlock()
            return
        }
        lastSignature = signature
        stateLock.unlock()
        handler(sourceGeneration)
    }

    private struct FileSignature: Equatable, Sendable {
        let fileNumber: UInt64?
        let byteCount: UInt64?
        let modificationDateBits: UInt64?
    }

    private func fileSignature(at url: URL) -> FileSignature? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        let byteCount = (attributes[.size] as? NSNumber)?.uint64Value
        let modificationDateBits = (attributes[.modificationDate] as? Date).map {
            $0.timeIntervalSince1970.bitPattern
        }
        return FileSignature(
            fileNumber: fileNumber,
            byteCount: byteCount,
            modificationDateBits: modificationDateBits
        )
    }

    private func openDirectory(at path: String) -> Int32 {
        #if canImport(Darwin)
        return open(path, O_EVTONLY)
        #else
        return open(path, O_RDONLY)
        #endif
    }
}
