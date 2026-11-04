import Foundation
import XCTest
@testable import EmulatorPlatform

final class DeviceStoreFileMonitorTests: XCTestCase {
    func testAtomicReplacementCoalescesBurstAndReportsLatestGeneration() throws {
        let fixture = try MonitorFixture()
        defer { fixture.remove() }

        let callback = LockedCallbacks()
        let callbackExpectation = expectation(description: "one coalesced device-store callback")
        let monitor = DeviceStoreFileMonitor(
            directory: fixture.directory,
            coalescingInterval: .milliseconds(80)
        ) { generation in
            callback.record(generation)
            callbackExpectation.fulfill()
        }

        try monitor.start()
        let generation = monitor.currentGeneration
        for index in 1...5 {
            try fixture.atomicReplace(Data("device-\(index)".utf8))
        }

        wait(for: [callbackExpectation], timeout: 2)

        XCTAssertTrue(monitor.isRunning)
        XCTAssertEqual(callback.count, 1)
        XCTAssertEqual(callback.generations, [generation])
        XCTAssertEqual(try Data(contentsOf: fixture.targetURL), Data("device-5".utf8))
        monitor.cancel()
    }

    func testUnrelatedDirectoryChangesDoNotReportADeviceStoreChange() throws {
        let fixture = try MonitorFixture()
        defer { fixture.remove() }

        let callback = LockedCallbacks()
        let unexpectedCallback = expectation(description: "unrelated file does not notify")
        unexpectedCallback.isInverted = true
        let monitor = DeviceStoreFileMonitor(
            directory: fixture.directory,
            coalescingInterval: .milliseconds(50)
        ) { generation in
            callback.record(generation)
            unexpectedCallback.fulfill()
        }

        try monitor.start()
        try Data("unrelated".utf8).write(
            to: fixture.directory.appendingPathComponent("unrelated.json"),
            options: .atomic
        )

        wait(for: [unexpectedCallback], timeout: 0.35)
        XCTAssertEqual(callback.count, 0)
        monitor.cancel()
    }

    func testCancelInvalidatesQueuedDeliveryAndASecondStartGetsANewGeneration() throws {
        let fixture = try MonitorFixture()
        defer { fixture.remove() }

        let callback = LockedCallbacks()
        let unexpectedCallback = expectation(description: "cancelled source does not notify")
        unexpectedCallback.isInverted = true
        let monitor = DeviceStoreFileMonitor(
            directory: fixture.directory,
            coalescingInterval: .milliseconds(150)
        ) { generation in
            callback.record(generation)
            unexpectedCallback.fulfill()
        }

        try monitor.start()
        let firstGeneration = monitor.currentGeneration
        try fixture.atomicReplace(Data("queued".utf8))
        monitor.cancel()
        let cancelledGeneration = monitor.currentGeneration
        XCTAssertFalse(monitor.isRunning)
        XCTAssertNotEqual(cancelledGeneration, firstGeneration)

        wait(for: [unexpectedCallback], timeout: 0.35)
        XCTAssertEqual(callback.count, 0)

        try monitor.start()
        XCTAssertTrue(monitor.isRunning)
        XCTAssertNotEqual(monitor.currentGeneration, cancelledGeneration)
        monitor.cancel()
    }
}

private final class LockedCallbacks: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0
    private(set) var generations: [UInt64] = []

    func record(_ generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        generations.append(generation)
    }
}

private final class MonitorFixture {
    let directory: URL
    let targetURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-device-store-monitor-\(UUID().uuidString)", isDirectory: true)
        targetURL = directory.appendingPathComponent("devices.json", isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("initial".utf8).write(to: targetURL, options: .atomic)
    }

    func atomicReplace(_ data: Data) throws {
        let temporaryURL = directory.appendingPathComponent("devices-\(UUID().uuidString).tmp", isDirectory: false)
        try data.write(to: temporaryURL, options: .atomic)
        _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: temporaryURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
