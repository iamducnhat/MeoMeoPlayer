import CryptoKit
import Darwin
import Foundation
import AppKit
import Metal
import MetalKit

private enum ReferenceError: LocalizedError {
    case usage(String)
    case invalidOption(String)
    case unavailable(String)
    case runtime(String)

    var errorDescription: String? {
        switch self {
        case let .usage(message), let .invalidOption(message), let .unavailable(message), let .runtime(message):
            return message
        }
    }
}

private struct Configuration {
    static let defaultOutput = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference/native-metal-reference.json")

    let iterations: Int
    let duration: Double
    let warmup: Int
    let outputURL: URL
    let fps: Double
    let visible: Bool

    static func parse(arguments: [String]) throws -> Configuration {
        if arguments.contains("--help") || arguments.contains("-h") {
            throw ReferenceError.usage(Self.usage)
        }

        var iterations = 32
        var duration = 5.0
        var warmup = 30
        var outputURL = Self.defaultOutput
        var fps = 0.0
        var fpsWasProvided = false
        var visible = false
        var index = 0

        while index < arguments.count {
            let argument = arguments[index]
            let (name, inlineValue): (String, String?)
            if let equals = argument.firstIndex(of: "=") {
                name = String(argument[..<equals])
                inlineValue = String(argument[argument.index(after: equals)...])
            } else {
                name = argument
                inlineValue = nil
            }

            func value(for option: String) throws -> String {
                if let inlineValue {
                    guard !inlineValue.isEmpty else {
                        throw ReferenceError.invalidOption("\(option) requires a value")
                    }
                    return inlineValue
                }
                let valueIndex = index + 1
                guard valueIndex < arguments.count else {
                    throw ReferenceError.invalidOption("\(option) requires a value")
                }
                index = valueIndex
                return arguments[valueIndex]
            }

            switch name {
            case "--visible":
                guard inlineValue == nil else {
                    throw ReferenceError.invalidOption("--visible does not take a value")
                }
                visible = true
            case "--iterations":
                let raw = try value(for: name)
                guard let parsed = Int(raw) else {
                    throw ReferenceError.invalidOption("--iterations must be an integer in 0, 32, 128, 512")
                }
                guard [0, 32, 128, 512].contains(parsed) else {
                    throw ReferenceError.invalidOption("--iterations must be one of 0, 32, 128, 512")
                }
                iterations = parsed
            case "--duration":
                let raw = try value(for: name)
                guard let parsed = Double(raw), parsed.isFinite, parsed > 0, parsed <= 180 else {
                    throw ReferenceError.invalidOption("--duration must be > 0 and <= 180 seconds")
                }
                duration = parsed
            case "--warmup":
                let raw = try value(for: name)
                guard let parsed = Int(raw), (0...100_000).contains(parsed) else {
                    throw ReferenceError.invalidOption("--warmup must be an integer from 0 through 100000")
                }
                warmup = parsed
            case "--output":
                let raw = try value(for: name)
                outputURL = expandPath(raw)
            case "--fps":
                let raw = try value(for: name)
                guard let parsed = Double(raw), parsed.isFinite, parsed >= 0, parsed <= 1_000 else {
                    throw ReferenceError.invalidOption("--fps must be 0 (unpaced) or a positive rate <= 1000")
                }
                fps = parsed
                fpsWasProvided = true
            default:
                throw ReferenceError.invalidOption("Unknown option '\(argument)'\n\n\(Self.usage)")
            }

            index += 1
        }

        if visible && !fpsWasProvided {
            fps = 60
        }
        if visible && fps <= 0 {
            throw ReferenceError.invalidOption("--visible requires a positive --fps so MTKView can request a display cadence; presentedTime remains authoritative")
        }

        return Configuration(iterations: iterations, duration: duration, warmup: warmup, outputURL: outputURL, fps: fps, visible: visible)
    }

    private static func expandPath(_ raw: String) -> URL {
        if raw == "~" {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        if raw.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(String(raw.dropFirst(2)))
        }
        return URL(fileURLWithPath: raw)
    }

    static let usage = """
    Usage: NativeMetalReference [options]

      --iterations N   Shader loop count: 0, 32, 128, or 512 (default: 32)
      --duration SEC   Measured duration, > 0 and <= 180 seconds (default: 5)
      --warmup N       Completed frames excluded from timing (default: 30)
      --output PATH    JSON report path (default: ~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference/native-metal-reference.json)
      --fps N          0 for unpaced, or a paced target rate (default: 0)
      --visible        Open a benchmark-only 1600x900 MTKView and record actual drawable presentedTime callbacks (default fps: 60)
    """
}

private enum MonotonicClock {
    static func now() -> Double {
        var timespec = timespec()
        clock_gettime(CLOCK_MONOTONIC_RAW, &timespec)
        return Double(timespec.tv_sec) + Double(timespec.tv_nsec) / 1_000_000_000.0
    }

    static func sleep(until deadline: Double) {
        while true {
            let remaining = deadline - now()
            guard remaining > 0 else { return }
            // A short sleep keeps pacing from spinning while leaving only the
            // final sub-millisecond interval to scheduler granularity.
            Thread.sleep(forTimeInterval: min(remaining, 0.005))
        }
    }
}

private struct FramePacer {
    let fps: Double
    private(set) var nextDeadline: Double?

    init(fps: Double) {
        self.fps = fps
        nextDeadline = nil
    }

    mutating func waitForNextFrame() {
        guard fps > 0 else { return }
        let interval = 1.0 / fps
        let now = MonotonicClock.now()
        guard var deadline = nextDeadline else {
            nextDeadline = now
            return
        }

        if deadline > now {
            MonotonicClock.sleep(until: deadline)
        }

        let afterSleep = MonotonicClock.now()
        deadline += interval
        if deadline < afterSleep - interval {
            deadline = afterSleep
        }
        nextDeadline = deadline
    }
}

private struct FragmentUniforms {
    var frameIndex: UInt32
    var iterations: UInt32
    var reserved: UInt32 = 0
    var reserved2: UInt32 = 0
}

private struct FrameSample {
    let frameIndex: UInt32
    let phase: Double
    let startTime: Double
    let endTime: Double
    let cpuWallMilliseconds: Double
    let gpuMilliseconds: Double?
}

private struct DistributionSummary: Codable {
    let count: Int
    let minimumMilliseconds: Double
    let p50Milliseconds: Double
    let p95Milliseconds: Double
    let p99Milliseconds: Double
    let maximumMilliseconds: Double
    let meanMilliseconds: Double
}

private struct ConfigurationReport: Codable {
    let iterations: Int
    let durationSeconds: Double
    let measuredDurationSeconds: Double
    let warmupFrames: Int
    let requestedFPS: Double
    let pacing: String
    let measuredFrameCount: Int
}

private struct DeviceReport: Codable {
    let name: String
    let registryID: UInt64?
    let lowPowerModeEnabled: Bool
    let thermalState: String
    let thermalStateCode: Int
    let hardwareModel: String?
    let operatingSystem: String
    let processArchitecture: String
}

private struct AttachmentContractReport: Codable {
    let androidColorFormat: String
    let androidDepthFormat: String
    let androidStencilFormat: String
    let androidSampleCount: Int
    let metalColorFormat: String
    let metalDepthFormat: String
    let metalStencilFormat: String
    let metalSampleCount: Int
    let depthTestEnabled: Bool
    let depthAttachmentLoadAction: String
    let depthAttachmentStoreAction: String
    let formatDifference: String
}

private struct WorkloadReport: Codable {
    let renderTargetWidth: Int
    let renderTargetHeight: Int
    let pixelFormat: String
    let sampleCount: Int
    let depthAttachment: String
    let fullscreenTriangle: [[Double]]
    let shaderSourceSHA256: String
    let shaderConstants: [String: String]
    let attachmentContract: AttachmentContractReport
    let finalFrameIndex: UInt32
    let finalPhase: Double
}

private struct TimingReport: Codable {
    let cpuWallBoundary: String
    let gpuTimerBoundary: String
    let frameStartClock: String
    let frameIndices: [UInt32]
    let framePhases: [Double]
    let frameStartTimesSeconds: [Double]
    let cpuWallMilliseconds: [Double]
    let gpuCommandBufferMilliseconds: [Double?]
    let frameIntervalMilliseconds: [Double]
    let cpuWallSummary: DistributionSummary?
    let gpuCommandBufferSummary: DistributionSummary?
    let frameIntervalSummary: DistributionSummary?
    let gpuDurationAvailableCount: Int
}

private struct Pixel: Codable, Equatable {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let a: UInt8
}

private struct ReadbackReport: Codable {
    let bytesRead: Int
    let sha256: String
    let checksumValid: Bool
    let alphaChannelValid: Bool
    let markerValid: Bool
    let topRightBlack64Valid: Bool
    let markerOrientationObserved: String
    let markerSpecification: String
    let tinyCorners: [String: Pixel]
    let markerSamples: [String: Pixel]
}

private struct ValidationReport: Codable {
    let status: String
    let shaderLibraryCompiled: Bool
    let pipelineCreated: Bool
    let commandBuffersCompleted: Bool
    let readbackCompleted: Bool
    let checksumAndMarkerValid: Bool
}

private struct ReferenceReport: Codable {
    let schema: String
    let status: String
    let generatedAtUTC: String
    let implementation: String
    let configuration: ConfigurationReport
    let device: DeviceReport
    let workload: WorkloadReport
    let timing: TimingReport
    let readback: ReadbackReport
    let validation: ValidationReport
    let scope: String
}

private struct PresentedDrawableEvent: Codable {
    let frameIndex: UInt32
    let drawableID: UInt64
    let callbackHostTimeSeconds: Double
    let presentedTimeSeconds: Double
}

private struct VisiblePresentationReport: Codable {
    let drawableWidthPixels: Int
    let drawableHeightPixels: Int
    let windowContentWidthPoints: Double
    let windowContentHeightPoints: Double
    let backingScaleFactor: Double
    let screenMaximumFramesPerSecond: Int?
    let preferredFramesPerSecond: Int
    let presentedDrawableEvents: [PresentedDrawableEvent]
    let presentedTimeIntervalsMilliseconds: [Double]
    let callbackHostIntervalsMilliseconds: [Double]
    let actualPresentedFPS: Double?
    let presentationCallbackCount: Int
    let nonzeroPresentedTimeCount: Int
    let presentationSupport: String
}

private struct VisibleValidationReport: Codable {
    let status: String
    let shaderLibraryCompiled: Bool
    let pipelineCreated: Bool
    let submittedFrameCount: Int
    let completedFrameCount: Int
    let presentationCallbackCount: Int
    let actualPresentedTimeCount: Int
    let actualPresentedTimesAvailable: Bool
}

private struct VisibleReferenceReport: Codable {
    let schema: String
    let status: String
    let generatedAtUTC: String
    let implementation: String
    let configuration: ConfigurationReport
    let device: DeviceReport
    let workload: WorkloadReport
    let timing: TimingReport
    let presentation: VisiblePresentationReport
    let validation: VisibleValidationReport
    let scope: String
}

private final class VisibleFrameRecord {
    let frameIndex: UInt32
    let phase: Double
    let startTime: Double
    var endTime: Double?
    var cpuWallMilliseconds: Double?
    var completionHostTimeSeconds: Double?
    var gpuMilliseconds: Double?

    init(frameIndex: UInt32, phase: Double, startTime: Double) {
        self.frameIndex = frameIndex
        self.phase = phase
        self.startTime = startTime
    }
}

private struct VisibleCollectorSnapshot {
    let frames: [VisibleFrameRecord]
    let presentedEvents: [PresentedDrawableEvent]
}

private final class VisibleFrameCollector {
    private let lock = NSLock()
    private var frameRecords: [UInt32: VisibleFrameRecord] = [:]
    private var presentedEvents: [PresentedDrawableEvent] = []

    func begin(frameIndex: UInt32, phase: Double, startTime: Double) {
        lock.lock()
        frameRecords[frameIndex] = VisibleFrameRecord(frameIndex: frameIndex, phase: phase, startTime: startTime)
        lock.unlock()
    }

    func finish(frameIndex: UInt32, endTime: Double) {
        lock.lock()
        if let frame = frameRecords[frameIndex] {
            frame.endTime = endTime
            frame.cpuWallMilliseconds = (endTime - frame.startTime) * 1_000.0
        }
        lock.unlock()
    }

    func complete(frameIndex: UInt32, callbackHostTime: Double, gpuMilliseconds: Double?) {
        lock.lock()
        if let frame = frameRecords[frameIndex] {
            frame.completionHostTimeSeconds = callbackHostTime
            frame.gpuMilliseconds = gpuMilliseconds
        }
        lock.unlock()
    }

    func recordPresented(frameIndex: UInt32, drawableID: UInt64, callbackHostTime: Double, presentedTime: Double) {
        lock.lock()
        presentedEvents.append(PresentedDrawableEvent(
            frameIndex: frameIndex,
            drawableID: drawableID,
            callbackHostTimeSeconds: callbackHostTime,
            presentedTimeSeconds: presentedTime
        ))
        lock.unlock()
    }

    func pendingCompletionCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return frameRecords.values.filter { $0.completionHostTimeSeconds == nil }.count
    }

    func snapshot() -> VisibleCollectorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return VisibleCollectorSnapshot(
            frames: frameRecords.values.sorted { $0.frameIndex < $1.frameIndex },
            presentedEvents: presentedEvents
        )
    }
}

private final class NativeMetalBenchmark {
    static let width = 1_600
    static let height = 900

    static let attachmentContract = AttachmentContractReport(
        androidColorFormat: "RGBA8",
        androidDepthFormat: "depth24",
        androidStencilFormat: "unknown",
        androidSampleCount: 0,
        metalColorFormat: "rgba8Unorm",
        metalDepthFormat: "depth32Float",
        metalStencilFormat: "none",
        metalSampleCount: 1,
        depthTestEnabled: false,
        depthAttachmentLoadAction: "clear",
        depthAttachmentStoreAction: "dontCare",
        formatDifference: "Android v1 evidence reports a depth24 attachment and samples0, but does not establish whether a stencil plane is present. This arm64 Metal reference uses depth32Float with no stencil because the macOS 27 SDK marks MTLPixelFormatDepth24Unorm_Stencil8 as never supported on Apple Silicon and deprecated. Metal rasterSampleCount 1 represents the same single-sample/no-MSAA semantics as Android samples0. The depth attachment is cleared and discarded, and depth testing remains disabled, so attachment cost is included without changing fragment ordering."
    )

    // The source is deliberately kept in this file so the report can hash the
    // exact shader used by the standalone reference binary.
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
    };

    struct FragmentUniforms {
        uint frameIndex;
        uint iterations;
        uint reserved;
        uint reserved2;
    };

    vertex VertexOut fullscreenVertex(uint vertexID [[vertex_id]]) {
        constexpr float2 vertices[3] = {
            float2(-1.0, -1.0),
            float2(3.0, -1.0),
            float2(-1.0, 3.0)
        };
        VertexOut output;
        output.position = float4(vertices[vertexID], 0.0, 1.0);
        return output;
    }

    fragment float4 workloadFragment(
        VertexOut input [[stage_in]],
        constant FragmentUniforms& uniforms [[buffer(0)]]) {
        float2 uv = input.position.xy / float2(1600.0, 900.0);
        float phase = float(uniforms.frameIndex % 1000u) * 0.001;
        float3 c = float3(uv, phase);
        for (uint i = 0; i < uniforms.iterations; ++i) {
            c = fract(
                c * float3(1.123, 1.456, 1.789) +
                c.yzx * float3(0.123, 0.234, 0.345) +
                float3(0.01, 0.02, 0.03)
            );
        }

        // 384x48 top-left marker: 24 big-endian bits, 16x32 pixels per bit,
        // followed by a 16-pixel-high constant magenta row. The marker is
        // written after the shader workload so it does not change the loop.
        uint pixelX = uint(input.position.x);
        uint pixelY = uint(input.position.y);
        if (pixelX < 384u && pixelY < 48u) {
            if (pixelY < 32u) {
                uint bit = 23u - pixelX / 16u;
                bool set = ((uniforms.frameIndex >> bit) & 1u) != 0u;
                c = set ? float3(1.0) : float3(0.0);
            } else {
                c = float3(1.0, 0.0, 1.0);
            }
        } else if (pixelX >= 1536u && pixelY < 64u) {
            // First-scene validation region: opaque black vec4(0,0,0,1).
            c = float3(0.0);
        }
        return float4(c, 1.0);
    }
    """

    private let configuration: Configuration
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let renderTarget: MTLTexture
    private let depthTarget: MTLTexture
    private let shaderHash: String

    init(configuration: Configuration) throws {
        self.configuration = configuration

        guard let device = MTLCreateSystemDefaultDevice() else {
            throw ReferenceError.unavailable("Metal is unavailable: MTLCreateSystemDefaultDevice() returned nil")
        }
        self.device = device
        guard let commandQueue = device.makeCommandQueue() else {
            throw ReferenceError.unavailable("Metal device could not create a command queue")
        }
        self.commandQueue = commandQueue
        self.commandQueue.label = "MeoMeoPlayer Native Metal Reference"

        let shaderData = Data(Self.shaderSource.utf8)
        shaderHash = SHA256.hash(data: shaderData).hexString

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            throw ReferenceError.runtime("Metal shader compilation failed: \(error.localizedDescription)")
        }
        guard let vertexFunction = library.makeFunction(name: "fullscreenVertex"),
              let fragmentFunction = library.makeFunction(name: "workloadFragment") else {
            throw ReferenceError.runtime("Metal shader library did not contain the reference entry points")
        }

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "MeoMeoPlayer Native Metal Reference Pipeline"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.rasterSampleCount = 1
        pipelineDescriptor.depthAttachmentPixelFormat = .depth32Float
        pipelineDescriptor.stencilAttachmentPixelFormat = .invalid
        pipelineDescriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        } catch {
            throw ReferenceError.runtime("Metal render pipeline creation failed: \(error.localizedDescription)")
        }

        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: Self.width,
            height: Self.height,
            mipmapped: false
        )
        textureDescriptor.sampleCount = 1
        textureDescriptor.storageMode = .shared
        textureDescriptor.usage = [.renderTarget]
        guard let renderTarget = device.makeTexture(descriptor: textureDescriptor) else {
            throw ReferenceError.unavailable("Metal device could not allocate the 1600x900 RGBA8Unorm render target")
        }
        renderTarget.label = "MeoMeoPlayer Native Metal Reference Render Target"
        self.renderTarget = renderTarget
        self.depthTarget = try Self.makeDepthTexture(device: device, label: "MeoMeoPlayer Native Metal Reference Depth32Float")
    }

    static func makeDepthTexture(device: MTLDevice, label: String) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.sampleCount = 1
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw ReferenceError.unavailable("Metal device could not allocate the 1600x900 depth32Float attachment")
        }
        texture.label = label
        return texture
    }

    func run() throws -> ReferenceReport {
        var framePacer = FramePacer(fps: configuration.fps)
        var frameIndex: UInt32 = 0

        for _ in 0..<configuration.warmup {
            framePacer.waitForNextFrame()
            _ = try render(frameIndex: frameIndex)
            frameIndex &+= 1
        }

        var samples: [FrameSample] = []
        samples.reserveCapacity(configuration.fps > 0 ? Int(configuration.duration * configuration.fps * 1.2) + 2 : 1_024)
        let measurementStart = MonotonicClock.now()
        repeat {
            framePacer.waitForNextFrame()
            samples.append(try render(frameIndex: frameIndex))
            frameIndex &+= 1
        } while MonotonicClock.now() - measurementStart < configuration.duration

        let measurementEnd = MonotonicClock.now()
        guard let lastSample = samples.last else {
            throw ReferenceError.runtime("The measurement produced no completed frames")
        }
        let readback = try makeReadbackReport(finalFrameIndex: lastSample.frameIndex)
        let report = makeReport(
            samples: samples,
            finalFrameIndex: lastSample.frameIndex,
            measuredDuration: measurementEnd - measurementStart,
            readback: readback
        )
        try write(report: report, to: configuration.outputURL)
        return report
    }

    private func render(frameIndex: UInt32) throws -> FrameSample {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw ReferenceError.runtime("Metal command queue could not create a command buffer")
        }
        commandBuffer.label = "reference frame \(frameIndex)"

        let passDescriptor = MTLRenderPassDescriptor()
        guard let colorAttachment = passDescriptor.colorAttachments[0] else {
            throw ReferenceError.runtime("Metal render pass did not expose color attachment 0")
        }
        colorAttachment.texture = renderTarget
        colorAttachment.loadAction = .dontCare
        colorAttachment.storeAction = .store
        let depthAttachment = MTLRenderPassDepthAttachmentDescriptor()
        depthAttachment.texture = depthTarget
        depthAttachment.loadAction = .clear
        depthAttachment.storeAction = .dontCare
        depthAttachment.clearDepth = 1.0
        passDescriptor.depthAttachment = depthAttachment

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            throw ReferenceError.runtime("Metal command buffer could not create the render encoder")
        }
        encoder.label = "reference fullscreen triangle"
        encoder.setRenderPipelineState(pipelineState)
        var uniforms = FragmentUniforms(frameIndex: frameIndex, iterations: UInt32(configuration.iterations))
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FragmentUniforms>.stride, index: 0)
        encoder.setViewport(MTLViewport(
            originX: 0,
            originY: 0,
            width: Double(Self.width),
            height: Double(Self.height),
            znear: 0,
            zfar: 1
        ))

        // This is intentionally the wall-clock boundary: immediately before
        // draw encoding, through endEncoding, commit, and completion wait.
        let startTime = MonotonicClock.now()
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let endTime = MonotonicClock.now()

        guard commandBuffer.status == .completed else {
            let detail = commandBuffer.error?.localizedDescription ?? "unknown Metal command-buffer error"
            throw ReferenceError.runtime("Metal command buffer \(frameIndex) did not complete: \(detail)")
        }

        let gpuStart = commandBuffer.gpuStartTime
        let gpuEnd = commandBuffer.gpuEndTime
        let gpuMilliseconds: Double?
        if gpuStart > 0, gpuEnd >= gpuStart {
            gpuMilliseconds = (gpuEnd - gpuStart) * 1_000.0
        } else {
            gpuMilliseconds = nil
        }

        return FrameSample(
            frameIndex: frameIndex,
            phase: Double(frameIndex % 1000) * 0.001,
            startTime: startTime,
            endTime: endTime,
            cpuWallMilliseconds: (endTime - startTime) * 1_000.0,
            gpuMilliseconds: gpuMilliseconds
        )
    }

    private func makeReport(
        samples: [FrameSample],
        finalFrameIndex: UInt32,
        measuredDuration: Double,
        readback: ReadbackReport
    ) -> ReferenceReport {
        let frameIntervals = zip(samples.dropFirst(), samples).map { current, previous in
            (current.startTime - previous.startTime) * 1_000.0
        }
        let cpuWall = samples.map(\.cpuWallMilliseconds)
        let gpu = samples.map(\.gpuMilliseconds)
        let gpuValues = gpu.compactMap { $0 }
        let processInfo = ProcessInfo.processInfo
        let shaderConstants: [String: String] = [
            "uv": "fragmentPosition.xy / float2(1600.0, 900.0)",
            "phase": "float(frameIndex % 1000u) * 0.001",
            "iterations": String(configuration.iterations),
            "multiply": "float3(1.123, 1.456, 1.789)",
            "swizzleMultiply": "float3(0.123, 0.234, 0.345)",
            "offset": "float3(0.01, 0.02, 0.03)",
            "output": "float4(c, 1.0)"
        ]

        return ReferenceReport(
            schema: "meomeoplayer.performance-reference.native-metal.v1",
            status: "completed",
            generatedAtUTC: ISO8601DateFormatter.withFractionalSeconds.string(from: Date()),
            implementation: "Standalone offscreen Metal render pipeline with an RGBA8 color target and depth32Float attachment (clear/discard, depth testing disabled); no MTKView, AVFoundation, QEMU, or Android guest runtime",
            configuration: ConfigurationReport(
                iterations: configuration.iterations,
                durationSeconds: configuration.duration,
                measuredDurationSeconds: measuredDuration,
                warmupFrames: configuration.warmup,
                requestedFPS: configuration.fps,
                pacing: configuration.fps == 0 ? "unpaced" : "paced",
                measuredFrameCount: samples.count
            ),
            device: DeviceReport(
                name: device.name,
                registryID: device.registryID,
                lowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
                thermalState: thermalStateName(processInfo.thermalState),
                thermalStateCode: processInfo.thermalState.rawValue,
                hardwareModel: sysctlString("hw.model"),
                operatingSystem: processInfo.operatingSystemVersionString,
                processArchitecture: "arm64"
            ),
            workload: WorkloadReport(
                renderTargetWidth: Self.width,
                renderTargetHeight: Self.height,
                pixelFormat: "rgba8Unorm",
                sampleCount: 1,
                depthAttachment: "depth32Float",
                fullscreenTriangle: [[-1.0, -1.0], [3.0, -1.0], [-1.0, 3.0]],
                shaderSourceSHA256: shaderHash,
                shaderConstants: shaderConstants,
                attachmentContract: Self.attachmentContract,
                finalFrameIndex: finalFrameIndex,
                finalPhase: Double(finalFrameIndex % 1000) * 0.001
            ),
            timing: TimingReport(
                cpuWallBoundary: "monotonic timestamp immediately before drawPrimitives through endEncoding, commit, and waitUntilCompleted",
                gpuTimerBoundary: "MTLCommandBuffer gpuStartTime through gpuEndTime, read after waitUntilCompleted; separate from CPU completion wall time",
                frameStartClock: "CLOCK_MONOTONIC_RAW seconds",
                frameIndices: samples.map(\.frameIndex),
                framePhases: samples.map(\.phase),
                frameStartTimesSeconds: samples.map(\.startTime),
                cpuWallMilliseconds: cpuWall,
                gpuCommandBufferMilliseconds: gpu,
                frameIntervalMilliseconds: frameIntervals,
                cpuWallSummary: summarize(cpuWall),
                gpuCommandBufferSummary: summarize(gpuValues),
                frameIntervalSummary: summarize(frameIntervals),
                gpuDurationAvailableCount: gpuValues.count
            ),
            readback: readback,
            validation: ValidationReport(
                status: readback.checksumValid ? "valid" : "readback_validation_failed",
                shaderLibraryCompiled: true,
                pipelineCreated: true,
                commandBuffersCompleted: true,
                readbackCompleted: true,
                checksumAndMarkerValid: readback.checksumValid
            ),
            scope: "This is a bounded native Metal shader-cost reference. It includes the fixed depth32Float attachment clear/discard cost and records the Android depth24/unknown-stencil versus Metal depth32Float/no-stencil difference. It is not an AVFoundation, QEMU, Android guest, emulator UI, or online-game equivalence measurement."
        )
    }

    private func makeReadbackReport(finalFrameIndex: UInt32) throws -> ReadbackReport {
        let bytesPerRow = Self.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * Self.height)
        let region = MTLRegionMake2D(0, 0, Self.width, Self.height)
        bytes.withUnsafeMutableBytes { rawBuffer in
            renderTarget.getBytes(rawBuffer.baseAddress!, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
        }

        let checksum = SHA256.hash(data: Data(bytes)).hexString
        let alphaValid = stride(from: 3, to: bytes.count, by: 4).allSatisfy { bytes[$0] == 255 }
        let topMarkerValid = validateMarker(bytes: bytes, bytesPerRow: bytesPerRow, frameIndex: finalFrameIndex, yOrigin: 0)
        let bottomMarkerValid = validateMarker(bytes: bytes, bytesPerRow: bytesPerRow, frameIndex: finalFrameIndex, yOrigin: Self.height - 48)
        let markerValid = topMarkerValid || bottomMarkerValid
        let topRightBlack64Valid = validateBlackSquare(bytes: bytes, bytesPerRow: bytesPerRow)
        let orientation: String
        if topMarkerValid && !bottomMarkerValid {
            orientation = "top-left (readback row 0 contains marker)"
        } else if bottomMarkerValid && !topMarkerValid {
            orientation = "bottom-left mirrored (readback row height-48 contains marker)"
        } else if topMarkerValid && bottomMarkerValid {
            orientation = "ambiguous (both marker regions matched)"
        } else {
            orientation = "undetermined (marker did not validate in either corner)"
        }

        let tinyCorners: [String: Pixel] = [
            "topLeft": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: 0),
            "topRight": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: Self.width - 1, y: 0),
            "bottomLeft": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: Self.height - 1),
            "bottomRight": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: Self.width - 1, y: Self.height - 1)
        ]
        let markerSamples: [String: Pixel] = [
            "readbackRow0Column0": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: 0),
            "readbackRow31Column0": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: 31),
            "readbackRow32Column0": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: 32),
            "readbackRow47Column0": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: 47),
            "readbackRowHeightMinus48Column0": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: Self.height - 48),
            "readbackRowHeightMinus33Column0": pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: 0, y: Self.height - 33)
        ]

        return ReadbackReport(
            bytesRead: bytes.count,
            sha256: checksum,
            checksumValid: bytes.count == bytesPerRow * Self.height && alphaValid && markerValid && topRightBlack64Valid,
            alphaChannelValid: alphaValid,
            markerValid: markerValid,
            topRightBlack64Valid: topRightBlack64Valid,
            markerOrientationObserved: orientation,
            markerSpecification: "Top-left 384x48 pixels: first 32 rows encode frameIndex as 24 big-endian bits, 16x32 pixels per bit, white=1/black=0; next 16 rows are constant magenta. Metal/readback orientation is recorded above.",
            tinyCorners: tinyCorners,
            markerSamples: markerSamples
        )
    }

    private func validateMarker(bytes: [UInt8], bytesPerRow: Int, frameIndex: UInt32, yOrigin: Int) -> Bool {
        guard yOrigin >= 0, yOrigin + 48 <= Self.height else { return false }
        for bitIndex in 0..<24 {
            let expected = ((frameIndex >> UInt32(23 - bitIndex)) & 1) == 1 ? UInt8(255) : UInt8(0)
            for y in yOrigin..<(yOrigin + 32) {
                for x in (bitIndex * 16)..<(bitIndex * 16 + 16) {
                    let p = pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: x, y: y)
                    guard p == Pixel(r: expected, g: expected, b: expected, a: 255) else { return false }
                }
            }
        }
        for y in (yOrigin + 32)..<(yOrigin + 48) {
            for x in 0..<384 {
                let p = pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: x, y: y)
                guard p == Pixel(r: 255, g: 0, b: 255, a: 255) else { return false }
            }
        }
        return true
    }

    private func validateBlackSquare(bytes: [UInt8], bytesPerRow: Int) -> Bool {
        for y in 0..<64 {
            for x in (Self.width - 64)..<Self.width {
                let p = pixel(bytes: bytes, bytesPerRow: bytesPerRow, x: x, y: y)
                guard p == Pixel(r: 0, g: 0, b: 0, a: 255) else { return false }
            }
        }
        return true
    }

    private func pixel(bytes: [UInt8], bytesPerRow: Int, x: Int, y: Int) -> Pixel {
        let offset = y * bytesPerRow + x * 4
        return Pixel(r: bytes[offset], g: bytes[offset + 1], b: bytes[offset + 2], a: bytes[offset + 3])
    }

    private func write(report: ReferenceReport, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        try data.write(to: url, options: .atomic)
    }
}

/// Optional benchmark-only presentation path. This is deliberately a plain
/// AppKit window around MTKView, with no host controls or production-app
/// integration. It exists to measure actual drawable presentation callbacks
/// in addition to the offscreen command-buffer timings.
private final class NativeMetalVisibleBenchmark: NSObject, MTKViewDelegate, NSWindowDelegate {
    private static let drainGraceSeconds = 0.25
    private static let drainTimeoutSeconds = 2.0

    private let configuration: Configuration
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let depthTarget: MTLTexture
    private let collector = VisibleFrameCollector()
    private let shaderHash: String

    private var window: NSWindow?
    private var metalView: MTKView?
    private var stopTimer: Timer?
    private var drainTimer: Timer?
    private var measurementStart: Double?
    private var drainDeadline: Double?
    private var drainNotBefore: Double?
    private var frameIndex: UInt32 = 0
    private var stopping = false
    private var finishedReport: VisibleReferenceReport?
    private var observedDrawableWidth = NativeMetalBenchmark.width
    private var observedDrawableHeight = NativeMetalBenchmark.height

    init(configuration: Configuration) throws {
        self.configuration = configuration
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw ReferenceError.unavailable("Metal is unavailable: MTLCreateSystemDefaultDevice() returned nil")
        }
        self.device = device
        guard let commandQueue = device.makeCommandQueue() else {
            throw ReferenceError.unavailable("Metal device could not create a command queue")
        }
        self.commandQueue = commandQueue
        self.commandQueue.label = "MeoMeoPlayer Native Metal Visible Reference"
        shaderHash = SHA256.hash(data: Data(NativeMetalBenchmark.shaderSource.utf8)).hexString

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: NativeMetalBenchmark.shaderSource, options: nil)
        } catch {
            throw ReferenceError.runtime("Metal shader compilation failed: \(error.localizedDescription)")
        }
        guard let vertexFunction = library.makeFunction(name: "fullscreenVertex"),
              let fragmentFunction = library.makeFunction(name: "workloadFragment") else {
            throw ReferenceError.runtime("Metal shader library did not contain the reference entry points")
        }

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "MeoMeoPlayer Native Metal Visible Reference Pipeline"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.rasterSampleCount = 1
        pipelineDescriptor.depthAttachmentPixelFormat = .depth32Float
        pipelineDescriptor.stencilAttachmentPixelFormat = .invalid
        pipelineDescriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        } catch {
            throw ReferenceError.runtime("Metal visible render pipeline creation failed: \(error.localizedDescription)")
        }
        self.depthTarget = try NativeMetalBenchmark.makeDepthTexture(
            device: device,
            label: "MeoMeoPlayer Native Metal Visible Reference Depth32Float"
        )
        super.init()
    }

    func run() throws -> VisibleReferenceReport {
        guard Thread.isMainThread else {
            throw ReferenceError.runtime("The visible reference must run its NSWindow and MTKView on the main thread")
        }

        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        try configureWindow()
        application.activate(ignoringOtherApps: true)
        application.run()

        if let finishedReport {
            return finishedReport
        }
        // This is only an emergency path for an external application stop;
        // it reports the observed state rather than manufacturing presentation
        // results.
        finish(status: "stopped_without_timer")
        guard let finishedReport else {
            throw ReferenceError.runtime("Visible reference stopped without producing a report")
        }
        return finishedReport
    }

    private func configureWindow() throws {
        let contentSize = NSSize(width: NativeMetalBenchmark.width, height: NativeMetalBenchmark.height)
        let contentRect = NSRect(origin: .zero, size: contentSize)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Native Metal Performance Reference"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = contentSize
        window.contentMaxSize = contentSize

        let metalView = MTKView(frame: contentRect, device: device)
        metalView.colorPixelFormat = .rgba8Unorm
        metalView.depthStencilPixelFormat = .invalid
        metalView.sampleCount = 1
        metalView.framebufferOnly = true
        metalView.enableSetNeedsDisplay = false
        metalView.autoResizeDrawable = false
        metalView.drawableSize = CGSize(width: NativeMetalBenchmark.width, height: NativeMetalBenchmark.height)
        metalView.preferredFramesPerSecond = max(1, Int(configuration.fps.rounded()))
        metalView.delegate = self
        metalView.isPaused = false

        window.contentView = metalView
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.setContentSize(contentSize)
        observedDrawableWidth = Int(metalView.drawableSize.width)
        observedDrawableHeight = Int(metalView.drawableSize.height)
        self.window = window
        self.metalView = metalView
        // Start a watchdog immediately so an occluded/locked display with no
        // drawable never leaves the standalone app running indefinitely. The
        // timer is reset when the first measured frame begins.
        scheduleStopTimer()
    }

    func draw(in view: MTKView) {
        guard !stopping else { return }
        let currentFrame = frameIndex
        frameIndex &+= 1
        let measured = currentFrame >= UInt32(configuration.warmup)

        guard let drawable = view.currentDrawable,
              let passDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        // MTKView is configured without an owned depth texture so the visible
        // path uses the same fixed 1600x900 depth32Float attachment as the
        // offscreen path. Depth testing remains disabled; this attachment is
        // bound only to include its clear/discard cost in the command buffer.
        let depthAttachment = MTLRenderPassDepthAttachmentDescriptor()
        depthAttachment.texture = depthTarget
        depthAttachment.loadAction = .clear
        depthAttachment.storeAction = .dontCare
        depthAttachment.clearDepth = 1.0
        passDescriptor.depthAttachment = depthAttachment

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return
        }

        if measured, measurementStart == nil {
            measurementStart = MonotonicClock.now()
            scheduleStopTimer()
        }

        encoder.label = "visible reference fullscreen triangle"
        encoder.setRenderPipelineState(pipelineState)
        var uniforms = FragmentUniforms(frameIndex: currentFrame, iterations: UInt32(configuration.iterations))
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FragmentUniforms>.stride, index: 0)
        encoder.setViewport(MTLViewport(
            originX: 0,
            originY: 0,
            width: Double(NativeMetalBenchmark.width),
            height: Double(NativeMetalBenchmark.height),
            znear: 0,
            zfar: 1
        ))

        if measured {
            commandBuffer.addCompletedHandler { [weak self, weak collector] commandBuffer in
                let callbackTime = MonotonicClock.now()
                let gpuStart = commandBuffer.gpuStartTime
                let gpuEnd = commandBuffer.gpuEndTime
                let gpuMilliseconds: Double? = gpuStart > 0 && gpuEnd >= gpuStart
                    ? (gpuEnd - gpuStart) * 1_000.0
                    : nil
                collector?.complete(
                    frameIndex: currentFrame,
                    callbackHostTime: callbackTime,
                    gpuMilliseconds: gpuMilliseconds
                )
                if let self {
                    DispatchQueue.main.async { [weak self] in
                        self?.checkDrainIfNeeded()
                    }
                }
            }
            drawable.addPresentedHandler { [weak collector] drawable in
                collector?.recordPresented(
                    frameIndex: currentFrame,
                    drawableID: UInt64(drawable.drawableID),
                    callbackHostTime: MonotonicClock.now(),
                    presentedTime: drawable.presentedTime
                )
            }
        }

        // Visible timing intentionally ends after commandBuffer.commit(). It
        // does not wait for GPU completion; completion and actual presentation
        // are recorded by their independent callbacks below.
        let startTime = measured ? MonotonicClock.now() : 0
        if measured {
            collector.begin(
                frameIndex: currentFrame,
                phase: Double(currentFrame % 1000) * 0.001,
                startTime: startTime
            )
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
        let endTime = MonotonicClock.now()
        if measured {
            collector.finish(frameIndex: currentFrame, endTime: endTime)
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // autoResizeDrawable is disabled and the window is fixed, but record
        // the actual drawable size if the display system reports a change.
        observedDrawableWidth = Int(size.width.rounded())
        observedDrawableHeight = Int(size.height.rounded())
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        requestStop(reason: "window_closed")
        return false
    }

    private func scheduleStopTimer() {
        stopTimer?.invalidate()
        stopTimer = Timer.scheduledTimer(withTimeInterval: configuration.duration, repeats: false) { [weak self] _ in
            self?.requestStop(reason: "duration_elapsed")
        }
    }

    private func requestStop(reason: String) {
        guard !stopping else { return }
        stopping = true
        stopTimer?.invalidate()
        metalView?.isPaused = true
        drainDeadline = MonotonicClock.now() + Self.drainTimeoutSeconds
        drainNotBefore = MonotonicClock.now() + Self.drainGraceSeconds
        checkDrainIfNeeded()
        if reason == "window_closed" {
            // Keep the reason observable without changing the report schema;
            // the bounded report status records that the run ended externally.
            window?.title = "Native Metal Performance Reference (closing)"
        }
    }

    private func checkDrainIfNeeded() {
        guard stopping, finishedReport == nil else { return }
        let now = MonotonicClock.now()
        let pending = collector.pendingCompletionCount()
        if pending == 0, now >= (drainNotBefore ?? now), now <= (drainDeadline ?? now) {
            finish(status: "completed")
            return
        }
        if now >= (drainDeadline ?? now) {
            finish(status: pending == 0 ? "completed" : "completion_drain_timeout")
            return
        }
        drainTimer?.invalidate()
        drainTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: false) { [weak self] _ in
            self?.checkDrainIfNeeded()
        }
    }

    private func finish(status: String) {
        guard finishedReport == nil else { return }
        stopTimer?.invalidate()
        drainTimer?.invalidate()
        metalView?.isPaused = true
        metalView?.delegate = nil

        let snapshot = collector.snapshot()
        let processInfo = ProcessInfo.processInfo
        let report = makeReport(snapshot: snapshot, status: status, processInfo: processInfo)
        finishedReport = report

        // Only this benchmark-created window is closed. No app-wide window or
        // production application lifecycle is touched.
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
        metalView = nil
        NSApplication.shared.stop(nil)
    }

    private func makeReport(
        snapshot: VisibleCollectorSnapshot,
        status: String,
        processInfo: ProcessInfo
    ) -> VisibleReferenceReport {
        let measuredFrames = snapshot.frames
        let frameIntervals = zip(measuredFrames.dropFirst(), measuredFrames).map { current, previous in
            (current.startTime - previous.startTime) * 1_000.0
        }
        let cpuWall = measuredFrames.compactMap(\.cpuWallMilliseconds)
        let gpu = measuredFrames.map(\.gpuMilliseconds)
        let gpuValues = gpu.compactMap { $0 }
        let measuredDuration: Double
        if let first = measuredFrames.first?.startTime, let last = measuredFrames.last?.startTime {
            measuredDuration = max(0, last - first)
        } else {
            measuredDuration = 0
        }
        let actualEvents = snapshot.presentedEvents.filter { $0.presentedTimeSeconds > 0 }
        let presentedSorted = actualEvents.sorted { $0.presentedTimeSeconds < $1.presentedTimeSeconds }
        let presentedIntervals = zip(presentedSorted.dropFirst(), presentedSorted).map { current, previous in
            (current.presentedTimeSeconds - previous.presentedTimeSeconds) * 1_000.0
        }
        let callbackSorted = snapshot.presentedEvents.sorted { $0.callbackHostTimeSeconds < $1.callbackHostTimeSeconds }
        let callbackIntervals = zip(callbackSorted.dropFirst(), callbackSorted).map { current, previous in
            (current.callbackHostTimeSeconds - previous.callbackHostTimeSeconds) * 1_000.0
        }
        let actualFPS: Double?
        if let first = presentedSorted.first?.presentedTimeSeconds,
           let last = presentedSorted.last?.presentedTimeSeconds,
           presentedSorted.count >= 2,
           last > first {
            actualFPS = Double(presentedSorted.count - 1) / (last - first)
        } else {
            actualFPS = nil
        }

        let screen = window?.screen ?? NSScreen.main
        let backingScaleFactor = window?.backingScaleFactor ?? 0
        let configurationReport = ConfigurationReport(
            iterations: configuration.iterations,
            durationSeconds: configuration.duration,
            measuredDurationSeconds: measuredDuration,
            warmupFrames: configuration.warmup,
            requestedFPS: configuration.fps,
            pacing: "MTKView display-link preferredFramesPerSecond; actual drawable presentedTime is authoritative",
            measuredFrameCount: measuredFrames.count
        )
        let shaderConstants: [String: String] = [
            "uv": "fragmentPosition.xy / float2(1600.0, 900.0)",
            "phase": "float(frameIndex % 1000u) * 0.001",
            "iterations": String(configuration.iterations),
            "multiply": "float3(1.123, 1.456, 1.789)",
            "swizzleMultiply": "float3(0.123, 0.234, 0.345)",
            "offset": "float3(0.01, 0.02, 0.03)",
            "output": "float4(c, 1.0)"
        ]

        let timing = TimingReport(
            cpuWallBoundary: "monotonic timestamp immediately before drawPrimitives through endEncoding, present(drawable), and commit; no waitUntilCompleted",
            gpuTimerBoundary: "MTLCommandBuffer gpuStartTime through gpuEndTime, read in the completion callback; separate from CPU draw-to-commit time",
            frameStartClock: "CLOCK_MONOTONIC_RAW seconds",
            frameIndices: measuredFrames.map(\.frameIndex),
            framePhases: measuredFrames.map(\.phase),
            frameStartTimesSeconds: measuredFrames.map(\.startTime),
            cpuWallMilliseconds: cpuWall,
            gpuCommandBufferMilliseconds: gpu,
            frameIntervalMilliseconds: frameIntervals,
            cpuWallSummary: summarize(cpuWall),
            gpuCommandBufferSummary: summarize(gpuValues),
            frameIntervalSummary: summarize(frameIntervals),
            gpuDurationAvailableCount: gpuValues.count
        )
        let presentation = VisiblePresentationReport(
            drawableWidthPixels: observedDrawableWidth,
            drawableHeightPixels: observedDrawableHeight,
            windowContentWidthPoints: Double(window?.contentView?.bounds.width ?? CGFloat(NativeMetalBenchmark.width)),
            windowContentHeightPoints: Double(window?.contentView?.bounds.height ?? CGFloat(NativeMetalBenchmark.height)),
            backingScaleFactor: backingScaleFactor,
            screenMaximumFramesPerSecond: screen?.maximumFramesPerSecond,
            preferredFramesPerSecond: max(1, Int(configuration.fps.rounded())),
            presentedDrawableEvents: snapshot.presentedEvents,
            presentedTimeIntervalsMilliseconds: presentedIntervals,
            callbackHostIntervalsMilliseconds: callbackIntervals,
            actualPresentedFPS: actualFPS,
            presentationCallbackCount: snapshot.presentedEvents.count,
            nonzeroPresentedTimeCount: actualEvents.count,
            presentationSupport: actualEvents.isEmpty ? "unsupported-no-nonzero-presentedTime-events" : "supported"
        )

        return VisibleReferenceReport(
            schema: "meomeoplayer.performance-reference.native-metal.visible.v1",
            status: status,
            generatedAtUTC: ISO8601DateFormatter.withFractionalSeconds.string(from: Date()),
            implementation: "Standalone plain NSWindow + MTKView visible Metal reference with an RGBA8 color target and depth32Float attachment (clear/discard, depth testing disabled); no host controls, AVFoundation, QEMU, or Android guest runtime",
            configuration: configurationReport,
            device: DeviceReport(
                name: device.name,
                registryID: device.registryID,
                lowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
                thermalState: thermalStateName(processInfo.thermalState),
                thermalStateCode: processInfo.thermalState.rawValue,
                hardwareModel: sysctlString("hw.model"),
                operatingSystem: processInfo.operatingSystemVersionString,
                processArchitecture: "arm64"
            ),
            workload: WorkloadReport(
                renderTargetWidth: NativeMetalBenchmark.width,
                renderTargetHeight: NativeMetalBenchmark.height,
                pixelFormat: "rgba8Unorm",
                sampleCount: 1,
                depthAttachment: "depth32Float",
                fullscreenTriangle: [[-1.0, -1.0], [3.0, -1.0], [-1.0, 3.0]],
                shaderSourceSHA256: shaderHash,
                shaderConstants: shaderConstants,
                attachmentContract: NativeMetalBenchmark.attachmentContract,
                finalFrameIndex: measuredFrames.last?.frameIndex ?? 0,
                finalPhase: measuredFrames.last?.phase ?? 0
            ),
            timing: timing,
            presentation: presentation,
            validation: VisibleValidationReport(
                status: actualEvents.isEmpty ? "no_actual_presented_time" : status,
                shaderLibraryCompiled: true,
                pipelineCreated: true,
                submittedFrameCount: measuredFrames.count,
                completedFrameCount: measuredFrames.filter { $0.completionHostTimeSeconds != nil }.count,
                presentationCallbackCount: snapshot.presentedEvents.count,
                actualPresentedTimeCount: actualEvents.count,
                actualPresentedTimesAvailable: !actualEvents.isEmpty
            ),
            scope: "This is a bounded visible native Metal presentation reference. It includes the fixed depth32Float attachment clear/discard cost and records the Android depth24/unknown-stencil versus Metal depth32Float/no-stencil difference. It is not an AVFoundation, QEMU, Android guest, emulator UI, or online-game equivalence measurement. Presented FPS is reported only when drawable presentedTime callbacks provide nonzero timestamps."
        )
    }
}

private func summarize(_ values: [Double]) -> DistributionSummary? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return DistributionSummary(
        count: sorted.count,
        minimumMilliseconds: sorted[0],
        p50Milliseconds: percentile(sorted, 0.50),
        p95Milliseconds: percentile(sorted, 0.95),
        p99Milliseconds: percentile(sorted, 0.99),
        maximumMilliseconds: sorted[sorted.count - 1],
        meanMilliseconds: sorted.reduce(0, +) / Double(sorted.count)
    )
}

private func percentile(_ sorted: [Double], _ quantile: Double) -> Double {
    guard sorted.count > 1 else { return sorted[0] }
    let position = quantile * Double(sorted.count - 1)
    let lower = Int(position.rounded(.down))
    let upper = Int(position.rounded(.up))
    if lower == upper { return sorted[lower] }
    let fraction = position - Double(lower)
    return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
}

private func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

private func sysctlString(_ name: String) -> String? {
    var length = 0
    guard sysctlbyname(name, nil, &length, nil, 0) == 0, length > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: length)
    guard sysctlbyname(name, &bytes, &length, nil, 0) == 0 else { return nil }
    return String(cString: bytes)
}

private extension SHA256.Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

private extension ISO8601DateFormatter {
    static let withFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

@main
private struct NativeMetalReferenceCLI {
    static func main() {
        do {
            let configuration = try Configuration.parse(arguments: Array(CommandLine.arguments.dropFirst()))
            if configuration.visible {
                let benchmark = try NativeMetalVisibleBenchmark(configuration: configuration)
                let report = try benchmark.run()
                try writeJSON(report: report, to: configuration.outputURL)
                let cpu = report.timing.cpuWallSummary
                let gpu = report.timing.gpuCommandBufferSummary
                print("Native Metal visible reference completed")
                print("  output: \(configuration.outputURL.path)")
                print("  device: \(report.device.name), lowPowerMode=\(report.device.lowPowerModeEnabled), thermal=\(report.device.thermalState)")
                print("  frames: \(report.configuration.measuredFrameCount), iterations=\(report.configuration.iterations), fps=\(report.configuration.requestedFPS)")
                if let cpu {
                    print(String(format: "  CPU draw-to-commit p50/p95/p99: %.3f / %.3f / %.3f ms", cpu.p50Milliseconds, cpu.p95Milliseconds, cpu.p99Milliseconds))
                }
                if let gpu {
                    print(String(format: "  GPU command-buffer p50/p95/p99: %.3f / %.3f / %.3f ms", gpu.p50Milliseconds, gpu.p95Milliseconds, gpu.p99Milliseconds))
                } else {
                    print("  GPU command-buffer timestamps: unavailable")
                }
                if let actualFPS = report.presentation.actualPresentedFPS {
                    print(String(format: "  actual drawable presented FPS: %.3f (%d callbacks)", actualFPS, report.presentation.nonzeroPresentedTimeCount))
                } else {
                    print("  actual drawable presented FPS: unavailable (no nonzero presentedTime callbacks)")
                }
            } else {
                let benchmark = try NativeMetalBenchmark(configuration: configuration)
                let report = try benchmark.run()
                let cpu = report.timing.cpuWallSummary
                let gpu = report.timing.gpuCommandBufferSummary
                print("Native Metal reference completed")
                print("  output: \(configuration.outputURL.path)")
                print("  device: \(report.device.name), lowPowerMode=\(report.device.lowPowerModeEnabled), thermal=\(report.device.thermalState)")
                print("  frames: \(report.configuration.measuredFrameCount), iterations=\(report.configuration.iterations), fps=\(report.configuration.requestedFPS)")
                if let cpu {
                    print(String(format: "  CPU draw-to-completion p50/p95/p99: %.3f / %.3f / %.3f ms", cpu.p50Milliseconds, cpu.p95Milliseconds, cpu.p99Milliseconds))
                }
                if let gpu {
                    print(String(format: "  GPU command-buffer p50/p95/p99: %.3f / %.3f / %.3f ms", gpu.p50Milliseconds, gpu.p95Milliseconds, gpu.p99Milliseconds))
                } else {
                    print("  GPU command-buffer timestamps: unavailable")
                }
                print("  readback: checksum=\(report.readback.sha256), valid=\(report.readback.checksumValid), orientation=\(report.readback.markerOrientationObserved)")
            }
        } catch let error as ReferenceError {
            let stream = error.localizedDescription.hasPrefix("Usage:")
                ? FileHandle.standardOutput
                : FileHandle.standardError
            stream.write(Data((error.localizedDescription + "\n").utf8))
            exit(error.localizedDescription.hasPrefix("Usage:") ? 0 : 2)
        } catch {
            FileHandle.standardError.write(Data(("NativeMetalReference: \(error.localizedDescription)\n").utf8))
            exit(1)
        }
    }
}

private func writeJSON<T: Encodable>(report: T, to url: URL) throws {
    let parent = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(report)
    try data.write(to: url, options: .atomic)
}
