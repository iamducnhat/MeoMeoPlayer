import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import EmulatorCore
import EmulatorPlatform

/// Keeps one small, local preview of the exact Android instance owned by a
/// per-instance app. The library manager only reads this file; it never adopts
/// a child's bridge or Android session.
enum InstanceThumbnailStore {
    static let maximumJPEGBytes = 512 * 1024

    static func thumbnailURL(baseURL: URL, deviceID: UUID) -> URL {
        DeviceStore(baseURL: baseURL).directory(for: deviceID)
            .appendingPathComponent("LibraryThumbnail.jpg", isDirectory: false)
    }

    static func publish(
        _ data: Data,
        baseURL: URL,
        deviceID: UUID
    ) -> Bool {
        guard !data.isEmpty, data.count <= maximumJPEGBytes else { return false }
        let url = thumbnailURL(baseURL: baseURL, deviceID: deviceID)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

/// Invisible player-owned observer that samples the already-published guest
/// frame at a low rate and saves a tiny preview outside the render path.
struct InstanceThumbnailCapture: View {
    let id: UUID
    @ObservedObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var coordinator: InstanceThumbnailCaptureCoordinator

    init(id: UUID, model: AppModel) {
        self.id = id
        self.model = model
        _coordinator = StateObject(wrappedValue: InstanceThumbnailCaptureCoordinator(id: id, model: model))
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear { coordinator.synchronize() }
            .onDisappear { coordinator.stopAndCaptureLatest() }
            .onChange(of: model.sessions[id]?.epoch) { _, _ in coordinator.synchronize() }
            .onChange(of: model.bridges[id].map { ObjectIdentifier($0) }) { _, _ in coordinator.synchronize() }
            .onChange(of: model.bridges[id]?.sessionGeneration) { _, _ in coordinator.synchronize() }
            .onChange(of: model.phases[id]) { oldPhase, newPhase in
                if newPhase == .stopping, oldPhase != .stopping {
                    coordinator.captureLatest()
                }
                coordinator.synchronize()
            }
            .onChange(of: scenePhase) { oldPhase, newPhase in
                if oldPhase == .active, newPhase != .active {
                    coordinator.captureLatest()
                }
            }
    }
}

@MainActor
private final class InstanceThumbnailCaptureCoordinator: ObservableObject {
    private struct SurfaceFrameKey: Equatable {
        let generation: UInt64
        let sequence: UInt64
    }

    private let id: UUID
    private weak var model: AppModel?
    private var bridge: DisplayBridge?
    private var sessionEpoch: UUID?
    private var bridgeGeneration: UInt64?
    private var cadenceTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var recaptureWhenIdle = false
    private var savedImageIdentity: ObjectIdentifier?
    private var savedSurfaceFrameKey: SurfaceFrameKey?

    init(id: UUID, model: AppModel) {
        self.id = id
        self.model = model
    }

    deinit {
        cadenceTask?.cancel()
    }

    func synchronize() {
        guard let model,
              model.role == .instance(id),
              let session = model.sessions[id],
              let bridge = model.bridges[id],
              model.phase(id).isActive else {
            detach()
            return
        }
        if self.bridge === bridge,
           sessionEpoch == session.epoch,
           bridgeGeneration == bridge.sessionGeneration {
            guard cadenceTask == nil else { return }
            startInitialFramePolling(sessionEpoch: session.epoch)
            return
        }

        detach()
        self.bridge = bridge
        sessionEpoch = session.epoch
        bridgeGeneration = bridge.sessionGeneration
        savedImageIdentity = nil
        savedSurfaceFrameKey = nil
        startInitialFramePolling(sessionEpoch: session.epoch)
        captureLatest()
    }

    private func startInitialFramePolling(sessionEpoch: UUID) {
        cadenceTask = Task { [weak self] in
            guard let self, self.sessionEpoch == sessionEpoch else { return }
            for _ in 0..<120 {
                guard !Task.isCancelled, !self.hasSavedPreview else { break }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                self.captureLatest()
            }
            self.cadenceTask = nil
        }
    }

    private var hasSavedPreview: Bool {
        savedSurfaceFrameKey != nil || savedImageIdentity != nil
    }

    func captureLatest() {
        if captureTask != nil {
            recaptureWhenIdle = true
            return
        }
        guard let model,
              model.role == .instance(id),
              let bridge,
              let sessionEpoch,
              let bridgeGeneration,
              model.sessions[id]?.epoch == sessionEpoch,
              model.bridges[id] === bridge,
              bridge.sessionGeneration == bridgeGeneration else { return }

        if let frame = bridge.frameStore.surfaceFrame {
            let sequence = frame.metadata.sequence
            let surfaceKey = SurfaceFrameKey(
                generation: frame.metadata.generation,
                sequence: sequence
            )
            guard surfaceKey != savedSurfaceFrameKey,
                  let pin = frame.beginReadback() else { return }
            let temporaryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("meomeoplayer-library-thumbnail-\(UUID().uuidString).png")
            captureTask = Task { [self, bridge] in
                defer { finishCapture() }
                let result = await Task.detached(priority: .utility) {
                    Self.captureSurfaceThumbnail(frame: frame, pin: pin, temporaryURL: temporaryURL)
                }.value
                guard let result,
                      isCurrent(bridge: bridge, epoch: sessionEpoch, generation: bridgeGeneration),
                      result.generation == surfaceKey.generation,
                      result.sequence == surfaceKey.sequence else { return }
                let written = InstanceThumbnailStore.publish(
                    result.jpegData,
                    baseURL: model.store.baseURL,
                    deviceID: id
                )
                if written {
                    savedSurfaceFrameKey = SurfaceFrameKey(
                        generation: result.generation,
                        sequence: result.sequence
                    )
                }
            }
            return
        }

        guard let image = bridge.frameStore.image else { return }
        let identity = ObjectIdentifier(image)
        guard identity != savedImageIdentity else { return }
        captureTask = Task { [self, bridge] in
            defer { finishCapture() }
            let jpegData = await Task.detached(priority: .utility) {
                Self.jpegData(from: image)
            }.value
            guard let jpegData,
                  isCurrent(bridge: bridge, epoch: sessionEpoch, generation: bridgeGeneration) else { return }
            let written = InstanceThumbnailStore.publish(
                jpegData,
                baseURL: model.store.baseURL,
                deviceID: id
            )
            if written { savedImageIdentity = identity }
        }
    }

    private func finishCapture() {
        captureTask = nil
        guard recaptureWhenIdle else { return }
        recaptureWhenIdle = false
        captureLatest()
    }

    func stopAndCaptureLatest() {
        captureLatest()
        cadenceTask?.cancel()
        cadenceTask = nil
    }

    private func detach() {
        cadenceTask?.cancel()
        cadenceTask = nil
        bridge = nil
        sessionEpoch = nil
        bridgeGeneration = nil
        savedImageIdentity = nil
        savedSurfaceFrameKey = nil
    }

    private func isCurrent(bridge: DisplayBridge, epoch: UUID, generation: UInt64) -> Bool {
        guard let model else { return false }
        guard model.role == .instance(id), bridge.sessionGeneration == generation else { return false }
        if let currentSession = model.sessions[id] {
            return currentSession.epoch == epoch && model.bridges[id] === bridge
        }
        return model.phase(id) == .stopped && (model.bridges[id] == nil || model.bridges[id] === bridge)
    }

    private nonisolated static func captureSurfaceThumbnail(
        frame: IOSurfaceDisplayFrame,
        pin: IOSurfaceDisplayFrame.ReadbackPin,
        temporaryURL: URL
    ) -> (jpegData: Data, generation: UInt64, sequence: UInt64)? {
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        do {
            let result = try IOSurfaceSnapshot.capture(
                frame: frame,
                readbackPin: pin,
                outputURL: temporaryURL,
                limits: IOSurfaceSnapshot.Limits(
                    maxWidth: 4_096,
                    maxHeight: 4_096,
                    maxPixels: 8 * 1_024 * 1_024,
                    maxSourceBytes: 64 * 1_024 * 1_024,
                    maxPNGBytes: 32 * 1_024 * 1_024
                )
            )
            guard let source = CGImageSourceCreateWithURL(temporaryURL as CFURL, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 640,
                        kCGImageSourceShouldCacheImmediately: true
                    ] as CFDictionary
                  ),
                  let jpegData = jpegData(from: thumbnail) else { return nil }
            return (jpegData, result.generation, result.sequence)
        } catch {
            pin.release()
            return nil
        }
    }

    private nonisolated static func jpegData(from image: CGImage) -> Data? {
        let maximumDimension = 640
        let scale = min(
            1,
            Double(maximumDimension) / Double(max(image.width, image.height))
        )
        let width = max(1, Int((Double(image.width) * scale).rounded(.down)))
        let height = max(1, Int((Double(image.height) * scale).rounded(.down)))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let resized = context.makeImage() else { return nil }

        for quality in [0.76, 0.6, 0.45, 0.3] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else { return nil }
            CGImageDestinationAddImage(
                destination,
                resized,
                [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
            )
            guard CGImageDestinationFinalize(destination) else { return nil }
            if output.length <= InstanceThumbnailStore.maximumJPEGBytes {
                return output as Data
            }
        }
        return nil
    }
}
