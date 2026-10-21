import CoreGraphics
import Darwin
import Foundation
import IOSurface
import XCTest
@testable import EmulatorPlatform

final class IOSurfaceSnapshotTests: XCTestCase {
    func testReadbackHonorsPaddedRGBARowStride() throws {
        let surface = try makeSurface(
            width: 2,
            height: 2,
            bytesPerRow: 16,
            pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat
        )
        try writeRows(
            to: surface,
            rows: [
                [1, 2, 3, 0, 5, 6, 7, 0],
                [9, 10, 11, 0, 13, 14, 15, 0]
            ],
            bytesPerRow: 16
        )
        let layout = try IOSurfaceSnapshot.validateLayout(
            width: 2,
            height: 2,
            bytesPerRow: 16,
            pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat
        )
        let result = try IOSurfaceSnapshot.copyRGBABytes(from: surface, layout: layout)
        XCTAssertEqual(
            result,
            Data([
                1, 2, 3, 255, 5, 6, 7, 255,
                9, 10, 11, 255, 13, 14, 15, 255
            ])
        )
    }

    func testReadbackNormalizesBGRAWhilePreservingAlpha() throws {
        let surface = try makeSurface(
            width: 1,
            height: 1,
            bytesPerRow: 8,
            pixelFormat: IOSurfaceSnapshot.bgraPixelFormat
        )
        try writeRows(to: surface, rows: [[30, 20, 10, 255]], bytesPerRow: 8)
        let layout = try IOSurfaceSnapshot.validateLayout(
            width: 1,
            height: 1,
            bytesPerRow: 8,
            pixelFormat: IOSurfaceSnapshot.bgraPixelFormat
        )
        let result = try IOSurfaceSnapshot.copyRGBABytes(from: surface, layout: layout)
        XCTAssertEqual(result, Data([10, 20, 30, 255]))
        XCTAssertNoThrow(try IOSurfaceSnapshot.makeImage(width: 1, height: 1, rgba: result))
    }

    func testReadbackPinDefersExplicitCompletionUntilReleased() throws {
        let surface = try makeSurface(
            width: 1,
            height: 1,
            bytesPerRow: 4,
            pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat
        )
        let metadata = IOSurfaceDisplayFrameMetadata(
            width: 1,
            height: 1,
            bytesPerRow: 4,
            pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat
        )
        let frame = IOSurfaceDisplayFrame(testingSurface: surface, metadata: metadata)
        let pin = try XCTUnwrap(frame.beginReadback())

        // A store/Metal teardown can request completion while the diagnostic
        // task still owns the frame. The scoped pin must keep the lease live.
        frame.complete()
        XCTAssertFalse(frame.isCompleted)

        pin.release()
        XCTAssertTrue(frame.isCompleted)
        XCTAssertNil(frame.beginReadback(), "A completed lease must not be read again")
    }

    func testRetainedFrameCaptureReadsCachedSurfaceWithoutSecondTransport() throws {
        let surface = try makeSurface(
            width: 2,
            height: 1,
            bytesPerRow: 8,
            pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat
        )
        try writeRows(
            to: surface,
            rows: [[12, 34, 56, 0, 78, 90, 123, 0]],
            bytesPerRow: 8
        )
        let metadata = IOSurfaceDisplayFrameMetadata(
            width: 2,
            height: 1,
            bytesPerRow: 8,
            pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat,
            generation: 7,
            sequence: 42
        )
        let frame = IOSurfaceDisplayFrame(testingSurface: surface, metadata: metadata)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-retained-frame-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("cached.png")

        // Mirror DisplayBridge: pin the cached lease before any detached
        // readback work, then prove completion is deferred until the copy has
        // released that pin.
        let pin = try XCTUnwrap(frame.beginReadback())
        frame.complete()
        XCTAssertFalse(frame.isCompleted)
        let result = try IOSurfaceSnapshot.capture(
            frame: frame,
            readbackPin: pin,
            outputURL: output
        )
        XCTAssertEqual(result.serviceName, "retained-display-frame")
        XCTAssertEqual(result.expectedServerPID, 0)
        XCTAssertEqual(result.sequence, 42)
        XCTAssertEqual(result.generation, 7)
        XCTAssertGreaterThan(result.pngBytes, 8)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))

        // The capture releases its pin immediately after the byte copy, so a
        // later normal teardown can complete the cached frame exactly once.
        XCTAssertTrue(frame.isCompleted)
    }

    func testBudgetAndFormatValidationHappenBeforeReadback() throws {
        let bounded = IOSurfaceSnapshot.Limits(
            maxWidth: 100,
            maxHeight: 100,
            maxPixels: 99,
            maxSourceBytes: 4_096,
            maxPNGBytes: 4_096
        )
        XCTAssertThrowsError(
            try IOSurfaceSnapshot.validateLayout(
                width: 10,
                height: 10,
                bytesPerRow: 40,
                pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat,
                limits: bounded
            )
        ) { error in
            XCTAssertEqual(error as? IOSurfaceSnapshot.Error, .sourceTooLarge)
        }
        XCTAssertThrowsError(
            try IOSurfaceSnapshot.validateLayout(
                width: 1,
                height: 1,
                bytesPerRow: 4,
                pixelFormat: 0x1234_5678
            )
        ) { error in
            XCTAssertEqual(error as? IOSurfaceSnapshot.Error, .unsupportedPixelFormat(0x1234_5678))
        }
    }

    func testPNGPublishIsCreateOnly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-surface-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("surface.png")
        let image = try IOSurfaceSnapshot.makeImage(
            width: 1,
            height: 1,
            rgba: Data([255, 0, 0, 255])
        )
        let byteCount = try IOSurfaceSnapshot.writePNGCreateOnly(
            image,
            to: output,
            maxBytes: 1_024 * 1_024
        )
        XCTAssertGreaterThan(byteCount, 8)
        XCTAssertEqual(try Data(contentsOf: output).prefix(8), Data([137, 80, 78, 71, 13, 10, 26, 10]))

        XCTAssertThrowsError(
            try IOSurfaceSnapshot.writePNGCreateOnly(
                image,
                to: output,
                maxBytes: 1_024 * 1_024
            )
        ) { error in
            XCTAssertEqual(error as? IOSurfaceSnapshot.Error, .outputAlreadyExists)
        }
    }

    func testConcurrentPNGPublishCreatesOneOutputAndCleansAllTemporaryFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-surface-concurrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("surface.png")
        let image = try IOSurfaceSnapshot.makeImage(
            width: 1,
            height: 1,
            rgba: Data([0, 128, 255, 255])
        )
        let resultLock = NSLock()
        var successCount = 0
        var collisionCount = 0
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                _ = try IOSurfaceSnapshot.writePNGCreateOnly(
                    image,
                    to: output,
                    maxBytes: 1_024 * 1_024
                )
                resultLock.lock()
                successCount += 1
                resultLock.unlock()
            } catch let error as IOSurfaceSnapshot.Error {
                resultLock.lock()
                if error == .outputAlreadyExists { collisionCount += 1 }
                resultLock.unlock()
            } catch {
                XCTFail("Unexpected concurrent publish error: \(error)")
            }
        }
        XCTAssertEqual(successCount, 1)
        XCTAssertEqual(collisionCount, 7)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        let temporaryFiles = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix(".meomeo-surface-") }
        XCTAssertTrue(temporaryFiles.isEmpty, "Owned temporary files leaked: \(temporaryFiles)")
    }

    func testImageByteCountChecksSecondMultiplicationOverflow() throws {
        let width = Int.max / 4
        XCTAssertThrowsError(
            try IOSurfaceSnapshot.makeImage(width: width, height: 2, rgba: Data())
        ) { error in
            XCTAssertEqual(error as? IOSurfaceSnapshot.Error, .imageCreationFailed)
        }
    }

    func testInvalidTransportSetupLeavesOutputUncreated() throws {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-invalid-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: output) }
        XCTAssertThrowsError(
            try IOSurfaceSnapshot.capture(
                serviceName: "invalid\u{0}service",
                expectedServerPID: 1,
                outputURL: output,
                timeoutMilliseconds: 1
            )
        ) { error in
            guard case .invalidServiceName = error as? IOSurfaceDisplayTransportError else {
                return XCTFail("Expected invalidServiceName, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testFrameRequestRetriesNilUntilAFrameArrivesWithinTheDeadline() throws {
        var clock: TimeInterval = 0
        var requestTimeouts: [UInt32] = []
        var requests = 0

        let frame: String? = try IOSurfaceSnapshot.requestFrameUntilDeadline(
            timeoutMilliseconds: 1_000,
            request: { timeoutMilliseconds in
                requests += 1
                requestTimeouts.append(timeoutMilliseconds)
                return requests == 3 ? "frame" : nil
            },
            now: { clock },
            sleep: { interval in clock += interval }
        )

        XCTAssertEqual(frame, "frame")
        XCTAssertEqual(requests, 3)
        XCTAssertEqual(requestTimeouts, [1_000, 990, 980])
        XCTAssertEqual(clock, 0.02, accuracy: 0.000_001)
    }

    func testRepeatedNilFrameRequestsStopAtTheTotalDeadline() throws {
        var clock: TimeInterval = 0
        var requests = 0
        var requestTimeouts: [UInt32] = []

        let frame: String? = try IOSurfaceSnapshot.requestFrameUntilDeadline(
            timeoutMilliseconds: 35,
            request: { timeoutMilliseconds in
                requests += 1
                requestTimeouts.append(timeoutMilliseconds)
                return nil
            },
            now: { clock },
            sleep: { interval in clock += interval }
        )

        XCTAssertNil(frame)
        XCTAssertGreaterThan(requests, 1)
        XCTAssertEqual(clock, 0.035, accuracy: 0.000_001)
        XCTAssertTrue(requestTimeouts.allSatisfy { $0 > 0 && $0 <= 35 })
    }

    private func makeSurface(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        pixelFormat: UInt32
    ) throws -> IOSurfaceRef {
        let properties: [String: Any] = [
            kIOSurfaceWidth as String: width,
            kIOSurfaceHeight as String: height,
            kIOSurfaceBytesPerRow as String: bytesPerRow,
            kIOSurfaceBytesPerElement as String: 4,
            kIOSurfaceAllocSize as String: bytesPerRow * height,
            kIOSurfacePixelFormat as String: pixelFormat
        ]
        guard let surface = IOSurfaceCreate(properties as CFDictionary) else {
            throw XCTSkip("The host did not create an IOSurface fixture")
        }
        return surface
    }

    private func writeRows(
        to surface: IOSurfaceRef,
        rows: [[UInt8]],
        bytesPerRow: Int
    ) throws {
        guard IOSurfaceLock(surface, [], nil) == kIOReturnSuccess else {
            throw XCTSkip("The host did not lock an IOSurface fixture")
        }
        defer { _ = IOSurfaceUnlock(surface, [], nil) }
        let base = IOSurfaceGetBaseAddress(surface)
        guard base != UnsafeMutableRawPointer(bitPattern: 0) else {
            throw XCTSkip("The IOSurface fixture has no base address")
        }
        let destination = base.assumingMemoryBound(to: UInt8.self)
        for (row, bytes) in rows.enumerated() {
            _ = bytes.withUnsafeBytes { source in
                memcpy(destination.advanced(by: row * bytesPerRow), source.baseAddress!, bytes.count)
            }
        }
    }
}
