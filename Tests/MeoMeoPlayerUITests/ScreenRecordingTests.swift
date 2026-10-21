import AVFoundation
import CoreGraphics
import Foundation
import EmulatorPlatform
import XCTest
@testable import OrbitApp

final class ScreenRecordingTests: XCTestCase {
    @MainActor
    func testRecordingFullRateDemandIsReleasedIdempotently() {
        let bridge = DisplayBridge()
        let store = bridge.frameStore
        let demand = store.retainFullRateImageDemand()
        XCTAssertTrue(store.hasFullRateImageDemand)

        // ScreenRecordingController uses this scoped token before subscribing
        // to `$image`; stop, cancellation, and writer failure all converge on
        // the same release operation.
        demand.release()
        XCTAssertFalse(store.hasFullRateImageDemand)
        demand.release()
        XCTAssertFalse(store.hasFullRateImageDemand)
    }

    func testWriterProducesH264MovieWithEvenDimensionsAndReadableFrames() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("android-recording.mov")
        let writer = try ScreenRecordingMovieWriter(outputURL: output)

        writer.append(image: try makeImage(width: 321, height: 241, red: 0.9), presentationTime: .zero)
        writer.append(
            image: try makeImage(width: 321, height: 241, red: 0.2),
            presentationTime: CMTime(value: 20, timescale: 600)
        )
        writer.append(
            image: try makeImage(width: 321, height: 241, red: 0.6),
            presentationTime: CMTime(value: 40, timescale: 600)
        )

        let finished = expectation(description: "movie writer finishes")
        var result: Result<ScreenRecordingResult, Error>?
        writer.finish {
            result = $0
            finished.fulfill()
        }
        wait(for: [finished], timeout: 8)

        let saved = try XCTUnwrap(try result?.get())
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(saved.url, output)
        XCTAssertEqual(Int(saved.dimensions.width) % 2, 0)
        XCTAssertEqual(Int(saved.dimensions.height) % 2, 0)
        XCTAssertGreaterThanOrEqual(saved.frameCount, 1)
        XCTAssertGreaterThanOrEqual(saved.duration.seconds, 1.0 / 600.0)

        let asset = AVAsset(url: output)
        let track = try XCTUnwrap(asset.tracks(withMediaType: .video).first)
        XCTAssertEqual(Int(abs(track.naturalSize.width)) % 2, 0)
        XCTAssertEqual(Int(abs(track.naturalSize.height)) % 2, 0)
        XCTAssertGreaterThan(track.nominalFrameRate, 0)
        XCTAssertGreaterThan(asset.duration.seconds, 0)

        let reader = try AVAssetReader(asset: asset)
        // Ask AVAssetReader to decode the H.264 track.  With compressed
        // sample buffers (`outputSettings: nil`), Core Media may expose the
        // sample-table/decode order rather than the presentation order, even
        // when frame reordering is disabled on the encoder.  A decoded pixel
        // buffer is the order a player actually presents to the user.
        let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ])
        XCTAssertTrue(reader.canAdd(trackOutput))
        reader.add(trackOutput)
        try reader.start()
        XCTAssertEqual(reader.status, .reading)
        var sampleCount = 0
        var previousPresentationTime: CMTime?
        while let sample = trackOutput.copyNextSampleBuffer() {
            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sample)
            if let previousPresentationTime {
                XCTAssertGreaterThan(CMTimeCompare(presentationTime, previousPresentationTime), 0)
            }
            previousPresentationTime = presentationTime
            sampleCount += 1
        }
        XCTAssertGreaterThan(sampleCount, 0)
    }

    func testFinishRetainsWriterAfterCallerReleasesReference() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("released-writer.mov")
        var writer: ScreenRecordingMovieWriter? = try ScreenRecordingMovieWriter(outputURL: output)
        writer?.append(
            image: try makeImage(width: 320, height: 180, red: 0.45),
            presentationTime: .zero
        )

        let finished = expectation(description: "released writer finishes")
        var result: Result<ScreenRecordingResult, Error>?
        writer?.finish {
            result = $0
            finished.fulfill()
        }
        // ScreenRecordingController drops its strong reference immediately
        // after requesting a finish. The writer must retain itself through the
        // queued drain and AVAssetWriter callback, or the UI stays in
        // "Finishing" and the output never receives a `moov` atom.
        writer = nil

        wait(for: [finished], timeout: 8)
        let saved = try XCTUnwrap(try result?.get())
        XCTAssertGreaterThan(saved.frameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        let asset = AVAsset(url: output)
        XCTAssertFalse(asset.tracks(withMediaType: .video).isEmpty)
        XCTAssertGreaterThan(asset.duration.seconds, 0)
    }

    func testCancellationRemovesPartialMovie() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("cancelled.mov")
        let writer = try ScreenRecordingMovieWriter(outputURL: output)
        writer.append(image: try makeImage(width: 64, height: 48, red: 0.4), presentationTime: .zero)

        let cancelled = expectation(description: "writer cancels")
        writer.cancel { cancelled.fulfill() }
        wait(for: [cancelled], timeout: 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testNoFramesFinishReportsErrorAndCleansOutput() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("empty.mov")
        let writer = try ScreenRecordingMovieWriter(outputURL: output)

        let finished = expectation(description: "empty writer finishes")
        var result: Result<ScreenRecordingResult, Error>?
        writer.finish {
            result = $0
            finished.fulfill()
        }
        wait(for: [finished], timeout: 4)
        guard case .failure(let error)? = result else {
            return XCTFail("Finishing a recording with no display frames should fail cleanly")
        }
        XCTAssertEqual((error as? ScreenRecordingError)?.localizedDescription, ScreenRecordingError.noFrames.localizedDescription)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testQueuePressureFinishesWithReadableMovieWithinBoundedWindow() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("queue-pressure.mov")
        let writer = try ScreenRecordingMovieWriter(outputURL: output)
        let image = try makeImage(width: 640, height: 360, red: 0.55)

        // Push substantially more frames than the admission window allows.
        // This exercises both bounded GCD admission and the finalization
        // path while the encoder is still draining its queue.
        for index in 0..<240 {
            writer.append(
                image: image,
                presentationTime: CMTime(value: CMTimeValue(index), timescale: 600)
            )
        }

        let finished = expectation(description: "queue-pressure writer finishes")
        var result: Result<ScreenRecordingResult, Error>?
        writer.finish {
            result = $0
            finished.fulfill()
        }
        wait(for: [finished], timeout: 8)

        let saved = try XCTUnwrap(try result?.get())
        XCTAssertGreaterThan(saved.frameCount, 0)
        XCTAssertGreaterThanOrEqual(saved.droppedFrameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))

        let asset = AVAsset(url: output)
        XCTAssertFalse(asset.tracks(withMediaType: .video).isEmpty)
        XCTAssertGreaterThan(asset.duration.seconds, 0)
    }

    func testDirectoryCannotBeUsedAsMovieOutput() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try ScreenRecordingMovieWriter(outputURL: root)) { error in
            XCTAssertEqual(
                (error as? ScreenRecordingError)?.localizedDescription,
                ScreenRecordingError.invalidOutputURL.localizedDescription
            )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeoMeoPlayer-ScreenRecording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeImage(width: Int, height: Int, red: CGFloat) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "ScreenRecordingTests", code: 1)
        }
        context.setFillColor(CGColor(red: red, green: 0.25, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            throw NSError(domain: "ScreenRecordingTests", code: 2)
        }
        return image
    }
}
