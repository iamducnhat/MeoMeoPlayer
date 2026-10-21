import AVFoundation
import AppKit
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import EmulatorPlatform
import UniformTypeIdentifiers

/// The host-side video recorder used by the player.  The emulator display is
/// already decoded into `CGImage` values by `DisplayBridge`, so recording does
/// not add a second screenshot/ADB path and cannot accidentally record a
/// different guest than the one visible in the player.
enum ScreenRecordingError: LocalizedError {
    case noRunningSession
    case sessionChanged
    case outputAlreadyExists(URL)
    case invalidOutputURL
    case invalidFrameDimensions
    case writerFailed(String)
    case noFrames

    var errorDescription: String? {
        switch self {
        case .noRunningSession:
            return "Start the Android device before recording its display."
        case .sessionChanged:
            return "The Android session changed while recording. The video was finalized up to the last valid frame."
        case .outputAlreadyExists(let url):
            return "A video already exists at \(url.lastPathComponent). Choose a new file name."
        case .invalidOutputURL:
            return "The selected video location is not writable."
        case .invalidFrameDimensions:
            return "The Android display returned an invalid frame size."
        case .writerFailed(let message):
            return "Video recording failed: \(message)"
        case .noFrames:
            return "No display frames arrived before recording stopped."
        }
    }
}

struct ScreenRecordingResult {
    let url: URL
    let dimensions: CGSize
    let frameCount: Int
    let droppedFrameCount: Int
    let duration: CMTime
}

private struct ScreenRecordingFrame {
    let image: CGImage
    let presentationTime: CMTime
}

/// A serial, bounded writer.  `AVAssetWriterInput` is intentionally only
/// touched on this queue.  If the encoder cannot accept a frame, the queue
/// keeps a small newest-frame window and drops older pending frames.  That
/// keeps recording memory bounded and preserves responsiveness during a short
/// H.264 encoder stall.
final class ScreenRecordingMovieWriter: @unchecked Sendable {
    private static let maximumDimension = 4_096
    private static let maximumPendingFrames = 6
    private static let timeScale: CMTimeScale = 600

    private let outputURL: URL
    private let queue: DispatchQueue
    private let enqueueLock = NSLock()
    private var pending: [ScreenRecordingFrame] = []
    private var scheduledAppends = 0
    private var earlyDroppedFrames = 0
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputSize: CGSize = .zero
    private var lastPresentationTime: CMTime?
    private var acceptsFrames = true
    private var finishing = false
    private var retryScheduled = false
    private var finishDeadline: DispatchTime?
    private var finishCompletion: ((Result<ScreenRecordingResult, Error>) -> Void)?
    /// Keep the writer alive until the bounded finalization watchdog fires.
    /// The controller releases its strong reference as soon as stop is
    /// requested, so a weak-only watchdog would disappear with the writer and
    /// leave the UI stuck in `Finishing` forever.
    private var finishWatchdog: DispatchWorkItem?
    private var finishWritingStarted = false
    private let failureHandler: ((Error) -> Void)?
    private var frameCount = 0
    private var droppedFrameCount = 0
    private var firstPresentationTime: CMTime?

    init(outputURL: URL, failureHandler: ((Error) -> Void)? = nil) throws {
        guard outputURL.isFileURL, !outputURL.path.isEmpty else {
            throw ScreenRecordingError.invalidOutputURL
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: outputURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw ScreenRecordingError.invalidOutputURL
        }
        let parent = outputURL.deletingLastPathComponent()
        var parentIsDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory), parentIsDirectory.boolValue else {
            throw ScreenRecordingError.invalidOutputURL
        }
        self.outputURL = outputURL
        self.failureHandler = failureHandler
        self.queue = DispatchQueue(label: "dev.meomeoplayer.screen-recording", qos: .userInitiated)
    }

    /// Enqueues a decoded display frame.  This method returns immediately;
    /// `CGImage` values are immutable and the writer owns at most six pending
    /// references before the newest-frame policy starts dropping frames.
    func append(image: CGImage, presentationTime: CMTime) {
        // Bound the number of queued GCD blocks as well as the writer's own
        // pending array. Without this admission gate, a stalled encoder would
        // leave one image captured by every queued block and defeat the memory
        // bound even though `pending` itself stayed small.
        enqueueLock.lock()
        guard scheduledAppends < Self.maximumPendingFrames else {
            earlyDroppedFrames += 1
            enqueueLock.unlock()
            return
        }
        scheduledAppends += 1
        enqueueLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.enqueueLock.lock()
            self.scheduledAppends = max(0, self.scheduledAppends - 1)
            let earlyDropped = self.earlyDroppedFrames
            self.earlyDroppedFrames = 0
            let acceptsFrame = self.acceptsFrames && !self.finishing
            self.enqueueLock.unlock()
            self.droppedFrameCount += earlyDropped
            guard acceptsFrame else { return }
            guard image.width > 0, image.height > 0,
                  image.width <= Self.maximumDimension * 8,
                  image.height <= Self.maximumDimension * 8 else {
                self.droppedFrameCount += 1
                return
            }
            if self.pending.count >= Self.maximumPendingFrames {
                self.pending.removeFirst()
                self.droppedFrameCount += 1
            }
            self.pending.append(ScreenRecordingFrame(image: image, presentationTime: presentationTime))
            self.drain()
        }
    }

    /// Finishes all frames that the encoder can accept, then closes the movie.
    /// A short retry window handles transient `isReadyForMoreMediaData == false`
    /// states without blocking the main actor.
    func finish(completion: @escaping (Result<ScreenRecordingResult, Error>) -> Void) {
        // The controller deliberately releases its reference immediately after
        // requesting a finish. Capture the writer strongly until this queued
        // state transition has installed the finish watchdog. A weak capture
        // here lets the writer deallocate before the block runs, which leaves
        // the save UI stuck in "Finishing" and produces a zero-byte `.mov`.
        queue.async { [self] in
            guard self.finishCompletion == nil else { return }
            self.acceptsFrames = false
            self.finishing = true
            self.finishDeadline = .now() + .seconds(3)
            self.finishCompletion = completion
            self.drain()
            self.finishWhenReady()
        }
    }

    /// Cancels the writer and removes any partial output.  This is used for
    /// a user cancellation or a writer failure; normal session transitions
    /// call `finish()` so the last valid frames remain usable.
    func cancel(completion: (() -> Void)? = nil) {
        queue.async { [self] in
            self.acceptsFrames = false
            self.finishing = true
            self.finishWatchdog?.cancel()
            self.finishWatchdog = nil
            self.pending.removeAll(keepingCapacity: false)
            self.writer?.cancelWriting()
            self.writer = nil
            self.input = nil
            self.adaptor = nil
            self.removeOutput()
            completion?()
        }
    }

    private func drain() {
        guard let input, let adaptor else {
            if writer == nil, let first = pending.first {
                do {
                    try configureWriter(for: first.image)
                } catch {
                    fail(error)
                    return
                }
            } else {
                return
            }
            return drain()
        }

        while !pending.isEmpty {
            guard input.isReadyForMoreMediaData else {
                scheduleRetry()
                return
            }
            let frame = pending.removeFirst()
            guard let pixelBuffer = makePixelBuffer(from: frame.image) else {
                droppedFrameCount += 1
                continue
            }

            let time = correctedPresentationTime(frame.presentationTime)
            if adaptor.append(pixelBuffer, withPresentationTime: time) {
                frameCount += 1
                lastPresentationTime = time
            } else {
                let message = writer?.error?.localizedDescription ?? "The H.264 encoder rejected a frame."
                fail(ScreenRecordingError.writerFailed(message))
                return
            }
        }
    }

    private func scheduleRetry() {
        guard !retryScheduled, !pending.isEmpty || scheduledAppendCount() > 0 else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(12)) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            guard self.writer != nil else { return }
            self.drain()
            if self.finishing { self.finishWhenReady() }
        }
    }

    private func scheduledAppendCount() -> Int {
        enqueueLock.lock()
        defer { enqueueLock.unlock() }
        return scheduledAppends
    }

    private func finishWhenReady() {
        guard finishing else { return }
        if !pending.isEmpty {
            if let finishDeadline, DispatchTime.now() >= finishDeadline {
                droppedFrameCount += pending.count
                pending.removeAll(keepingCapacity: false)
            }
        }
        if !pending.isEmpty {
            if writer?.status == .failed || writer?.status == .cancelled {
                fail(writer?.error ?? ScreenRecordingError.writerFailed("The H.264 encoder stopped."))
                return
            }
            // Do not wait forever for a hardware encoder that has gone away.
            // The retry loop is bounded by the number of attempts below.
            if retryScheduled { return }
            scheduleRetry()
            return
        }
        // `append` is intentionally non-blocking. If stop races the last
        // display callback, its enqueue block can still be waiting behind the
        // finish block. Do not turn that race into a false no-frame result;
        // let the bounded retry window account for the admitted enqueue.
        if scheduledAppendCount() > 0 {
            if let finishDeadline, DispatchTime.now() >= finishDeadline {
                finishNoFrames()
            } else {
                scheduleRetry()
            }
            return
        }
        guard let writer, let input else {
            finishNoFrames()
            return
        }
        guard frameCount > 0 else {
            finishNoFrames()
            return
        }
        guard !finishWritingStarted else { return }
        finishWritingStarted = true
        input.markAsFinished()
        scheduleFinishWatchdog()
        writer.finishWriting { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                // A timeout may have cancelled this writer and completed the
                // caller's request already. Ignore a late AVFoundation
                // callback instead of resurrecting a partial movie or calling
                // the completion twice.
                guard self.finishing, self.finishCompletion != nil else { return }
                self.finishWatchdog?.cancel()
                self.finishWatchdog = nil
                if writer.status == .completed {
                    do {
                        let result = try self.validatedResult()
                        self.complete(.success(result))
                    } catch {
                        self.fail(error)
                    }
                } else {
                    self.fail(writer.error ?? ScreenRecordingError.writerFailed("The movie could not be finalized."))
                }
            }
        }
    }

    /// Bounds the AVAssetWriter finalization itself. The existing pending
    /// frame deadline only covered draining the input queue; it did not cover
    /// a VideoToolbox writer whose completion callback never arrived.
    private func scheduleFinishWatchdog() {
        finishWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [self] in
            guard self.finishing, self.finishCompletion != nil else { return }
            self.finishWatchdogExpired()
        }
        finishWatchdog = watchdog
        queue.asyncAfter(deadline: .now() + .seconds(3), execute: watchdog)
    }

    private func finishWatchdogExpired() {
        guard finishing, finishCompletion != nil else { return }
        finishWatchdog = nil
        let writer = self.writer
        self.writer = nil
        self.input = nil
        self.adaptor = nil
        let outputURL = self.outputURL
        let error = ScreenRecordingError.writerFailed("The H.264 encoder did not finish within 3 seconds.")

        // AVAssetWriter.cancelWriting is documented as blocking until the
        // encoder has stopped. Do not run it on the writer queue: if the
        // encoder is the reason finishWriting never called back, waiting here
        // would reproduce the same UI hang. Complete the caller immediately
        // and clean the partial output on a utility queue instead.
        complete(.failure(error))
        DispatchQueue.global(qos: .utility).async {
            writer?.cancelWriting()
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: outputURL.path, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }
    }

    /// AVAssetWriter can report `.completed` while the output handle was
    /// interrupted. Validate that the resulting file contains a readable
    /// video track before publishing success, so the UI never reports a
    /// partial `.mov` as saved.
    private func validatedResult() throws -> ScreenRecordingResult {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: outputURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let attributes = try? FileManager.default.attributesOfItem(atPath: outputURL.path),
              let fileSize = attributes[.size] as? NSNumber,
              fileSize.int64Value > 0
        else {
            throw ScreenRecordingError.writerFailed("The finalized movie file is empty or missing.")
        }

        let asset = AVAsset(url: outputURL)
        guard let track = asset.tracks(withMediaType: .video).first,
              track.naturalSize.width > 0,
              track.naturalSize.height > 0,
              asset.duration.isNumeric,
              asset.duration > .zero
        else {
            throw ScreenRecordingError.writerFailed("The finalized movie has no readable video track.")
        }

        let duration = lastPresentationTime.map {
            CMTimeAdd($0, CMTime(value: 1, timescale: Self.timeScale))
        } ?? asset.duration
        return ScreenRecordingResult(
            url: outputURL,
            dimensions: outputSize,
            frameCount: frameCount,
            droppedFrameCount: droppedFrameCount,
            duration: duration
        )
    }

    private func configureWriter(for image: CGImage) throws {
        let size = try evenOutputSize(width: image.width, height: image.height)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            // The system video toolbox selects the best available encoder for
            // the host.  We deliberately do not request software rendering or
            // a software codec implementation here.
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(1_000_000, Int(size.width * size.height) * 4),
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalKey: 120,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attributes
        )
        guard writer.canAdd(input) else {
            throw ScreenRecordingError.writerFailed("The movie writer rejected its video track.")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? ScreenRecordingError.writerFailed("The movie writer could not start.")
        }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.outputSize = size
    }

    private func evenOutputSize(width: Int, height: Int) throws -> CGSize {
        guard width > 0, height > 0,
              width <= Self.maximumDimension * 8,
              height <= Self.maximumDimension * 8 else {
            throw ScreenRecordingError.invalidFrameDimensions
        }
        let scale = min(1.0, Double(Self.maximumDimension) / Double(max(width, height)))
        var outputWidth = max(2, Int(floor(Double(width) * scale)))
        var outputHeight = max(2, Int(floor(Double(height) * scale)))
        if outputWidth % 2 != 0 { outputWidth -= 1 }
        if outputHeight % 2 != 0 { outputHeight -= 1 }
        guard outputWidth >= 2, outputHeight >= 2 else {
            throw ScreenRecordingError.invalidFrameDimensions
        }
        return CGSize(width: outputWidth, height: outputHeight)
    }

    private func correctedPresentationTime(_ candidate: CMTime) -> CMTime {
        var time = candidate.isNumeric ? candidate.convertScale(Self.timeScale, method: .roundHalfAwayFromZero) : .zero
        if time < .zero { time = .zero }
        if let lastPresentationTime, time <= lastPresentationTime {
            time = CMTimeAdd(lastPresentationTime, CMTime(value: 1, timescale: Self.timeScale))
        }
        if firstPresentationTime == nil { firstPresentationTime = time }
        return time
    }

    private func makePixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        let width = Int(outputSize.width)
        let height = Int(outputSize.height)
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &buffer
        ) == kCVReturnSuccess,
        let buffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let targetRect = CGRect(x: 0, y: 0, width: width, height: height)
        let sourceAspect = CGFloat(image.width) / CGFloat(image.height)
        let targetAspect = targetRect.width / targetRect.height
        let drawRect: CGRect
        if sourceAspect > targetAspect {
            let drawHeight = targetRect.width / sourceAspect
            drawRect = CGRect(
                x: targetRect.minX,
                y: targetRect.midY - drawHeight / 2,
                width: targetRect.width,
                height: drawHeight
            )
        } else {
            let drawWidth = targetRect.height * sourceAspect
            drawRect = CGRect(
                x: targetRect.midX - drawWidth / 2,
                y: targetRect.minY,
                width: drawWidth,
                height: targetRect.height
            )
        }
        context.draw(image, in: drawRect)
        return buffer
    }

    private func finishNoFrames() {
        finishWatchdog?.cancel()
        finishWatchdog = nil
        writer?.cancelWriting()
        writer = nil
        input = nil
        adaptor = nil
        removeOutput()
        complete(.failure(ScreenRecordingError.noFrames))
    }

    private func fail(_ error: Error) {
        let hadFinishCompletion = finishCompletion != nil
        finishWatchdog?.cancel()
        finishWatchdog = nil
        pending.removeAll(keepingCapacity: false)
        writer?.cancelWriting()
        writer = nil
        input = nil
        adaptor = nil
        removeOutput()
        complete(.failure(error))
        if !hadFinishCompletion {
            failureHandler?(error)
        }
    }

    private func complete(_ result: Result<ScreenRecordingResult, Error>) {
        finishWatchdog?.cancel()
        finishWatchdog = nil
        let completion = finishCompletion
        finishCompletion = nil
        finishing = false
        acceptsFrames = false
        finishDeadline = nil
        completion?(result)
    }

    private func removeOutput() {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: outputURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
        try? FileManager.default.removeItem(at: outputURL)
    }
}

/// Owns one recording for one emulator device.  The controller captures both
/// the RuntimeSession epoch and the DisplayBridge generation at start, and
/// refuses every frame that does not belong to that exact pair.
@MainActor
final class ScreenRecordingController: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var isFinishing = false
    @Published private(set) var error: String?
    @Published private(set) var status = ""

    let deviceID: UUID
    weak var model: AppModel?

    private var frameSubscription: AnyCancellable?
    private var lifecycleSubscriptions: Set<AnyCancellable> = []
    private var writer: ScreenRecordingMovieWriter?
    /// Recording is the only current consumer that needs a compatibility
    /// `CGImage` for every raw frame.  Keep this demand alive before attaching
    /// the `$image` subscription, then release it on every terminal path.
    private var fullRateImageDemand: DisplayFrameStore.FullRateImageDemand?
    private weak var recordingBridge: DisplayBridge?
    private var recordingEpoch: UUID?
    private var recordingGeneration: UInt64?
    private var recordingOriginUptime: TimeInterval?

    init(deviceID: UUID, model: AppModel) {
        self.deviceID = deviceID
        self.model = model
        observeLifecycle(model)
    }

    isolated deinit {
        frameSubscription?.cancel()
        fullRateImageDemand?.release()
        lifecycleSubscriptions.forEach { $0.cancel() }
    }

    /// Opens the native save panel, then revalidates the exact session before
    /// attaching the frame stream.  This is synchronous by design so the
    /// panel is owned by the app's main actor, like screenshot and macro export.
    func start() {
        guard !isRecording, !isFinishing else {
            status = isFinishing ? "Finishing the previous video…" : "Recording is already active."
            return
        }
        guard let model,
              model.phase(deviceID) == .running,
              let session = model.sessions[deviceID],
              let bridge = model.bridges[deviceID]
        else {
            error = ScreenRecordingError.noRunningSession.localizedDescription
            status = ""
            return
        }
        let expectedEpoch = session.epoch
        let expectedGeneration = bridge.sessionGeneration

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "\(model.device(deviceID)?.name ?? "Android") Recording.mov"
        panel.message = "Save the Android display recording."
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension.lowercased() != "mov" {
            url.appendPathExtension("mov")
        }
        guard model.phase(deviceID) == .running,
              model.sessions[deviceID]?.epoch == expectedEpoch,
              model.bridges[deviceID] === bridge,
              bridge.sessionGeneration == expectedGeneration
        else {
            error = ScreenRecordingError.sessionChanged.localizedDescription
            status = ""
            return
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            error = ScreenRecordingError.outputAlreadyExists(url).localizedDescription
            status = ""
            return
        }

        do {
            writer = try ScreenRecordingMovieWriter(outputURL: url) { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.handleWriterFailure(error)
                }
            }
        } catch {
            self.error = error.localizedDescription
            status = ""
            return
        }

        recordingBridge = bridge
        recordingEpoch = expectedEpoch
        recordingGeneration = expectedGeneration
        recordingOriginUptime = nil
        error = nil
        status = "Recording video only…"
        isRecording = true

        // Acquire the demand before subscribing so an immediately published
        // current image and all following frames use the full-rate image path.
        fullRateImageDemand = bridge.frameStore.retainFullRateImageDemand()
        frameSubscription = bridge.frameStore.$image
            .receive(on: RunLoop.main)
            .sink { [weak self, weak bridge] image in
                guard let self, let bridge, let image else { return }
                self.accept(image: image, from: bridge)
            }
    }

    /// Stops accepting new frames and finalizes the current `.mov`.  It is
    /// safe to call repeatedly; a second call while finishing is ignored.
    func stop() {
        guard isRecording, !isFinishing else { return }
        isRecording = false
        isFinishing = true
        frameSubscription?.cancel()
        frameSubscription = nil
        fullRateImageDemand?.release()
        fullRateImageDemand = nil
        recordingBridge = nil
        recordingEpoch = nil
        recordingGeneration = nil
        recordingOriginUptime = nil
        status = "Finishing video…"

        let writer = writer
        self.writer = nil
        guard let writer else {
            isFinishing = false
            error = ScreenRecordingError.noFrames.localizedDescription
            status = ""
            return
        }
        writer.finish { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFinishing = false
                switch result {
                case .success(let saved):
                    self.error = nil
                    self.status = "Saved \(saved.frameCount) frames to \(saved.url.lastPathComponent)."
                case .failure(let error):
                    self.error = error.localizedDescription
                    self.status = ""
                }
            }
        }
    }

    private func accept(image: CGImage, from bridge: DisplayBridge) {
        guard isRecording,
              let model,
              let writer,
              bridge === recordingBridge,
              model.bridges[deviceID] === bridge,
              model.sessions[deviceID]?.epoch == recordingEpoch,
              [.running, .paused].contains(model.phase(deviceID)),
              bridge.sessionGeneration == recordingGeneration
        else {
            if isRecording { stopForSessionChange() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if recordingOriginUptime == nil { recordingOriginUptime = now }
        let elapsed = max(0, now - (recordingOriginUptime ?? now))
        writer.append(
            image: image,
            presentationTime: CMTime(seconds: elapsed, preferredTimescale: 600)
        )
    }

    private func observeLifecycle(_ model: AppModel) {
        model.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.validateSession() }
            .store(in: &lifecycleSubscriptions)
        model.$phases
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.validateSession() }
            .store(in: &lifecycleSubscriptions)
        model.$bridges
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.validateSession() }
            .store(in: &lifecycleSubscriptions)
    }

    private func validateSession() {
        guard isRecording else { return }
        guard let model,
              let bridge = recordingBridge,
              [.running, .paused].contains(model.phase(deviceID)),
              model.sessions[deviceID]?.epoch == recordingEpoch,
              model.bridges[deviceID] === bridge,
              bridge.sessionGeneration == recordingGeneration
        else {
            stopForSessionChange()
            return
        }
    }

    private func stopForSessionChange() {
        guard isRecording else { return }
        error = ScreenRecordingError.sessionChanged.localizedDescription
        stop()
    }

    private func handleWriterFailure(_ error: Error) {
        guard isRecording else { return }
        frameSubscription?.cancel()
        frameSubscription = nil
        fullRateImageDemand?.release()
        fullRateImageDemand = nil
        recordingBridge = nil
        recordingEpoch = nil
        recordingGeneration = nil
        recordingOriginUptime = nil
        isRecording = false
        isFinishing = false
        status = ""
        self.error = error.localizedDescription
        writer = nil
    }
}
