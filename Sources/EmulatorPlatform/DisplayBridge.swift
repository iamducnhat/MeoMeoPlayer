import Combine
import CoreGraphics
import Darwin
import EmulatorCore
import Foundation
import ImageIO

private let orbitMaxFrameDimension = 8_192
private let orbitMaxFramePayload = 256 * 1024 * 1024
/// A displayed FPS value describes frames accepted by the bridge during the
/// recent receive window. Once that window has no arrivals, the diagnostic
/// must fall to zero even if the Metal surface keeps redrawing its retained
/// IOSurface. This is deliberately separate from connection/error state: an
/// idle guest display can still have a healthy bridge.
private let orbitFrameRateFreshnessWindow: TimeInterval = 1.0
private let orbitFrameRateFreshnessMonitorInterval: Duration = .milliseconds(250)
private let orbitMaxDiagnosticBytes = 32 * 1024
/// A pooled frame owns four frame-sized blocks at most.  Keep the pool below
/// this cap so a large or unusual guest surface falls back to a normal owned
/// `Data` allocation instead of reserving hundreds of megabytes solely for
/// reuse. The cap is shared with old pools kept alive by retained frames. The
/// pool is a latency/jitter optimization; it is never allowed to block a
/// frame or reuse bytes that a consumer still owns.
private let orbitOwnedFramePoolSlotCount = 4
private let orbitOwnedFramePoolMaxBytes = 64 * 1024 * 1024

private func orbitOwnedFramePageSize() -> Int {
    // Apple Silicon page sizes are not a source-level constant.  Keep the
    // allocator and the Metal admission contract on the same runtime value.
    max(1, Int(getpagesize()))
}

private func orbitOwnedFramePageRoundedCapacity(_ byteCount: Int) -> Int? {
    guard byteCount > 0 else { return nil }
    let pageSize = orbitOwnedFramePageSize()
    let (adjusted, overflow) = byteCount.addingReportingOverflow(pageSize - 1)
    guard !overflow else { return nil }
    let pages = adjusted / pageSize
    let (capacity, capacityOverflow) = pages.multipliedReportingOverflow(by: pageSize)
    guard !capacityOverflow, capacity >= byteCount else { return nil }
    return capacity
}

/// Tracks pooled storage across the current pool and any old-size pools that
/// are still retained by an in-flight `Data` lease. A resize can otherwise
/// briefly keep both pools alive, so a per-pool cap alone would allow a rapid
/// sequence of sizes to exceed the intended process-wide memory budget.
private final class OwnedFramePoolBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var allocatedBytes = 0

    func reserve(_ byteCount: Int) -> Bool {
        guard byteCount > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard allocatedBytes <= orbitOwnedFramePoolMaxBytes - byteCount else { return false }
        allocatedBytes += byteCount
        return true
    }

    func release(_ byteCount: Int) {
        guard byteCount > 0 else { return }
        lock.lock()
        allocatedBytes = max(0, allocatedBytes - byteCount)
        lock.unlock()
    }
}

private let orbitOwnedFramePoolBudget = OwnedFramePoolBudget()

/// The optional allocation contract carried by a pooled MMAP frame.  The
/// pointer is valid only while this descriptor is retained.  The bridge keeps
/// the descriptor private to its owned-frame path; the Metal surface consumes
/// it only to create a shared buffer with Apple's documented no-copy API.
///
/// `@unchecked Sendable` is intentional: the immutable scalar fields, retained
/// Data snapshot, and retained lease make the allocation stable across the
/// bridge reader, MainActor store, upload worker, and Metal completion
/// callbacks. Callers must not write through `pointer` after the descriptor is
/// created.
public final class OwnedDisplayFrameAllocation: @unchecked Sendable {
    public let pointer: UnsafeMutableRawPointer
    public let length: Int
    public let capacity: Int
    public let pageSize: Int

    // Keep both ownership dimensions explicit. The lease keeps the pool
    // allocation alive even if Foundation inlines/copies Data or invokes its
    // custom deallocator early; the retained Data snapshot keeps the storage
    // shared so a caller's mutable Data copy must COW instead of writing into
    // bytes that Metal may still be sampling. Data's custom deallocator holds
    // the lease, while this descriptor holds Data and the same lease; there is
    // no cycle back from either object to the descriptor.
    private let retainedData: Data
    private let retainedLease: AnyObject

    fileprivate init(
        pointer: UnsafeMutableRawPointer,
        length: Int,
        capacity: Int,
        pageSize: Int,
        retainedData: Data,
        retainedLease: AnyObject
    ) {
        self.pointer = pointer
        self.length = length
        self.capacity = capacity
        self.pageSize = pageSize
        self.retainedData = retainedData
        self.retainedLease = retainedLease
    }

    /// A cheap defensive check repeated at the Metal admission boundary.
    /// Allocation creation already enforces these invariants, but the check
    /// keeps a future producer from turning a malformed descriptor into an
    /// unsafe bytesNoCopy buffer.
    public var isPageAligned: Bool {
        pageSize > 0
            && capacity > 0
            && capacity % pageSize == 0
            && Int(bitPattern: UnsafeRawPointer(pointer)) % pageSize == 0
            && length > 0
            && length <= capacity
    }
}

private func checkedRGBAByteCount(width: Int, height: Int) -> Int? {
    guard width > 0, height > 0,
          width <= orbitMaxFrameDimension,
          height <= orbitMaxFrameDimension else { return nil }
    let (pixels, pixelsOverflowed) = width.multipliedReportingOverflow(by: height)
    guard !pixelsOverflowed else { return nil }
    let (bytes, bytesOverflowed) = pixels.multipliedReportingOverflow(by: 4)
    guard !bytesOverflowed, bytes <= orbitMaxFramePayload else { return nil }
    return bytes
}

/// A touch contact expressed in Android display pixels.
public struct TouchPoint: Codable, Equatable, Hashable, Sendable {
    public var identifier: Int
    public var x: Int
    public var y: Int
    /// Non-zero means contact is active; zero releases the identifier.
    public var pressure: Int
    public var touchMajor: Int
    public var touchMinor: Int
    public var orientation: Int
    public var expiration: String

    /// The full raw pressure used by AEMU for a digital contact.  The
    /// RuntimeBridge proto only gives pressure its binary active/release
    /// meaning, while the pinned emulator's input device exposes 1024 raw
    /// levels.  Keep this value at the wire boundary instead of changing
    /// `ControlContact`'s internal 1/0 state or normalizing raw callers.
    public static let digitalActivePressure = 0x400

    /// Creates a digital contact at AEMU's normal active pressure.  The raw
    /// initializer below intentionally remains available for analog callers.
    public static func digital(
        identifier: Int,
        x: Int,
        y: Int,
        touchMajor: Int = 0,
        touchMinor: Int = 0,
        orientation: Int = 0,
        expiration: String = "never"
    ) -> TouchPoint {
        TouchPoint(
            identifier: identifier,
            x: x,
            y: y,
            pressure: digitalActivePressure,
            touchMajor: touchMajor,
            touchMinor: touchMinor,
            orientation: orientation,
            expiration: expiration
        )
    }

    public init(
        identifier: Int,
        x: Int,
        y: Int,
        pressure: Int = 1,
        touchMajor: Int = 0,
        touchMinor: Int = 0,
        orientation: Int = 0,
        expiration: String = "never"
    ) {
        self.identifier = identifier
        self.x = x
        self.y = y
        self.pressure = pressure
        self.touchMajor = touchMajor
        self.touchMinor = touchMinor
        self.orientation = orientation
        self.expiration = expiration
    }
}

public enum KeyEventType: String, Codable, Sendable {
    case keydown
    case keyup
    case keypress
}

public enum KeyCodeType: String, Codable, Sendable {
    case usb
    case evdev
    case xkb
    case win
    case mac
}

/// A typed, session-scoped input record emitted after an input command has
/// been accepted by the bridge writer.  Macro recording can subscribe to
/// this stream without parsing the RuntimeBridge JSON pipe or guessing which
/// window/session an event came from.
public struct InputObservation: Sendable {
    public enum Payload: Sendable {
        case touch(points: [TouchPoint], display: Int)
        case key(code: Int, type: KeyEventType, codeType: KeyCodeType)
        case systemKey(String)
        case text(String)
        case scroll(x: Int, y: Int, dx: Int, dy: Int)
    }

    public let payload: Payload
    public let timestamp: Date
    public let sessionGeneration: UInt64

    public init(payload: Payload, timestamp: Date = Date(), sessionGeneration: UInt64) {
        self.payload = payload
        self.timestamp = timestamp
        self.sessionGeneration = sessionGeneration
    }
}

public enum DisplayBridgeError: LocalizedError, Sendable {
    case invalidPort(Int)
    case invalidFrameRate(Int)
    case runtimeBridgeNotFound
    case pythonNotFound
    case processStartFailed(String)
    case invalidWireHeader
    case wireEOF
    case payloadTooLarge(Int)
    case invalidFrame(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port): return "Invalid emulator gRPC port: \(port)"
        case .invalidFrameRate(let rate): return "Invalid display frame rate: \(rate) Hz (allowed 1–240 Hz)"
        case .runtimeBridgeNotFound: return "RuntimeBridge/runtime_bridge.py was not found"
        case .pythonNotFound: return "No Python interpreter was found for RuntimeBridge"
        case .processStartFailed(let message): return "RuntimeBridge failed to start: \(message)"
        case .invalidWireHeader: return "RuntimeBridge sent an invalid frame header"
        case .wireEOF: return "RuntimeBridge closed its frame stream"
        case .payloadTooLarge(let length): return "RuntimeBridge payload is too large: \(length) bytes"
        case .invalidFrame(let message): return "Invalid emulator frame: \(message)"
        }
    }
}

/// Paces native IOSurface requests against the host capture cadence without
/// accumulating a catch-up burst after a bounded request blocks. The guest
/// may still target a higher Android refresh rate; this cadence only limits
/// how often the host asks the native display service for a frame.
enum IOSurfaceRequestCadence {
    private static let noFrameBackoffFPS = 120

    static func clampedFPS(_ requested: Int) -> Int {
        min(
            max(requested, DisplayFrameRatePolicy.supportedRange.lowerBound),
            DisplayFrameRatePolicy.supportedRange.upperBound
        )
    }

    static func interval(forFPS fps: Int) -> TimeInterval {
        1.0 / Double(clampedFPS(fps))
    }

    /// Empty responses are still bounded to at most 120 requests per second,
    /// even when a 240 Hz capture target is configured. This is a cadence
    /// bound, not an unconditional sleep appended to every request.
    static func noFrameInterval(forFPS fps: Int) -> TimeInterval {
        max(interval(forFPS: fps), 1.0 / Double(noFrameBackoffFPS))
    }

    /// Return the next request deadline using the *actual request start* as
    /// the cadence origin. If a bounded request consumed the whole interval,
    /// the next request is due immediately; adding another full period here
    /// would unnecessarily halve the effective request rate. The worker still
    /// issues one request at a time, so returning `now` cannot create a
    /// catch-up burst.
    static func nextDeadline(
        after requestStart: TimeInterval,
        now: TimeInterval,
        interval: TimeInterval
    ) -> TimeInterval {
        guard interval.isFinite, interval > 0 else { return now }
        guard requestStart.isFinite else { return now + interval }
        let scheduled = requestStart + interval
        guard scheduled.isFinite else { return now }
        guard now.isFinite else { return scheduled }
        return max(scheduled, now)
    }
}

/// Pure frame-arrival accounting shared by the pipe and IOSurface paths.
///
/// The host may continue presenting the last leased IOSurface while the guest
/// is idle or while the producer has stopped delivering new leases. Reusing
/// the previous scalar FPS in that state makes the status bar claim that the
/// guest is still producing frames. Keep this helper independent of transport
/// and wall-clock scheduling so the stale-to-zero boundary is unit-testable.
enum DisplayFrameRateFreshness {
    static let window: TimeInterval = orbitFrameRateFreshnessWindow

    static func sample(arrivals: [TimeInterval], now: TimeInterval) -> (fps: Double, recentArrivals: [TimeInterval]) {
        guard now.isFinite else { return (0, []) }
        let cutoff = now - window
        let recent = arrivals.filter { arrival in
            arrival.isFinite && arrival >= cutoff && arrival <= now
        }
        guard recent.count > 1, let first = recent.first else {
            return (0, recent)
        }
        let elapsed = max(now - first, 0.001)
        return (Double(recent.count - 1) / elapsed, recent)
    }
}

private struct PendingFrame: Sendable {
    let header: WireHeader
    let payload: Data
    let allocation: OwnedDisplayFrameAllocation?
    let runID: UInt64
    let sessionID: String
}

/// Serializes all JSON written to RuntimeBridge's stdin without making the
/// MainActor wait for a pipe write. The MMAP reader uses the same writer for
/// frame ACKs, so an ACK cannot interleave with a user input command. The
/// queue is deliberately bounded: high-rate touch moves and wheel updates
/// may be coalesced, while down/up, cancellation, text and system commands
/// are retained in order until the bounded reserve is exhausted.
private final class BridgeInputWriter: @unchecked Sendable {
    private struct Pending: Sendable {
        let data: Data
        let kind: Kind
        let touchIDs: Set<Int>
        let isRecovery: Bool

        enum Kind: Sendable, Equatable {
            case touchMove
            case wheel
            case terminal
            case priority
        }
    }

    private let condition = NSCondition()
    /// The writer owns a duplicated descriptor. The Pipe/FileHandle supplied
    /// by Process remains owned by the process setup, so invalidation cannot
    /// close an object that another lifecycle path or Foundation may still be
    /// using.
    private var fileDescriptor: Int32
    /// POSIX writes and descriptor close share this lock. The descriptor is
    /// nonblocking, so a close waits only for the current syscall/poll window
    /// and never races FileHandle's Objective-C exception path.
    private let ioLock = NSLock()
    private let sessionID: String
    private var queue: [Pending] = []
    private var priorityQueue: [Pending] = []
    private var invalidated = false
    private let capacity = 384
    /// Terminal input gets a separate bounded reserve. This means a burst of
    /// moves cannot make a key-up/contact-up return false merely because the
    /// normal queue is full, while still keeping memory finite if the runtime
    /// is disconnected or stops reading stdin.
    private let terminalReserveCapacity = 128
    private let priorityCapacity = 16
    private let maximumRecoverableKeys = 64
    private let maximumRecoverableTouches = 32
    private var activeTouchIDs: Set<Int> = []
    private var activeTouchPoints: [Int: [String: Any]] = [:]
    private struct ActiveKey: Hashable, Sendable {
        let code: Int
        let codeType: String
    }
    private var activeKeys: Set<ActiveKey> = []
    private var recoveryOnly = false
    private var recoveryPending = 0
    private var didReportOverflow = false
    private let diagnostic: ((String) -> Void)?
    private var worker: Thread?
    private var isWriting = false

    init(handle: FileHandle, sessionID: String, diagnostic: ((String) -> Void)? = nil) {
        self.fileDescriptor = Darwin.dup(handle.fileDescriptor)
        self.sessionID = sessionID
        self.diagnostic = diagnostic
        // A FileHandle write to a child stdin pipe raises SIGPIPE before it
        // can throw when the child exits. Configure the owned descriptor so a
        // stale runtime bridge becomes an ordinary, recoverable write error.
        // Nonblocking mode is paired with a short poll in writePending(), so
        // invalidate(flush:) has a bounded way to stop a full pipe.
        let descriptor = self.fileDescriptor
        let flags = descriptor == -1 ? -1 : Darwin.fcntl(descriptor, F_GETFL)
        let configured = descriptor != -1
            && Darwin.fcntl(descriptor, F_SETNOSIGPIPE, 1) != -1
            && flags != -1
            && Darwin.fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1
        if !configured {
            self.invalidated = true
            self.worker = nil
            let errorCode = errno
            self.fileDescriptor = -1
            if descriptor != -1 { _ = Darwin.close(descriptor) }
            diagnostic?("Could not configure SIGPIPE-safe RuntimeBridge input pipe (errno \(errorCode)); input disabled")
            return
        }
        let worker = Thread { [weak self] in self?.drainLoop() }
        worker.name = "meomeoplayer-runtime-input-writer"
        worker.qualityOfService = .userInitiated
        self.worker = worker
        worker.start()
    }

    func send(_ command: [String: Any]) -> Bool {
        var command = command
        command["session"] = sessionID
        guard JSONSerialization.isValidJSONObject(command),
              var data = try? JSONSerialization.data(withJSONObject: command, options: []) else {
            return false
        }
        data.append(0x0A)
        condition.lock()
        defer { condition.unlock() }
        guard fileDescriptor != -1, !invalidated else { return false }
        let kind = classify(command)

        if kind == .priority {
            // Frame ACKs and stop are control-plane messages. Let them pass
            // queued motion so a high-rate display cannot wait behind input.
            guard priorityQueue.count < priorityCapacity else { return false }
            priorityQueue.append(Pending(data: data, kind: kind, touchIDs: touchIDs(command), isRecovery: false))
            condition.signal()
            return true
        }

        if recoveryOnly {
            return false
        }

        let pending = Pending(data: data, kind: kind, touchIDs: touchIDs(command), isRecovery: false)

        // Keep the active-state ledger bounded. If a caller somehow holds
        // more simultaneous keys/contacts than we can release safely, fail
        // closed and emit bounded recovery releases instead of accepting a
        // transition that could leave the guest stuck.
        if !canTrack(command) {
            failClosedLocked(reason: "RuntimeBridge input state exceeded its bounded recovery limit; active input was released")
            return false
        }

        if pending.kind == .touchMove, let last = queue.last, last.kind == .touchMove,
           last.touchIDs == pending.touchIDs {
            // Keep the newest position for a still-active contact. There is
            // no release/down boundary between these two records.
            queue[queue.count - 1] = pending
            updateActiveState(for: command)
            condition.signal()
            return true
        }
        if pending.kind == .wheel, let last = queue.last, last.kind == .wheel,
           let combined = combineWheel(last: last, next: pending) {
            queue[queue.count - 1] = combined
            condition.signal()
            return true
        }
        if queue.count >= capacity {
            // Make space by evicting an older coalescible update. Terminal
            // records are never evicted in favour of a new move/wheel.
            if let index = queue.firstIndex(where: { $0.kind == .touchMove || $0.kind == .wheel }) {
                queue.remove(at: index)
            } else if pending.kind == .terminal,
                      queue.count < capacity + terminalReserveCapacity {
                // Use the terminal reserve. The total queue remains bounded,
                // but release/down transitions do not silently disappear when
                // the normal queue contains terminal records.
            } else if pending.kind == .terminal {
                // The reserve itself is exhausted. Remove all queued input,
                // enqueue idempotent releases for the accepted active state,
                // and reject new input until those releases drain.
                failClosedLocked(reason: "RuntimeBridge input queue overflow; queued input was cleared and active keys/contacts were released")
                return false
            } else {
                // Motion is safe to drop at a bounded queue boundary. A
                // terminal reserve remains available for the corresponding
                // release transition.
                return false
            }
        }
        queue.append(pending)
        updateActiveState(for: command)
        condition.signal()
        return true
    }

    func invalidate(flush: Bool = false) {
        condition.lock()
        if flush, (!queue.isEmpty || !priorityQueue.isEmpty || isWriting), !invalidated {
            let deadline = Date().addingTimeInterval(0.5)
            while (!queue.isEmpty || !priorityQueue.isEmpty || isWriting), Date() < deadline {
                condition.wait(until: min(deadline, Date().addingTimeInterval(0.02)))
            }
        }
        invalidated = true
        let descriptor = fileDescriptor
        fileDescriptor = -1
        queue.removeAll(keepingCapacity: false)
        priorityQueue.removeAll(keepingCapacity: false)
        recoveryPending = 0
        condition.broadcast()
        condition.unlock()
        closeDescriptor(descriptor)
        worker?.cancel()
        worker = nil
    }

    private func drainLoop() {
        while true {
            condition.lock()
            while queue.isEmpty, priorityQueue.isEmpty, !invalidated { condition.wait() }
            guard !queue.isEmpty || !priorityQueue.isEmpty || !invalidated else {
                condition.unlock()
                return
            }
            let next = priorityQueue.isEmpty ? queue.removeFirst() : priorityQueue.removeFirst()
            isWriting = true
            condition.signal()
            condition.unlock()
            let result = writePending(next.data)
            condition.lock()
            isWriting = false
            condition.signal()
            condition.unlock()
            switch result {
            case .cancelled:
                return
            case .failure(let errorCode):
                invalidateAfterWriteFailure(errorCode)
                return
            case .success:
                break
            }
            if next.isRecovery {
                condition.lock()
                recoveryPending = max(0, recoveryPending - 1)
                if recoveryPending == 0 {
                    recoveryOnly = false
                    didReportOverflow = false
                }
                condition.broadcast()
                condition.unlock()
            }
        }
    }

    private enum WriteResult {
        case success
        case cancelled
        case failure(Int32)
    }

    /// Writes one queued record without touching Foundation's FileHandle
    /// object. Partial writes are completed in order; a full pipe is waited
    /// on in bounded poll intervals so lifecycle invalidation remains prompt.
    private func writePending(_ data: Data) -> WriteResult {
        ioLock.lock()
        defer { ioLock.unlock() }

        condition.lock()
        guard !invalidated, fileDescriptor != -1 else {
            condition.unlock()
            return .cancelled
        }
        let descriptor = fileDescriptor
        condition.unlock()

        var offset = 0
        while offset < data.count {
            if isInvalidated() { return .cancelled }
            let written = data.withUnsafeBytes { bytes -> Int in
                guard let baseAddress = bytes.baseAddress else { return 0 }
                return Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    data.count - offset
                )
            }
            if written > 0 {
                offset += written
                continue
            }
            if written == 0 {
                return .failure(EPIPE)
            }
            let errorCode = errno
            if errorCode == EINTR { continue }
            if errorCode == EAGAIN || errorCode == EWOULDBLOCK {
                var descriptorEvents = pollfd(
                    fd: descriptor,
                    events: Int16(POLLOUT),
                    revents: 0
                )
                let pollResult = Darwin.poll(&descriptorEvents, 1, 20)
                if pollResult < 0 {
                    if errno == EINTR { continue }
                    return .failure(errno)
                }
                if pollResult > 0 {
                    let errorEvents = Int16(POLLERR | POLLHUP | POLLNVAL)
                    if descriptorEvents.revents & errorEvents != 0 {
                        return .failure(EPIPE)
                    }
                }
                continue
            }
            return .failure(errorCode)
        }
        return .success
    }

    private func isInvalidated() -> Bool {
        condition.lock()
        let value = invalidated || fileDescriptor == -1
        condition.unlock()
        return value
    }

    private func closeDescriptor(_ descriptor: Int32) {
        guard descriptor != -1 else { return }
        ioLock.lock()
        _ = Darwin.close(descriptor)
        ioLock.unlock()
    }

    private func invalidateAfterWriteFailure(_ errorCode: Int32) {
        condition.lock()
        guard !invalidated else {
            condition.unlock()
            return
        }
        invalidated = true
        let descriptor = fileDescriptor
        fileDescriptor = -1
        queue.removeAll(keepingCapacity: false)
        priorityQueue.removeAll(keepingCapacity: false)
        recoveryPending = 0
        condition.broadcast()
        condition.unlock()
        closeDescriptor(descriptor)

        let message: String
        if errorCode == EPIPE {
            message = "RuntimeBridge input pipe closed (EPIPE); queued input was discarded safely"
        } else {
            let detail = String(cString: strerror(errorCode))
            message = "RuntimeBridge input pipe write failed; queued input was discarded safely: \(detail)"
        }
        diagnostic?(message)
    }

    private func classify(_ command: [String: Any]) -> Pending.Kind {
        switch command["type"] as? String {
        case "frame-consumed", "stop": return .priority
        case "wheel": return .wheel
        case "touch":
            let points = command["touches"] as? [[String: Any]] ?? []
            let ids = Set(points.compactMap { ($0["identifier"] as? NSNumber)?.intValue })
            let hasRelease = points.contains { (($0["pressure"] as? NSNumber)?.intValue ?? 1) == 0 }
            let isMove = !ids.isEmpty && !hasRelease && ids == activeTouchIDs
            return isMove ? .touchMove : .terminal
        default: return .terminal
        }
    }

    private func canTrack(_ command: [String: Any]) -> Bool {
        switch command["type"] as? String {
        case "touch":
            let points = command["touches"] as? [[String: Any]] ?? []
            let positive = Set(points.compactMap { point -> Int? in
                guard ((point["pressure"] as? NSNumber)?.intValue ?? 1) != 0 else { return nil }
                return (point["identifier"] as? NSNumber)?.intValue
            })
            let released = Set(points.compactMap { point -> Int? in
                guard ((point["pressure"] as? NSNumber)?.intValue ?? 1) == 0 else { return nil }
                return (point["identifier"] as? NSNumber)?.intValue
            })
            let resultingCount = activeTouchIDs.subtracting(released).union(positive).count
            return resultingCount <= maximumRecoverableTouches
        case "key":
            let eventType = command["event_type"] as? String
            guard eventType == "keydown", let code = (command["code"] as? NSNumber)?.intValue else { return true }
            let codeType = command["code_type"] as? String ?? "mac"
            return activeKeys.contains(ActiveKey(code: code, codeType: codeType)) || activeKeys.count < maximumRecoverableKeys
        default:
            return true
        }
    }

    private func updateActiveState(for command: [String: Any]) {
        switch command["type"] as? String {
        case "touch":
            let points = command["touches"] as? [[String: Any]] ?? []
            for point in points {
                guard let identifier = (point["identifier"] as? NSNumber)?.intValue else { continue }
                let pressure = (point["pressure"] as? NSNumber)?.intValue ?? 1
                if pressure == 0 {
                    activeTouchIDs.remove(identifier)
                    activeTouchPoints.removeValue(forKey: identifier)
                } else {
                    activeTouchIDs.insert(identifier)
                    activeTouchPoints[identifier] = point
                }
            }
        case "key":
            guard let code = (command["code"] as? NSNumber)?.intValue else { return }
            let codeType = command["code_type"] as? String ?? "mac"
            let key = ActiveKey(code: code, codeType: codeType)
            switch command["event_type"] as? String {
            case "keydown": activeKeys.insert(key)
            case "keyup": activeKeys.remove(key)
            default: break
            }
        default:
            break
        }
    }

    private func failClosedLocked(reason: String) {
        guard !didReportOverflow else { return }
        didReportOverflow = true
        recoveryOnly = true
        queue.removeAll(keepingCapacity: true)

        let touchIDs = activeTouchIDs
        let touchPoints = activeTouchPoints
        let keys = activeKeys
        activeTouchIDs.removeAll(keepingCapacity: true)
        activeTouchPoints.removeAll(keepingCapacity: true)
        activeKeys.removeAll(keepingCapacity: true)

        var recovery: [Pending] = []
        if !touchIDs.isEmpty {
            let points: [[String: Any]] = touchIDs.sorted().map {
                var point = touchPoints[$0] ?? [
                    "identifier": $0, "x": 0, "y": 0, "pressure": 0,
                    "touch_major": 0, "touch_minor": 0, "orientation": 0,
                    "expiration": "never",
                ]
                point["identifier"] = $0
                point["pressure"] = 0
                return point
            }
            let command: [String: Any] = ["type": "touch", "touches": points, "session": sessionID]
            if let data = try? JSONSerialization.data(withJSONObject: command, options: []) {
                var data = data; data.append(0x0A)
                recovery.append(Pending(data: data, kind: .terminal, touchIDs: touchIDs, isRecovery: true))
            }
        }
        for key in keys.sorted(by: { $0.code == $1.code ? $0.codeType < $1.codeType : $0.code < $1.code }) {
            let command: [String: Any] = [
                "type": "key", "code": key.code, "event_type": "keyup",
                "code_type": key.codeType, "session": sessionID,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: command, options: []) {
                var data = data; data.append(0x0A)
                recovery.append(Pending(data: data, kind: .terminal, touchIDs: [], isRecovery: true))
            }
        }

        recoveryPending = recovery.count
        if recovery.isEmpty {
            recoveryOnly = false
            didReportOverflow = false
        } else {
            queue.append(contentsOf: recovery)
        }
        diagnostic?(reason)
        condition.signal()
    }

    private func touchIDs(_ command: [String: Any]) -> Set<Int> {
        guard command["type"] as? String == "touch",
              let points = command["touches"] as? [[String: Any]] else { return [] }
        return Set(points.compactMap { ($0["identifier"] as? NSNumber)?.intValue })
    }

    private func combineWheel(last: Pending, next: Pending) -> Pending? {
        guard let lastObject = try? JSONSerialization.jsonObject(with: Data(last.data.dropLast())) as? [String: Any],
              let nextObject = try? JSONSerialization.jsonObject(with: Data(next.data.dropLast())) as? [String: Any],
              let lastDX = (lastObject["dx"] as? NSNumber)?.intValue,
              let lastDY = (lastObject["dy"] as? NSNumber)?.intValue,
              let nextDX = (nextObject["dx"] as? NSNumber)?.intValue,
              let nextDY = (nextObject["dy"] as? NSNumber)?.intValue else { return nil }
        var command = nextObject
        command["dx"] = max(-2048, min(2048, lastDX + nextDX))
        command["dy"] = max(-2048, min(2048, lastDY + nextDY))
        guard var data = try? JSONSerialization.data(withJSONObject: command, options: []) else { return nil }
        data.append(0x0A)
        return Pending(data: data, kind: .wheel, touchIDs: [], isRecovery: false)
    }
}

/// A Foundation process is owned by the MainActor bridge, but the bounded
/// exit poll used by `stopAndDrain()` must keep running even when its caller
/// has already been cancelled. The box makes that ownership explicit at the
/// one boundary where the process is observed from a detached task.
private final class BridgeProcessReference: @unchecked Sendable {
    let process: Process

    init(_ process: Process) {
        self.process = process
    }
}

/// Reuses a small number of owned RGBA blocks without extending the lifetime
/// of the producer's mmap.  A slot is returned only when the `Data` storage
/// that owns it is deallocated, so the pool never overwrites bytes retained by
/// the Metal surface, a compatibility `CGImage`, or a test consumer.
///
/// The pool is intentionally nonblocking.  If all four slots are retained,
/// callers fall back to a normal heap-backed `Data` copy for that frame.  This
/// keeps frame delivery and the copy-before-ACK boundary independent from
/// consumer scheduling. Slots are allocated lazily, and the four slots in one
/// pool share a 64 MiB allocation cap; a frame size whose four-slot
/// reservation would exceed that budget uses the same heap-backed fallback
/// without creating a pool. Each pooled frame carries a reference-counted
/// lease retained by the Data deallocator and, when admitted, by its Metal
/// allocation descriptor, so an old-size pool remains valid during a resize or
/// stop and is freed once its final consumer lease dies.
private final class OwnedFrameBufferPool: @unchecked Sendable {
    struct Slot {
        let index: Int
        let pointer: UnsafeMutableRawPointer
        let capacity: Int
        let lease: OwnedFrameBufferLease
    }

    let byteCount: Int
    let capacity: Int
    let pageSize: Int
    private let lock = NSLock()
    // Slots are allocated on first use. A bridge can be created before its
    // first frame, and a transient frame-size change should not immediately
    // reserve four large blocks that may never be consumed.
    private var pointers: [UnsafeMutableRawPointer?]
    private var leased: [Bool]
    private var allocatedBytes = 0

    init?(byteCount: Int) {
        let pageSize = orbitOwnedFramePageSize()
        guard let capacity = orbitOwnedFramePageRoundedCapacity(byteCount),
              byteCount > 0,
              byteCount <= orbitMaxFramePayload,
              capacity <= orbitOwnedFramePoolMaxBytes / orbitOwnedFramePoolSlotCount else {
            return nil
        }
        self.byteCount = byteCount
        self.capacity = capacity
        self.pageSize = pageSize
        self.pointers = Array(repeating: nil, count: orbitOwnedFramePoolSlotCount)
        self.leased = Array(repeating: false, count: orbitOwnedFramePoolSlotCount)
    }

    func acquire() -> Slot? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = leased.firstIndex(of: false) else { return nil }
        if pointers[index] == nil {
            // The per-pool capacity cap is checked before every allocation.
            // This keeps page padding bounded even when all four slots are
            // eventually used, while an oversized frame simply takes the
            // normal owned Data fallback in `NativeMMapBuffer.copyRGBA`.
            guard allocatedBytes <= orbitOwnedFramePoolMaxBytes - capacity,
                  orbitOwnedFramePoolBudget.reserve(capacity) else { return nil }
            var allocated: UnsafeMutableRawPointer?
            guard Darwin.posix_memalign(&allocated, pageSize, capacity) == 0,
                  let pointer = allocated else {
                orbitOwnedFramePoolBudget.release(capacity)
                return nil
            }
            pointers[index] = pointer
            allocatedBytes += capacity
        }
        leased[index] = true
        guard let pointer = pointers[index] else { return nil }
        return Slot(
            index: index,
            pointer: pointer,
            capacity: capacity,
            lease: OwnedFrameBufferLease(pool: self, index: index)
        )
    }

    /// Idempotent by design.  Foundation invokes a custom Data deallocator
    /// once per storage allocation, but retaining the guard makes cleanup safe
    /// if a future caller adds an explicit lease-release path.
    func release(index: Int) {
        lock.lock()
        guard leased.indices.contains(index), leased[index] else {
            lock.unlock()
            return
        }
        leased[index] = false
        lock.unlock()
    }

    deinit {
        pointers.compactMap { $0 }.forEach { Darwin.free($0) }
        orbitOwnedFramePoolBudget.release(allocatedBytes)
    }
}

/// One reference-counted lease for a pool slot. Both Foundation's custom
/// Data deallocator and `OwnedDisplayFrameAllocation` retain this object, so
/// an implementation-defined Data inline optimization cannot release the pool
/// slot while a Metal resource still owns the descriptor.
private final class OwnedFrameBufferLease: @unchecked Sendable {
    private let pool: OwnedFrameBufferPool
    private let index: Int

    init(pool: OwnedFrameBufferPool, index: Int) {
        self.pool = pool
        self.index = index
    }

    deinit {
        pool.release(index: index)
    }
}

private struct OwnedFramePayload: Sendable {
    let data: Data
    let allocation: OwnedDisplayFrameAllocation?
}

/// One private, bounded, sparse RGBA file owned by this bridge instance.
///
/// The file path is generated locally and is never accepted from a frame
/// header. The mapping is read-only on Swift's side; the emulator gRPC server
/// opens the same known path for each unary MMAP screenshot. `copyRGBA` makes
/// an owned `Data` copy before the caller ACKs, so rendering never depends on
/// the server's next write or on the mapping's lifetime.
private final class NativeMMapBuffer: @unchecked Sendable {
    let fileURL: URL
    private let directoryURL: URL
    private let fileDescriptor: Int32
    private let mappedAddress: UnsafeMutableRawPointer
    private let capacity: Int
    private let poolLock = NSLock()
    private var framePool: OwnedFrameBufferPool?

    init(capacity: Int = orbitMaxFramePayload) throws {
        guard capacity > 0, capacity <= orbitMaxFramePayload else {
            throw DisplayBridgeError.payloadTooLarge(capacity)
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeoMeoPlayer-mmap-\(UUID().uuidString)", isDirectory: true)
        guard Darwin.mkdir(directory.path, 0o700) == 0 else {
            throw DisplayBridgeError.invalidFrame("could not create the private MMAP directory")
        }
        let file = directory.appendingPathComponent("frame.rgba", isDirectory: false)
        let descriptor = Darwin.open(file.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw DisplayBridgeError.invalidFrame("could not create the private MMAP file")
        }
        guard ftruncate(descriptor, off_t(capacity)) == 0 else {
            Darwin.close(descriptor)
            try? FileManager.default.removeItem(at: directory)
            throw DisplayBridgeError.invalidFrame("could not size the private MMAP file")
        }
        let mapped = mmap(nil, capacity, PROT_READ, MAP_SHARED, descriptor, 0)
        guard let mappedAddress = mapped, mappedAddress != MAP_FAILED else {
            Darwin.close(descriptor)
            try? FileManager.default.removeItem(at: directory)
            throw DisplayBridgeError.invalidFrame("could not map the private MMAP file")
        }
        self.fileURL = file
        self.directoryURL = directory
        self.fileDescriptor = descriptor
        self.mappedAddress = mappedAddress
        self.capacity = capacity
    }

    func copyRGBA(width: Int, height: Int) -> OwnedFramePayload? {
        guard let byteCount = checkedRGBAByteCount(width: width, height: height), byteCount <= capacity else {
            return nil
        }

        // Copy into a reusable owned block when the frame is small enough for
        // the bounded pool.  The custom Data deallocator returns the block
        // only after every consumer has released the Data.  It is important
        // that the ACK remains after this method returns: the pool removes
        // allocator churn, but does not weaken the producer ownership fence.
        if let pooled = copyIntoOwnedPool(byteCount: byteCount) {
            return pooled
        }

        // If all pooled blocks are retained, or the frame would exceed the
        // pool's 64 MiB total budget, use the existing nonblocking fallback.
        // Data(bytes:count:) copies synchronously while the mapping remains
        // retained, so the caller can preserve the same ACK boundary.
        return OwnedFramePayload(
            data: Data(bytes: mappedAddress, count: byteCount),
            allocation: nil
        )
    }

    private func copyIntoOwnedPool(byteCount: Int) -> OwnedFramePayload? {
        let pool: OwnedFrameBufferPool
        poolLock.lock()
        if let existing = framePool, existing.byteCount == byteCount {
            pool = existing
        } else if let replacement = OwnedFrameBufferPool(byteCount: byteCount) {
            // Replacing this reference does not invalidate old leases. Their
            // Data/Metal lease owner retains the old pool until release.
            framePool = replacement
            pool = replacement
        } else {
            poolLock.unlock()
            return nil
        }
        poolLock.unlock()

        guard let slot = pool.acquire() else { return nil }
        memcpy(slot.pointer, mappedAddress, byteCount)

        // Capture a lease rather than releasing the pool directly. The
        // descriptor retains the same lease after Data is released, including
        // when Foundation chooses an inline representation for a small value.
        // No callback is performed while the pool lock is held, avoiding
        // reentrant deallocator deadlocks.
        let lease = slot.lease
        let data = Data(
            bytesNoCopy: slot.pointer,
            count: byteCount,
            deallocator: .custom { _, _ in
                _ = lease
            }
        )
        let allocation = OwnedDisplayFrameAllocation(
            pointer: slot.pointer,
            length: byteCount,
            capacity: slot.capacity,
            pageSize: pool.pageSize,
            retainedData: data,
            retainedLease: lease
        )
        return OwnedFramePayload(data: data, allocation: allocation)
    }

    deinit {
        _ = munmap(mappedAddress, capacity)
        _ = Darwin.close(fileDescriptor)
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

/// Keeps only the newest frame while the main actor is busy drawing. The
/// reader never queues one MainActor task per frame, which prevents a 60/120Hz
/// stream from growing an unbounded task backlog during a resize or hitch.
private final class FrameCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: PendingFrame?
    private var drainScheduled = false

    func offer(_ frame: PendingFrame) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        latest = frame
        guard !drainScheduled else { return false }
        drainScheduled = true
        return true
    }

    func takeLatest() -> PendingFrame? {
        lock.lock()
        defer { lock.unlock() }
        let frame = latest
        latest = nil
        return frame
    }

    /// Ends one drain. Returns true when another frame arrived while the
    /// current frame was being decoded/rendered.
    func finishDrain() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if latest != nil { return true }
        drainScheduled = false
        return false
    }

    func reset() {
        lock.lock()
        latest = nil
        drainScheduled = false
        lock.unlock()
    }
}

/// One native frame together with the host request boundary that admitted it.
/// The request boundary is deliberately host-local. It is not the guest
/// DisplayManager generation and must never be interpreted as an atomic
/// orientation transaction with the guest compositor.
struct IOSurfacePendingFrame: @unchecked Sendable {
    let frame: IOSurfaceDisplayFrame
    let requestEpoch: UInt64
}

/// Coalesces native IOSurface leases before they reach the MainActor. A lease
/// replaced here was never submitted to Metal, so it can be acknowledged
/// immediately; the latest lease remains bounded until the surface consumer
/// takes it. `replace` separates the short coalescer lock from lease
/// completion so the request-boundary lock never covers an acknowledgement.
final class IOSurfaceFrameCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: IOSurfacePendingFrame?
    private var drainScheduled = false

    func replace(_ pending: IOSurfacePendingFrame) -> (replaced: IOSurfacePendingFrame?, shouldSchedule: Bool) {
        let replaced: IOSurfacePendingFrame?
        lock.lock()
        replaced = latest
        latest = pending
        let shouldSchedule = !drainScheduled
        if shouldSchedule { drainScheduled = true }
        lock.unlock()
        return (replaced, shouldSchedule)
    }

    func offer(_ pending: IOSurfacePendingFrame) -> Bool {
        let result = replace(pending)
        result.replaced?.frame.complete()
        return result.shouldSchedule
    }

    func takeLatest() -> IOSurfacePendingFrame? {
        lock.lock()
        defer { lock.unlock() }
        let frame = latest
        latest = nil
        return frame
    }

    func finishDrain() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if latest != nil { return true }
        drainScheduled = false
        return false
    }

    /// Remove the pending lease without completing it. The caller uses this
    /// when it must complete outside another synchronization boundary.
    func takeAndReset() -> IOSurfacePendingFrame? {
        lock.lock()
        let frame = latest
        latest = nil
        drainScheduled = false
        lock.unlock()
        return frame
    }

    func reset() {
        takeAndReset()?.frame.complete()
    }
}

/// Fences the native request stream at a host invalidation boundary. A ticket
/// is captured immediately before `IOSurfaceDisplayTransport.request()` and
/// is admitted only while the same epoch is current. The boundary never holds
/// its lock across a Mach request, a Metal completion, a callback, or an
/// await. This rejects both queued stale leases and late responses from a
/// request that started before invalidation, even when their dimensions and
/// producer metadata happen to match the new orientation.
final class IOSurfaceRequestBoundary: @unchecked Sendable {
    struct Ticket: Equatable, Sendable {
        let epoch: UInt64
    }

    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var activeCoalescer: IOSurfaceFrameCoalescer?

    /// Bind tickets to the currently running worker's coalescer. This keeps a
    /// canceled worker from reusing a newly current epoch after a transport
    /// restart merely because it shares the same host boundary object.
    func activate(coalescer: IOSurfaceFrameCoalescer) {
        lock.lock()
        activeCoalescer = coalescer
        lock.unlock()
    }

    func beginRequest() -> Ticket {
        lock.lock()
        let ticket = Ticket(epoch: epoch)
        lock.unlock()
        return ticket
    }

    func isCurrent(_ ticket: Ticket) -> Bool {
        lock.lock()
        let current = ticket.epoch == epoch
        lock.unlock()
        return current
    }

    func isCurrent(_ ticket: Ticket, coalescer: IOSurfaceFrameCoalescer) -> Bool {
        lock.lock()
        let current = ticket.epoch == epoch && activeCoalescer === coalescer
        lock.unlock()
        return current
    }

    /// Advances the request epoch and removes any queued lease. Completing
    /// the removed lease happens after the boundary lock is released.
    func invalidate(coalescer: IOSurfaceFrameCoalescer) {
        lock.lock()
        epoch &+= 1
        let pending = coalescer.takeAndReset()
        lock.unlock()
        pending?.frame.complete()
    }

    /// Atomically checks the ticket and installs the lease into the bounded
    /// coalescer. Replaced or rejected leases are completed after the
    /// boundary lock is released.
    func offer(
        _ frame: IOSurfaceDisplayFrame,
        ticket: Ticket,
        coalescer: IOSurfaceFrameCoalescer
    ) -> Bool {
        lock.lock()
        guard ticket.epoch == epoch, activeCoalescer === coalescer else {
            lock.unlock()
            frame.complete()
            return false
        }
        let result = coalescer.replace(
            IOSurfacePendingFrame(frame: frame, requestEpoch: ticket.epoch)
        )
        lock.unlock()
        result.replaced?.frame.complete()
        return result.shouldSchedule
    }
}

/// Cancellation state for the native IOSurface request worker.  Capturing a
/// DispatchWorkItem from its own closure creates a retain cycle; this small
/// independently-owned flag lets stop/start fence the worker without keeping
/// the bridge or the work item alive indefinitely.
private final class IOSurfaceWorkerCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// The high-rate frame presentation channel is deliberately separate from
/// `DisplayBridge.objectWillChange`. The bridge is also observed by the host
/// toolbar, connection overlay, and device library; publishing a new image on
/// that shared object for every frame makes SwiftUI reconsider unrelated
/// controls at display rate. Only the canvas observes this store.
public struct DisplayRawFrame: Sendable, Equatable {
    /// Guest pixels are delivered in tightly packed, top-left-origin RGBA8
    /// order. The Metal presentation surface uploads this storage to its
    /// persistent texture ring, or to the explicit owned-allocation experiment
    /// when the descriptor is present; it is deliberately independent of
    /// CGImage.
    public let width: Int
    public let height: Int
    public let rgba: Data
    /// Present only for a frame copied into the bridge's page-aligned owned
    /// pool. Ordinary pipe/fallback frames leave this nil and use the
    /// persistent Metal copy ring. The descriptor is an optimization hint;
    /// the first MMAP ownership copy and ACK boundary are unchanged.
    public let ownedAllocation: OwnedDisplayFrameAllocation?
    /// The bridge sequence that accepted this frame. It is diagnostic only;
    /// presentation must always coalesce to the newest frame available.
    public let sequence: UInt64

    public init(width: Int, height: Int, rgba: Data, sequence: UInt64 = 0) {
        self.width = width
        self.height = height
        self.rgba = rgba
        self.sequence = sequence
        self.ownedAllocation = nil
    }

    init(
        width: Int,
        height: Int,
        rgba: Data,
        sequence: UInt64,
        ownedAllocation: OwnedDisplayFrameAllocation?
    ) {
        self.width = width
        self.height = height
        self.rgba = rgba
        self.sequence = sequence
        self.ownedAllocation = ownedAllocation
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.width == rhs.width
            && lhs.height == rhs.height
            && lhs.rgba == rhs.rgba
            && lhs.sequence == rhs.sequence
    }
}

private struct PendingCompressedDisplayFrame {
    let image: CGImage
    let width: Int
    let height: Int
    let sequence: UInt64
    let generation: UInt64
}

@MainActor
public final class DisplayFrameStore: ObservableObject {
    /// Creates an empty frame store for lightweight consumers such as the
    /// control editor preview.  The display bridge still installs its normal
    /// compatibility-demand callback when it owns the store.
    public init() {}

    /// A scoped request for compatibility `CGImage` delivery at the native
    /// frame rate.  The Android Metal surface does not need this demand; it
    /// consumes `rawFrame` directly.  Recording holds one token while it is
    /// subscribed to `image`, then releases it before finalizing the writer.
    @MainActor
    public final class FullRateImageDemand {
        private weak var store: DisplayFrameStore?
        private var released = false

        fileprivate init(store: DisplayFrameStore) {
            self.store = store
        }

        /// Release this demand.  The operation is idempotent so stop/cancel
        /// and writer-failure cleanup can safely converge on the same path.
        public func release() {
            guard !released else { return }
            released = true
            store?.releaseFullRateImageDemand()
        }

        /// Balance an abandoned demand token on the main actor.  Explicit
        /// lifecycle release remains the normal path; `release()` is
        /// idempotent so destruction is safe after stop/cancel cleanup.
        isolated deinit {
            release()
        }
    }

    /// The default compatibility image preview cadence.  Raw RGBA frames are
    /// still published at the bridge's full receive rate; this only bounds
    /// the legacy `CGImage`/SwiftUI preview path.
    public static let compatibilityPreviewInterval: TimeInterval = 0.25

    @Published public private(set) var image: CGImage?
    /// The latest owned RGBA frame for the native Android canvas. This
    /// publication is intentionally typed and does not construct a SwiftUI
    /// `Image`; `AndroidDisplayView` consumes it through its Metal surface.
    /// The `image` property remains for recording, library thumbnails, and
    /// existing diagnostics that explicitly need a CGImage snapshot.
    @Published public private(set) var rawFrame: DisplayRawFrame?
    /// The latest GPU-backed IOSurface frame. The lease is retained by the
    /// Metal surface until its command buffer completes; no pixel `Data` is
    /// created for this path.
    @Published public private(set) var surfaceFrame: IOSurfaceDisplayFrame?
    /// The validated orientation snapshot that belongs to the native frame
    /// channel.  The bridge updates this on the MainActor before publishing a
    /// fresh raw/IOSurface lease, so the Metal coordinator can fence its old
    /// texture ring without waiting for an unrelated SwiftUI view update.
    @Published public private(set) var nativePresentationTransform: GuestDisplayPresentationTransform?
    /// Called when a compatibility `CGImage` consumer starts or stops asking
    /// for frames. The bridge maps this demand to the explicit compatibility
    /// capture command in the IOSurface RuntimeBridge mode.
    var compatibilityDemandChanged: ((Bool) -> Void)?
    /// PNG/CGImage is a compatibility transport only. Keep at most one
    /// pending conversion and one conversion in flight so an older compressed
    /// stream cannot build an unbounded MainActor backlog behind the native
    /// Metal canvas.
    private var pendingCompressedFrame: PendingCompressedDisplayFrame?
    private var compressedConversionInFlight = false
    private var latestPresentationSequence: UInt64?
    private var presentationGeneration: UInt64 = 0
    private var fullRateImageDemandCount = 0
    private var hasCompatibilityImage = false
    private var lastCompatibilityImageUptime: TimeInterval = 0

    /// True while at least one consumer requires a compatibility image for
    /// every raw frame.  This is intentionally an ordinary state query rather
    /// than a publisher; recording owns the demand lifetime explicitly.
    public var hasFullRateImageDemand: Bool { fullRateImageDemandCount > 0 }

    /// Retain full-rate compatibility-image delivery until the returned token
    /// is released.  Callers should retain the token before subscribing to
    /// `$image` so the first frame observed by the subscriber follows the same
    /// demand policy as subsequent frames.
    public func retainFullRateImageDemand() -> FullRateImageDemand {
        let wasEmpty = fullRateImageDemandCount == 0
        fullRateImageDemandCount += 1
        if wasEmpty { compatibilityDemandChanged?(true) }
        return FullRateImageDemand(store: self)
    }

    fileprivate func releaseFullRateImageDemand() {
        let wasActive = fullRateImageDemandCount > 0
        fullRateImageDemandCount = max(0, fullRateImageDemandCount - 1)
        if wasActive, fullRateImageDemandCount == 0 { compatibilityDemandChanged?(false) }
    }

    /// Returns whether the compatibility path should build a `CGImage` for a
    /// raw RGBA frame accepted at `uptime`. The first frame and a resize are
    /// always admitted so connection overlays and library previews have a
    /// correctly sized image; normal preview frames are then limited to about
    /// four per second.
    func shouldGenerateCompatibilityImage(
        at uptime: TimeInterval,
        dimensionsChanged: Bool = false
    ) -> Bool {
        guard !dimensionsChanged else { return true }
        guard fullRateImageDemandCount == 0 else { return true }
        guard hasCompatibilityImage else { return true }
        return uptime - lastCompatibilityImageUptime >= Self.compatibilityPreviewInterval
    }

    /// Records a successfully generated compatibility image for the preview
    /// cadence.  Failed image construction deliberately does not advance the
    /// cadence, allowing the next valid raw frame to retry.
    func didGenerateCompatibilityImage(at uptime: TimeInterval) {
        hasCompatibilityImage = true
        lastCompatibilityImageUptime = uptime
    }

    /// The latest image is owned by the store. This method is internal so the
    /// RuntimeBridge boundary remains the only producer while tests can still
    /// exercise the presentation channel without starting a guest.
    func present(_ image: CGImage) {
        presentationGeneration &+= 1
        pendingCompressedFrame = nil
        latestPresentationSequence = nil
        if rawFrame != nil { rawFrame = nil }
        if surfaceFrame != nil { surfaceFrame = nil }
        hasCompatibilityImage = true
        self.image = image
    }

    /// Publishes a frame to the native canvas path and, when supplied, updates
    /// the compatibility CGImage path. The data is already owned by the MMAP
    /// reader, so this method does not copy the RGBA payload. A nil image is a
    /// deliberate low-rate preview skip and preserves the last snapshot.
    func present(rawFrame: DisplayRawFrame, image: CGImage?) {
        presentationGeneration &+= 1
        pendingCompressedFrame = nil
        latestPresentationSequence = rawFrame.sequence
        if surfaceFrame != nil { surfaceFrame = nil }
        self.rawFrame = rawFrame
        // A nil compatibility image means this raw frame was intentionally
        // throttled.  Preserve the latest preview for overlays/library cards
        // while the Metal surface receives every raw frame above.
        if let image {
            hasCompatibilityImage = true
            self.image = image
        }
    }

    func present(surfaceFrame: IOSurfaceDisplayFrame) {
        presentationGeneration &+= 1
        pendingCompressedFrame = nil
        latestPresentationSequence = surfaceFrame.metadata.sequence
        if rawFrame != nil { rawFrame = nil }
        self.surfaceFrame = surfaceFrame
    }

    /// Updates only the compatibility snapshot. An IOSurface transport may
    /// request an occasional CGImage for a thumbnail, recorder, or diagnostic
    /// overlay; that request must never clear or replace the zero-copy frame
    /// currently owned by the Metal surface.
    func presentCompatibilityImage(_ image: CGImage) {
        hasCompatibilityImage = true
        self.image = image
    }

    /// Remove only the native frame channel while retaining the last
    /// compatibility snapshot for thumbnails/recording. Orientation changes
    /// use this fence so an old raw/IOSurface lease cannot be redrawn through
    /// an identity or stale UV mapping while the next frame is validated.
    func clearNativeFrame() {
        presentationGeneration &+= 1
        pendingCompressedFrame = nil
        latestPresentationSequence = nil
        rawFrame = nil
        surfaceFrame = nil
    }

    /// Fence a conversion that has not reached the native frame channel yet,
    /// while retaining the last validated frame for the visible freeze during
    /// an orientation transition. The next valid transform calls
    /// `clearNativeFrame()` before admitting the next native lease.
    func fencePendingNativeFrame() {
        presentationGeneration &+= 1
        pendingCompressedFrame = nil
    }

    /// Compatibility path for older RuntimeBridge PNG frames. The CGImage is
    /// kept for recording/thumbnail consumers immediately, while its bounded
    /// RGBA conversion happens off the MainActor and is published to the same
    /// typed Metal channel when it is still the newest frame.
    func present(
        compressedImage image: CGImage,
        width: Int,
        height: Int,
        sequence: UInt64
    ) {
        latestPresentationSequence = sequence
        hasCompatibilityImage = true
        self.image = image
        pendingCompressedFrame = PendingCompressedDisplayFrame(
            image: image,
            width: width,
            height: height,
            sequence: sequence,
            generation: presentationGeneration
        )
        startCompressedConversionIfNeeded()
    }

    func clear() {
        presentationGeneration &+= 1
        pendingCompressedFrame = nil
        latestPresentationSequence = nil
        rawFrame = nil
        surfaceFrame = nil
        nativePresentationTransform = nil
        image = nil
        hasCompatibilityImage = false
        lastCompatibilityImageUptime = 0
    }

    /// Publish the orientation snapshot used by the native canvas. This is a
    /// low-rate state change (orientation/geometry only), separate from the
    /// high-rate frame publishers above.
    func updateNativePresentationTransform(_ transform: GuestDisplayPresentationTransform?) {
        guard nativePresentationTransform != transform else { return }
        nativePresentationTransform = transform
    }

    private func startCompressedConversionIfNeeded() {
        guard !compressedConversionInFlight,
              let pending = pendingCompressedFrame else { return }
        pendingCompressedFrame = nil
        compressedConversionInFlight = true
        let conversion = Task.detached(priority: .userInitiated) {
            Self.rgbaData(
                from: pending.image,
                width: pending.width,
                height: pending.height
            )
        }
        Task { @MainActor [weak self] in
            let rgba = await conversion.value
            self?.finishCompressedConversion(
                rgba: rgba,
                width: pending.width,
                height: pending.height,
                sequence: pending.sequence,
                generation: pending.generation
            )
        }
    }

    private func finishCompressedConversion(
        rgba: Data?,
        width: Int,
        height: Int,
        sequence: UInt64,
        generation: UInt64
    ) {
        compressedConversionInFlight = false
        if generation == presentationGeneration,
           latestPresentationSequence == sequence {
            if let rgba {
                rawFrame = DisplayRawFrame(
                    width: width,
                    height: height,
                    rgba: rgba,
                    sequence: sequence
                )
            } else {
                // A failed conversion must not leave the previous guest
                // image presented forever. The CGImage compatibility channel
                // remains available to recording/thumbnail consumers.
                rawFrame = nil
            }
        }
        if pendingCompressedFrame != nil {
            startCompressedConversionIfNeeded()
        }
    }

    private nonisolated static func rgbaData(
        from image: CGImage,
        width: Int,
        height: Int
    ) -> Data? {
        guard width > 0, height > 0,
              let expectedBytes = checkedRGBAByteCount(width: width, height: height) else {
            return nil
        }
        var data = Data(count: expectedBytes)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        let rendered = data.withUnsafeMutableBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            // CoreGraphics writes the bitmap's first memory row from the
            // image's top row for this CGImage-backed context. This matches
            // the top-left-origin contract of DisplayRawFrame and Metal's
            // texture coordinates, so no extra per-frame swizzle is needed.
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? data : nil
    }
}

/// Main-actor display/input bridge for the Android Emulator gRPC controller.
///
/// `image` is produced by the emulator's screenshot RPC through RuntimeBridge.
/// The bridge prefers serialized unary MMAP frames, and falls back to the
/// existing stream when the server or an older bridge cannot use MMAP. It is
/// never an ADB screenshot or a placeholder. Input methods send `sendTouch`,
/// `sendKey`, and `setClipboard` commands through the same authenticated
/// RuntimeBridge process. The bridge owns a session generation so frames from
/// a stopped/replaced emulator cannot be applied to a new player window.
/// One bounded, one-shot preview captured from the current display lease. The
/// production Metal surface is read only under an IOSurfaceDisplayFrame
/// readback pin, then the pin is released before PNG encoding. If no cached
/// lease exists, the older authenticated diagnostic transport is used as a
/// bounded fallback; neither path retains a compatibility demand.
public struct DisplayDiagnosticSnapshot: Sendable {
    public let pngData: Data
    public let sequence: UInt64
    public let generation: UInt64
    public let capturedAtUptime: TimeInterval

    public init(
        pngData: Data,
        sequence: UInt64,
        generation: UInt64,
        capturedAtUptime: TimeInterval
    ) {
        self.pngData = pngData
        self.sequence = sequence
        self.generation = generation
        self.capturedAtUptime = capturedAtUptime
    }
}

public enum DisplayDiagnosticSnapshotError: LocalizedError, Equatable, Sendable {
    case surfaceUnavailable
    case sessionChanged
    case invalidImage

    public var errorDescription: String? {
        switch self {
        case .surfaceUnavailable:
            return "The native Android display snapshot is unavailable for this session."
        case .sessionChanged:
            return "The Android session changed while the preview was being captured."
        case .invalidImage:
            return "The native Android display returned an invalid preview image."
        }
    }
}

@MainActor
public final class DisplayBridge: ObservableObject {
    enum StaleRecoveryDecision: Equatable {
        case waiting
        case recover
        case exhausted
    }

    private enum StartReason {
        case external
        case legacyPipeFallback
        case staleRecovery(nonce: UInt64)
    }

    private struct StartConfiguration {
        let grpcPort: Int
        let tokenFile: URL?
        let discoveryDirectory: URL?
        let preferMMap: Bool
        let maxFPS: Int
        let guestTargetFPS: Int
        let runtimeBridgeScript: URL?
        let runtimePython: URL?
        let surfaceServiceName: String?
        let surfaceServerPID: Int32?
        let requireGuestDisplayOrientation: Bool
    }

    /// A transport-only recovery keeps the RuntimeBridge watcher/guest epoch
    /// alive. Preserve a presentation only when that epoch has already been
    /// paired with a native frame; a pending or unavailable watcher event
    /// must still fail closed and wait for a fresh orientation/frame pair.
    private var canPreserveGuestDisplayPresentation: Bool {
        requiresGuestDisplayOrientation
            && guestDisplayOrientationAvailable
            && presentationTransform != nil
            && !orientationNeedsFreshRawFrame
            && guestDisplayOrientationState?.isAvailable == true
    }

    /// A five-second gap is long enough to distinguish a stalled stream from
    /// ordinary frame coalescing, while matching the host validation observer
    /// stale-metrics boundary. The same bounded interval is used for a stream
    /// that was established and then stopped producing headers.
    static let staleFrameRecoveryInterval: TimeInterval = 5.0
    /// Keep the existing first-frame grace intact. SDK first boot and the
    /// RuntimeBridge/gRPC handshake can take a long time before the first
    /// accepted frame; a live process must not be restarted during that
    /// window merely because no frame has crossed the pipe yet.
    static let firstFrameRecoveryGraceInterval: TimeInterval = 60.0
    static let maximumAutomaticStaleRecoveries = 1

    static func isMMapAckTimeoutFallback(_ message: String) -> Bool {
        let normalized = message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.contains("mmap frame ack timed out")
            && normalized.contains("falling back to pipe")
    }

    static func staleRecoveryDecision(
        currentUptime: TimeInterval,
        lastFrameArrivalUptime: TimeInterval,
        hasEstablishedFrame: Bool,
        observedAckTimeoutFallback _: Bool,
        recoveryAttempts: Int,
        expectedGeneration: UInt64,
        currentGeneration: UInt64,
        frameConsumptionEnabled: Bool = true,
        frameConsumptionPaused: Bool = false,
        frameConsumptionOccluded: Bool = false,
        startupUptime: TimeInterval = 0,
        recoveryBaselineUptime: TimeInterval? = nil
    ) -> StaleRecoveryDecision {
        guard expectedGeneration == currentGeneration,
              frameConsumptionEnabled,
              !frameConsumptionPaused,
              !frameConsumptionOccluded,
              currentUptime.isFinite,
              currentUptime >= 0 else {
            return .waiting
        }

        // A pause/occlusion transition establishes a new observation
        // boundary. Do not count silence from before the host resumed frame
        // consumption as evidence that the RuntimeBridge is wedged.
        let baseline = recoveryBaselineUptime.flatMap { value in
            value.isFinite && value >= 0 ? value : nil
        }
        if hasEstablishedFrame {
            let effectiveLastFrame = max(lastFrameArrivalUptime, baseline ?? 0)
            guard lastFrameArrivalUptime > 0,
                  lastFrameArrivalUptime.isFinite,
                  effectiveLastFrame.isFinite,
                  currentUptime >= effectiveLastFrame,
                  currentUptime - effectiveLastFrame >= staleFrameRecoveryInterval else {
                return .waiting
            }
        } else {
            let effectiveStartup = max(startupUptime, baseline ?? 0)
            guard startupUptime.isFinite,
                  effectiveStartup > 0,
                  currentUptime >= effectiveStartup,
                  currentUptime - effectiveStartup >= firstFrameRecoveryGraceInterval else {
                return .waiting
            }
        }
        return recoveryAttempts < maximumAutomaticStaleRecoveries ? .recover : .exhausted
    }

    /// Latest compatibility image snapshot for lifecycle/diagnostic consumers.
    /// RGBA frames update this at first-frame/preview cadence unless a
    /// recorder has retained full-rate image demand. It is not `@Published`:
    /// frame-rate presentation belongs to `frameStore`, so a frame cannot
    /// invalidate the host toolbar or other bridge observers.
    public private(set) var image: CGImage?
    /// High-rate presentation channel used by the Android canvas. Keeping it
    /// as a stable child observable object limits SwiftUI invalidation to the
    /// leaf that renders guest pixels.
    public let frameStore: DisplayFrameStore
    @Published public private(set) var fps: Double = 0
    /// The Android compositor target requested from the guest. This remains
    /// independent from the host window's capture/request cadence.
    @Published public private(set) var guestTargetFPS: Int = DisplayFrameRatePolicy.conservativeFallback
    /// The maximum refresh rate advertised by the screen containing the
    /// player window. A missing value means AppKit has not supplied a usable
    /// screen limit yet; the native worker then uses its conservative
    /// fallback request budget.
    @Published public private(set) var windowMaximumFPS: Int?
    /// Native IOSurface request cadence derived from the guest target and the
    /// current player window screen. This is a request budget, not a physical
    /// scan-out measurement.
    @Published public private(set) var nativeRequestFPS: Int = DisplayFrameRatePolicy.conservativeFallback
    /// Legacy MMAP/compatibility screenshot cadence. It is intentionally
    /// separate from `nativeRequestFPS` and remains bounded at 60 Hz.
    @Published public private(set) var compatCaptureFPS: Int = DisplayFrameRatePolicy.conservativeFallback
    @Published public private(set) var status: String = "stopped"
    /// Logical guest dimensions used by host layout and input. Native frame
    /// storage continues to retain the raw physical dimensions.
    @Published public private(set) var frameSize: CGSize = .zero
    /// Raw dimensions of the most recent native guest frame.
    @Published public private(set) var rawFrameSize: CGSize = .zero
    /// Validated logical-to-physical mapping consumed by Metal and logical
    /// input. Nil means that the current frame is not orientation-ready.
    @Published public private(set) var presentationTransform: GuestDisplayPresentationTransform?
    /// Input is admitted only after a native frame validates watcher geometry.
    @Published public private(set) var guestDisplayOrientationAvailable = false
    /// Bounded, actionable orientation diagnostic for lifecycle/UI owners.
    @Published public private(set) var guestDisplayOrientationError: String?
    @Published public private(set) var lastError: String?
    @Published public private(set) var guestClipboard: String?
    /// True only after a valid MMAP frame was copied into owned `Data` and its
    /// sequence ACK was written. A pipe fallback sets it back to false.
    public private(set) var usesSharedMemory = false
    /// The most recent bounded RuntimeBridge explanation for why the display
    /// did not stay on MMAP. This is diagnostic state, not an acceptance
    /// signal: `usesSharedMemory` remains true only after the native reader
    /// copied and ACKed a valid MMAP frame. The value intentionally survives a
    /// later pipe `streaming` status so a caller can report the actual fallback
    /// reason after the first visible frame arrives.
    public private(set) var mmapFallbackDiagnostic: String?
    /// Set when RuntimeBridge cannot keep the persistent input stream and
    /// falls back to serialized unary input RPCs.
    @Published public private(set) var inputTransportDiagnostic: String?
    /// Current stop/start generation, exposed so a macro recorder can reject
    /// stale observations after a session replacement.
    public var sessionGeneration: UInt64 { generation }
    /// Native IOSurface sessions can require an orientation watcher before
    /// accepting coordinate input. Legacy pipe/MMAP callers keep the
    /// identity-compatible input path unless they opt in explicitly.
    public private(set) var requiresGuestDisplayOrientation = false
    /// Monotonic count of valid frames accepted by the current bridge run.
    /// This is intentionally diagnostic state rather than a published SwiftUI
    /// property: callers that need a transport proof can sample it on the
    /// MainActor without invalidating the host surface at display rate.
    public private(set) var frameSequence: UInt64 = 0
    /// True once either the serialized frame path or the native IOSurface
    /// path has accepted a valid guest frame. This remains separate from the
    /// optional CGImage snapshot because zero-copy display mode intentionally
    /// does not manufacture one for the player overlay.
    public var hasReceivedFrame: Bool { hasEstablishedFrame }
    /// A retained image must not keep guest keyboard capture alive when the
    /// connection needs a host recovery action.
    public var hasFatalDisplayError: Bool {
        lastError != nil && (status == "error" || status == "exited")
    }
    /// True when a managed native display can restart only its orientation
    /// watcher without tearing down the authenticated RuntimeBridge or the
    /// last valid IOSurface lease.  This is deliberately narrow: a watcher
    /// failure may leave the guest compositor idle, so rebuilding the bridge
    /// would discard the visible frame and wait indefinitely for a new dirty
    /// frame.  Callers must still fence input through the orientation barrier;
    /// this predicate only authorizes retaining the display transport.
    public var canRestartGuestDisplayWatcherWithoutTransportReset: Bool {
        guard requiresGuestDisplayOrientation,
              hasEstablishedFrame,
              process?.isRunning == true,
              sessionID != nil,
              surfaceServiceName != nil,
              surfaceServerPID != nil,
              surfaceTransport != nil else {
            return false
        }
        return status == "streaming" || status == "waiting for display orientation"
    }
    /// Monotonic host uptime at which the most recent valid frame was accepted.
    /// Zero means that this bridge run has not received a valid frame yet.
    public private(set) var lastFrameArrivalUptime: TimeInterval = 0
    /// Whether the host currently expects this bridge to consume periodic
    /// frames. The default keeps the existing display behavior; lifecycle
    /// owners should disable it while the guest is paused or while its
    /// presentation surface is hidden/occluded.
    public private(set) var frameConsumptionEnabled = true
    /// Host-side pause state for frame consumption. This does not pause the
    /// Android guest; it only prevents silence during an intentional host
    /// pause from being treated as a transport failure.
    public private(set) var frameConsumptionPaused = false
    /// Host-side occlusion state for frame consumption. An occluded window
    /// may retain its last Metal lease without asking the transport for new
    /// work, so automatic recovery is suspended until it becomes visible.
    public private(set) var frameConsumptionOccluded = false
    /// True when automatic recovery is allowed to use frame-arrival silence
    /// as a transport signal for the current host lifecycle state.
    public var isFrameConsumptionActive: Bool {
        frameConsumptionEnabled
            && !frameConsumptionPaused
            && !frameConsumptionOccluded
    }
    /// Called on the MainActor after a command enters the bounded input writer.
    /// Macro playback should clear this callback or disable recording first.
    public var inputObserver: ((InputObservation) -> Void)?
    /// Logical-coordinate input observations for macro recording. The legacy
    /// observer remains physical for compatibility with existing diagnostics.
    public var logicalInputObserver: ((InputObservation) -> Void)?
    /// Receives actual getSensor/setSensor/shake responses from the
    /// RuntimeBridge service. Enqueue acceptance is reported by the Bool
    /// returned from the sensor methods; this observer is the service-level
    /// result and therefore can carry a gRPC/status failure explicitly.
    public var sensorObserver: ((MotionSensorBridgeResponse) -> Void)?
    /// The latest bounded motion-sensor service failure. This is separate from
    /// the display diagnostic so a sensor command cannot overwrite it.
    @Published public private(set) var lastSensorError: MotionSensorError?
    /// The latest service-level response, including an explicit error or
    /// cancellation. SwiftUI sensor surfaces can observe this value without
    /// taking ownership of `sensorObserver`.
    @Published public private(set) var lastSensorResponse: MotionSensorBridgeResponse?
    /// The request ID of the most recent sensor command accepted by the
    /// bounded input writer. A locally rejected enqueue never replaces this
    /// value, so callers can capture it only after a sensor method returns
    /// `true` and match the eventual service response exactly.
    public private(set) var lastEnqueuedSensorRequestID: String?

    public typealias GuestDisplayPresentationChangeHandler = (
        _ oldTransform: GuestDisplayPresentationTransform?,
        _ newTransform: GuestDisplayPresentationTransform?
    ) -> Void

    private var presentationChangeObservers: [UUID: GuestDisplayPresentationChangeHandler] = [:]

    private var process: Process?
    private var stdout: FileHandle?
    private var stderr: FileHandle?
    private var inputWriter: BridgeInputWriter?
    private var mmapBuffer: NativeMMapBuffer?
    private var surfaceTransport: IOSurfaceDisplayTransport?
    private var surfaceWorker: DispatchWorkItem?
    private var surfaceWorkerCancellation: IOSurfaceWorkerCancellation?
    /// At most one authenticated current-frame demand may be in flight. A
    /// newer orientation/reconnect event marks a retry instead of issuing a
    /// second Mach request concurrently; the completion then coalesces that
    /// retry against the newest host request epoch.
    private var currentFrameRequestInFlight = false
    private var currentFrameRequestNeedsRetry = false
    private var surfaceServiceName: String?
    private var surfaceServerPID: Int32?
    private var sessionID: String?
    private var generation: UInt64 = 0
    private var sensorRequestCounter: UInt64 = 0
    private var pendingSensorRequests: [String: (operation: MotionSensorOperation, sensor: MotionSensorKind)] = [:]
    private var frameArrivalTimes: [TimeInterval] = []
    private var frameCoalescer = FrameCoalescer()
    private var surfaceFrameCoalescer = IOSurfaceFrameCoalescer()
    /// Host-local request fence for the managed IOSurface path. This remains
    /// separate from both the guest watcher generation and producer metadata.
    private let surfaceRequestBoundary = IOSurfaceRequestBoundary()
    private var stderrDiagnostic: String?
    private var firstFrameWatchdog: Task<Void, Never>?
    private var staleFrameRecoveryTask: Task<Void, Never>?
    private var frameRateFreshnessTask: Task<Void, Never>?
    private var staleRecoveryInFlight = false
    private var staleRecoveryAttempts = 0
    private var staleRecoveryNonce: UInt64 = 0
    private var didObserveMMapAckTimeoutFallback = false
    private var hasEstablishedFrame = false
    private var runStartedUptime: TimeInterval = 0
    /// Reset whenever frame consumption is intentionally suspended. This
    /// prevents silence from before a pause/occlusion transition from
    /// immediately triggering recovery when the surface resumes.
    private var recoveryBaselineUptime: TimeInterval?
    private var currentRunLaunchedMMap = false
    private var guestDisplayOrientationState: GuestDisplayOrientationState?
    private var lastGuestDisplayOrientationGeneration: UInt64?
    /// Keep the last validated logical size while a watcher transition is
    /// waiting for its next native frame. This prevents the host window from
    /// bouncing through the raw physical aspect ratio during that short
    /// input/display fence.
    private var lastValidLogicalFrameSize: CGSize = .zero
    /// A watcher reset must wait for a frame from the new watcher/display
    /// epoch before reusing a matching raw size from the previous epoch.
    private var orientationNeedsFreshRawFrame = true
    /// Physical contacts are tracked at the wire boundary so every input
    /// owner can be released before a new orientation becomes visible.
    private var activePhysicalTouches: [Int: TouchPoint] = [:]
    private var lastFPSPublishUptime: TimeInterval = 0
    private let fpsPublishInterval: TimeInterval = 0.25
    private var configuredRuntimeBridgeScript: URL?
    private var configuredRuntimePython: URL?
    private var activeStartConfiguration: StartConfiguration?
    /// Shared between the MainActor window lifecycle and the background
    /// IOSurface request worker. Updating its screen limit never restarts the
    /// authenticated transport or invalidates an in-flight lease.
    private let captureCadence = DisplayCaptureCadence(
        guestTargetFPS: DisplayFrameRatePolicy.conservativeFallback
    )
    public init() {
        frameStore = DisplayFrameStore()
        frameStore.compatibilityDemandChanged = { [weak self] enabled in
            self?.updateSurfaceCompatibilityDemand(enabled: enabled)
        }
    }

    /// The current native/compatibility cadence values for diagnostics and
    /// host surface lifecycle owners. `nativeRequestFPS` is the IOSurface
    /// worker's request budget; it must not be presented as physical display
    /// FPS.
    public var displayFrameRateSnapshot: DisplayFrameRateSnapshot {
        captureCadence.snapshot()
    }

    /// Apply the maximum refresh rate of the screen containing the player.
    /// AppKit may deliver this more than once while moving a window or when
    /// display parameters change, so the holder deduplicates equivalent
    /// updates. The worker reads the next snapshot between requests and does
    /// not restart the transport.
    @discardableResult
    public func updateWindowMaximumFPS(_ value: Int?) -> Bool {
        windowMaximumFPS = DisplayFrameRatePolicy.normalizedWindowMaximumFPS(value)
        let changed = captureCadence.update(windowMaximumFPS: value)
        if changed { publishCadenceSnapshot() }
        return changed
    }

    /// Update the host's frame-consumption lifecycle gate. Automatic bridge
    /// recovery is meaningful only while the host is actively asking for
    /// periodic frames; guest pause and AppKit occlusion therefore suspend
    /// the watchdog and establish a fresh silence baseline on resume.
    @discardableResult
    public func updateFrameConsumption(
        enabled: Bool? = nil,
        paused: Bool? = nil,
        occluded: Bool? = nil
    ) -> Bool {
        let nextEnabled = enabled ?? frameConsumptionEnabled
        let nextPaused = paused ?? frameConsumptionPaused
        let nextOccluded = occluded ?? frameConsumptionOccluded
        let changed = nextEnabled != frameConsumptionEnabled
            || nextPaused != frameConsumptionPaused
            || nextOccluded != frameConsumptionOccluded
        guard changed else { return false }

        frameConsumptionEnabled = nextEnabled
        frameConsumptionPaused = nextPaused
        frameConsumptionOccluded = nextOccluded
        let now = ProcessInfo.processInfo.systemUptime
        recoveryBaselineUptime = now
        if isFrameConsumptionActive {
            startStaleFrameRecoveryWatchdogIfNeeded()
        } else {
            // Also fence a replacement that already passed the watchdog's
            // decision and is awaiting stop/start. Cancelling only the task
            // would leave that in-flight recovery authorized by its old
            // consumption state.
            invalidateStaleRecovery()
        }
        return true
    }

    public func setFrameConsumptionEnabled(_ enabled: Bool) {
        _ = updateFrameConsumption(enabled: enabled)
    }

    public func setFrameConsumptionPaused(_ paused: Bool) {
        _ = updateFrameConsumption(paused: paused)
    }

    public func setFrameConsumptionOccluded(_ occluded: Bool) {
        _ = updateFrameConsumption(occluded: occluded)
    }

    private func publishCadenceSnapshot() {
        let snapshot = captureCadence.snapshot()
        guestTargetFPS = snapshot.guestTargetFPS
        windowMaximumFPS = snapshot.windowMaximumFPS
        nativeRequestFPS = snapshot.nativeRequestFPS
        compatCaptureFPS = snapshot.compatCaptureFPS
    }

    /// Register a synchronous presentation-change observer. The observer is
    /// invoked on the MainActor before the bridge publishes a new transform,
    /// allowing input owners to release logical contacts through the old
    /// mapping. The returned token must be removed when the owner is detached.
    @discardableResult
    public func addGuestDisplayPresentationChangeObserver(
        _ observer: @escaping GuestDisplayPresentationChangeHandler
    ) -> UUID {
        let token = UUID()
        presentationChangeObservers[token] = observer
        return token
    }

    public func removeGuestDisplayPresentationChangeObserver(_ token: UUID) {
        presentationChangeObservers.removeValue(forKey: token)
    }

    /// Captures one authenticated IOSurface frame for a diagnostic/editor
    /// preview. The current production lease is preferred, which avoids a
    /// second transport client competing with the display worker on a static
    /// frame. The bounded CPU readback runs off the MainActor and its scoped
    /// pin is released before PNG encoding. Callers should invoke this only on
    /// open or on an explicit Refresh action.
    public func captureDiagnosticSnapshot(
        timeoutMilliseconds: UInt32 = 1_000
    ) async throws -> DisplayDiagnosticSnapshot {
        let retainedFrame = frameStore.surfaceFrame
        // Acquire the readback fence while the cached frame is still the
        // selected production lease. If the store contained a frame but it
        // was completed concurrently, report a stale cache rather than
        // opening a second diagnostic transport client.
        let retainedReadbackPin = retainedFrame?.beginReadback()
        if retainedFrame != nil, retainedReadbackPin == nil {
            throw DisplayDiagnosticSnapshotError.surfaceUnavailable
        }
        let fallbackService = surfaceServiceName
        let fallbackPID = surfaceServerPID
        guard retainedFrame != nil
                || (fallbackService != nil && (fallbackPID ?? 0) > 0) else {
            throw DisplayDiagnosticSnapshotError.surfaceUnavailable
        }
        let runGeneration = generation
        let runSessionID = sessionID
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-preview-\(UUID().uuidString).png")

        let snapshot = try await Task.detached(priority: .utility) {
            defer { try? FileManager.default.removeItem(at: outputURL) }
            defer { retainedReadbackPin?.release() }
            let result: IOSurfaceSnapshot.Result
            if let retainedFrame {
                guard let retainedReadbackPin else {
                    throw IOSurfaceSnapshot.Error.noFrame
                }
                // The pin was acquired before this task was detached. A
                // stale cached frame is an honest diagnostic failure; it
                // must not be converted into a competing second subscriber.
                result = try IOSurfaceSnapshot.capture(
                    frame: retainedFrame,
                    readbackPin: retainedReadbackPin,
                    outputURL: outputURL
                )
            } else {
                guard let fallbackService,
                      let fallbackPID,
                      fallbackPID > 0 else {
                    throw IOSurfaceSnapshot.Error.noFrame
                }
                result = try IOSurfaceSnapshot.capture(
                    serviceName: fallbackService,
                    expectedServerPID: fallbackPID,
                    outputURL: outputURL,
                    timeoutMilliseconds: timeoutMilliseconds
                )
            }
            let pngData = try Data(contentsOf: result.outputURL, options: [.mappedIfSafe])
            return DisplayDiagnosticSnapshot(
                pngData: pngData,
                sequence: result.sequence,
                generation: result.generation,
                capturedAtUptime: ProcessInfo.processInfo.systemUptime
            )
        }.value

        guard generation == runGeneration, sessionID == runSessionID else {
            throw DisplayDiagnosticSnapshotError.sessionChanged
        }
        return snapshot
    }

    /// Start a bridge using either a raw token file or an emulator discovery
    /// file containing `grpc.token`. A nil token is valid for plaintext local
    /// gRPC when the emulator was started without `-grpc-use-token`. `maxFPS`
    /// is retained as the bounded compatibility/MMAP capture rate; native
    /// IOSurface requests use `guestTargetFPS` plus the live player-window
    /// screen limit.
    public func start(
        grpcPort: Int,
        tokenFile: URL? = nil,
        preferMMap: Bool = true,
        maxFPS: Int = DisplayFrameRatePolicy.conservativeFallback,
        guestTargetFPS: Int? = nil,
        requireGuestDisplayOrientation: Bool = false
    ) async throws {
        try await start(
            grpcPort: grpcPort,
            tokenFile: tokenFile,
            discoveryDirectory: nil,
            preferMMap: preferMMap,
            maxFPS: maxFPS,
            guestTargetFPS: guestTargetFPS,
            requireGuestDisplayOrientation: requireGuestDisplayOrientation
        )
    }

    /// Variant used by a runtime session that keeps `grpc.token` in a private
    /// discovery directory. The directory itself is passed through; Python
    /// resolves its `grpc.token`/discovery file without looking at `~/.android`.
    /// The compatibility/MMAP rate and native guest target remain separate so
    /// a 240 Hz guest target is not reduced by an unrelated host display.
    public func start(
        grpcPort: Int,
        tokenFile: URL?,
        discoveryDirectory: URL?,
        preferMMap: Bool = true,
        maxFPS: Int = DisplayFrameRatePolicy.conservativeFallback,
        guestTargetFPS: Int? = nil,
        runtimeBridgeScript: URL? = nil,
        runtimePython: URL? = nil,
        surfaceServiceName: String? = nil,
        surfaceServerPID: Int32? = nil,
        requireGuestDisplayOrientation: Bool = false
    ) async throws {
        try await start(
            grpcPort: grpcPort,
            tokenFile: tokenFile,
            discoveryDirectory: discoveryDirectory,
            preferMMap: preferMMap,
            maxFPS: maxFPS,
            guestTargetFPS: guestTargetFPS,
            runtimeBridgeScript: runtimeBridgeScript,
            runtimePython: runtimePython,
            surfaceServiceName: surfaceServiceName,
            surfaceServerPID: surfaceServerPID,
            requireGuestDisplayOrientation: requireGuestDisplayOrientation,
            reason: .external
        )
    }

    private func start(
        grpcPort: Int,
        tokenFile: URL?,
        discoveryDirectory: URL?,
        preferMMap: Bool,
        maxFPS: Int,
        guestTargetFPS: Int?,
        runtimeBridgeScript: URL?,
        runtimePython: URL?,
        surfaceServiceName: String?,
        surfaceServerPID: Int32?,
        requireGuestDisplayOrientation: Bool,
        reason: StartReason
    ) async throws {
        guard (1...65_535).contains(grpcPort) else {
            throw DisplayBridgeError.invalidPort(grpcPort)
        }
        guard DisplayFrameRatePolicy.supportedRange.contains(maxFPS) else {
            throw DisplayBridgeError.invalidFrameRate(maxFPS)
        }
        let normalizedGuestTargetFPS = DisplayFrameRatePolicy.normalizedAndroidTargetFPS(
            requested: guestTargetFPS ?? maxFPS
        )
        let preserveGuestDisplayPresentation = {
            guard case .staleRecovery = reason else { return false }
            return requireGuestDisplayOrientation && canPreserveGuestDisplayPresentation
        }()

        switch reason {
        case .external:
            // A new caller-owned engine connection starts a fresh bounded
            // recovery budget. Internal fallback/recovery starts below keep
            // the budget so a stalled stream cannot restart indefinitely.
            staleRecoveryAttempts = 0
            let drainGeneration = generation
            invalidateStaleRecovery()
            let claimedNonce = staleRecoveryNonce
            await stopAndDrain(cancelStaleRecovery: false)
            guard staleRecoveryNonce == claimedNonce,
                  generation == drainGeneration &+ 1 else {
                throw CancellationError()
            }
        case .legacyPipeFallback:
            let drainGeneration = generation
            let callerNonce = staleRecoveryNonce
            cancelStaleFrameRecoveryTask()
            await stopAndDrain(cancelStaleRecovery: false)
            guard staleRecoveryNonce == callerNonce,
                  generation == drainGeneration &+ 1 else {
                throw CancellationError()
            }
        case .staleRecovery(let nonce):
            guard nonce == staleRecoveryNonce else { throw CancellationError() }
            let drainGeneration = generation
            // The watchdog task invokes this method after clearing its own
            // task handle. Keep its nonce alive while replacing the process.
            cancelStaleFrameRecoveryTask()
            await stopAndDrain(
                cancelStaleRecovery: false,
                preserveGuestDisplayPresentation: preserveGuestDisplayPresentation
            )
            guard nonce == staleRecoveryNonce,
                  generation == drainGeneration &+ 1 else {
                throw CancellationError()
            }
        }

        // A reconnect can arrive while the previous RuntimeBridge is still
        // unwinding its gRPC callbacks. Give that process a bounded chance to
        // receive `stop` and close its stream before starting a new session.
        generation &+= 1
        let runID = generation
        let session = UUID().uuidString.lowercased()
        runStartedUptime = ProcessInfo.processInfo.systemUptime
        recoveryBaselineUptime = isFrameConsumptionActive ? runStartedUptime : nil
        sessionID = session
        image = nil
        frameStore.clear()
        if preserveGuestDisplayPresentation,
           let presentationTransform {
            frameStore.updateNativePresentationTransform(presentationTransform)
        }
        if !preserveGuestDisplayPresentation {
            invalidateGuestDisplayOrientation()
        }
        activePhysicalTouches.removeAll(keepingCapacity: true)
        lastValidLogicalFrameSize = .zero
        rawFrameSize = .zero
        frameSize = .zero
        fps = 0
        usesSharedMemory = false
        frameArrivalTimes.removeAll(keepingCapacity: true)
        frameSequence = 0
        lastFrameArrivalUptime = 0
        lastFPSPublishUptime = 0
        frameCoalescer = FrameCoalescer()
        stderrDiagnostic = nil
        inputTransportDiagnostic = nil
        lastError = nil
        status = "starting"
        configuredRuntimeBridgeScript = runtimeBridgeScript
        configuredRuntimePython = runtimePython
        self.surfaceServiceName = surfaceServiceName
        self.surfaceServerPID = surfaceServerPID
        // The orientation requirement is an explicit caller contract. A
        // surface service/PID only identifies the transport; native CLI and
        // diagnostic callers may intentionally keep the legacy identity path
        // until they have started a watcher and opt into the fence.
        requiresGuestDisplayOrientation = requireGuestDisplayOrientation
        _ = captureCadence.update(guestTargetFPS: normalizedGuestTargetFPS)
        _ = captureCadence.update(windowMaximumFPS: windowMaximumFPS)
        publishCadenceSnapshot()
        if case .external = reason {
            activeStartConfiguration = StartConfiguration(
                grpcPort: grpcPort,
                tokenFile: tokenFile,
                discoveryDirectory: discoveryDirectory,
                preferMMap: preferMMap,
                maxFPS: maxFPS,
                guestTargetFPS: normalizedGuestTargetFPS,
                runtimeBridgeScript: runtimeBridgeScript,
                runtimePython: runtimePython,
                surfaceServiceName: surfaceServiceName,
                surfaceServerPID: surfaceServerPID,
                requireGuestDisplayOrientation: requiresGuestDisplayOrientation
            )
        }

        let root = Self.workspaceRoot
        guard let script = Self.findBridgeScript(root: root, explicit: runtimeBridgeScript) else {
            status = "error"
            lastError = DisplayBridgeError.runtimeBridgeNotFound.localizedDescription
            throw DisplayBridgeError.runtimeBridgeNotFound
        }
        guard let python = Self.findPython(root: root, explicit: runtimePython) else {
            status = "error"
            lastError = DisplayBridgeError.pythonNotFound.localizedDescription
            throw DisplayBridgeError.pythonNotFound
        }

        let selectedToken = tokenFile ?? discoveryDirectory
        let launchesIOSurface = surfaceServiceName != nil && surfaceServerPID != nil
        let newMMapBuffer: NativeMMapBuffer?
        if preferMMap && !launchesIOSurface {
            do {
                newMMapBuffer = try NativeMMapBuffer()
            } catch {
                newMMapBuffer = nil
                mmapFallbackDiagnostic = Self.redactedDiagnostic(
                    "MMAP setup unavailable; using pipe: \(error.localizedDescription)"
                )
            }
        } else {
            newMMapBuffer = nil
        }
        var arguments = [
            // Imports must never add bytecode files to the signed app bundle.
            "-B",
            script.path,
            "--grpc-port", String(grpcPort),
            "--session", session,
        ]
        if let newMMapBuffer {
            arguments += [
                "--transport", "mmap",
                "--mmap-path", newMMapBuffer.fileURL.path,
                // `maxFPS` is the compatibility/MMAP cap. The native
                // IOSurface worker reads `captureCadence` independently.
                "--mmap-fps", String(maxFPS),
                "--mmap-ack-timeout", "1.5",
            ]
        }
        if surfaceServiceName != nil, surfaceServerPID != nil {
            // The IOSurface service token is native-only.  The RuntimeBridge
            // process already receives the transport mode from its launch
            // environment and must not be handed host Mach service details as
            // unsupported Python CLI flags.
            arguments += ["--transport", "iosurface"]
        }
        if let selectedToken {
            arguments += ["--token-file", selectedToken.path]
        }
        // Capture metrics are an explicit opt-in for bounded workload
        // instrumentation.  Keep the normal raw-frame path free of metrics
        // I/O and reject relative values so an inherited environment cannot
        // redirect output into an unexpected working directory.
        if let metricsPath = ProcessInfo.processInfo.environment["MEOMEOPLAYER_CAPTURE_METRICS_PATH"],
           !metricsPath.isEmpty,
           metricsPath.hasPrefix("/") {
            arguments += ["--metrics-path", metricsPath]
        }

        let process = Process()
        process.executableURL = python
        process.arguments = arguments
        // runtime_bridge.py resolves generated bindings relative to itself;
        // using its directory keeps a bundled app independent of the source
        // checkout path.
        process.currentDirectoryURL = script.deletingLastPathComponent()
        process.environment = (ProcessInfo.processInfo.environment).merging([
            "PYTHONUNBUFFERED": "1",
            "ORBIT_RUNTIME_SESSION": session,
        ]) { _, new in new }

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        process.qualityOfService = .userInitiated
        let launchedMMap = newMMapBuffer != nil && !launchesIOSurface
        currentRunLaunchedMMap = launchedMMap
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == runID else { return }
                self.cancelStaleFrameRecoveryTask()
                if launchedMMap, self.image == nil, self.status != "stopped" {
                    // An older installed RuntimeBridge may reject the new
                    // optional CLI flags before it can emit a frame. Restart
                    // this same session in the legacy pipe mode once; the
                    // Python parser and existing input contract remain usable.
                    let fallbackNonce = self.staleRecoveryNonce
                    do {
                        try await self.start(
                            grpcPort: grpcPort,
                            tokenFile: tokenFile,
                            discoveryDirectory: discoveryDirectory,
                            preferMMap: false,
                            maxFPS: maxFPS,
                            guestTargetFPS: normalizedGuestTargetFPS,
                            runtimeBridgeScript: self.configuredRuntimeBridgeScript,
                            runtimePython: self.configuredRuntimePython,
                            surfaceServiceName: self.surfaceServiceName,
                            surfaceServerPID: self.surfaceServerPID,
                            requireGuestDisplayOrientation: self.requiresGuestDisplayOrientation,
                            reason: .legacyPipeFallback
                        )
                    } catch is CancellationError {
                        // An external stop or replacement claimed this
                        // termination before the legacy fallback drained.
                        return
                    } catch {
                        guard self.staleRecoveryNonce == fallbackNonce,
                              self.generation != runID else { return }
                        self.status = "error"
                        self.lastError = error.localizedDescription
                    }
                    return
                }
                if self.status != "stopped" {
                    self.status = "exited"
                    if self.lastError == nil, let diagnostic = self.stderrDiagnostic {
                        self.lastError = diagnostic
                    }
                    if self.lastError == nil {
                        self.lastError = "The Android display disconnected. Reconnect it or open Runtime Log for details."
                    }
                }
            }
        }

        do {
            try process.run()
        } catch {
            status = "error"
            let detail = "Could not launch Android display interpreter at \(python.path): \(error.localizedDescription)"
            lastError = detail
            throw DisplayBridgeError.processStartFailed(detail)
        }

        self.process = process
        self.inputWriter = BridgeInputWriter(
            handle: inputPipe.fileHandleForWriting,
            sessionID: session,
            diagnostic: { [weak self] message in
                // The writer may report an overload from the MainActor input
                // path or from its worker. Marshal the bounded diagnostic
                // back to this bridge without synchronously waiting on UI.
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runID, self.sessionID == session else { return }
                    self.lastError = message
                    self.inputTransportDiagnostic = message
                }
            }
        )
        self.mmapBuffer = newMMapBuffer
        self.stdout = outputPipe.fileHandleForReading
        self.stderr = errorPipe.fileHandleForReading
        status = "connecting"
        if let surfaceServiceName, let surfaceServerPID {
            startSurfaceTransport(
                serviceName: surfaceServiceName,
                serverPID: surfaceServerPID,
                guestTargetFPS: normalizedGuestTargetFPS,
                runID: runID,
                sessionID: session
            )
        }
        firstFrameWatchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self,
                  self.generation == runID,
                  !self.hasEstablishedFrame,
                  self.lastError == nil else { return }
            self.lastError = "No picture after 60 seconds. Android may still be starting for the first time. Open Runtime Log to check progress, or reconnect the display."
        }

        Self.drain(stderr: errorPipe.fileHandleForReading) { [weak self] diagnostic in
            Task { @MainActor [weak self] in
                guard let self, self.generation == runID, !diagnostic.isEmpty else { return }
                self.stderrDiagnostic = diagnostic
                if self.status == "connecting" || self.status == "error" || self.status == "exited" {
                    self.lastError = diagnostic
                }
            }
        }
        let coalescer = frameCoalescer
        let frameBuffer = mmapBuffer
        let writer = inputWriter
        Self.readFrames(
            from: outputPipe.fileHandleForReading,
            sessionID: session,
            mmapBuffer: frameBuffer,
            inputWriter: writer,
            transportUpdate: { [weak self] usesSharedMemory in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runID, self.sessionID == session else { return }
                    self.usesSharedMemory = usesSharedMemory
                }
            },
            consumer: { [weak self, coalescer] header, payload, allocation in
                guard self != nil else { return }
                if header.type == "frame" {
                    let pending = PendingFrame(
                        header: header,
                        payload: payload,
                        allocation: allocation,
                        runID: runID,
                        sessionID: session
                    )
                    guard coalescer.offer(pending) else { return }
                    Task { @MainActor [weak self, coalescer] in
                        self?.drainFrames(coalescer: coalescer, runID: runID, sessionID: session)
                    }
                } else {
                    // Status/error messages are sparse and must not be
                    // coalesced behind a newer video frame.
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.consume(
                            header: header,
                            payload: payload,
                            runID: runID,
                            sessionID: session,
                            ownedAllocation: nil
                        )
                    }
                }
            },
            failure: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runID, self.status != "stopped" else { return }
                    self.cancelStaleFrameRecoveryTask()
                    if self.stderrDiagnostic == nil {
                        self.lastError = error.localizedDescription
                    }
                    if self.status != "exited" {
                        self.status = "error"
                    }
                }
            }
        )
        // Arm the same bounded watchdog for a live stream that never emits
        // its first header. The decision helper preserves the existing
        // first-frame grace and the host lifecycle gate; no reader-task exit
        // is inferred from a MainActor closure that simply drops a frame.
        startStaleFrameRecoveryWatchdogIfNeeded()
    }

    /// Stop the current process immediately and invalidate all queued
    /// frames/input. This synchronous API remains available to teardown paths
    /// that cannot await. Runtime lifecycle owners should prefer
    /// `stopAndDrain()` so RuntimeBridge can close its gRPC stream first.
    public func stop() {
        cancelPendingSensorRequests()
        invalidateStaleRecovery()
        firstFrameWatchdog?.cancel(); firstFrameWatchdog = nil
        surfaceWorkerCancellation?.cancel()
        surfaceWorker?.cancel()
        surfaceWorkerCancellation = nil
        surfaceWorker = nil
        surfaceTransport?.stop()
        surfaceTransport = nil
        surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
        generation &+= 1
        if process?.isRunning == true {
            _ = inputWriter?.send(["type": "stop"])
        }
        inputWriter?.invalidate(flush: true)
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
        stdout = nil
        stderr = nil
        inputWriter = nil
        mmapBuffer = nil
        sessionID = nil
        resetPresentationState(status: "stopped")
    }

    /// Ask RuntimeBridge to stop and give its frame/input workers time to
    /// cancel the active gRPC call and close the channel before terminating
    /// the child process.
    ///
    /// The wait is deliberately performed by detached, bounded helpers. A
    /// caller commonly reaches this method from a cancelled startup/cleanup
    /// task; cancellation must not turn the graceful-drain window into an
    /// immediate `SIGTERM`. The current process and generation are checked
    /// again after every await, so a newer session can never be cleared or
    /// terminated by an older stop operation.
    public func stopAndDrain(grace: TimeInterval = 3.5) async {
        await stopAndDrain(grace: grace, cancelStaleRecovery: true)
    }

    private func stopAndDrain(
        grace: TimeInterval = 3.5,
        cancelStaleRecovery: Bool,
        preserveGuestDisplayPresentation: Bool = false
    ) async {
        cancelPendingSensorRequests()
        if cancelStaleRecovery {
            invalidateStaleRecovery()
        }
        guard let activeProcess = process else {
            // Keep the no-process path idempotent while also clearing a stale
            // writer/state left by a failed launch.
            firstFrameWatchdog?.cancel(); firstFrameWatchdog = nil
            surfaceWorkerCancellation?.cancel()
            surfaceWorker?.cancel()
            surfaceWorkerCancellation = nil
            surfaceWorker = nil
            surfaceTransport?.stop()
            surfaceTransport = nil
            surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
            generation &+= 1
            inputWriter?.invalidate(flush: true)
            process = nil
            stdout = nil
            stderr = nil
            inputWriter = nil
            mmapBuffer = nil
            sessionID = nil
            resetPresentationState(
                status: "stopped",
                preserveGuestDisplayPresentation: preserveGuestDisplayPresentation
            )
            return
        }

        let activeWriter = inputWriter
        if activeProcess.isRunning {
            _ = activeWriter?.send(["type": "stop"])
        }

        firstFrameWatchdog?.cancel(); firstFrameWatchdog = nil
        surfaceWorkerCancellation?.cancel()
        surfaceWorker?.cancel()
        surfaceWorkerCancellation = nil
        surfaceWorker = nil
        surfaceTransport?.stop()
        surfaceTransport = nil
        surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
        generation &+= 1
        let stoppingGeneration = generation
        // Drop the writer from the live session immediately. User input must
        // fail closed while the old process is draining, even if the child
        // has not exited yet.
        inputWriter = nil
        sessionID = nil
        resetPresentationState(
            status: "stopping",
            preserveGuestDisplayPresentation: preserveGuestDisplayPresentation
        )

        // FileHandle writes can block on a full pipe. Flush/close the writer
        // away from the MainActor while the process-exit poll runs in
        // parallel. Both detached tasks are non-throwing and therefore still
        // complete when this calling task was cancelled before entry.
        let writerDrain = Task.detached(priority: .utility) {
            activeWriter?.invalidate(flush: true)
        }
        let exitedGracefully = await Self.waitForProcessExit(activeProcess, timeout: max(0, grace))
        await writerDrain.value

        // The process may have exited between the timeout poll and this
        // check. Never send a signal unless this is still the exact run that
        // initiated the drain.
        if !exitedGracefully,
           process === activeProcess,
           generation == stoppingGeneration,
           activeProcess.isRunning {
            activeProcess.terminate()
            _ = await Self.waitForProcessExit(activeProcess, timeout: 0.75)
        }

        // A concurrent stop/start owns cleanup if the identity changed while
        // we were awaiting. In that case this old operation must return
        // without touching the new process, writer, frame state or status.
        guard process === activeProcess, generation == stoppingGeneration else { return }
        process = nil
        stdout = nil
        stderr = nil
        mmapBuffer = nil
        resetPresentationState(
            status: "stopped",
            preserveGuestDisplayPresentation: preserveGuestDisplayPresentation
        )
    }

    /// Cancel a watchdog without invalidating its generation nonce. Internal
    /// process replacement uses this when the generation itself will fence
    /// any queued callback; caller-owned stop/start paths use
    /// `invalidateStaleRecovery()` below to prevent a recovery from
    /// resurrecting a later session.
    private func cancelStaleFrameRecoveryTask() {
        staleFrameRecoveryTask?.cancel()
        staleFrameRecoveryTask = nil
        staleRecoveryInFlight = false
    }

    private func invalidateStaleRecovery() {
        staleRecoveryNonce &+= 1
        cancelStaleFrameRecoveryTask()
    }

    /// Clear presentation-only state after the run identity has already been
    /// invalidated. Process/writer ownership is handled by the caller so an
    /// async drain can keep those references alive until the child exits.
    private func resetPresentationState(
        status: String,
        preserveGuestDisplayPresentation: Bool = false
    ) {
        frameRateFreshnessTask?.cancel()
        frameRateFreshnessTask = nil
        image = nil
        frameStore.clear()
        if preserveGuestDisplayPresentation,
           let presentationTransform {
            frameStore.updateNativePresentationTransform(presentationTransform)
        }
        fps = 0
        usesSharedMemory = false
        if !preserveGuestDisplayPresentation {
            invalidateGuestDisplayOrientation()
        }
        activePhysicalTouches.removeAll(keepingCapacity: true)
        lastValidLogicalFrameSize = .zero
        rawFrameSize = .zero
        frameSize = .zero
        frameArrivalTimes.removeAll(keepingCapacity: true)
        frameSequence = 0
        lastFrameArrivalUptime = 0
        lastFPSPublishUptime = 0
        didObserveMMapAckTimeoutFallback = false
        hasEstablishedFrame = false
        runStartedUptime = 0
        recoveryBaselineUptime = nil
        currentRunLaunchedMMap = false
        frameCoalescer.reset()
        surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
        stderrDiagnostic = nil
        mmapFallbackDiagnostic = nil
        inputTransportDiagnostic = nil
        self.status = status
    }

    /// Keep the displayed FPS tied to recent bridge arrivals. The task is a
    /// diagnostic monitor only: it never changes `status` or `lastError`, so a
    /// quiet but connected guest remains an idle display rather than becoming
    /// a transport error. Generation/session checks fence callbacks from a
    /// previous runtime during stop/start replacement.
    private func startFrameRateFreshnessMonitorIfNeeded(
        runID: UInt64,
        sessionID: String
    ) {
        guard frameRateFreshnessTask == nil else { return }
        frameRateFreshnessTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: orbitFrameRateFreshnessMonitorInterval)
                } catch {
                    return
                }
                guard let self,
                      !Task.isCancelled,
                      self.generation == runID,
                      self.sessionID == sessionID,
                      self.status != "stopped",
                      self.status != "stopping" else {
                    return
                }
                self.refreshFrameRate(at: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    /// Prune the bounded one-second arrival window and publish its current
    /// rate at most four times per second. The same path is used after an
    /// arrival and by the idle monitor, which makes a stopped producer settle
    /// to zero without touching the retained frame or connection status.
    private func refreshFrameRate(at now: TimeInterval) {
        let sample = DisplayFrameRateFreshness.sample(arrivals: frameArrivalTimes, now: now)
        frameArrivalTimes = sample.recentArrivals
        guard now - lastFPSPublishUptime >= fpsPublishInterval else { return }
        if abs(fps - sample.fps) >= 0.01 { fps = sample.fps }
        lastFPSPublishUptime = now
    }

    /// The primary RuntimeBridge pipe is a producer stream: it may remain
    /// silent while the device has no new frame. Automatic silence recovery
    /// is therefore limited to a run that actually launched the periodic
    /// MMAP request transport. A requested MMAP session that fell back before
    /// launch, and the ordinary pipe path, must retain their idle semantics.
    private var canAutomaticallyRecoverStaleFrames: Bool {
        guard let configuration = activeStartConfiguration else { return false }
        return configuration.preferMMap && currentRunLaunchedMMap
    }

    private func startStaleFrameRecoveryWatchdogIfNeeded() {
        guard isFrameConsumptionActive,
              process?.isRunning == true,
              activeStartConfiguration != nil,
              canAutomaticallyRecoverStaleFrames,
              staleFrameRecoveryTask == nil,
              !staleRecoveryInFlight else { return }
        let runID = generation
        staleFrameRecoveryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                guard self.generation == runID,
                      self.process?.isRunning == true,
                      self.status != "stopped",
                      self.status != "stopping",
                      self.canAutomaticallyRecoverStaleFrames else {
                    // A stop or replacement owns any new watchdog handle.
                    // Do not clear it when this old task observes the fence.
                    return
                }
                switch Self.staleRecoveryDecision(
                    currentUptime: ProcessInfo.processInfo.systemUptime,
                    lastFrameArrivalUptime: self.lastFrameArrivalUptime,
                    hasEstablishedFrame: self.hasEstablishedFrame,
                    observedAckTimeoutFallback: self.didObserveMMapAckTimeoutFallback,
                    recoveryAttempts: self.staleRecoveryAttempts,
                    expectedGeneration: runID,
                    currentGeneration: self.generation,
                    frameConsumptionEnabled: self.frameConsumptionEnabled,
                    frameConsumptionPaused: self.frameConsumptionPaused,
                    frameConsumptionOccluded: self.frameConsumptionOccluded,
                    startupUptime: self.runStartedUptime,
                    recoveryBaselineUptime: self.recoveryBaselineUptime
                ) {
                case .waiting:
                    continue
                case .recover:
                    // The task is about to await a replacement start. Clear
                    // only its handle so the replacement can arm a watchdog
                    // for its own generation later.
                    self.staleFrameRecoveryTask = nil
                    await self.recoverStaleDisplay(runID: runID)
                    return
                case .exhausted:
                    self.staleFrameRecoveryTask = nil
                    self.status = "error"
                    self.lastError = "The Android screen stopped updating. Reconnect the display to continue."
                    return
                }
            }
        }
    }

    private func recoverStaleDisplay(runID: UInt64) async {
        guard generation == runID,
              process?.isRunning == true,
              let configuration = activeStartConfiguration,
              canAutomaticallyRecoverStaleFrames,
              isFrameConsumptionActive,
              Self.staleRecoveryDecision(
                  currentUptime: ProcessInfo.processInfo.systemUptime,
                  lastFrameArrivalUptime: lastFrameArrivalUptime,
                  hasEstablishedFrame: hasEstablishedFrame,
                  observedAckTimeoutFallback: didObserveMMapAckTimeoutFallback,
                  recoveryAttempts: staleRecoveryAttempts,
                  expectedGeneration: runID,
                  currentGeneration: generation,
                  frameConsumptionEnabled: frameConsumptionEnabled,
                  frameConsumptionPaused: frameConsumptionPaused,
                  frameConsumptionOccluded: frameConsumptionOccluded,
                  startupUptime: runStartedUptime,
                  recoveryBaselineUptime: recoveryBaselineUptime
              ) == .recover else { return }

        staleRecoveryAttempts += 1
        staleRecoveryInFlight = true
        let nonce = staleRecoveryNonce
        defer {
            if staleRecoveryNonce == nonce {
                staleRecoveryInFlight = false
            }
        }

        do {
            try await start(
                grpcPort: configuration.grpcPort,
                tokenFile: configuration.tokenFile,
                discoveryDirectory: configuration.discoveryDirectory,
                preferMMap: configuration.preferMMap,
                maxFPS: configuration.maxFPS,
                guestTargetFPS: configuration.guestTargetFPS,
                runtimeBridgeScript: configuration.runtimeBridgeScript,
                runtimePython: configuration.runtimePython,
                surfaceServiceName: configuration.surfaceServiceName,
                surfaceServerPID: configuration.surfaceServerPID,
                requireGuestDisplayOrientation: configuration.requireGuestDisplayOrientation,
                reason: .staleRecovery(nonce: nonce)
            )
        } catch is CancellationError {
            // An external stop or replacement invalidated the recovery nonce.
            // The newer session owns all state and must remain untouched.
        } catch {
            guard staleRecoveryNonce == nonce else { return }
            // A failed replacement no longer has a transport that can prove
            // the cached watcher state. Close the preserved presentation so
            // a later reconnect cannot admit input through a dead session.
            invalidateGuestDisplayOrientation()
            status = "error"
            lastError = "Could not reconnect to Android: \(error.localizedDescription). Try Reconnect Display again."
        }
    }

    /// Poll a process from an uncancelled detached task. `Process.waitUntilExit`
    /// cannot be used here because a hung child would strand the task and
    /// because the MainActor must retain a hard upper bound for shutdown.
    private nonisolated static func waitForProcessExit(
        _ process: Process,
        timeout: TimeInterval
    ) async -> Bool {
        let reference = BridgeProcessReference(process)
        return await Task.detached(priority: .utility) {
            let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
            while reference.process.isRunning,
                  ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            return !reference.process.isRunning
        }.value
    }

    /// Apply one validated orientation event from the current guest watcher.
    /// The watcher decoder owns wire validation; this boundary additionally
    /// fences the local generation and waits for a native frame before
    /// admitting input. A pending first event is accepted and returns true,
    /// but `guestDisplayOrientationAvailable` remains false until geometry
    /// can be checked against the frame that Metal will present.
    @discardableResult
    public func applyGuestDisplayOrientation(_ state: GuestDisplayOrientationState) -> Bool {
        guard state.schemaVersion == GuestDisplayOrientationDecoder.schemaVersion else {
            rejectGuestDisplayOrientation("Unsupported guest display orientation schema.")
            return false
        }
        guard state.displayID == 0 else {
            rejectGuestDisplayOrientation(
                "Guest display " + String(state.displayID) + " is unavailable; only display 0 is supported."
            )
            return false
        }
        guard state.generation > 0 else {
            rejectGuestDisplayOrientation("Guest display orientation generation is invalid.")
            return false
        }
        if let previous = lastGuestDisplayOrientationGeneration,
           state.generation <= previous {
            rejectGuestDisplayOrientation(
                "Guest display orientation generation " + String(state.generation)
                    + " is older than " + String(previous) + "."
            )
            return false
        }
        if state.event == .unavailable {
            guard state.rotation == nil, state.logicalSize == nil else {
                rejectGuestDisplayOrientation("Unavailable orientation must not contain display geometry.")
                return false
            }
        } else {
            guard let rotation = state.rotation,
                  let logicalSize = state.logicalSize,
                  (1...GuestDisplayOrientationGeometry.maxDimension).contains(logicalSize.width),
                  (1...GuestDisplayOrientationGeometry.maxDimension).contains(logicalSize.height) else {
                rejectGuestDisplayOrientation("Guest display orientation is missing valid logical geometry.")
                return false
            }
            _ = rotation
        }

        // The watcher event and the next native IOSurface lease are separate
        // channels. Advance the host request fence before recording the new
        // state so a queued or in-flight frame from the previous event cannot
        // become the "fresh" same-size frame for this one. This is a host
        // request boundary only; it does not claim an atomic guest compositor
        // transaction with the DisplayManager event.
        surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
        lastGuestDisplayOrientationGeneration = state.generation
        guestDisplayOrientationState = state
        if state.event == .unavailable {
            orientationNeedsFreshRawFrame = true
            let reason = state.unavailabilityReason.map {
                "Guest display orientation unavailable: \($0)"
            } ?? "Guest display orientation is unavailable. Input is paused until the guest reports a valid state."
            publishGuestDisplayPresentation(
                transform: nil,
                available: false,
                error: reason,
                logicalSize: rawFrameSize
            )
            return true
        }

        // A changed watcher state is not atomically paired with the next
        // native IOSurface lease. Keep the old mapping fenced until a fresh
        // frame has crossed the same bridge generation, including a 180°
        // change whose raw dimensions remain identical.
        orientationNeedsFreshRawFrame = true
        guestDisplayOrientationError = nil
        reconcileGuestDisplayPresentation()
        if let sessionID {
            requestCurrentNativeFrameIfNeeded(runID: generation, sessionID: sessionID)
        }
        return true
    }

    /// Reset orientation state at a bridge-session boundary. A new watcher
    /// may legitimately start at generation one after this explicit reset.
    /// Keeping the transform nil here is a deliberate input fail-closed fence.
    public func invalidateGuestDisplayOrientation() {
        let previousRawFrameSize = rawFrameSize
        // The watcher state and native frame are separate channels. Advance
        // the host request fence before accepting any further lease so a
        // response from a request that began before this invalidation cannot
        // reopen the old mapping, even when its dimensions are unchanged.
        surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
        guestDisplayOrientationState = nil
        lastGuestDisplayOrientationGeneration = nil
        orientationNeedsFreshRawFrame = true
        publishGuestDisplayPresentation(
            transform: nil,
            available: false,
            error: nil,
            logicalSize: previousRawFrameSize
        )
        if let sessionID {
            requestCurrentNativeFrameIfNeeded(runID: generation, sessionID: sessionID)
        }
    }

    private func rejectGuestDisplayOrientation(_ message: String) {
        // A rejected event also closes the old presentation epoch. Retaining
        // a queued lease here would allow an invalid watcher state to be
        // paired with a pre-event native frame after the next retry.
        surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
        guestDisplayOrientationState = nil
        orientationNeedsFreshRawFrame = true
        publishGuestDisplayPresentation(
            transform: nil,
            available: false,
            error: message,
            logicalSize: rawFrameSize
        )
    }

    /// Reconcile the pending watcher state with the dimensions of the latest
    /// raw frame. This is called before the frame enters the Metal store so a
    /// resize cannot render through a stale quarter-turn mapping.
    private func reconcileGuestDisplayPresentation() {
        guard !orientationNeedsFreshRawFrame else {
            publishGuestDisplayPresentation(
                transform: nil,
                available: false,
                error: guestDisplayOrientationError,
                logicalSize: rawFrameSize
            )
            return
        }
        guard rawFrameSize.width > 0, rawFrameSize.height > 0 else {
            publishGuestDisplayPresentation(
                transform: nil,
                available: false,
                error: guestDisplayOrientationError,
                logicalSize: rawFrameSize
            )
            return
        }
        guard let state = guestDisplayOrientationState,
              state.isAvailable else {
            publishGuestDisplayPresentation(
                transform: nil,
                available: false,
                error: guestDisplayOrientationError,
                logicalSize: rawFrameSize
            )
            return
        }
        let rawSize = GuestDisplaySize(
            width: Int(rawFrameSize.width.rounded(.down)),
            height: Int(rawFrameSize.height.rounded(.down))
        )
        guard let transform = GuestDisplayPresentationTransform(rawSize: rawSize, state: state) else {
            let error =
                "Guest orientation geometry does not match the native frame "
                    + String(rawSize.width) + "×" + String(rawSize.height) + "."
            publishGuestDisplayPresentation(
                transform: nil,
                available: false,
                error: error,
                logicalSize: rawFrameSize
            )
            return
        }
        publishGuestDisplayPresentation(
            transform: transform,
            available: true,
            error: nil,
            logicalSize: CGSize(width: transform.logicalSize.width, height: transform.logicalSize.height)
        )
    }

    private func publishGuestDisplayPresentation(
        transform: GuestDisplayPresentationTransform?,
        available: Bool,
        error: String?,
        logicalSize: CGSize
    ) {
        if presentationTransform != transform {
            let oldTransform = presentationTransform
            if transform != nil {
                frameStore.clearNativeFrame()
            } else if oldTransform != nil {
                frameStore.fencePendingNativeFrame()
            }
            let observers = Array(presentationChangeObservers.values)
            for observer in observers {
                observer(oldTransform, transform)
            }
            releaseActivePhysicalTouches()
            presentationTransform = transform
        }
        // Keep the transform and the next native lease on the same MainActor
        // publication boundary. The Metal coordinator observes this snapshot
        // directly; the SwiftUI bridge property remains useful for layout
        // and input diagnostics but is not the renderer's timing primitive.
        if let transform {
            frameStore.updateNativePresentationTransform(transform)
            lastValidLogicalFrameSize = logicalSize
        }
        if guestDisplayOrientationAvailable != available {
            guestDisplayOrientationAvailable = available
        }
        if guestDisplayOrientationError != error {
            guestDisplayOrientationError = error
        }
        let effectiveLogicalSize: CGSize
        if transform != nil {
            effectiveLogicalSize = logicalSize
        } else if !requiresGuestDisplayOrientation,
                  logicalSize.width > 0,
                  logicalSize.height > 0 {
            // Legacy pipe/MMAP sessions intentionally do not have an
            // orientation watcher or presentation transform. Their raw
            // frame dimensions are already the logical input/layout space;
            // keeping this path explicit prevents the transform fence from
            // leaving frameSize at zero after the first valid MMAP frame.
            effectiveLogicalSize = logicalSize
        } else if lastValidLogicalFrameSize != .zero {
            effectiveLogicalSize = lastValidLogicalFrameSize
        } else {
            effectiveLogicalSize = .zero
        }
        if frameSize != effectiveLogicalSize {
            frameSize = effectiveLogicalSize
        }
    }

    private func releaseActivePhysicalTouches() {
        guard !activePhysicalTouches.isEmpty else { return }
        let releases = activePhysicalTouches.values.map { point -> TouchPoint in
            var release = point
            release.pressure = 0
            return release
        }
        guard touch(releases) else {
            lastError = "The display orientation changed while active Android contacts could not be released."
            return
        }
        // `touch` removes successful releases from this table. Keep the
        // explicit clear as a guard if a future low-level input path changes
        // its bookkeeping implementation.
        activePhysicalTouches.removeAll(keepingCapacity: true)
    }

    /// Accept raw dimensions from a native frame before it enters the frame
    /// store. This centralizes the fresh-frame fence and is intentionally
    /// internal so focused tests can exercise publication coalescing without
    /// constructing a live RuntimeBridge process.
    func updateNativeFrameGeometry(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        let nextRawFrameSize = CGSize(width: width, height: height)
        if rawFrameSize != nextRawFrameSize {
            rawFrameSize = nextRawFrameSize
        }
        orientationNeedsFreshRawFrame = false
        reconcileGuestDisplayPresentation()
    }

    /// Send an emulator key event. The default `mac` code type matches native
    /// macOS `NSEvent.keyCode` values used by AndroidDisplayView.
    ///
    /// The result reports bounded local enqueue acceptance. It does not claim
    /// that Android has already dispatched the event; RuntimeBridge does not
    /// expose a guest acknowledgement for this input path.
    @discardableResult
    public func key(code: Int, type: KeyEventType = .keypress, codeType: KeyCodeType = .mac) -> Bool {
        let command: [String: Any] = [
            "type": "key",
            "code": code,
            "event_type": type.rawValue,
            "code_type": codeType.rawValue,
        ]
        if send(command: command) {
            observeShared(.key(code: code, type: type, codeType: codeType))
            return true
        }
        return false
    }

    @discardableResult
    public func touch(_ points: [TouchPoint], display: Int = 0) -> Bool {
        let encodedPoints: [[String: Any]] = points.map { point in
            [
                "identifier": point.identifier,
                "x": point.x,
                "y": point.y,
                "pressure": point.pressure,
                "touch_major": point.touchMajor,
                "touch_minor": point.touchMinor,
                "orientation": point.orientation,
                "expiration": point.expiration,
            ]
        }
        if send(command: ["type": "touch", "display": display, "touches": encodedPoints]) {
            for point in points {
                if point.pressure > 0 {
                    activePhysicalTouches[point.identifier] = point
                } else {
                    activePhysicalTouches.removeValue(forKey: point.identifier)
                }
            }
            observe(.touch(points: points, display: display))
            return true
        }
        return false
    }

    @discardableResult
    public func scroll(x: Int, y: Int, dx: Int, dy: Int) -> Bool {
        let clampedDX = max(-2048, min(2048, dx))
        let clampedDY = max(-2048, min(2048, dy))
        if send(command: ["type": "wheel", "x": x, "y": y, "dx": clampedDX, "dy": clampedDY]) {
            observe(.scroll(x: x, y: y, dx: clampedDX, dy: clampedDY))
            return true
        }
        return false
    }

    /// Send a logical guest touch after the display orientation has been
    /// validated against a native frame. An explicit transform is used by
    /// cancellation paths so contacts are released through the old mapping
    /// before a newly published orientation takes effect.
    @discardableResult
    public func sendLogicalTouch(
        _ points: [TouchPoint],
        display: Int = 0,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        guard let transform = transformOverride ?? presentationTransform else {
            guard !requiresGuestDisplayOrientation else { return false }
            guard touch(points, display: display) else { return false }
            observeLogical(.touch(points: points, display: display))
            return true
        }
        let mapped = points.map(transform.physicalTouchPoint)
        guard touch(mapped, display: display) else { return false }
        observeLogical(.touch(points: points, display: display))
        return true
    }

    /// Send a logical wheel event. RuntimeBridge/QEMU treats dx/dy as wheel
    /// axes rather than screen-space vectors, so only the logical anchor is
    /// rotated; the deltas remain unchanged.
    @discardableResult
    public func sendLogicalScroll(
        x: Int,
        y: Int,
        dx: Int,
        dy: Int,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> Bool {
        guard let transform = transformOverride ?? presentationTransform else {
            guard !requiresGuestDisplayOrientation else { return false }
            guard scroll(x: x, y: y, dx: dx, dy: dy) else { return false }
            let clampedDX = max(-2048, min(2048, dx))
            let clampedDY = max(-2048, min(2048, dy))
            observeLogical(.scroll(x: x, y: y, dx: clampedDX, dy: clampedDY))
            return true
        }
        let anchor = transform.physicalPixelPoint(x: x, y: y)
        guard scroll(x: anchor.x, y: anchor.y, dx: dx, dy: dy) else { return false }
        let clampedDX = max(-2048, min(2048, dx))
        let clampedDY = max(-2048, min(2048, dy))
        observeLogical(.scroll(x: x, y: y, dx: clampedDX, dy: clampedDY))
        return true
    }

    public func text(_ text: String) {
        if send(command: ["type": "text", "text": text]) {
            observeShared(.text(text))
        }
    }

    public func setClipboard(_ text: String) {
        send(command: ["type": "clipboard", "text": text])
    }

    public func requestClipboard() { send(command: ["type": "clipboard_get"]) }
    /// Send a named Android system key. The result reports bounded local
    /// enqueue acceptance, not guest execution acknowledgement.
    @discardableResult
    public func systemKey(_ name: String) -> Bool {
        if send(command: ["type": "key_named", "key": name]) {
            observeShared(.systemKey(name))
            return true
        }
        return false
    }

    /// Queue one finite acceleration or gyroscope value through the ordered
    /// RuntimeBridge writer. The Bool only describes local enqueue
    /// acceptance; sensorObserver reports the actual setSensor response.
    @discardableResult
    public func setSensor(_ reading: MotionSensorReading) -> Bool {
        enqueueSensor(
            operation: .set,
            sensor: reading.sensor,
            values: reading.vector.components,
            unit: reading.unit.rawValue
        )
    }

    /// Queue a getSensor request. The service response, including a
    /// NO_SERVICE/DISABLED/UNKNOWN state, is delivered through sensorObserver.
    @discardableResult
    public func getSensor(_ sensor: MotionSensorKind) -> Bool {
        enqueueSensor(
            operation: .get,
            sensor: sensor,
            values: nil,
            unit: sensor.unit.rawValue
        )
    }

    /// Queue one bounded manual acceleration shake. RuntimeBridge captures
    /// the actual acceleration value, emits a finite sequence, then restores
    /// that value on the same ordered input worker. No host timer is created
    /// for this command. Zero acceleration remains an explicit set-to-zero
    /// action, not a normal-gravity baseline.
    @discardableResult
    public func shake(_ pulse: MotionSensorShakePulse) -> Bool {
        enqueueSensor(
            operation: .shake,
            sensor: .acceleration,
            values: pulse.amplitude.components,
            unit: MotionSensorUnit.metersPerSecondSquared.rawValue,
            durationMilliseconds: pulse.durationMilliseconds,
            rateHz: pulse.rateHz
        )
    }

    @discardableResult
    public func resetSensor(_ sensor: MotionSensorKind) -> Bool {
        setSensor(.zero(for: sensor))
    }

    private func enqueueSensor(
        operation: MotionSensorOperation,
        sensor: MotionSensorKind,
        values: [Double]?,
        unit: String,
        durationMilliseconds: Int? = nil,
        rateHz: Double? = nil
    ) -> Bool {
        sensorRequestCounter &+= 1
        let requestID = "\(generation)-\(sensorRequestCounter)"
        var command: [String: Any] = [
            "type": "sensor",
            "operation": operation.rawValue,
            "request_id": requestID,
            "sensor": sensor.rawValue,
            "unit": unit,
        ]
        if let values {
            command["values"] = values
        }
        if let durationMilliseconds {
            command["duration_ms"] = durationMilliseconds
        }
        if let rateHz {
            command["rate_hz"] = rateHz
        }
        guard send(command: command) else {
            publishSensorFailure(
                requestID: requestID,
                operation: operation,
                sensor: sensor,
                error: .notConnected
            )
            return false
        }
        lastEnqueuedSensorRequestID = requestID
        pendingSensorRequests[requestID] = (operation: operation, sensor: sensor)
        return true
    }

    @discardableResult
    private func send(command: [String: Any]) -> Bool {
        guard let process, process.isRunning, let inputWriter else { return false }
        if !inputWriter.send(command) {
            lastError = "Could not write RuntimeBridge input command"
            return false
        }
        return true
    }

    private func observe(_ payload: InputObservation.Payload) {
        inputObserver?(InputObservation(payload: payload, sessionGeneration: generation))
    }

    private func observeLogical(_ payload: InputObservation.Payload) {
        logicalInputObserver?(InputObservation(payload: payload, sessionGeneration: generation))
    }

    private func observeShared(_ payload: InputObservation.Payload) {
        let observation = InputObservation(payload: payload, sessionGeneration: generation)
        inputObserver?(observation)
        logicalInputObserver?(observation)
    }

    private func publishSensorFailure(
        requestID: String,
        operation: MotionSensorOperation,
        sensor: MotionSensorKind,
        error: MotionSensorError
    ) {
        pendingSensorRequests.removeValue(forKey: requestID)
        lastSensorError = error
        let response = MotionSensorBridgeResponse(
            requestID: requestID,
            operation: operation,
            sensor: sensor,
            status: error == .cancelled ? .cancelled : .error,
            rpcCode: error == .cancelled ? "CANCELLED" : nil,
            message: error.localizedDescription
        )
        lastSensorResponse = response
        sensorObserver?(response)
    }

    private func publishSensorResponse(_ response: MotionSensorBridgeResponse) {
        pendingSensorRequests.removeValue(forKey: response.requestID)
        lastSensorResponse = response
        if response.succeeded {
            lastSensorError = nil
        } else if response.status == .cancelled {
            lastSensorError = .cancelled
        } else {
            lastSensorError = .serviceFailure(
                code: response.rpcCode ?? "sensor_error",
                message: response.message ?? "The motion sensor service returned an error."
            )
        }
        sensorObserver?(response)
    }

    private func consumeSensorResponse(
        header: WireHeader,
        runID: UInt64,
        sessionID: String
    ) {
        guard generation == runID,
              self.sessionID == sessionID,
              header.session == nil || header.session == sessionID else {
            return
        }
        guard let requestID = header.requestID,
              let operationRaw = header.operation,
              let operation = MotionSensorOperation(rawValue: operationRaw.lowercased()),
              let sensorRaw = header.sensor,
              let sensor = MotionSensorKind(rawValue: sensorRaw.lowercased()) else {
            let error = MotionSensorError.malformedResponse("missing request, operation, or sensor")
            lastSensorError = error
            return
        }

        guard let pending = pendingSensorRequests[requestID] else {
            // A response from a prior generation or an unsolicited service
            // frame must never become a fresh host reading. The generation
            // and session guards above handle normal teardown; this map guard
            // also rejects duplicate/unknown request IDs within a session.
            return
        }
        guard pending.operation == operation, pending.sensor == sensor else {
            publishSensorFailure(
                requestID: requestID,
                operation: pending.operation,
                sensor: pending.sensor,
                error: .malformedResponse("response does not match its queued sensor request")
            )
            return
        }
        guard let unit = header.unit else {
            publishSensorFailure(
                requestID: requestID,
                operation: operation,
                sensor: sensor,
                error: .malformedResponse("sensor response omitted its unit")
            )
            return
        }
        guard unit == sensor.unit.rawValue else {
            publishSensorFailure(
                requestID: requestID,
                operation: operation,
                sensor: sensor,
                error: .malformedResponse("unit does not match the queued sensor")
            )
            return
        }

        let status = (header.status ?? "error").lowercased()
        guard status == MotionSensorResponseStatus.ok.rawValue else {
            let responseStatus: MotionSensorResponseStatus = status == MotionSensorResponseStatus.cancelled.rawValue
                ? .cancelled
                : .error
            publishSensorResponse(
                MotionSensorBridgeResponse(
                    requestID: requestID,
                    operation: operation,
                    sensor: sensor,
                    status: responseStatus,
                    rpcCode: header.rpcCode ?? header.status,
                    message: header.message ?? "The motion sensor service returned an error."
                )
            )
            return
        }

        do {
            let reading: MotionSensorReading?
            if let values = header.values {
                guard values.count == 3 else {
                    throw MotionSensorError.malformedResponse("sensor values must contain exactly three components")
                }
                reading = try MotionSensorReading(
                    sensor: sensor,
                    x: values[0],
                    y: values[1],
                    z: values[2]
                )
            } else {
                reading = nil
            }
            if operation == .get, reading == nil {
                throw MotionSensorError.malformedResponse("getSensor response omitted its vector")
            }
            publishSensorResponse(
                MotionSensorBridgeResponse(
                    requestID: requestID,
                    operation: operation,
                    sensor: sensor,
                    status: .ok,
                    reading: reading,
                    message: header.message
                )
            )
        } catch let error as MotionSensorError {
            publishSensorFailure(
                requestID: requestID,
                operation: operation,
                sensor: sensor,
                error: error
            )
        } catch {
            publishSensorFailure(
                requestID: requestID,
                operation: operation,
                sensor: sensor,
                error: .malformedResponse(error.localizedDescription)
            )
        }
    }

    private func cancelPendingSensorRequests() {
        let pending = pendingSensorRequests
        pendingSensorRequests.removeAll(keepingCapacity: false)
        guard !pending.isEmpty else { return }
        lastSensorError = .cancelled
        for (requestID, request) in pending {
            let response = MotionSensorBridgeResponse(
                requestID: requestID,
                operation: request.operation,
                sensor: request.sensor,
                status: .cancelled,
                rpcCode: "CANCELLED",
                message: MotionSensorError.cancelled.localizedDescription
            )
            lastSensorResponse = response
            sensorObserver?(response)
        }
    }

    /// A managed IOSurface session must never show a raw frame while the
    /// watcher geometry is still pending or disagrees with the native frame.
    /// Compatibility-only sessions deliberately keep the legacy identity path
    /// and therefore remain ready without a watcher.
    private var nativePresentationIsReady: Bool {
        !requiresGuestDisplayOrientation
            || (guestDisplayOrientationAvailable && presentationTransform != nil)
    }

    private func noteNativePresentationWaiting() {
        if status != "waiting for display orientation" {
            status = "waiting for display orientation"
        }
        if lastError == nil {
            lastError = guestDisplayOrientationError
                ?? "Waiting for Android to report its screen orientation."
        }
    }

    private func consume(
        header: WireHeader,
        payload: Data,
        runID: UInt64,
        sessionID: String,
        ownedAllocation: OwnedDisplayFrameAllocation? = nil
    ) {
        guard generation == runID, self.sessionID == sessionID else { return }
        if header.type == "clipboard" { guestClipboard = header.message; return }
        if header.type == "sensor" {
            consumeSensorResponse(header: header, runID: runID, sessionID: sessionID)
            return
        }
        if header.type == "status" || header.type == "error" {
            if let state = header.status, !state.isEmpty {
                status = state
            }
            if let message = header.message, !message.isEmpty {
                let diagnostic = Self.redactedDiagnostic(message)
                let lowercased = diagnostic.lowercased()
                let indicatesFallback = lowercased.contains("unavailable")
                    || lowercased.contains("falling back")
                    || lowercased.contains("rejected")
                    || lowercased.contains("timed out")
                    || lowercased.contains("failed_precondition")
                if indicatesFallback
                    && (lowercased.contains("mmap") || lowercased.contains("shared memory")) {
                    // RuntimeBridge emits the concrete transport failure as a
                    // normal status before it starts the ordinary pipe stream.
                    // Keep that bounded message instead of replacing it with
                    // the later generic "receiving emulator frames" status.
                    mmapFallbackDiagnostic = diagnostic
                }
                if currentRunLaunchedMMap, Self.isMMapAckTimeoutFallback(diagnostic) {
                    didObserveMMapAckTimeoutFallback = true
                    startStaleFrameRecoveryWatchdogIfNeeded()
                }
            }
            if header.type == "error" || header.status == "error" {
                lastError = header.message.map(Self.redactedDiagnostic)
            }
            if let message = header.message,
               message.localizedCaseInsensitiveContains("streamInputEvent")
                    || message.localizedCaseInsensitiveContains("unary input")
                    || message.localizedCaseInsensitiveContains("input stream")
                    || message.localizedCaseInsensitiveContains("uncertain events") {
                inputTransportDiagnostic = Self.redactedDiagnostic(message)
            }
            return
        }
        guard header.type == "frame" || header.type == "compatibility-frame" else { return }
        guard header.session == nil || header.session == sessionID else { return }
        guard let width = header.width, let height = header.height, width > 0, height > 0 else {
            lastError = DisplayBridgeError.invalidFrame("missing width or height").localizedDescription
            return
        }
        guard width <= orbitMaxFrameDimension, height <= orbitMaxFrameDimension else {
            lastError = DisplayBridgeError.invalidFrame(
                "dimensions exceed \(orbitMaxFrameDimension) pixels"
            ).localizedDescription
            return
        }
        guard payload.count <= orbitMaxFramePayload else {
            lastError = DisplayBridgeError.payloadTooLarge(payload.count).localizedDescription
            return
        }
        if (header.format ?? "rgba8888").lowercased() == "rgba8888",
           checkedRGBAByteCount(width: width, height: height) == nil {
            lastError = DisplayBridgeError.invalidFrame("RGBA dimensions exceed the frame memory bound").localizedDescription
            return
        }
        let format = (header.format ?? "rgba8888").lowercased()
        let nextFrameSequence = frameSequence &+ 1
        let now = ProcessInfo.processInfo.systemUptime
        let nextRawFrameSize = CGSize(width: width, height: height)
        let dimensionsChanged = rawFrameSize != nextRawFrameSize
        if header.type != "compatibility-frame" {
            updateNativeFrameGeometry(width: width, height: height)
        }
        if header.type == "frame", !nativePresentationIsReady {
            // The pipe producer has already consumed/acknowledged this frame
            // at the RuntimeBridge boundary. Drop the untrusted pixels rather
            // than letting an identity/raw frame leak onto the managed native
            // canvas; the next geometry-valid frame will be admitted.
            noteNativePresentationWaiting()
            return
        }
        let rawFrame: DisplayRawFrame?
        if format == "rgba8888", header.type == "frame" {
            rawFrame = DisplayRawFrame(
                width: width,
                height: height,
                rgba: payload,
                sequence: nextFrameSequence,
                ownedAllocation: ownedAllocation
            )
        } else {
            // PNG is retained for the existing compatibility path. The
            // managed RuntimeBridge MMAP path is RGBA8, so the Metal canvas
            // never needs to decode a compressed frame on the MainActor.
            rawFrame = nil
        }
        // Raw RGBA is the native presentation contract and is published for
        // every accepted frame.  Building a CGImage/provider is a compatibility
        // concern only: admit the first valid frame, then previews at ~4 Hz,
        // unless a recorder has retained an explicit full-rate demand.
        let shouldGenerateImage = header.type == "compatibility-frame"
            || format != "rgba8888"
            || self.image == nil
            || frameStore.shouldGenerateCompatibilityImage(
                at: now,
                dimensionsChanged: dimensionsChanged
            )
        let image = shouldGenerateImage
            ? Self.makeImage(format: format, payload: payload, width: width, height: height)
            : nil
        guard image != nil || rawFrame != nil else {
            lastError = DisplayBridgeError.invalidFrame("unsupported pixel format").localizedDescription
            return
        }
        if header.type == "compatibility-frame" {
            // This is an explicit snapshot request while the native
            // IOSurface lease remains the Metal canvas' source of truth.
            // Keep it out of the frame sequence/FPS accounting and do not
            // clear the current surface frame.
            if presentationTransform == nil,
               frameSize != nextRawFrameSize {
                frameSize = nextRawFrameSize
            }
            if let image {
                self.image = image
                frameStore.presentCompatibilityImage(image)
            }
            return
        }
        if let image {
            self.image = image
            if format == "rgba8888" {
                frameStore.didGenerateCompatibilityImage(at: now)
            }
        }
        if let rawFrame {
            frameStore.present(rawFrame: rawFrame, image: image)
        } else if let image {
            // Keep the existing CGImage consumer contract, then convert this
            // compressed compatibility frame to the typed Metal channel in a
            // bounded off-MainActor job. The production MMAP/RGBA path above
            // does not enter this conversion branch.
            frameStore.present(
                compressedImage: image,
                width: width,
                height: height,
                sequence: nextFrameSequence
            )
        }
        firstFrameWatchdog?.cancel(); firstFrameWatchdog = nil
        if lastError != nil { lastError = nil }
        if status != "streaming" { status = "streaming" }
        frameSequence = nextFrameSequence
        lastFrameArrivalUptime = now
        hasEstablishedFrame = true
        startStaleFrameRecoveryWatchdogIfNeeded()
        frameArrivalTimes.append(now)
        startFrameRateFreshnessMonitorIfNeeded(runID: runID, sessionID: sessionID)
        refreshFrameRate(at: now)
    }

    private func drainFrames(coalescer: FrameCoalescer, runID: UInt64, sessionID: String) {
        guard generation == runID, self.sessionID == sessionID else {
            coalescer.reset()
            return
        }
        guard let pending = coalescer.takeLatest() else {
            _ = coalescer.finishDrain()
            return
        }
        consume(
            header: pending.header,
            payload: pending.payload,
            runID: pending.runID,
            sessionID: pending.sessionID,
            ownedAllocation: pending.allocation
        )
        if coalescer.finishDrain() {
            Task { @MainActor [weak self, coalescer] in
                self?.drainFrames(coalescer: coalescer, runID: runID, sessionID: sessionID)
            }
        }
    }

    private func startSurfaceTransport(
        serviceName: String,
        serverPID: Int32,
        guestTargetFPS: Int,
        runID: UInt64,
        sessionID: String
    ) {
        surfaceWorker?.cancel()
        surfaceWorkerCancellation?.cancel()
        surfaceTransport?.stop()
        surfaceTransport = nil
        surfaceRequestBoundary.invalidate(coalescer: surfaceFrameCoalescer)
        surfaceFrameCoalescer = IOSurfaceFrameCoalescer()
        surfaceRequestBoundary.activate(coalescer: surfaceFrameCoalescer)

        let cancellation = IOSurfaceWorkerCancellation()
        let coalescer = surfaceFrameCoalescer
        let requestBoundary = surfaceRequestBoundary
        let cadence = captureCadence
        _ = cadence.update(guestTargetFPS: guestTargetFPS)
        let workItem = DispatchWorkItem { [weak self] in
            var transport: IOSurfaceDisplayTransport?
            var lastError: Error?
            for _ in 0..<60 where !cancellation.isCancelled {
                do {
                    transport = try IOSurfaceDisplayTransport(
                        serviceName: serviceName,
                        expectedServerPID: serverPID
                    )
                    break
                } catch {
                    lastError = error
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            guard let transport, !cancellation.isCancelled else {
                if !cancellation.isCancelled, let lastError {
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.generation == runID,
                              self.sessionID == sessionID else { return }
                        self.lastError = "IOSurface display service unavailable: \(lastError.localizedDescription)"
                        self.status = "error"
                    }
                }
                return
            }
            transport.updateNativeRequestCadence(cadence.snapshot())
            var nextRequestDeadline = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self,
                      self.generation == runID,
                      self.sessionID == sessionID,
                      self.process?.isRunning == true else {
                    transport.stop()
                    return
                }
                self.surfaceTransport = transport
                self.updateSurfaceCompatibilityDemand(enabled: self.frameStore.hasFullRateImageDemand)
                // A freshly connected producer may be completely static and
                // therefore never publish a dirty frame on its own. Issue one
                // authenticated, bounded native repost so reconnect does not
                // wait for a guest UI change before the first IOSurface lease.
                self.requestCurrentNativeFrameIfNeeded(runID: runID, sessionID: sessionID)
            }
            while !cancellation.isCancelled {
                do {
                    let now = ProcessInfo.processInfo.systemUptime
                    if nextRequestDeadline > now {
                        Thread.sleep(forTimeInterval: nextRequestDeadline - now)
                    }
                    // Capture the real start instant after any sleep. Using
                    // the prior scheduled deadline loses the time spent
                    // waking the worker and can add a second full period when
                    // the bounded request itself takes one cadence interval.
                    let requestStart = ProcessInfo.processInfo.systemUptime
                    let cadenceSnapshot = cadence.snapshot()
                    let requestInterval = IOSurfaceRequestCadence.interval(
                        forFPS: cadenceSnapshot.nativeRequestFPS
                    )
                    let noFrameInterval = IOSurfaceRequestCadence.noFrameInterval(
                        forFPS: cadenceSnapshot.nativeRequestFPS
                    )
                    let requestTicket = requestBoundary.beginRequest()
                    transport.recordNativeRequestStart(
                        at: requestStart,
                        cadence: cadenceSnapshot
                    )
                    guard let frame = try transport.request(timeoutMilliseconds: 100) else {
                        transport.recordNativeEmptyResponse()
                        let requestEnd = ProcessInfo.processInfo.systemUptime
                        // Empty responses use the same start-budget rule as
                        // frames, with the separate 120 Hz no-frame bound.
                        nextRequestDeadline = IOSurfaceRequestCadence.nextDeadline(
                            after: requestStart,
                            now: requestEnd,
                            interval: noFrameInterval
                        )
                        continue
                    }
                    transport.recordNativeFrameResponse()
                    let requestEnd = ProcessInfo.processInfo.systemUptime
                    guard !cancellation.isCancelled else {
                        frame.complete()
                        break
                    }
                    let shouldSchedule = requestBoundary.offer(
                        frame,
                        ticket: requestTicket,
                        coalescer: coalescer
                    )
                    if shouldSchedule {
                        Task { @MainActor [weak self, coalescer] in
                            self?.drainSurfaceFrames(
                                coalescer: coalescer,
                                runID: runID,
                                sessionID: sessionID
                            )
                        }
                    }
                    nextRequestDeadline = IOSurfaceRequestCadence.nextDeadline(
                        after: requestStart,
                        now: requestEnd,
                        interval: requestInterval
                    )
                } catch let error as IOSurfaceDisplayTransportError {
                    if cancellation.isCancelled {
                        break
                    }
                    if case .stopped = error { break }
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.generation == runID,
                              self.sessionID == sessionID,
                              self.status != "stopped",
                              self.status != "stopping" else { return }
                        self.lastError = "IOSurface display failed: \(error.localizedDescription)"
                        self.status = "error"
                    }
                    break
                } catch {
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.generation == runID,
                              self.sessionID == sessionID,
                              self.status != "stopped" else { return }
                        self.lastError = "IOSurface display failed: \(error.localizedDescription)"
                        self.status = "error"
                    }
                    break
                }
            }
            transport.stop()
        }
        surfaceWorkerCancellation = cancellation
        surfaceWorker = workItem
        DispatchQueue.global(qos: .userInteractive).async(execute: workItem)
    }

    /// Ask the producer to repost its latest GPU-backed frame once. This is a
    /// host-local demand boundary: it does not claim that the watcher event
    /// and the compositor transaction are atomic. The transport extension is
    /// explicitly negotiated and returns a bounded unsupported/timeout result
    /// on older engines, so the ordinary request loop remains authoritative.
    ///
    /// Only one demand is in flight. If an orientation/reconnect boundary
    /// advances while that demand is waiting, the newest boundary coalesces a
    /// single retry after the old request has either returned or been fenced.
    private func requestCurrentNativeFrameIfNeeded(runID: UInt64, sessionID: String) {
        guard let transport = surfaceTransport,
              process?.isRunning == true,
              status != "stopped",
              status != "stopping" else { return }
        if currentFrameRequestInFlight {
            currentFrameRequestNeedsRetry = true
            return
        }

        currentFrameRequestInFlight = true
        currentFrameRequestNeedsRetry = false
        let coalescer = surfaceFrameCoalescer
        let boundary = surfaceRequestBoundary
        let ticket = boundary.beginRequest()
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var frame: IOSurfaceDisplayFrame?
            do {
                frame = try transport.requestCurrent(timeoutMilliseconds: 250)
            } catch {
                // Unsupported peers, a bounded timeout, and a disconnect are
                // all ordinary compatibility outcomes for this optional
                // one-shot path. The normal request loop reports fatal
                // transport failures through its existing lifecycle state.
            }

            Task { @MainActor [weak self] in
                guard let self else {
                    frame?.complete()
                    return
                }
                let retry = self.currentFrameRequestNeedsRetry
                self.currentFrameRequestNeedsRetry = false
                self.currentFrameRequestInFlight = false

                let isCurrentRun = self.generation == runID
                    && self.sessionID == sessionID
                    && self.surfaceTransport === transport
                    && self.process?.isRunning == true
                if !isCurrentRun {
                    frame?.complete()
                    if retry, let currentSessionID = self.sessionID {
                        self.requestCurrentNativeFrameIfNeeded(
                            runID: self.generation,
                            sessionID: currentSessionID
                        )
                    }
                    return
                }

                if let frame {
                    guard boundary.isCurrent(ticket, coalescer: coalescer) else {
                        frame.complete()
                        if retry {
                            self.requestCurrentNativeFrameIfNeeded(
                                runID: self.generation,
                                sessionID: sessionID
                            )
                        }
                        return
                    }
                    if boundary.offer(frame, ticket: ticket, coalescer: coalescer) {
                        Task { @MainActor [weak self, coalescer] in
                            self?.drainSurfaceFrames(
                                coalescer: coalescer,
                                runID: runID,
                                sessionID: sessionID
                            )
                        }
                    }
                }
                if retry {
                    self.requestCurrentNativeFrameIfNeeded(runID: runID, sessionID: sessionID)
                }
            }
        }
    }

    private func drainSurfaceFrames(
        coalescer: IOSurfaceFrameCoalescer,
        runID: UInt64,
        sessionID: String
    ) {
        guard generation == runID, self.sessionID == sessionID else {
            coalescer.reset()
            return
        }
        guard let pending = coalescer.takeLatest() else {
            _ = coalescer.finishDrain()
            return
        }
        let frame = pending.frame
        guard surfaceRequestBoundary.isCurrent(
            IOSurfaceRequestBoundary.Ticket(epoch: pending.requestEpoch),
            coalescer: coalescer
        ) else {
            // The drain may have taken this lease immediately before the
            // orientation invalidation. Same-size producer metadata is not a
            // freshness proof; reject the stale host request epoch.
            frame.complete()
            finishSurfaceFrameDrain(
                coalescer: coalescer,
                runID: runID,
                sessionID: sessionID
            )
            return
        }
        guard frame.metadata.width > 0,
              frame.metadata.height > 0,
              frame.metadata.generation > 0,
              frame.metadata.sequence > 0,
              frame.metadata.requestID > 0 else {
            frame.complete()
            if coalescer.finishDrain() {
                Task { @MainActor [weak self, coalescer] in
                    self?.drainSurfaceFrames(
                        coalescer: coalescer,
                        runID: runID,
                        sessionID: sessionID
                    )
                }
            }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        updateNativeFrameGeometry(width: frame.metadata.width, height: frame.metadata.height)
        guard nativePresentationIsReady else {
            // This lease was never submitted to Metal, so completing it here
            // is the correct bounded ACK. No raw/r0 fallback is permitted for
            // a managed native session while watcher geometry is uncertain.
            frame.complete()
            noteNativePresentationWaiting()
            finishSurfaceFrameDrain(
                coalescer: coalescer,
                runID: runID,
                sessionID: sessionID
            )
            return
        }
        frameStore.present(surfaceFrame: frame)
        frameSequence = max(frameSequence, frame.metadata.sequence)
        lastFrameArrivalUptime = now
        hasEstablishedFrame = true
        firstFrameWatchdog?.cancel(); firstFrameWatchdog = nil
        if lastError != nil { lastError = nil }
        if status != "streaming" { status = "streaming" }
        frameArrivalTimes.append(now)
        startFrameRateFreshnessMonitorIfNeeded(runID: runID, sessionID: sessionID)
        refreshFrameRate(at: now)
        finishSurfaceFrameDrain(
            coalescer: coalescer,
            runID: runID,
            sessionID: sessionID
        )
    }

    private func finishSurfaceFrameDrain(
        coalescer: IOSurfaceFrameCoalescer,
        runID: UInt64,
        sessionID: String
    ) {
        guard coalescer.finishDrain() else { return }
        Task { @MainActor [weak self, coalescer] in
            self?.drainSurfaceFrames(
                coalescer: coalescer,
                runID: runID,
                sessionID: sessionID
            )
        }
    }

    private func updateSurfaceCompatibilityDemand(enabled: Bool) {
        guard surfaceTransport != nil,
              process?.isRunning == true else { return }
        _ = inputWriter?.send([
            "type": "surface-compatibility",
            "enabled": enabled,
            "fps": enabled ? 120 : 1,
        ])
    }

    private static func makeImage(format: String, payload: Data, width: Int, height: Int) -> CGImage? {
        if format.lowercased() == "png" {
            guard let source = CGImageSourceCreateWithData(payload as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard format.lowercased() == "rgba8888",
              let expectedBytes = checkedRGBAByteCount(width: width, height: height),
              payload.count == expectedBytes else { return nil }
        guard let provider = CGDataProvider(data: payload as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: Self.rgbaColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static let rgbaColorSpace = CGColorSpaceCreateDeviceRGB()

    private static var workspaceRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        // Sources/EmulatorPlatform/DisplayBridge.swift -> checkout root.
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return url
    }

    private static func findBridgeScript(root: URL, explicit: URL? = nil) -> URL? {
        if let explicit {
            return FileManager.default.isReadableFile(atPath: explicit.path) ? explicit : nil
        }
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["ORBIT_RUNTIME_BRIDGE"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        candidates += [
            Bundle.main.resourceURL?.appendingPathComponent("RuntimeBridge/runtime_bridge.py"),
            Bundle.main.resourceURL?.appendingPathComponent("Resources/RuntimeBridge/runtime_bridge.py"),
            Bundle.main.url(forResource: "runtime_bridge", withExtension: "py", subdirectory: "RuntimeBridge"),
            Bundle.main.url(forResource: "runtime_bridge", withExtension: "py"),
            root.appendingPathComponent("RuntimeBridge/runtime_bridge.py"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    private static func findPython(root: URL, explicit: URL? = nil) -> URL? {
        if let explicit {
            return FileManager.default.isExecutableFile(atPath: explicit.path) ? explicit : nil
        }
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["ORBIT_RUNTIME_PYTHON"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        candidates += [
            // Packaging may ship a standalone arm64 Python runtime here.
            Bundle.main.resourceURL?.appendingPathComponent("RuntimeBridge/python/bin/python3.13"),
            Bundle.main.resourceURL?.appendingPathComponent("RuntimeBridge/python/bin/python3"),
            Bundle.main.resourceURL?.appendingPathComponent("RuntimeBridge/python/bin/python"),
            Bundle.main.resourceURL?.appendingPathComponent("Resources/RuntimeBridge/python/bin/python3"),
            Bundle.main.resourceURL?.appendingPathComponent("Resources/RuntimeBridge/python/bin/python"),
            Bundle.main.resourceURL?.appendingPathComponent("RuntimeBridge/.runtime-venv/bin/python"),
            Bundle.main.resourceURL?.appendingPathComponent("Resources/RuntimeBridge/.runtime-venv/bin/python"),
            root.appendingPathComponent("RuntimeBridge/python/bin/python3.13"),
            root.appendingPathComponent("RuntimeBridge/.runtime-venv/bin/python"),
            root.appendingPathComponent(".runtime-venv/bin/python"),
            URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
            URL(fileURLWithPath: "/usr/local/bin/python3"),
            URL(fileURLWithPath: "/usr/bin/python3"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private nonisolated static func drain(stderr handle: FileHandle, consumer: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            var captured = Data()
            while true {
                let keepReading: Bool = autoreleasepool {
                    do {
                        guard let data = try handle.read(upToCount: 4096), !data.isEmpty else { return false }
                        // Keep stderr drained so a verbose Python/grpc diagnostic
                        // cannot block the frame stream. Capture only a bounded
                        // prefix; credentials are redacted before UI exposure.
                        if captured.count < orbitMaxDiagnosticBytes {
                            captured.append(contentsOf: data.prefix(orbitMaxDiagnosticBytes - captured.count))
                        }
                        return true
                    } catch {
                        return false
                    }
                }
                if !keepReading { break }
            }
            guard var diagnostic = String(data: captured, encoding: .utf8), !diagnostic.isEmpty else { return }
            diagnostic = Self.redactedDiagnostic(diagnostic)
            if !diagnostic.isEmpty {
                consumer(diagnostic)
            }
        }
    }

    private nonisolated static func redactedDiagnostic(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { rawLine -> String in
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = line.lowercased()
            if lower.contains("grpc.token") || lower.contains("authorization") || lower.contains("bearer ") || lower.contains("the token `") {
                return "[RuntimeBridge diagnostic redacted]"
            }
            return line
        }
        return String(lines.joined(separator: "\n").prefix(2_000))
    }

    private nonisolated static func readFrames(
        from handle: FileHandle,
        sessionID: String,
        mmapBuffer: NativeMMapBuffer?,
        inputWriter: BridgeInputWriter?,
        transportUpdate: @escaping (Bool) -> Void,
        consumer: @escaping (WireHeader, Data, OwnedDisplayFrameAllocation?) -> Void,
        failure: @escaping (Error) -> Void
    ) {
        DispatchQueue.global(qos: .userInteractive).async {
            do {
                var lastMMapSequence: Int?
                while true {
                    try autoreleasepool {
                        let lengthData = try Self.readExactly(handle, count: 4)
                        let length = lengthData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                        guard length > 0, length <= 1_048_576 else { throw DisplayBridgeError.invalidWireHeader }
                        let headerData = try Self.readExactly(handle, count: Int(length))
                        let header = try JSONDecoder().decode(WireHeader.self, from: headerData)
                        let payloadLength = header.payloadLength
                        guard payloadLength >= 0, payloadLength <= orbitMaxFramePayload else {
                            throw DisplayBridgeError.payloadTooLarge(payloadLength)
                        }
                        if header.type == "frame" {
                            let dimensionsAreValid = header.width.map { $0 > 0 && $0 <= orbitMaxFrameDimension } == true
                                && header.height.map { $0 > 0 && $0 <= orbitMaxFrameDimension } == true
                            if !dimensionsAreValid {
                                if header.transport == "mmap" {
                                    if payloadLength > 0 {
                                        _ = try Self.readExactly(handle, count: payloadLength)
                                    }
                                    return
                                }
                                throw DisplayBridgeError.invalidFrame("frame dimensions are outside the accepted bound")
                            }
                            if (header.format ?? "rgba8888").lowercased() == "rgba8888",
                               checkedRGBAByteCount(width: header.width!, height: header.height!) == nil {
                                if header.transport == "mmap" {
                                    if payloadLength > 0 {
                                        _ = try Self.readExactly(handle, count: payloadLength)
                                    }
                                    return
                                }
                                throw DisplayBridgeError.invalidFrame("RGBA dimensions exceed the frame memory bound")
                            }
                        }
                        let payload: Data
                        let allocation: OwnedDisplayFrameAllocation?
                        if header.type == "frame", header.transport == "mmap" {
                            // A shared frame has no pipe payload. Invalid or stale
                            // metadata is dropped without terminating the reader;
                            // Python's finite ACK timeout then switches to pipe.
                            if payloadLength > 0 {
                                _ = try Self.readExactly(handle, count: payloadLength)
                            }
                            guard (header.session == nil || header.session == sessionID),
                                  (header.format ?? "rgba8888").lowercased() == "rgba8888",
                                  payloadLength == 0,
                                  let width = header.width,
                                  let height = header.height,
                                  let sequence = header.sequence,
                                  sequence >= 0,
                                  lastMMapSequence.map({ sequence > $0 }) ?? true,
                                  let mmapBuffer,
                                  let inputWriter,
                                  let copied = mmapBuffer.copyRGBA(width: width, height: height) else {
                                return
                            }
                            guard inputWriter.send(["type": "frame-consumed", "seq": sequence]) else {
                                return
                            }
                            lastMMapSequence = sequence
                            transportUpdate(true)
                            payload = copied.data
                            allocation = copied.allocation
                        } else {
                            payload = payloadLength == 0 ? Data() : try Self.readExactly(handle, count: payloadLength)
                            allocation = nil
                            if header.type == "frame" {
                                transportUpdate(false)
                            }
                        }
                        if header.session == nil || header.session == sessionID {
                            consumer(header, payload, allocation)
                        }
                    }
                }
            } catch {
                failure(error)
            }
        }
    }

    private nonisolated static func readExactly(_ handle: FileHandle, count: Int) throws -> Data {
        guard count >= 0 else { throw DisplayBridgeError.invalidWireHeader }
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw DisplayBridgeError.wireEOF
            }
            result.append(chunk)
        }
        return result
    }
}

private struct WireHeader: Decodable, Sendable {
    let type: String
    let session: String?
    let status: String?
    let message: String?
    let operation: String?
    let requestID: String?
    let sensor: String?
    let unit: String?
    let values: [Double]?
    let rpcCode: String?
    let width: Int?
    let height: Int?
    let format: String?
    let sequence: Int?
    let transport: String?
    let payloadLength: Int

    enum CodingKeys: String, CodingKey {
        case type, session, status, message, operation, requestID = "request_id"
        case sensor, unit, values, rpcCode = "rpc_code"
        case width, height, format, sequence = "seq", transport
        case payloadLength = "payload_length"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        session = try container.decodeIfPresent(String.self, forKey: .session)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        operation = try container.decodeIfPresent(String.self, forKey: .operation)
        requestID = try container.decodeIfPresent(String.self, forKey: .requestID)
        sensor = try container.decodeIfPresent(String.self, forKey: .sensor)
        unit = try container.decodeIfPresent(String.self, forKey: .unit)
        values = try container.decodeIfPresent([Double].self, forKey: .values)
        rpcCode = try container.decodeIfPresent(String.self, forKey: .rpcCode)
        width = try container.decodeIfPresent(Int.self, forKey: .width)
        height = try container.decodeIfPresent(Int.self, forKey: .height)
        format = try container.decodeIfPresent(String.self, forKey: .format)
        sequence = try container.decodeIfPresent(Int.self, forKey: .sequence)
        transport = try container.decodeIfPresent(String.self, forKey: .transport)
        payloadLength = try container.decodeIfPresent(Int.self, forKey: .payloadLength) ?? 0
    }
}
