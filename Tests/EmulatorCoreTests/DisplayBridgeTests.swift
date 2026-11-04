import XCTest
import Combine
import CoreGraphics
import Foundation
import Darwin
import IOSurface
import Metal
@testable import EmulatorPlatform

private func materializedFixturePython() throws -> URL {
    let fileManager = FileManager.default
    let candidates = [
        URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
        URL(fileURLWithPath: "/usr/local/bin/python3"),
        URL(fileURLWithPath: "/usr/bin/python3"),
    ]
    if let python = candidates.first(where: { fileManager.isExecutableFile(atPath: $0.path) }) {
        return python
    }
    throw XCTSkip("No materialized host Python interpreter is available for the display fixture")
}

private func makeRGBAImage(width: Int, height: Int, rgba: Data) throws -> CGImage {
    let provider = try XCTUnwrap(CGDataProvider(data: rgba as CFData))
    return try XCTUnwrap(CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    ))
}

private func repeatedRGBA(_ color: [UInt8], pixelCount: Int) -> Data {
    precondition(color.count == 4)
    var data = Data()
    data.reserveCapacity(pixelCount * color.count)
    for _ in 0..<pixelCount {
        data.append(contentsOf: color)
    }
    return data
}

private final class MetalAllocationLifetimeProbe: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func signal() {
        semaphore.signal()
    }

    func wait(timeout: DispatchTime = .now() + .seconds(1)) -> Bool {
        semaphore.wait(timeout: timeout) == .success
    }
}

private final class WeakOwnedFrameAllocationBox {
    weak var value: OwnedDisplayFrameAllocation?
}

private func writeMMapRecoveryFixture(to script: URL) throws {
    try #"""
    import json, os, struct, sys

    session = os.environ["ORBIT_RUNTIME_SESSION"]
    mmap_path = sys.argv[sys.argv.index("--mmap-path") + 1]
    log_path = os.environ["ORBIT_RECOVERY_LAUNCH_LOG"]
    try:
        with open(log_path, "r", encoding="utf-8") as log:
            launch = len([line for line in log if line.strip()]) + 1
    except FileNotFoundError:
        launch = 1
    with open(log_path, "a", encoding="utf-8") as log:
        log.write(f"{launch}|{session}|{mmap_path}\n")
        log.flush()

    color = bytes((255, 0, 0, 255)) if launch == 1 else bytes((0, 255, 0, 255))
    with open(mmap_path, "r+b", buffering=0) as mapped:
        mapped.seek(0)
        mapped.write(color)
        mapped.flush()
    header = json.dumps(dict(
        type="frame", session=session, seq=launch, width=1, height=1,
        format="rgba8888", transport="mmap", payload_length=0,
    )).encode()
    sys.stdout.buffer.write(struct.pack(">I", len(header)) + header)
    sys.stdout.buffer.flush()

    # The host must copy the mapped bytes and ACK before this status is sent.
    # The first launch then goes silent, reproducing the observed sticky pipe
    # fallback. A fresh second launch emits one frame and remains alive.
    ack = sys.stdin.readline()
    if launch == 1:
        status = json.dumps(dict(
            type="status", session=session, status="connecting",
            message="MMAP frame ACK timed out; falling back to pipe",
        )).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(status)) + status)
        sys.stdout.buffer.flush()

    for line in sys.stdin:
        try:
            if json.loads(line).get("type") == "stop":
                break
        except Exception:
            pass
    """#.write(to: script, atomically: true, encoding: .utf8)
}

private func writeMMapOrientationRecoveryFixture(to script: URL) throws {
    try #"""
    import json, os, struct, sys

    session = os.environ["ORBIT_RUNTIME_SESSION"]
    mmap_path = sys.argv[sys.argv.index("--mmap-path") + 1]
    log_path = os.environ["ORBIT_ORIENTATION_RECOVERY_LAUNCH_LOG"]
    try:
        with open(log_path, "r", encoding="utf-8") as log:
            launch = len([line for line in log if line.strip()]) + 1
    except FileNotFoundError:
        launch = 1
    with open(log_path, "a", encoding="utf-8") as log:
        log.write(f"{launch}|{session}|{mmap_path}\n")
        log.flush()

    # Let the test publish the valid watcher state before the first native
    # frame. The replacement launch emits immediately, matching a transport
    # recovery where the watcher does not resend unchanged geometry.
    if launch == 1:
        sys.stdin.readline()

    color = bytes((255, 0, 0, 255)) if launch == 1 else bytes((0, 255, 0, 255))
    with open(mmap_path, "r+b", buffering=0) as mapped:
        mapped.seek(0)
        mapped.write(color)
        mapped.flush()
    header = json.dumps(dict(
        type="frame", session=session, seq=launch, width=1, height=1,
        format="rgba8888", transport="mmap", payload_length=0,
    )).encode()
    sys.stdout.buffer.write(struct.pack(">I", len(header)) + header)
    sys.stdout.buffer.flush()

    # The host ACK proves the mapped bytes were copied before this process
    # goes quiet. The watchdog should replace only the stalled MMAP run.
    sys.stdin.readline()
    for line in sys.stdin:
        try:
            if json.loads(line).get("type") == "stop":
                break
        except Exception:
            pass
    """#.write(to: script, atomically: true, encoding: .utf8)
}

private func makeBoundarySurface() throws -> IOSurfaceRef {
    let properties: [CFString: Any] = [
        kIOSurfaceWidth: 1,
        kIOSurfaceHeight: 1,
        kIOSurfaceBytesPerElement: 4,
        kIOSurfaceBytesPerRow: 4,
        kIOSurfaceAllocSize: 4,
        kIOSurfacePixelFormat: IOSurfaceSnapshot.rgbaPixelFormat,
    ]
    return try XCTUnwrap(IOSurfaceCreate(properties as CFDictionary))
}

private func makeBoundaryFrame(
    surface: IOSurfaceRef,
    generation: UInt64,
    sequence: UInt64,
    requestID: UInt64
) -> IOSurfaceDisplayFrame {
    IOSurfaceDisplayFrame(
        testingSurface: surface,
        metadata: IOSurfaceDisplayFrameMetadata(
            width: 1,
            height: 1,
            bytesPerRow: 4,
            pixelFormat: IOSurfaceSnapshot.rgbaPixelFormat,
            generation: generation,
            sequence: sequence,
            requestID: requestID
        )
    )
}

final class DisplayBridgeTests: XCTestCase {
    func testIOSurfaceRequestBoundaryCompletesQueuedLeaseOnInvalidation() throws {
        let surface = try makeBoundarySurface()
        let coalescer = IOSurfaceFrameCoalescer()
        let boundary = IOSurfaceRequestBoundary()
        boundary.activate(coalescer: coalescer)
        let frame = makeBoundaryFrame(surface: surface, generation: 4, sequence: 42, requestID: 7)
        let ticket = boundary.beginRequest()

        XCTAssertTrue(boundary.offer(frame, ticket: ticket, coalescer: coalescer))
        boundary.invalidate(coalescer: coalescer)

        XCTAssertNil(coalescer.takeLatest())
        XCTAssertTrue(frame.isCompleted, "Invalidation must finish a queued lease exactly once")
        frame.complete()
        XCTAssertTrue(frame.isCompleted, "A late completion must remain idempotent")
    }

    func testIOSurfaceRequestBoundaryRejectsLateOldRequestWithSameSizeMetadata() throws {
        let surface = try makeBoundarySurface()
        let coalescer = IOSurfaceFrameCoalescer()
        let boundary = IOSurfaceRequestBoundary()
        boundary.activate(coalescer: coalescer)
        let oldFrame = makeBoundaryFrame(
            surface: surface,
            generation: 9,
            sequence: 180,
            requestID: 18
        )
        let oldTicket = boundary.beginRequest()
        XCTAssertTrue(boundary.offer(oldFrame, ticket: oldTicket, coalescer: coalescer))

        // Simulate a MainActor drain taking the old lease immediately before
        // orientation invalidation. The request ticket must still reject it.
        let taken = try XCTUnwrap(coalescer.takeLatest())
        boundary.invalidate(coalescer: coalescer)
        XCTAssertFalse(
            boundary.isCurrent(IOSurfaceRequestBoundary.Ticket(epoch: taken.requestEpoch)),
            "A request that started before invalidation must not cross the new barrier"
        )
        taken.frame.complete()
        XCTAssertTrue(oldFrame.isCompleted)

        // Producer sequence/generation may reset on a new connection. A
        // same-size frame is accepted only because it belongs to the new
        // host request epoch, not because of a guessed producer comparison.
        let newFrame = makeBoundaryFrame(
            surface: surface,
            generation: 1,
            sequence: 1,
            requestID: 1
        )
        let newTicket = boundary.beginRequest()
        XCTAssertTrue(boundary.offer(newFrame, ticket: newTicket, coalescer: coalescer))
        let accepted = try XCTUnwrap(coalescer.takeLatest())
        XCTAssertEqual(accepted.frame.metadata.width, oldFrame.metadata.width)
        XCTAssertEqual(accepted.frame.metadata.height, oldFrame.metadata.height)
        XCTAssertEqual(accepted.frame.metadata.generation, 1)
        accepted.frame.complete()
        XCTAssertTrue(newFrame.isCompleted)
    }

    func testIOSurfaceRequestBoundaryRejectsCanceledWorkerBoundToOldCoalescer() throws {
        let surface = try makeBoundarySurface()
        let oldCoalescer = IOSurfaceFrameCoalescer()
        let newCoalescer = IOSurfaceFrameCoalescer()
        let boundary = IOSurfaceRequestBoundary()
        boundary.activate(coalescer: oldCoalescer)
        boundary.invalidate(coalescer: oldCoalescer)
        boundary.activate(coalescer: newCoalescer)

        // This models a canceled worker that starts one final request after
        // the transport restart has already installed the new coalescer.
        let lateOldFrame = makeBoundaryFrame(surface: surface, generation: 1, sequence: 1, requestID: 1)
        let currentTicket = boundary.beginRequest()
        XCTAssertFalse(
            boundary.offer(lateOldFrame, ticket: currentTicket, coalescer: oldCoalescer),
            "A worker from the old transport must not use the new request epoch"
        )
        XCTAssertTrue(lateOldFrame.isCompleted)
        XCTAssertNil(newCoalescer.takeLatest())
    }

    @MainActor
    func testHighRateFrameStoreDoesNotPublishThroughBridge() throws {
        let bridge = DisplayBridge()
        let payload = Data([255, 0, 0, 255])
        let provider = try XCTUnwrap(CGDataProvider(data: payload as CFData))
        let image = try XCTUnwrap(CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        var bridgePublications = 0
        var framePublications = 0
        let bridgeCancellable = bridge.objectWillChange.sink { bridgePublications += 1 }
        let frameCancellable = bridge.frameStore.objectWillChange.sink { framePublications += 1 }

        bridge.frameStore.present(image)
        bridge.frameStore.present(image)

        XCTAssertEqual(framePublications, 2)
        XCTAssertEqual(bridgePublications, 0)
        XCTAssertNil(bridge.image, "The bridge snapshot is written by RuntimeBridge consumption; direct frame presentation must stay on the leaf channel.")
        withExtendedLifetime((bridgeCancellable, frameCancellable)) {}
    }

    @MainActor
    func testRawRGBAFramesRemainHighRateWhileCompatibilityPreviewsThrottle() throws {
        let store = DisplayFrameStore()
        let image = try makeRGBAImage(width: 1, height: 1, rgba: Data([255, 0, 0, 255]))
        var rawSequences: [UInt64] = []
        var compatibilityImagePublications = 0
        let rawCancellable = store.$rawFrame.sink { frame in
            if let frame { rawSequences.append(frame.sequence) }
        }
        let imageCancellable = store.$image.sink { image in
            if image != nil { compatibilityImagePublications += 1 }
        }

        // Ten raw frames arrive at 20 Hz.  The first compatibility image is
        // required immediately, then the default preview cadence admits only
        // the frame at the 250 ms boundary.  Every raw frame still reaches
        // the native channel.
        for index in 0..<10 {
            let uptime = Double(index) * 0.05
            let shouldGenerate = store.shouldGenerateCompatibilityImage(at: uptime)
            if shouldGenerate { store.didGenerateCompatibilityImage(at: uptime) }
            store.present(
                rawFrame: DisplayRawFrame(
                    width: 1,
                    height: 1,
                    rgba: Data([UInt8(index), 0, 0, 255]),
                    sequence: UInt64(index + 1)
                ),
                image: shouldGenerate ? image : nil
            )
        }

        XCTAssertEqual(rawSequences, Array(1...10).map(UInt64.init))
        XCTAssertEqual(compatibilityImagePublications, 2)
        XCTAssertEqual(store.rawFrame?.sequence, 10)
        XCTAssertNotNil(store.image, "The first valid RGBA frame must keep an overlay/preview image available")
        withExtendedLifetime((rawCancellable, imageCancellable)) {}
    }

    @MainActor
    func testFullRateImageDemandPublishesCompatibilityImageForEveryRawFrameAndReleases() throws {
        let store = DisplayFrameStore()
        let image = try makeRGBAImage(width: 1, height: 1, rgba: Data([0, 255, 0, 255]))
        var compatibilityImagePublications = 0
        let imageCancellable = store.$image.sink { image in
            if image != nil { compatibilityImagePublications += 1 }
        }
        let demand = store.retainFullRateImageDemand()
        XCTAssertTrue(store.hasFullRateImageDemand)

        for index in 0..<6 {
            let uptime = Double(index) * 0.01
            XCTAssertTrue(store.shouldGenerateCompatibilityImage(at: uptime))
            store.didGenerateCompatibilityImage(at: uptime)
            store.present(
                rawFrame: DisplayRawFrame(
                    width: 1,
                    height: 1,
                    rgba: Data([0, UInt8(index), 0, 255]),
                    sequence: UInt64(index + 1)
                ),
                image: image
            )
        }

        XCTAssertEqual(compatibilityImagePublications, 6)
        demand.release()
        XCTAssertFalse(store.hasFullRateImageDemand)
        demand.release()
        XCTAssertFalse(store.hasFullRateImageDemand, "Demand release must be idempotent during stop/cancel cleanup")
        withExtendedLifetime(imageCancellable) {}
    }

    @MainActor
    func testRawFrameClearResetsCompatibilityPreviewAndGenerationBoundary() throws {
        let store = DisplayFrameStore()
        let image = try makeRGBAImage(width: 1, height: 1, rgba: Data([0, 0, 255, 255]))
        store.present(
            rawFrame: DisplayRawFrame(width: 1, height: 1, rgba: Data([0, 0, 255, 255]), sequence: 1),
            image: image
        )
        XCTAssertNotNil(store.rawFrame)
        XCTAssertNotNil(store.image)
        store.clear()
        XCTAssertNil(store.rawFrame)
        XCTAssertNil(store.image)
        XCTAssertTrue(store.shouldGenerateCompatibilityImage(at: 42), "A cleared run must admit its first frame immediately")
    }

    @MainActor
    func testResizeForcesImmediateCompatibilityImageAlongsideRawFrame() throws {
        let store = DisplayFrameStore()
        let firstImage = try makeRGBAImage(width: 1, height: 1, rgba: Data([255, 0, 0, 255]))
        let resizedImage = try makeRGBAImage(
            width: 2,
            height: 2,
            rgba: Data([
                0, 255, 0, 255, 0, 255, 0, 255,
                0, 255, 0, 255, 0, 255, 0, 255,
            ])
        )

        store.present(
            rawFrame: DisplayRawFrame(width: 1, height: 1, rgba: Data([255, 0, 0, 255]), sequence: 1),
            image: firstImage
        )
        store.didGenerateCompatibilityImage(at: 10)
        XCTAssertFalse(
            store.shouldGenerateCompatibilityImage(at: 10.01),
            "A same-size preview remains bounded by the normal cadence"
        )
        XCTAssertTrue(
            store.shouldGenerateCompatibilityImage(at: 10.01, dimensionsChanged: true),
            "A resize must bypass the preview cadence"
        )
        store.didGenerateCompatibilityImage(at: 10.01)
        store.present(
            rawFrame: DisplayRawFrame(
                width: 2,
                height: 2,
                rgba: Data([
                    0, 255, 0, 255, 0, 255, 0, 255,
                    0, 255, 0, 255, 0, 255, 0, 255,
                ]),
                sequence: 2
            ),
            image: resizedImage
        )

        XCTAssertEqual(store.rawFrame?.sequence, 2)
        XCTAssertEqual(store.rawFrame?.width, 2)
        XCTAssertEqual(store.rawFrame?.height, 2)
        XCTAssertEqual(store.image?.width, 2)
        XCTAssertEqual(store.image?.height, 2)
    }

    @MainActor
    func testCompressedFramePublishesBoundedTypedRGBAWithTopRowPreserved() async throws {
        let expected = Data([
            255, 0, 0, 255, 0, 255, 0, 255,
            0, 0, 255, 255, 255, 255, 255, 255,
        ])
        let store = DisplayFrameStore()
        let image = try makeRGBAImage(width: 2, height: 2, rgba: expected)

        store.present(compressedImage: image, width: 2, height: 2, sequence: 1)
        let deadline = Date().addingTimeInterval(2)
        while store.rawFrame == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let frame = try XCTUnwrap(store.rawFrame)
        XCTAssertEqual(frame.width, 2)
        XCTAssertEqual(frame.height, 2)
        XCTAssertEqual(frame.sequence, 1)
        XCTAssertEqual(Array(frame.rgba), Array(expected))
    }

    @MainActor
    func testCompressedConversionFromClearedGenerationCannotWinSequenceCollision() async throws {
        let oldPixels = Data([255, 0, 0, 255])
        let newPixels = Data([0, 255, 0, 255])
        let store = DisplayFrameStore()
        let oldImage = try makeRGBAImage(width: 1, height: 1, rgba: oldPixels)
        let newImage = try makeRGBAImage(width: 1, height: 1, rgba: newPixels)

        store.present(compressedImage: oldImage, width: 1, height: 1, sequence: 1)
        store.clear()
        // A new bridge run starts its sequence at one again. The old detached
        // conversion must not overwrite this frame if it completes later.
        store.present(compressedImage: newImage, width: 1, height: 1, sequence: 1)

        let deadline = Date().addingTimeInterval(2)
        while store.rawFrame?.rgba != newPixels, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let frame = try XCTUnwrap(store.rawFrame)
        XCTAssertEqual(frame.sequence, 1)
        XCTAssertEqual(frame.rgba, newPixels)
    }

    func testFrameRatePolicyUsesLowestPositiveConnectedDisplayLimit() {
        XCTAssertEqual(DisplayFrameRatePolicy.effectiveFPS(requested: 120, screenMaximums: [60, 120]), 60)
        XCTAssertEqual(DisplayFrameRatePolicy.effectiveFPS(requested: 240, screenMaximums: [120, 144]), 120)
        XCTAssertEqual(DisplayFrameRatePolicy.effectiveFPS(requested: 120, screenMaximums: [0, -1]), 60)
        XCTAssertEqual(DisplayFrameRatePolicy.effectiveFPS(requested: 300, screenMaximums: [480]), 240)
    }

    func testAndroidTargetRemainsHighRefreshWhenHostCaptureIsBounded() {
        XCTAssertEqual(DisplayFrameRatePolicy.normalizedAndroidTargetFPS(requested: 240), 240)
        XCTAssertEqual(DisplayFrameRatePolicy.normalizedAndroidTargetFPS(requested: 300), 240)
        XCTAssertEqual(DisplayFrameRatePolicy.effectiveCaptureFPS(requested: 240, screenMaximums: [120]), 120)
        XCTAssertEqual(DisplayFrameRatePolicy.effectiveCaptureFPS(requested: 240, screenMaximums: [60, 120]), 60)
        XCTAssertEqual(DisplayFrameRatePolicy.effectiveCaptureFPS(requested: 240, screenMaximums: [0, -1]), 60)
    }

    func testIOSurfaceRequestCadenceClampsAndUsesRequestStartBudget() {
        XCTAssertEqual(IOSurfaceRequestCadence.clampedFPS(0), 1)
        XCTAssertEqual(IOSurfaceRequestCadence.clampedFPS(240), 240)
        XCTAssertEqual(IOSurfaceRequestCadence.clampedFPS(999), 240)
        XCTAssertEqual(
            IOSurfaceRequestCadence.noFrameInterval(forFPS: 240),
            1.0 / 120.0,
            accuracy: 0.000_000_1
        )
        XCTAssertEqual(
            IOSurfaceRequestCadence.noFrameInterval(forFPS: 60),
            1.0 / 60.0,
            accuracy: 0.000_000_1
        )

        let interval = IOSurfaceRequestCadence.interval(forFPS: 60)
        let requestStart = 10.0
        let earlyCompletion = requestStart + interval * 0.25
        let earlyNext = IOSurfaceRequestCadence.nextDeadline(
            after: requestStart,
            now: earlyCompletion,
            interval: interval
        )
        XCTAssertEqual(earlyNext, requestStart + interval, accuracy: 0.000_000_1)

        let exactCompletion = requestStart + interval
        let exactNext = IOSurfaceRequestCadence.nextDeadline(
            after: requestStart,
            now: exactCompletion,
            interval: interval
        )
        XCTAssertEqual(exactNext, exactCompletion, accuracy: 0.000_000_1)

        let justOverCompletion = exactCompletion + 0.000_001
        let justOverNext = IOSurfaceRequestCadence.nextDeadline(
            after: requestStart,
            now: justOverCompletion,
            interval: interval
        )
        XCTAssertEqual(justOverNext, justOverCompletion, accuracy: 0.000_000_1)

        let longCompletion = requestStart + (interval * 3.5)
        let longNext = IOSurfaceRequestCadence.nextDeadline(
            after: requestStart,
            now: longCompletion,
            interval: interval
        )
        XCTAssertEqual(longNext, longCompletion, accuracy: 0.000_000_1)

        let future = IOSurfaceRequestCadence.nextDeadline(
            after: 20.0,
            now: 19.5,
            interval: interval
        )
        XCTAssertEqual(future, 20.0 + interval, accuracy: 0.000_000_1)
    }

    func testIOSurfaceRequestCadenceUsesBoundedNoFrameInterval() {
        let requestStart = 30.0
        let noFrameInterval = IOSurfaceRequestCadence.noFrameInterval(forFPS: 240)
        XCTAssertEqual(noFrameInterval, 1.0 / 120.0, accuracy: 0.000_000_1)

        let earlyCompletion = requestStart + noFrameInterval * 0.2
        XCTAssertEqual(
            IOSurfaceRequestCadence.nextDeadline(
                after: requestStart,
                now: earlyCompletion,
                interval: noFrameInterval
            ),
            requestStart + noFrameInterval,
            accuracy: 0.000_000_1
        )

        let blockedCompletion = requestStart + noFrameInterval + 0.000_001
        XCTAssertEqual(
            IOSurfaceRequestCadence.nextDeadline(
                after: requestStart,
                now: blockedCompletion,
                interval: noFrameInterval
            ),
            blockedCompletion,
            accuracy: 0.000_000_1
        )
    }

    func testDisplayFrameRateFreshnessExpiresRetainedFrameRateWithoutChangingConnectionState() {
        let active = DisplayFrameRateFreshness.sample(
            arrivals: [100.0, 100.25, 100.5],
            now: 100.5
        )
        XCTAssertEqual(active.fps, 4.0, accuracy: 0.000_001)
        XCTAssertEqual(active.recentArrivals, [100.0, 100.25, 100.5])

        // The Metal surface may still be drawing its last retained lease, but
        // the bridge has accepted no new frame in the bounded freshness
        // window. The diagnostic rate must therefore become zero.
        let idle = DisplayFrameRateFreshness.sample(
            arrivals: active.recentArrivals,
            now: 101.51
        )
        XCTAssertEqual(idle.fps, 0, accuracy: 0.000_001)
        XCTAssertTrue(idle.recentArrivals.isEmpty)
    }

    func testDisplayFrameRateFreshnessIgnoresFutureAndNonFiniteSamples() {
        let sample = DisplayFrameRateFreshness.sample(
            arrivals: [Double.nan, 99.0, 100.0, 100.25, 100.5, 101.0],
            now: 100.5
        )
        XCTAssertEqual(sample.fps, 4.0, accuracy: 0.000_001)
        XCTAssertEqual(sample.recentArrivals, [100.0, 100.25, 100.5])
    }

    @MainActor
    func testCaptureMetricsPathIsOptInAndAbsoluteOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-capture-metrics-args-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let received = directory.appendingPathComponent("received.txt")
        try #"""
        import os, sys
        value = "absent"
        if "--metrics-path" in sys.argv:
            value = sys.argv[sys.argv.index("--metrics-path") + 1]
        with open(os.environ["ORBIT_CAPTURE_METRICS_ARGS"], "a", encoding="utf-8") as output:
            output.write(value + "\n")
            output.flush()
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)

        let previousMetricsPath = ProcessInfo.processInfo.environment["MEOMEOPLAYER_CAPTURE_METRICS_PATH"]
        let previousReceivedPath = ProcessInfo.processInfo.environment["ORBIT_CAPTURE_METRICS_ARGS"]
        let absolutePath = directory.appendingPathComponent("capture.json").path
        setenv("MEOMEOPLAYER_CAPTURE_METRICS_PATH", absolutePath, 1)
        setenv("ORBIT_CAPTURE_METRICS_ARGS", received.path, 1)
        defer {
            if let previousMetricsPath {
                setenv("MEOMEOPLAYER_CAPTURE_METRICS_PATH", previousMetricsPath, 1)
            } else {
                unsetenv("MEOMEOPLAYER_CAPTURE_METRICS_PATH")
            }
            if let previousReceivedPath {
                setenv("ORBIT_CAPTURE_METRICS_ARGS", previousReceivedPath, 1)
            } else {
                unsetenv("ORBIT_CAPTURE_METRICS_ARGS")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        let firstDeadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: received.path), Date() < firstDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        bridge.stop()

        setenv("MEOMEOPLAYER_CAPTURE_METRICS_PATH", "relative/capture.json", 1)
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        let secondDeadline = Date().addingTimeInterval(2)
        while (try? String(contentsOf: received, encoding: .utf8))?.split(whereSeparator: \.isNewline).count != 2,
              Date() < secondDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let values = try String(contentsOf: received, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(values, [absolutePath, "absent"])
    }

    @MainActor
    func testNativeBridgePassesRequestedAndDefaultMMapFPSToProcess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-fps-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let rates = directory.appendingPathComponent("rates.txt")
        try "value = 1\n".write(to: directory.appendingPathComponent("fixture_dependency.py"), atomically: true, encoding: .utf8)
        try #"""
        import os, sys
        import fixture_dependency
        rate = sys.argv[sys.argv.index("--mmap-fps") + 1]
        with open(os.environ["ORBIT_MMAP_RATE_LOG"], "a", encoding="utf-8") as log:
            log.write(rate + "\n")
            log.flush()
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)
        let previousRates = ProcessInfo.processInfo.environment["ORBIT_MMAP_RATE_LOG"]
        setenv("ORBIT_MMAP_RATE_LOG", rates.path, 1)
        defer {
            if let previousRates { setenv("ORBIT_MMAP_RATE_LOG", previousRates, 1) } else { unsetenv("ORBIT_MMAP_RATE_LOG") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, maxFPS: 120, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let firstDeadline = Date().addingTimeInterval(3)
        while Date() < firstDeadline {
            if (try? String(contentsOf: rates, encoding: .utf8))?.split(whereSeparator: \.isNewline).count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try String(contentsOf: rates, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init), ["120"])

        bridge.stop()
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let secondDeadline = Date().addingTimeInterval(3)
        while Date() < secondDeadline {
            if (try? String(contentsOf: rates, encoding: .utf8))?.split(whereSeparator: \.isNewline).count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try String(contentsOf: rates, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init), ["120", "60"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("__pycache__").path),
                       "Bridge imports must not create bytecode inside signed app resources")
    }

    @MainActor
    func testNativeConsumerAcceptsAFramedImageAndClearsItOnStop() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-frame-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        try #"""
        import json, os, struct, sys
        session = os.environ["ORBIT_RUNTIME_SESSION"]
        sys.stdin.readline()  # Let the bridge finish attaching its frame reader.
        payload = bytes([255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,255,255])
        header = json.dumps(dict(type="frame", session=session, width=2, height=2, format="rgba8888", payload_length=len(payload))).encode()
        sys.stdout.buffer.write(struct.pack(">I",len(header))+header+payload)
        sys.stdout.buffer.flush()
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        bridge.text("start-fixture")
        let deadline = Date().addingTimeInterval(3)
        while bridge.image == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let image = try XCTUnwrap(bridge.image, "Native frame consumer: \(bridge.status), \(bridge.lastError ?? "no diagnostic")")
        XCTAssertEqual(image.width, 2); XCTAssertEqual(image.height, 2)
        XCTAssertEqual(bridge.status, "streaming")
        XCTAssertFalse(bridge.usesSharedMemory)
        bridge.stop()
        XCTAssertNil(bridge.image); XCTAssertEqual(bridge.status, "stopped")
    }

    @MainActor
    func testNativeConsumerDropsInvalidMMapPacketAndAcceptsNextPacket() async throws {
        let directory = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("orbit-mmap-invalid-packet-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let ackLog = directory.appendingPathComponent("ack.json")
        try #"""
        import json, os, struct, sys
        session = os.environ["ORBIT_RUNTIME_SESSION"]
        mmap_path = sys.argv[sys.argv.index("--mmap-path") + 1]
        ack_path = os.environ["ORBIT_INVALID_MMAP_ACK"]
        sys.stdin.readline()  # Let the bridge finish attaching its frame reader.

        # Invalid MMAP metadata is a recoverable packet drop. It must not
        # consume the following valid packet or terminate the reader.
        invalid = json.dumps(dict(type="frame", session=session, seq=1,
                                  width=0, height=1, format="rgba8888",
                                  transport="mmap", payload_length=0)).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(invalid)) + invalid)
        sys.stdout.buffer.flush()

        with open(mmap_path, "r+b", buffering=0) as mapped:
            mapped.seek(0)
            mapped.write(bytes((0, 255, 0, 255)))
            mapped.flush()
        valid = json.dumps(dict(type="frame", session=session, seq=2,
                                width=1, height=1, format="rgba8888",
                                transport="mmap", payload_length=0)).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(valid)) + valid)
        sys.stdout.buffer.flush()
        line = sys.stdin.readline()
        if line:
            with open(ack_path, "w", encoding="utf-8") as output:
                output.write(line)
                output.flush()
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)
        let previousAck = ProcessInfo.processInfo.environment["ORBIT_INVALID_MMAP_ACK"]
        setenv("ORBIT_INVALID_MMAP_ACK", ackLog.path, 1)
        defer {
            if let previousAck { setenv("ORBIT_INVALID_MMAP_ACK", previousAck, 1) } else { unsetenv("ORBIT_INVALID_MMAP_ACK") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: true,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        bridge.text("start-fixture")
        let deadline = Date().addingTimeInterval(5)
        while (
            bridge.image == nil
                || (try? String(contentsOf: ackLog, encoding: .utf8))?.contains("frame-consumed") != true
                || (try? String(contentsOf: ackLog, encoding: .utf8))?.contains("\"seq\":2") != true
        ), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let image = try XCTUnwrap(bridge.image, "MMAP packet reader: \(bridge.status), \(bridge.lastError ?? "no diagnostic")")
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
        XCTAssertTrue(bridge.usesSharedMemory)
        let ack = try String(contentsOf: ackLog, encoding: .utf8)
        XCTAssertTrue(ack.contains("frame-consumed"))
        XCTAssertTrue(ack.contains("\"seq\":2"), "The valid packet must be ACKed after the invalid packet is dropped")
        XCTAssertFalse(ack.contains("\"seq\":1"))
    }

    @MainActor
    func testNativeConsumerReportsWireEOFAfterOutputCloses() async throws {
        let directory = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("orbit-frame-eof-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        try #"""
        import json, os, struct, sys, time
        session = os.environ["ORBIT_RUNTIME_SESSION"]
        sys.stdin.readline()  # Let the bridge finish attaching its frame reader.
        payload = bytes((255, 0, 0, 255))
        header = json.dumps(dict(type="frame", session=session, width=1, height=1,
                                 format="rgba8888", payload_length=len(payload))).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(header)) + header + payload)
        sys.stdout.buffer.flush()
        # Close only stdout so readFrames observes wireEOF while the process
        # remains alive long enough for the bridge's failure callback to run.
        os.close(1)
        time.sleep(1.0)
        """#.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: directory) }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        bridge.text("start-fixture")
        let frameDeadline = Date().addingTimeInterval(3)
        while bridge.image == nil, Date() < frameDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(bridge.image)
        let errorDeadline = Date().addingTimeInterval(3)
        while bridge.lastError == nil, Date() < errorDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(bridge.lastError, DisplayBridgeError.wireEOF.localizedDescription)
        XCTAssertEqual(bridge.status, "error")
    }

    @MainActor
    func testInputPipeClosureDoesNotTerminateTheTestProcess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-input-close-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let marker = directory.appendingPathComponent("closed.txt")
        try #"""
        import os, time
        marker = os.environ["ORBIT_INPUT_CLOSE_MARKER"]
        with open(marker, "w", encoding="utf-8") as output:
            output.write("ready\n")
            output.flush()
        os.close(0)
        time.sleep(1.0)
        """#.write(to: script, atomically: true, encoding: .utf8)

        let previousMarker = ProcessInfo.processInfo.environment["ORBIT_INPUT_CLOSE_MARKER"]
        setenv("ORBIT_INPUT_CLOSE_MARKER", marker.path, 1)
        defer {
            if let previousMarker { setenv("ORBIT_INPUT_CLOSE_MARKER", previousMarker, 1) } else { unsetenv("ORBIT_INPUT_CLOSE_MARKER") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, preferMMap: false, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let markerDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < markerDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

        // The child has already closed fd 0, but remains alive briefly. These
        // commands force the writer to encounter the closed pipe. With a
        // process-global SIGPIPE handler this test process exits with signal
        // 13 instead of reaching the assertions below.
        for code in 0..<512 {
            bridge.key(code: code, type: .keypress, codeType: .evdev)
        }

        let diagnosticDeadline = Date().addingTimeInterval(3)
        while bridge.inputTransportDiagnostic == nil, Date() < diagnosticDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(
            bridge.inputTransportDiagnostic?.localizedCaseInsensitiveContains("input pipe") == true,
            "Expected a bounded input-pipe diagnostic after child closure"
        )
    }

    @MainActor
    func testInputWriterBackpressureCloseIsBounded() async throws {
        let directory = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("orbit-input-backpressure-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let marker = directory.appendingPathComponent("ready.txt")
        try #"""
        import os, time
        marker = os.environ["ORBIT_INPUT_BACKPRESSURE_MARKER"]
        with open(marker, "w", encoding="utf-8") as output:
            output.write("ready\n")
            output.flush()
        # Keep stdin open without reading it. The host writer must use bounded
        # nonblocking backpressure and close promptly during teardown.
        time.sleep(5.0)
        """#.write(to: script, atomically: true, encoding: .utf8)

        let previousMarker = ProcessInfo.processInfo.environment["ORBIT_INPUT_BACKPRESSURE_MARKER"]
        setenv("ORBIT_INPUT_BACKPRESSURE_MARKER", marker.path, 1)
        defer {
            if let previousMarker {
                setenv("ORBIT_INPUT_BACKPRESSURE_MARKER", previousMarker, 1)
            } else {
                unsetenv("ORBIT_INPUT_BACKPRESSURE_MARKER")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        let markerDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < markerDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

        // A child that does not consume stdin must fill the OS pipe and the
        // bounded writer queue. Teardown must not wait for the child's sleep
        // or leave a writer blocked in a FileHandle call.
        for code in 0..<1_024 {
            bridge.key(code: code, type: .keypress, codeType: .evdev)
        }
        let started = Date()
        await bridge.stopAndDrain(grace: 0.25)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 2.0, "Backpressured input close exceeded the bounded teardown window")
        XCTAssertEqual(bridge.status, "stopped")
    }

    @MainActor
    func testInputWriterFlushesQueuedRecordsBeforeClose() async throws {
        let directory = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("orbit-input-flush-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let marker = directory.appendingPathComponent("ready.txt")
        let log = directory.appendingPathComponent("input.jsonl")
        try #"""
        import os
        marker = os.environ["ORBIT_INPUT_FLUSH_MARKER"]
        log = os.environ["ORBIT_INPUT_FLUSH_LOG"]
        with open(marker, "w", encoding="utf-8") as output:
            output.write("ready\n")
            output.flush()
        # Continue reading after stop so the priority stop record cannot make
        # already queued records disappear before the writer's flush window.
        with open(log, "a", encoding="utf-8") as output:
            for line in os.fdopen(0, "r", encoding="utf-8", closefd=False):
                output.write(line)
                output.flush()
        """#.write(to: script, atomically: true, encoding: .utf8)

        let previousMarker = ProcessInfo.processInfo.environment["ORBIT_INPUT_FLUSH_MARKER"]
        let previousLog = ProcessInfo.processInfo.environment["ORBIT_INPUT_FLUSH_LOG"]
        setenv("ORBIT_INPUT_FLUSH_MARKER", marker.path, 1)
        setenv("ORBIT_INPUT_FLUSH_LOG", log.path, 1)
        defer {
            if let previousMarker {
                setenv("ORBIT_INPUT_FLUSH_MARKER", previousMarker, 1)
            } else {
                unsetenv("ORBIT_INPUT_FLUSH_MARKER")
            }
            if let previousLog {
                setenv("ORBIT_INPUT_FLUSH_LOG", previousLog, 1)
            } else {
                unsetenv("ORBIT_INPUT_FLUSH_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        let markerDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < markerDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

        for code in 0..<32 {
            bridge.key(code: code, type: .keypress, codeType: .evdev)
        }
        await bridge.stopAndDrain(grace: 1.0)

        let lines = try String(contentsOf: log, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        let commands = lines.compactMap { line -> [String: Any]? in
            guard let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        XCTAssertEqual(commands.filter { $0["type"] as? String == "key" }.count, 32)
        XCTAssertTrue(commands.contains { $0["type"] as? String == "stop" })
        XCTAssertEqual(bridge.status, "stopped")
    }

    @MainActor
    func testNativeConsumerPreservesMMapFallbackReasonAfterPipeStarts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-mmap-diagnostic-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let fallback = "MMAP frame ACK timed out; falling back to pipe"
        try #"""
        import json, os, struct, sys
        session = os.environ["ORBIT_RUNTIME_SESSION"]
        sys.stdin.readline()  # Let the bridge finish attaching its frame reader.
        fallback = "MMAP frame ACK timed out; falling back to pipe"
        status = json.dumps(dict(type="status", session=session, status="connecting", message=fallback)).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(status)) + status)
        payload = bytes([255, 0, 0, 255])
        header = json.dumps(dict(type="frame", session=session, width=1, height=1, format="rgba8888", payload_length=len(payload))).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(header)) + header + payload)
        sys.stdout.buffer.flush()
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, preferMMap: true, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        bridge.text("start-fixture")
        let deadline = Date().addingTimeInterval(3)
        while (bridge.image == nil || bridge.mmapFallbackDiagnostic == nil) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(bridge.image)
        XCTAssertFalse(bridge.usesSharedMemory)
        XCTAssertEqual(bridge.mmapFallbackDiagnostic, fallback)
    }

    @MainActor
    func testMMapAckFallbackRecoversWithFreshSessionAndMapping() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-mmap-recovery-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let launchLog = directory.appendingPathComponent("launches.txt")
        try writeMMapRecoveryFixture(to: script)

        let previousLaunchLog = ProcessInfo.processInfo.environment["ORBIT_RECOVERY_LAUNCH_LOG"]
        setenv("ORBIT_RECOVERY_LAUNCH_LOG", launchLog.path, 1)
        defer {
            if let previousLaunchLog {
                setenv("ORBIT_RECOVERY_LAUNCH_LOG", previousLaunchLog, 1)
            } else {
                unsetenv("ORBIT_RECOVERY_LAUNCH_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        func launchRecords() -> [String] {
            (try? String(contentsOf: launchLog, encoding: .utf8))?
                .split(whereSeparator: \.isNewline)
                .map(String.init) ?? []
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: true,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )

        let firstDeadline = Date().addingTimeInterval(3)
        while (bridge.frameStore.rawFrame == nil || !bridge.usesSharedMemory || launchRecords().count < 1), Date() < firstDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(bridge.frameStore.rawFrame)
        XCTAssertTrue(bridge.usesSharedMemory)
        XCTAssertEqual(launchRecords().count, 1)
        let firstGeneration = bridge.sessionGeneration

        // The exact fallback status is emitted after the first ACK. The
        // bridge must wait for the bounded stale interval before replacing
        // the process and its mapping.
        let recoveryDeadline = Date().addingTimeInterval(7)
        while launchRecords().count < 2, Date() < recoveryDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let records = launchRecords()
        XCTAssertEqual(records.count, 2, "Expected one bounded fresh recovery launch")

        let firstFields = records[0].split(separator: "|", omittingEmptySubsequences: false)
        let secondFields = records[1].split(separator: "|", omittingEmptySubsequences: false)
        XCTAssertEqual(firstFields.count, 3)
        XCTAssertEqual(secondFields.count, 3)
        XCTAssertNotEqual(firstFields[1], secondFields[1], "Recovery must create a new RuntimeBridge session")
        XCTAssertNotEqual(firstFields[2], secondFields[2], "Recovery must never reuse an uncertain MMAP mapping")
        XCTAssertGreaterThan(bridge.sessionGeneration, firstGeneration)

        let secondFrameDeadline = Date().addingTimeInterval(1)
        while bridge.frameStore.rawFrame?.rgba != Data([0, 255, 0, 255]), Date() < secondFrameDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(bridge.frameStore.rawFrame?.rgba, Data([0, 255, 0, 255]))
        XCTAssertEqual(bridge.frameSequence, 1, "A fresh generation starts its accepted-frame sequence again")

        // The replacement inherits the single automatic-recovery budget. It
        // is intentionally still alive and frame-starved here, so a second
        // stale interval must report exhaustion instead of launching a third
        // RuntimeBridge process.
        let exhaustedDeadline = Date().addingTimeInterval(6.5)
        while bridge.status != "error", Date() < exhaustedDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(bridge.status, "error")
        XCTAssertEqual(launchRecords().count, 2, "Automatic stale recovery must remain bounded across its replacement run")

        bridge.stop()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(launchRecords().count, 2, "Stopping after recovery must not launch a third process")
    }

    @MainActor
    func testMMapTransportRecoveryPreservesAcceptedGuestOrientation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-mmap-orientation-recovery-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let launchLog = directory.appendingPathComponent("launches.txt")
        try writeMMapOrientationRecoveryFixture(to: script)

        let previousLaunchLog = ProcessInfo.processInfo.environment["ORBIT_ORIENTATION_RECOVERY_LAUNCH_LOG"]
        setenv("ORBIT_ORIENTATION_RECOVERY_LAUNCH_LOG", launchLog.path, 1)
        defer {
            if let previousLaunchLog {
                setenv("ORBIT_ORIENTATION_RECOVERY_LAUNCH_LOG", previousLaunchLog, 1)
            } else {
                unsetenv("ORBIT_ORIENTATION_RECOVERY_LAUNCH_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        func launchRecords() -> [String] {
            (try? String(contentsOf: launchLog, encoding: .utf8))?
                .split(whereSeparator: \.isNewline)
                .map(String.init) ?? []
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: true,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython(),
            requireGuestDisplayOrientation: true
        )

        let orientation = GuestDisplayOrientationState(
            schemaVersion: GuestDisplayOrientationDecoder.schemaVersion,
            event: .initial,
            generation: 1,
            displayID: 0,
            rotation: .r0,
            logicalSize: GuestDisplaySize(width: 1, height: 1),
            guestUptimeMilliseconds: 1,
            unavailabilityReason: nil
        )
        XCTAssertTrue(bridge.applyGuestDisplayOrientation(orientation))
        XCTAssertFalse(bridge.guestDisplayOrientationAvailable)

        // Release the fixture's first-frame gate after the watcher state has
        // been accepted. The first frame establishes the presentation epoch;
        // the second launch then tests recovery without a watcher resend.
        bridge.text("release")
        let firstDeadline = Date().addingTimeInterval(3)
        while (!bridge.guestDisplayOrientationAvailable
            || bridge.presentationTransform == nil
            || bridge.frameStore.rawFrame == nil
            || launchRecords().count < 1), Date() < firstDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(bridge.guestDisplayOrientationAvailable)
        let firstTransform = try XCTUnwrap(bridge.presentationTransform)
        XCTAssertEqual(bridge.frameStore.rawFrame?.rgba, Data([255, 0, 0, 255]))
        XCTAssertEqual(launchRecords().count, 1)
        let firstGeneration = bridge.sessionGeneration

        let recoveryDeadline = Date().addingTimeInterval(7)
        while launchRecords().count < 2, Date() < recoveryDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(launchRecords().count, 2, "Expected one bounded MMAP recovery launch")

        let secondFrameDeadline = Date().addingTimeInterval(1)
        while bridge.frameStore.rawFrame?.rgba != Data([0, 255, 0, 255]), Date() < secondFrameDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(bridge.frameStore.rawFrame?.rgba, Data([0, 255, 0, 255]))
        XCTAssertGreaterThan(bridge.sessionGeneration, firstGeneration)
        XCTAssertTrue(bridge.guestDisplayOrientationAvailable)
        XCTAssertEqual(bridge.presentationTransform, firstTransform)
        XCTAssertEqual(bridge.status, "streaming")
    }

    @MainActor
    func testStoppingDuringPendingMMapRecoveryPreventsReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-mmap-recovery-stop-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let launchLog = directory.appendingPathComponent("launches.txt")
        try writeMMapRecoveryFixture(to: script)

        let previousLaunchLog = ProcessInfo.processInfo.environment["ORBIT_RECOVERY_LAUNCH_LOG"]
        setenv("ORBIT_RECOVERY_LAUNCH_LOG", launchLog.path, 1)
        defer {
            if let previousLaunchLog {
                setenv("ORBIT_RECOVERY_LAUNCH_LOG", previousLaunchLog, 1)
            } else {
                unsetenv("ORBIT_RECOVERY_LAUNCH_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        func launchRecords() -> [String] {
            (try? String(contentsOf: launchLog, encoding: .utf8))?
                .split(whereSeparator: \.isNewline)
                .map(String.init) ?? []
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: true,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        let fallbackDeadline = Date().addingTimeInterval(3)
        while (bridge.mmapFallbackDiagnostic == nil || launchRecords().count < 1), Date() < fallbackDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(launchRecords().count, 1)
        XCTAssertEqual(
            bridge.mmapFallbackDiagnostic,
            "MMAP frame ACK timed out; falling back to pipe"
        )

        // Stop well before the five-second stale threshold. The cancelled
        // watchdog must not resurrect the process after this generation ends.
        bridge.stop()
        try await Task.sleep(for: .milliseconds(5_500))
        XCTAssertEqual(launchRecords().count, 1)
        XCTAssertEqual(bridge.status, "stopped")
    }

    @MainActor
    func testIdlePipeStreamDoesNotTriggerStaleTransportRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-idle-pipe-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let launchLog = directory.appendingPathComponent("launches.txt")
        try #"""
        import json, os, struct, sys

        session = os.environ["ORBIT_RUNTIME_SESSION"]
        launch_log = os.environ["ORBIT_IDLE_PIPE_LAUNCH_LOG"]
        with open(launch_log, "a", encoding="utf-8") as log:
            log.write("launch\n")
            log.flush()

        payload = bytes((255, 0, 0, 255))
        header = json.dumps(dict(
            type="frame", session=session, seq=1, width=1, height=1,
            format="rgba8888", payload_length=len(payload),
        )).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(header)) + header + payload)
        sys.stdout.buffer.flush()

        # The real streamScreenshot RPC is allowed to wait here while the
        # device has no newly produced frame. Keep the child alive so a
        # mistaken host watchdog would be observable as a second launch.
        for line in sys.stdin:
            try:
                if json.loads(line).get("type") == "stop":
                    break
            except Exception:
                pass
        """#.write(to: script, atomically: true, encoding: .utf8)

        let previousLaunchLog = ProcessInfo.processInfo.environment["ORBIT_IDLE_PIPE_LAUNCH_LOG"]
        setenv("ORBIT_IDLE_PIPE_LAUNCH_LOG", launchLog.path, 1)
        defer {
            if let previousLaunchLog {
                setenv("ORBIT_IDLE_PIPE_LAUNCH_LOG", previousLaunchLog, 1)
            } else {
                unsetenv("ORBIT_IDLE_PIPE_LAUNCH_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        func launchCount() -> Int {
            (try? String(contentsOf: launchLog, encoding: .utf8))?
                .split(whereSeparator: \.isNewline)
                .count ?? 0
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )

        let firstFrameDeadline = Date().addingTimeInterval(3)
        while (bridge.frameStore.rawFrame == nil || launchCount() < 1), Date() < firstFrameDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(bridge.frameStore.rawFrame)
        XCTAssertEqual(launchCount(), 1)
        let generation = bridge.sessionGeneration

        // More than one stale interval must remain an ordinary idle pipe
        // stream: the protocol only promises a frame when the device
        // produces a new one.
        try await Task.sleep(for: .milliseconds(5_500))
        XCTAssertEqual(bridge.sessionGeneration, generation)
        XCTAssertEqual(bridge.status, "streaming")
        XCTAssertEqual(launchCount(), 1, "Idle pipe silence must not restart RuntimeBridge")
    }

    @MainActor
    func testNativeConsumerCopiesMMapBeforeAcknowledgingNextFrame() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-mmap-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let ackLog = directory.appendingPathComponent("acks.txt")
        try #"""
        import json, os, struct, sys
        session = os.environ["ORBIT_RUNTIME_SESSION"]
        mmap_path = sys.argv[sys.argv.index("--mmap-path") + 1]
        ack_log = os.environ["ORBIT_MMAP_ACK_LOG"]
        count = 0
        sys.stdin.readline()  # Let the bridge finish attaching its frame reader.
        for sequence in (1, 2, 3):
            color = ((255,0,0,255), (0,255,0,255), (0,0,255,255))[sequence - 1]
            payload = bytes(color) * 4
            with open(mmap_path, "r+b", buffering=0) as mapped:
                mapped.seek(0); mapped.write(payload); mapped.flush()
            header = json.dumps(dict(type="frame", session=session, seq=sequence, width=2, height=2, format="rgba8888", transport="mmap", payload_length=0)).encode()
            sys.stdout.buffer.write(struct.pack(">I",len(header))+header)
            sys.stdout.buffer.flush()
            line = sys.stdin.readline()
            if not line:
                break
            if json.loads(line).get("type") == "frame-consumed":
                count += 1
                if sequence == 1:
                    # Overwrite the shared bytes immediately after the ACK,
                    # without announcing another frame. The first CGImage
                    # must keep its red pixels while this file is green.
                    with open(mmap_path, "r+b", buffering=0) as mapped:
                        mapped.write(bytes((0,255,0,255)) * 4)
                with open(ack_log, "w", encoding="utf-8") as log:
                    log.write(str(count))
                if sequence == 1:
                    sys.stdin.readline()  # test explicitly releases frame 2
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)
        let previousAckLog = ProcessInfo.processInfo.environment["ORBIT_MMAP_ACK_LOG"]
        setenv("ORBIT_MMAP_ACK_LOG", ackLog.path, 1)
        defer {
            if let previousAckLog { setenv("ORBIT_MMAP_ACK_LOG", previousAckLog, 1) } else { unsetenv("ORBIT_MMAP_ACK_LOG") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, preferMMap: true, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let imageDemand = bridge.frameStore.retainFullRateImageDemand()
        defer { imageDemand.release() }
        bridge.text("start-fixture")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if bridge.image != nil, (try? String(contentsOf: ackLog, encoding: .utf8)) == "1" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let firstImage = try XCTUnwrap(bridge.image)
        let firstPixels = try XCTUnwrap(firstImage.dataProvider?.data) as Data
        XCTAssertEqual(Array(firstPixels.prefix(4)), [255, 0, 0, 255], "ACK must follow a copy into owned pixel storage")
        bridge.text("continue-fixture") // consumed by this fake bridge only
        while Date() < deadline {
            if bridge.image != nil,
               bridge.usesSharedMemory,
               bridge.frameSequence == 3,
               bridge.frameStore.rawFrame?.sequence == 3,
               (try? String(contentsOf: ackLog, encoding: .utf8)) == "3" {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let image = try XCTUnwrap(bridge.image, "Native MMAP frame consumer: \(bridge.status), \(bridge.lastError ?? "no diagnostic")")
        XCTAssertEqual(image.width, 2); XCTAssertEqual(image.height, 2)
        XCTAssertEqual(try String(contentsOf: ackLog, encoding: .utf8), "3")
        XCTAssertTrue(bridge.usesSharedMemory)
        XCTAssertEqual(bridge.frameSequence, 3)
        XCTAssertEqual(bridge.frameStore.rawFrame?.sequence, 3)
        let finalPixels = try XCTUnwrap(image.dataProvider?.data) as Data
        XCTAssertEqual(Array(finalPixels.prefix(4)), [0, 0, 255, 255])
        let retainedPixels = try XCTUnwrap(firstImage.dataProvider?.data) as Data
        XCTAssertEqual(Array(retainedPixels.prefix(4)), [255, 0, 0, 255], "Rendering an old frame must survive later shared-buffer writes")
        bridge.stop()
    }

    @MainActor
    func testNativeConsumerRetainsOwnedFramesWhenPoolIsExhausted() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-mmap-owned-pool-exhaustion-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let ackLog = directory.appendingPathComponent("acks.txt")
        try #"""
        import json, os, struct, sys

        session = os.environ["ORBIT_RUNTIME_SESSION"]
        mmap_path = sys.argv[sys.argv.index("--mmap-path") + 1]
        ack_log = os.environ["ORBIT_MMAP_POOL_ACK_LOG"]
        sys.stdin.readline()  # Start gate.
        count = 0
        colors = (
            (255, 0, 0, 255),
            (0, 255, 0, 255),
            (0, 0, 255, 255),
            (255, 255, 0, 255),
            (255, 0, 255, 255),
            (0, 255, 255, 255),
            (255, 128, 0, 255),
            (128, 0, 255, 255),
        )
        width = 64
        height = 64
        for sequence, color in enumerate(colors, start=1):
            with open(mmap_path, "r+b", buffering=0) as mapped:
                mapped.seek(0)
                mapped.write(bytes(color) * (width * height))
                mapped.flush()
            header = json.dumps(dict(
                type="frame", session=session, seq=sequence, width=width, height=height,
                format="rgba8888", transport="mmap", payload_length=0,
            )).encode()
            sys.stdout.buffer.write(struct.pack(">I", len(header)) + header)
            sys.stdout.buffer.flush()
            line = sys.stdin.readline()
            if not line or json.loads(line).get("type") != "frame-consumed":
                break
            count += 1
            with open(ack_log, "w", encoding="utf-8") as output:
                output.write(str(count))
                output.flush()
            if sequence != len(colors):
                sys.stdin.readline()  # Release the next frame after the host consumes this one.
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)

        let previousAckLog = ProcessInfo.processInfo.environment["ORBIT_MMAP_POOL_ACK_LOG"]
        setenv("ORBIT_MMAP_POOL_ACK_LOG", ackLog.path, 1)
        defer {
            if let previousAckLog {
                setenv("ORBIT_MMAP_POOL_ACK_LOG", previousAckLog, 1)
            } else {
                unsetenv("ORBIT_MMAP_POOL_ACK_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        var retainedFrames: [DisplayRawFrame] = []
        let frameCancellable = bridge.frameStore.$rawFrame.sink { frame in
            if let frame { retainedFrames.append(frame) }
        }
        defer { frameCancellable.cancel() }

        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: true,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        bridge.text("start-pool-fixture")

        let colors: [[UInt8]] = [
            [255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255], [255, 255, 0, 255],
            [255, 0, 255, 255], [0, 255, 255, 255], [255, 128, 0, 255], [128, 0, 255, 255],
        ]
        var releasedFrames = 0
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            while releasedFrames < min(retainedFrames.count, colors.count - 1) {
                bridge.text("release-" + String(releasedFrames))
                releasedFrames += 1
            }
            let ackCount = Int((try? String(contentsOf: ackLog, encoding: .utf8)) ?? "0") ?? 0
            if ackCount == colors.count, retainedFrames.count == colors.count { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let ackCount = Int((try? String(contentsOf: ackLog, encoding: .utf8)) ?? "0") ?? 0
        XCTAssertEqual(ackCount, colors.count, "The nonblocking fallback must keep delivering frames after all four pool slots are retained")
        XCTAssertEqual(retainedFrames.count, colors.count)
        let pooledAllocations = retainedFrames.compactMap(\.ownedAllocation)
        XCTAssertEqual(pooledAllocations.count, 4)
        XCTAssertLessThanOrEqual(
            pooledAllocations.reduce(0) { $0 + $1.capacity },
            64 * 1024 * 1024
        )
        for allocation in pooledAllocations {
            XCTAssertTrue(allocation.isPageAligned)
            XCTAssertEqual(allocation.capacity % allocation.pageSize, 0)
            XCTAssertGreaterThanOrEqual(allocation.capacity, allocation.length)
            XCTAssertEqual(Int(bitPattern: UnsafeRawPointer(allocation.pointer)) % allocation.pageSize, 0)
        }
        for (index, frame) in retainedFrames.enumerated() {
            XCTAssertEqual(frame.width, 64)
            XCTAssertEqual(frame.height, 64)
            XCTAssertEqual(
                frame.rgba,
                repeatedRGBA(colors[index], pixelCount: 64 * 64),
                "An owned frame must not change when the mmap is reused"
            )
        }
    }

    @MainActor
    func testNativeConsumerKeepsOldPoolLeasesAliveAcrossResize() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-mmap-owned-pool-resize-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let ackLog = directory.appendingPathComponent("acks.txt")
        try #"""
        import json, os, struct, sys

        session = os.environ["ORBIT_RUNTIME_SESSION"]
        mmap_path = sys.argv[sys.argv.index("--mmap-path") + 1]
        ack_log = os.environ["ORBIT_MMAP_POOL_RESIZE_ACK_LOG"]
        sys.stdin.readline()  # Start gate.
        frames = (
            (32, 32, (255, 0, 0, 255)),
            (48, 32, (0, 255, 0, 255)),
            (32, 48, (0, 0, 255, 255)),
            (48, 32, (255, 255, 0, 255)),
        )
        for sequence, (width, height, color) in enumerate(frames, start=1):
            with open(mmap_path, "r+b", buffering=0) as mapped:
                mapped.seek(0)
                mapped.write(bytes(color) * (width * height))
                mapped.flush()
            header = json.dumps(dict(
                type="frame", session=session, seq=sequence, width=width, height=height,
                format="rgba8888", transport="mmap", payload_length=0,
            )).encode()
            sys.stdout.buffer.write(struct.pack(">I", len(header)) + header)
            sys.stdout.buffer.flush()
            line = sys.stdin.readline()
            if not line or json.loads(line).get("type") != "frame-consumed":
                break
            with open(ack_log, "w", encoding="utf-8") as output:
                output.write(str(sequence))
                output.flush()
            if sequence != len(frames):
                sys.stdin.readline()  # Let the host observe each frame before resizing again.
        sys.stdin.readline()
        """#.write(to: script, atomically: true, encoding: .utf8)

        let previousAckLog = ProcessInfo.processInfo.environment["ORBIT_MMAP_POOL_RESIZE_ACK_LOG"]
        setenv("ORBIT_MMAP_POOL_RESIZE_ACK_LOG", ackLog.path, 1)
        defer {
            if let previousAckLog {
                setenv("ORBIT_MMAP_POOL_RESIZE_ACK_LOG", previousAckLog, 1)
            } else {
                unsetenv("ORBIT_MMAP_POOL_RESIZE_ACK_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        var retainedFrames: [DisplayRawFrame] = []
        let frameCancellable = bridge.frameStore.$rawFrame.sink { frame in
            if let frame { retainedFrames.append(frame) }
        }
        defer { frameCancellable.cancel() }

        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: true,
            runtimeBridgeScript: script,
            runtimePython: try materializedFixturePython()
        )
        bridge.text("start-resize-fixture")

        var releasedFrames = 0
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            while releasedFrames < min(retainedFrames.count, 3) {
                bridge.text("release-" + String(releasedFrames))
                releasedFrames += 1
            }
            let ackCount = Int((try? String(contentsOf: ackLog, encoding: .utf8)) ?? "0") ?? 0
            if ackCount == 4, retainedFrames.count == 4 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let ackCount = Int((try? String(contentsOf: ackLog, encoding: .utf8)) ?? "0") ?? 0
        XCTAssertEqual(ackCount, 4)
        XCTAssertEqual(retainedFrames.count, 4)
        XCTAssertEqual(retainedFrames.compactMap(\.ownedAllocation).count, 4)
        var retainedAllocation: OwnedDisplayFrameAllocation? = try XCTUnwrap(retainedFrames.first?.ownedAllocation)
        XCTAssertTrue(retainedAllocation?.isPageAligned == true)
        XCTAssertEqual(retainedAllocation!.capacity % retainedAllocation!.pageSize, 0)
        XCTAssertGreaterThanOrEqual(retainedAllocation!.capacity, retainedAllocation!.length)
        let expectedFrames: [(width: Int, height: Int, color: [UInt8])] = [
            (32, 32, [255, 0, 0, 255]),
            (48, 32, [0, 255, 0, 255]),
            (32, 48, [0, 0, 255, 255]),
            (48, 32, [255, 255, 0, 255]),
        ]
        for (index, expected) in expectedFrames.enumerated() {
            let frame = retainedFrames[index]
            XCTAssertEqual(frame.width, expected.width)
            XCTAssertEqual(frame.height, expected.height)
            XCTAssertEqual(
                frame.rgba,
                repeatedRGBA(expected.color, pixelCount: expected.width * expected.height),
                "A frame from the old pool must retain every pixel after a resize"
            )
        }
        // Keep only the explicit allocation descriptor and a mutable Data
        // value extracted from the frame. This exercises both ownership
        // dimensions independently: the descriptor must retain the pool
        // lease, while the retained Data snapshot must force the extracted
        // value to COW instead of mutating bytes that a Metal resource may
        // still be sampling.
        let originalAllocationBytes = Data(
            bytes: retainedAllocation!.pointer,
            count: retainedAllocation!.length
        )
        var copiedBytes = retainedFrames[0].rgba
        retainedFrames.removeAll()
        copiedBytes.withUnsafeMutableBytes { bytes in
            guard !bytes.isEmpty else { return }
            bytes[0] = bytes[0] ^ UInt8.max
        }
        XCTAssertNotEqual(copiedBytes, originalAllocationBytes)
        let retainedBytes = Data(
            bytes: retainedAllocation!.pointer,
            count: retainedAllocation!.length
        )
        XCTAssertEqual(
            retainedBytes,
            originalAllocationBytes,
            "Mutating a copied Data value must COW away from a GPU-leased allocation"
        )

        // Bind the actual bridge descriptor to a Metal resource and verify
        // that the descriptor survives frame/store teardown until the GPU
        // completion fence and bytesNoCopy resource release have both passed.
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("The test host has no hardware Metal device.")
        }
        let allocationPointer = retainedAllocation!.pointer
        let allocationCapacity = retainedAllocation!.capacity
        let allocationLength = retainedAllocation!.length
        let allocationBox = WeakOwnedFrameAllocationBox()
        allocationBox.value = retainedAllocation
        let deallocatorProbe = MetalAllocationLifetimeProbe()
        var sourceBuffer: MTLBuffer?
        var readbackBuffer: MTLBuffer?
        var commandBuffer: MTLCommandBuffer?
        do {
            sourceBuffer = device.makeBuffer(
                bytesNoCopy: allocationPointer,
                length: allocationCapacity,
                options: .storageModeShared,
                deallocator: { [retainedAllocation] _, _ in
                    withExtendedLifetime(retainedAllocation) {
                        deallocatorProbe.signal()
                    }
                }
            )
            guard let sourceBuffer,
                  let queue = device.makeCommandQueue(),
                  let nextCommandBuffer = queue.makeCommandBuffer(),
                  let blit = nextCommandBuffer.makeBlitCommandEncoder(),
                  let nextReadbackBuffer = device.makeBuffer(
                      length: allocationLength,
                      options: .storageModeShared
                  ) else { return }
            readbackBuffer = nextReadbackBuffer
            commandBuffer = nextCommandBuffer
            blit.copy(
                from: sourceBuffer,
                sourceOffset: 0,
                to: nextReadbackBuffer,
                destinationOffset: 0,
                size: allocationLength
            )
            blit.endEncoding()
            nextCommandBuffer.commit()
            await nextCommandBuffer.completed()
            XCTAssertEqual(nextCommandBuffer.status, .completed)
            XCTAssertEqual(
                Data(bytes: nextReadbackBuffer.contents(), count: allocationLength),
                originalAllocationBytes,
                "The Metal resource must read the bridge-owned allocation before release"
            )
        }
        // The command has completed, so releasing the Metal resource is the
        // final owner transition. The deallocator capture keeps the actual
        // descriptor alive until that transition, even after frame teardown.
        commandBuffer = nil
        readbackBuffer = nil
        sourceBuffer = nil
        retainedAllocation = nil
        XCTAssertTrue(
            deallocatorProbe.wait(),
            "Metal did not release the descriptor-backed no-copy buffer after GPU completion"
        )
        let allocationReleaseDeadline = Date().addingTimeInterval(1)
        while allocationBox.value != nil, Date() < allocationReleaseDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(
            allocationBox.value,
            "The bridge descriptor must be released after the Metal resource and GPU fence"
        )
    }

    @MainActor
    func testStopAndDrainWaitsForFakeRuntimeFinallyBeforeReturningEvenWhenCallerCancelled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-graceful-stop-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let ready = directory.appendingPathComponent("ready")
        let stop = directory.appendingPathComponent("stop")
        let finished = directory.appendingPathComponent("finished")
        try #"""
        import json, os, sys, time

        def mark(path):
            with open(path, "a", encoding="utf-8") as output:
                output.write("1\n")
                output.flush()

        mark(os.environ["ORBIT_DRAIN_READY"])
        try:
            for line in sys.stdin:
                if json.loads(line).get("type") == "stop":
                    mark(os.environ["ORBIT_DRAIN_STOP"])
                    # Model RuntimeBridge's stream cancellation/finally work.
                    time.sleep(0.12)
                    break
        finally:
            mark(os.environ["ORBIT_DRAIN_FINISHED"])
        """#.write(to: script, atomically: true, encoding: .utf8)

        let oldReady = ProcessInfo.processInfo.environment["ORBIT_DRAIN_READY"]
        let oldStop = ProcessInfo.processInfo.environment["ORBIT_DRAIN_STOP"]
        let oldFinished = ProcessInfo.processInfo.environment["ORBIT_DRAIN_FINISHED"]
        setenv("ORBIT_DRAIN_READY", ready.path, 1)
        setenv("ORBIT_DRAIN_STOP", stop.path, 1)
        setenv("ORBIT_DRAIN_FINISHED", finished.path, 1)
        defer {
            if let oldReady { setenv("ORBIT_DRAIN_READY", oldReady, 1) } else { unsetenv("ORBIT_DRAIN_READY") }
            if let oldStop { setenv("ORBIT_DRAIN_STOP", oldStop, 1) } else { unsetenv("ORBIT_DRAIN_STOP") }
            if let oldFinished { setenv("ORBIT_DRAIN_FINISHED", oldFinished, 1) } else { unsetenv("ORBIT_DRAIN_FINISHED") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, preferMMap: false, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let readyDeadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))

        let drain = Task { @MainActor in
            await bridge.stopAndDrain(grace: 1.0)
        }
        // Startup error handlers can reach cleanup with their task already
        // cancelled. The drain itself must still honor its grace window.
        drain.cancel()
        await drain.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path), "The fake RuntimeBridge must receive stop before the writer closes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: finished.path), "stopAndDrain must wait for RuntimeBridge finally/channel cleanup")
        XCTAssertEqual(bridge.status, "stopped")
    }

    @MainActor
    func testStopAndDrainTerminatesFakeRuntimeAfterGraceDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-forced-stop-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let ready = directory.appendingPathComponent("ready")
        let terminated = directory.appendingPathComponent("terminated")
        try #"""
        import os, signal, time

        def on_term(signum, frame):
            with open(os.environ["ORBIT_FORCED_STOP_TERMINATED"], "w", encoding="utf-8") as output:
                output.write("sigterm\n")
                output.flush()
            os._exit(0)

        signal.signal(signal.SIGTERM, on_term)
        with open(os.environ["ORBIT_FORCED_STOP_READY"], "w", encoding="utf-8") as output:
            output.write("ready\n")
            output.flush()
        while True:
            time.sleep(0.05)
        """#.write(to: script, atomically: true, encoding: .utf8)

        let oldReady = ProcessInfo.processInfo.environment["ORBIT_FORCED_STOP_READY"]
        let oldTerminated = ProcessInfo.processInfo.environment["ORBIT_FORCED_STOP_TERMINATED"]
        setenv("ORBIT_FORCED_STOP_READY", ready.path, 1)
        setenv("ORBIT_FORCED_STOP_TERMINATED", terminated.path, 1)
        defer {
            if let oldReady { setenv("ORBIT_FORCED_STOP_READY", oldReady, 1) } else { unsetenv("ORBIT_FORCED_STOP_READY") }
            if let oldTerminated { setenv("ORBIT_FORCED_STOP_TERMINATED", oldTerminated, 1) } else { unsetenv("ORBIT_FORCED_STOP_TERMINATED") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, preferMMap: false, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let readyDeadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))

        let started = Date()
        await bridge.stopAndDrain(grace: 0.15)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(FileManager.default.fileExists(atPath: terminated.path), "A non-cooperative RuntimeBridge must receive bounded SIGTERM")
        XCTAssertLessThan(elapsed, 2.0, "The forced cleanup must remain bounded")
        XCTAssertEqual(bridge.status, "stopped")
    }

    @MainActor
    func testOldStopAndDrainCannotClearAReplacementGeneration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-generation-stop-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let ready = directory.appendingPathComponent("ready")
        try #"""
        import json, os, sys, time
        with open(os.environ["ORBIT_GENERATION_READY"], "a", encoding="utf-8") as output:
            output.write("ready\n")
            output.flush()
        for line in sys.stdin:
            if json.loads(line).get("type") == "stop":
                time.sleep(0.35)
                break
        """#.write(to: script, atomically: true, encoding: .utf8)

        let oldReady = ProcessInfo.processInfo.environment["ORBIT_GENERATION_READY"]
        setenv("ORBIT_GENERATION_READY", ready.path, 1)
        defer {
            if let oldReady { setenv("ORBIT_GENERATION_READY", oldReady, 1) } else { unsetenv("ORBIT_GENERATION_READY") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, preferMMap: false, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let firstReadyDeadline = Date().addingTimeInterval(2)
        while (try? String(contentsOf: ready, encoding: .utf8).contains("ready")) != true,
              Date() < firstReadyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let firstGeneration = bridge.sessionGeneration

        let draining = Task { @MainActor in
            await bridge.stopAndDrain(grace: 1.0)
        }
        let stoppingDeadline = Date().addingTimeInterval(1)
        while bridge.status != "stopping", Date() < stoppingDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(bridge.status, "stopping")

        // Simulate a caller that replaces the session while an older cleanup
        // task is still awaiting its child. The old task must return without
        // resetting this new bridge's state.
        bridge.stop()
        try await bridge.start(grpcPort: 12345, tokenFile: nil, discoveryDirectory: nil, preferMMap: false, runtimeBridgeScript: script, runtimePython: try materializedFixturePython())
        let replacementGeneration = bridge.sessionGeneration
        await draining.value

        XCTAssertGreaterThan(replacementGeneration, firstGeneration)
        XCTAssertNotEqual(bridge.status, "stopped")
        XCTAssertTrue(bridge.status == "connecting" || bridge.status == "streaming")
    }

    @MainActor
    func testMMapAckFallbackClassificationIsExact() {
        XCTAssertTrue(DisplayBridge.isMMapAckTimeoutFallback(
            "MMAP frame ACK timed out; falling back to pipe"
        ))
        XCTAssertTrue(DisplayBridge.isMMapAckTimeoutFallback(
            "  mmap FRAME ack TIMED OUT: falling back to pipe  "
        ))
        XCTAssertFalse(DisplayBridge.isMMapAckTimeoutFallback(
            "MMAP unavailable; using pipe"
        ))
        XCTAssertFalse(DisplayBridge.isMMapAckTimeoutFallback(
            "MMAP frame ACK timed out; using pipe"
        ))
        XCTAssertFalse(DisplayBridge.isMMapAckTimeoutFallback(
            "frame stream interrupted: ACK timed out"
        ))
    }

    @MainActor
    func testStaleRecoveryCoversEstablishedSilenceWithOrWithoutAckFallback() {
        let common = (
            lastFrameArrivalUptime: 100.0,
            hasEstablishedFrame: true,
            observedAckTimeoutFallback: true,
            expectedGeneration: UInt64(7),
            currentGeneration: UInt64(7)
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 104.99,
                lastFrameArrivalUptime: common.lastFrameArrivalUptime,
                hasEstablishedFrame: common.hasEstablishedFrame,
                observedAckTimeoutFallback: common.observedAckTimeoutFallback,
                recoveryAttempts: 0,
                expectedGeneration: common.expectedGeneration,
                currentGeneration: common.currentGeneration
            ),
            .waiting
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 105.0,
                lastFrameArrivalUptime: common.lastFrameArrivalUptime,
                hasEstablishedFrame: common.hasEstablishedFrame,
                observedAckTimeoutFallback: common.observedAckTimeoutFallback,
                recoveryAttempts: 0,
                expectedGeneration: common.expectedGeneration,
                currentGeneration: common.currentGeneration
            ),
            .recover
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 105.0,
                lastFrameArrivalUptime: common.lastFrameArrivalUptime,
                hasEstablishedFrame: common.hasEstablishedFrame,
                observedAckTimeoutFallback: common.observedAckTimeoutFallback,
                recoveryAttempts: 1,
                expectedGeneration: common.expectedGeneration,
                currentGeneration: common.currentGeneration
            ),
            .exhausted
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 105.0,
                lastFrameArrivalUptime: common.lastFrameArrivalUptime,
                hasEstablishedFrame: common.hasEstablishedFrame,
                observedAckTimeoutFallback: false,
                recoveryAttempts: 0,
                expectedGeneration: common.expectedGeneration,
                currentGeneration: common.currentGeneration
            ),
            .recover,
            "A live transport that stops producing frames must recover even without an MMAP ACK diagnostic"
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 105.0,
                lastFrameArrivalUptime: common.lastFrameArrivalUptime,
                hasEstablishedFrame: false,
                observedAckTimeoutFallback: common.observedAckTimeoutFallback,
                recoveryAttempts: 0,
                expectedGeneration: common.expectedGeneration,
                currentGeneration: common.currentGeneration
            ),
            .waiting,
            "Startup with no accepted frame must retain the existing failure path"
        )
    }

    @MainActor
    func testStaleRecoveryStartupHonorsFirstFrameGraceAndAttemptCap() {
        let generation: UInt64 = 11
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 159.99,
                lastFrameArrivalUptime: 0,
                hasEstablishedFrame: false,
                observedAckTimeoutFallback: false,
                recoveryAttempts: 0,
                expectedGeneration: generation,
                currentGeneration: generation,
                startupUptime: 100
            ),
            .waiting
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 160,
                lastFrameArrivalUptime: 0,
                hasEstablishedFrame: false,
                observedAckTimeoutFallback: false,
                recoveryAttempts: 0,
                expectedGeneration: generation,
                currentGeneration: generation,
                startupUptime: 100
            ),
            .recover
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 160,
                lastFrameArrivalUptime: 0,
                hasEstablishedFrame: false,
                observedAckTimeoutFallback: false,
                recoveryAttempts: DisplayBridge.maximumAutomaticStaleRecoveries,
                expectedGeneration: generation,
                currentGeneration: generation,
                startupUptime: 100
            ),
            .exhausted,
            "A startup stall gets one bridge-only recovery attempt"
        )
    }

    @MainActor
    func testStaleRecoveryDoesNotRunWhileConsumptionIsDisabledPausedOrOccluded() {
        let flags: [(enabled: Bool, paused: Bool, occluded: Bool)] = [
            (false, false, false),
            (true, true, false),
            (true, false, true),
        ]
        for flag in flags {
            XCTAssertEqual(
                DisplayBridge.staleRecoveryDecision(
                    currentUptime: 205,
                    lastFrameArrivalUptime: 200,
                    hasEstablishedFrame: true,
                    observedAckTimeoutFallback: false,
                    recoveryAttempts: 0,
                    expectedGeneration: 4,
                    currentGeneration: 4,
                    frameConsumptionEnabled: flag.enabled,
                    frameConsumptionPaused: flag.paused,
                    frameConsumptionOccluded: flag.occluded
                ),
                .waiting,
                "Intentional host suppression must not be treated as transport starvation"
            )
        }

        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 205,
                lastFrameArrivalUptime: 200,
                hasEstablishedFrame: true,
                observedAckTimeoutFallback: false,
                recoveryAttempts: 0,
                expectedGeneration: 4,
                currentGeneration: 4,
                frameConsumptionEnabled: true,
                recoveryBaselineUptime: 203
            ),
            .waiting,
            "Recovery resumes its silence window after the host consumption boundary"
        )
        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 208,
                lastFrameArrivalUptime: 200,
                hasEstablishedFrame: true,
                observedAckTimeoutFallback: false,
                recoveryAttempts: 0,
                expectedGeneration: 4,
                currentGeneration: 4,
                frameConsumptionEnabled: true,
                recoveryBaselineUptime: 203
            ),
            .recover
        )
    }

    @MainActor
    func testFrameConsumptionLifecycleStateResetsItsRecoveryBaseline() {
        let bridge = DisplayBridge()
        XCTAssertTrue(bridge.isFrameConsumptionActive)

        XCTAssertTrue(bridge.updateFrameConsumption(enabled: false))
        XCTAssertFalse(bridge.frameConsumptionEnabled)
        XCTAssertFalse(bridge.isFrameConsumptionActive)

        XCTAssertTrue(bridge.updateFrameConsumption(enabled: true, paused: true))
        XCTAssertTrue(bridge.frameConsumptionEnabled)
        XCTAssertTrue(bridge.frameConsumptionPaused)
        XCTAssertFalse(bridge.isFrameConsumptionActive)

        bridge.setFrameConsumptionPaused(false)
        XCTAssertTrue(bridge.isFrameConsumptionActive)
        bridge.setFrameConsumptionOccluded(true)
        XCTAssertFalse(bridge.isFrameConsumptionActive)
        bridge.setFrameConsumptionOccluded(false)
        XCTAssertTrue(bridge.isFrameConsumptionActive)
    }

    @MainActor
    func testStaleRecoveryGenerationFenceStopsAQueuedRecovery() {
        let bridge = DisplayBridge()
        let oldGeneration = bridge.sessionGeneration

        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 205,
                lastFrameArrivalUptime: 200,
                hasEstablishedFrame: true,
                observedAckTimeoutFallback: true,
                recoveryAttempts: 0,
                expectedGeneration: oldGeneration,
                currentGeneration: oldGeneration
            ),
            .recover
        )

        bridge.stop()

        XCTAssertEqual(
            DisplayBridge.staleRecoveryDecision(
                currentUptime: 205,
                lastFrameArrivalUptime: 200,
                hasEstablishedFrame: true,
                observedAckTimeoutFallback: true,
                recoveryAttempts: 0,
                expectedGeneration: oldGeneration,
                currentGeneration: bridge.sessionGeneration
            ),
            .waiting,
            "Stopping the bridge advances its generation and fences queued recovery"
        )
    }
}
