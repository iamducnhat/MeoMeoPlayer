import XCTest
import Foundation
import Darwin
@testable import EmulatorNative

final class NativeQMPTests: XCTestCase {
    func testSocketPathUsesSame103ByteLimitAsLaunchPlan() {
        let path = "/tmp/" + String(repeating: "x", count: 98)
        XCTAssertEqual(path.utf8.count, 103)
        XCTAssertThrowsError(try NativeQMPClient.connect(socketPath: URL(fileURLWithPath: path), timeout: 0.05)) { error in
            guard case NativeQMPError.connectionFailed = error else {
                return XCTFail("A 103-byte path should reach connect, got \(error)")
            }
        }
    }

    func testRealUnixQMPHandshakeEventsAndCorrelation() throws {
        let server = try QMPFixture()
        defer { server.stop() }
        let client = try NativeQMPClient.connect(socketPath: server.socketURL, timeout: 2)
        defer { client.close() }

        let status = try client.queryStatus(timeout: 2)
        XCTAssertEqual(status.status, "running")
        XCTAssertEqual(status.running, true)
        XCTAssertEqual(client.drainEvents().map(\.name), ["STOP"])
        try client.stop(timeout: 2)
        try client.continue(timeout: 2)
        try client.quit(timeout: 2)
        XCTAssertTrue(server.receivedCommands.contains("qmp_capabilities"))
        XCTAssertTrue(server.receivedCommands.contains("query-status"))
        XCTAssertTrue(server.receivedCommands.contains("pmemsave") == false)
    }

    func testPhysicalMemoryUsesApprovedRangeAndExactTemporaryFile() throws {
        let server = try QMPFixture()
        defer { server.stop() }
        let client = try NativeQMPClient.connect(socketPath: server.socketURL, timeout: 2)
        defer { client.close() }
        let approved = [try NativePhysicalMemoryRange(startAddress: 0x4000_0000, length: 0x10_000)]

        let data = try client.readPhysicalMemory(
            address: 0x4000_1800,
            length: 4096,
            approvedRanges: approved,
            timeout: 2
        )
        XCTAssertEqual(data.count, 4096)
        XCTAssertEqual(data.first, UInt8(0xA5))
        XCTAssertEqual(data.last, UInt8(0xA5))
        let leftovers = try FileManager.default.contentsOfDirectory(at: client.runtimeDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("pmem-") }
        XCTAssertTrue(leftovers.isEmpty, "pmemsave temporary output must be removed after validation")

        XCTAssertThrowsError(try client.readPhysicalMemory(address: 0x1000, length: 4096, approvedRanges: approved)) { error in
            guard case NativeQMPError.memoryRangeNotApproved = error else {
                return XCTFail("Expected approved-range rejection, got \(error)")
            }
        }
        XCTAssertThrowsError(try client.readPhysicalMemory(address: 0x4000_1000, length: 1_048_577, approvedRanges: approved)) { error in
            guard case NativeQMPError.memoryReadTooLarge = error else {
                return XCTFail("Expected read cap, got \(error)")
            }
        }
    }

    func testQMPTimeoutAndResponseCapCloseOnlyTheOwnedSocket() throws {
        let timeoutServer = try QMPFixture()
        let timeoutClient = try NativeQMPClient.connect(socketPath: timeoutServer.socketURL, timeout: 2)
        XCTAssertThrowsError(try timeoutClient.execute(command: "timeout", timeout: 0.05)) { error in
            guard case NativeQMPError.timedOut = error else {
                return XCTFail("Expected finite read timeout, got \(error)")
            }
        }
        XCTAssertThrowsError(try timeoutClient.queryStatus(timeout: 0.05))
        timeoutClient.close()
        timeoutServer.stop()

        let eventServer = try QMPFixture()
        let eventClient = try NativeQMPClient.connect(socketPath: eventServer.socketURL, timeout: 2)
        defer {
            eventClient.close()
            eventServer.stop()
        }
        let eventStart = Date()
        XCTAssertThrowsError(try eventClient.execute(command: "timeout-events", timeout: 0.08)) { error in
            guard case NativeQMPError.timedOut = error else {
                return XCTFail("Expected whole-command timeout while events flow, got \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(eventStart), 0.75)

        let largeServer = try QMPFixture()
        defer { largeServer.stop() }
        let largeClient = try NativeQMPClient.connect(socketPath: largeServer.socketURL, timeout: 2)
        defer { largeClient.close() }
        XCTAssertThrowsError(try largeClient.execute(command: "oversize", timeout: 2)) { error in
            guard case NativeQMPError.responseTooLarge = error else {
                return XCTFail("Expected response cap, got \(error)")
            }
        }
    }
}

/// A tiny in-process Unix-domain QMP peer.  It speaks enough of the real
/// line-delimited QMP protocol to exercise greeting negotiation, events,
/// out-of-order replies, pmemsave output, finite timeouts, and response caps.
private final class QMPFixture: @unchecked Sendable {
    let socketURL: URL
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "mmp-qmp-fixture")
    private let lock = NSLock()
    private var stopped = false
    private(set) var receivedCommands: [String] = []

    init() throws {
        let socket = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("mmp-qmp-\(UUID().uuidString).sock")
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var address = sockaddr_un()
        address.sun_len = UInt8(min(Int(UInt8.max), socket.path.utf8.count + 2))
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socket.path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() where index < raw.count - 1 { raw[index] = byte }
        }
        unlink(socket.path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        socketURL = socket
        descriptor = fd
        queue.async { [weak self] in self?.serve() }
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        lock.unlock()
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
        _ = Darwin.close(descriptor)
        unlink(socketURL.path)
    }

    private func serve() {
        var clientAddress = sockaddr_un()
        var length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let client = withUnsafeMutablePointer(to: &clientAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(descriptor, $0, &length)
            }
        }
        guard client >= 0 else { return }
        disableSIGPIPE(on: client)
        defer { Darwin.close(client) }
        send(#"{"QMP":{"version":{"qemu":{"major":8,"minor":2,"micro":0}},"capabilities":[]}}"# + "\n", to: client)
        while !isStopped {
            guard let line = readLine(from: client) else { return }
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let command = object["execute"] as? String,
                  let id = (object["id"] as? NSNumber)?.int64Value else { return }
            record(command)
            switch command {
            case "qmp_capabilities":
                reply(id: id, payload: "{}", to: client)
            case "query-status":
                send(#"{"event":"STOP","data":{"reason":"fixture"}}"# + "\n", to: client)
                // An unrelated response is deliberately interleaved before
                // the requested id. The client must retain it without
                // mistaking it for query-status.
                reply(id: id + 50, payload: #"{"status":"other"}"#, to: client)
                reply(id: id, payload: #"{"status":"running","running":true}"#, to: client)
            case "stop", "cont", "quit":
                reply(id: id, payload: "{}", to: client)
                if command == "quit" { return }
            case "pmemsave":
                let args = object["arguments"] as? [String: Any]
                let filename = args?["filename"] as? String
                let size = (args?["size"] as? NSNumber)?.intValue ?? 0
                if let filename, size > 0 { try? Data(repeating: 0xA5, count: size).write(to: URL(fileURLWithPath: filename)) }
                reply(id: id, payload: "{}", to: client)
            case "oversize":
                let huge = String(repeating: "x", count: 1_100_000)
                reply(id: id, payload: "{\"payload\":\"\(huge)\"}", to: client)
            case "timeout":
                Thread.sleep(forTimeInterval: 2)
            case "timeout-events":
                let deadline = Date().addingTimeInterval(2)
                while !isStopped, Date() < deadline {
                    send(#"{"event":"PROGRESS","data":{"fixture":true}}"# + "\n", to: client)
                    Thread.sleep(forTimeInterval: 0.005)
                }
            default:
                reply(id: id, payload: "{}", to: client)
            }
        }
    }

    private var isStopped: Bool {
        lock.withLock { stopped }
    }

    private func record(_ command: String) {
        lock.withLock { receivedCommands.append(command) }
    }

    private func reply(id: Int64, payload: String, to client: Int32) {
        send("{\"return\":\(payload),\"id\":\(id)}\n", to: client)
    }

    private func disableSIGPIPE(on client: Int32) {
        var enabled: Int32 = 1
        _ = withUnsafePointer(to: &enabled) { pointer in
            Darwin.setsockopt(
                client,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                pointer,
                socklen_t(MemoryLayout<Int32>.size)
            )
        }
    }

    private func send(_ string: String, to client: Int32) {
        let data = Data(string.utf8)
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { raw in
                Darwin.write(client, raw.baseAddress!.advanced(by: offset), data.count - offset)
            }
            guard written > 0 else { return }
            offset += written
        }
    }

    private func readLine(from client: Int32) -> String? {
        var data = Data()
        var byte: UInt8 = 0
        while true {
            let count = withUnsafeMutableBytes(of: &byte) { raw in
                Darwin.read(client, raw.baseAddress!, 1)
            }
            guard count == 1 else { return nil }
            if byte == 0x0A { return String(decoding: data, as: UTF8.self) }
            data.append(byte)
            if data.count > 2 * 1024 * 1024 { return nil }
        }
    }
}
