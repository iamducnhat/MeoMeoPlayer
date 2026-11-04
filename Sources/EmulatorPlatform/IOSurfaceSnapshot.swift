import CoreGraphics
import Darwin
import Foundation
import ImageIO
import IOSurface
import UniformTypeIdentifiers

/// A bounded, one-shot diagnostic snapshot of a guest IOSurface.
///
/// A snapshot is bounded and one-shot.  The preferred live-player path reads
/// the already-owned display frame from `DisplayFrameStore` under a scoped
/// readback pin; this does not create a second Mach client and does not compete
/// with the production frame worker.  The separate authenticated transport
/// overload remains for diagnostics that do not have a cached frame.
public enum IOSurfaceSnapshot {
    public static let rgbaPixelFormat: UInt32 = 0x5247_4241 // 'RGBA'
    public static let bgraPixelFormat: UInt32 = 0x4247_5241 // 'BGRA'

    private static let absoluteMaxWidth = 8_192
    private static let absoluteMaxHeight = 8_192
    // 16M pixels equals 64 MiB of tightly packed RGBA readback, before the
    // Core Graphics and ImageIO working sets are accounted for.
    private static let absoluteMaxPixels = 16 * 1024 * 1024
    private static let absoluteMaxSourceBytes = 128 * 1024 * 1024
    private static let absoluteMaxPNGBytes = 256 * 1024 * 1024
    private static let absoluteMaxTimeoutMilliseconds: UInt32 = 30_000

    public struct Limits: Equatable, Sendable {
        public var maxWidth: Int
        public var maxHeight: Int
        public var maxPixels: Int
        public var maxSourceBytes: Int
        public var maxPNGBytes: Int

        public init(
            maxWidth: Int = 8_192,
            maxHeight: Int = 8_192,
            maxPixels: Int = 16 * 1024 * 1024,
            maxSourceBytes: Int = 128 * 1024 * 1024,
            maxPNGBytes: Int = 256 * 1024 * 1024
        ) {
            self.maxWidth = maxWidth
            self.maxHeight = maxHeight
            self.maxPixels = maxPixels
            self.maxSourceBytes = maxSourceBytes
            self.maxPNGBytes = maxPNGBytes
        }

        public static let `default` = Limits()
    }

    public struct Result: Equatable, Sendable {
        public let serviceName: String
        public let expectedServerPID: Int32
        public let outputURL: URL
        public let width: Int
        public let height: Int
        public let bytesPerRow: Int
        public let pixelFormat: UInt32
        public let sequence: UInt64
        public let generation: UInt64
        public let rgbaBytes: Int
        public let pngBytes: Int

        fileprivate init(
            serviceName: String,
            expectedServerPID: Int32,
            outputURL: URL,
            width: Int,
            height: Int,
            bytesPerRow: Int,
            pixelFormat: UInt32,
            sequence: UInt64,
            generation: UInt64,
            rgbaBytes: Int,
            pngBytes: Int
        ) {
            self.serviceName = serviceName
            self.expectedServerPID = expectedServerPID
            self.outputURL = outputURL
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow
            self.pixelFormat = pixelFormat
            self.sequence = sequence
            self.generation = generation
            self.rgbaBytes = rgbaBytes
            self.pngBytes = pngBytes
        }
    }

    public enum Error: LocalizedError, Sendable, Equatable {
        case invalidOutputPath
        case outputParentMissing
        case outputAlreadyExists
        case outputIsSymbolicLink
        case outputWriteFailed(String)
        case noFrame
        case invalidTimeout
        case invalidLimits
        case invalidDimensions
        case invalidRowStride
        case unsupportedPixelFormat(UInt32)
        case sourceTooLarge
        case lockFailed(Int32)
        case missingBaseAddress
        case imageCreationFailed
        case pngEncodingFailed
        case pngTooLarge

        public var errorDescription: String? {
            switch self {
            case .invalidOutputPath:
                return "The snapshot output must be an absolute local filesystem path."
            case .outputParentMissing:
                return "The snapshot output parent must already exist and be a directory."
            case .outputAlreadyExists:
                return "Refusing to replace an existing snapshot output."
            case .outputIsSymbolicLink:
                return "The snapshot output must not be redirected by a symbolic link."
            case .outputWriteFailed(let message):
                return "The snapshot PNG could not be published: \(message)"
            case .noFrame:
                return "The display service did not provide a frame before the bounded timeout."
            case .invalidTimeout:
                return "The snapshot timeout must be between 1 ms and 30 seconds."
            case .invalidLimits:
                return "The snapshot limits exceed the native diagnostic safety bounds."
            case .invalidDimensions:
                return "The IOSurface dimensions exceed the snapshot bounds."
            case .invalidRowStride:
                return "The IOSurface row stride is smaller than one RGBA pixel row."
            case .unsupportedPixelFormat(let format):
                return String(format: "The IOSurface pixel format 0x%08x is not RGBA or BGRA.", format)
            case .sourceTooLarge:
                return "The IOSurface exceeds the bounded snapshot byte or pixel budget."
            case .lockFailed(let status):
                return "IOSurfaceLock failed with status \(status)."
            case .missingBaseAddress:
                return "The IOSurface did not expose a readable base address."
            case .imageCreationFailed:
                return "The readback could not be represented as a Core Graphics image."
            case .pngEncodingFailed:
                return "ImageIO could not finalize the PNG snapshot."
            case .pngTooLarge:
                return "The encoded PNG exceeds the bounded output byte budget."
            }
        }
    }

    /// Captures exactly one frame through a separate, PID-fenced transport
    /// client and publishes a new PNG without replacing an existing path.
    public static func capture(
        serviceName: String,
        expectedServerPID: Int32,
        outputURL: URL,
        timeoutMilliseconds: UInt32 = 1_000,
        limits: Limits = .default
    ) throws -> Result {
        let output = try validateOutputURL(outputURL)
        try validateLimits(limits)
        guard timeoutMilliseconds > 0,
              timeoutMilliseconds <= absoluteMaxTimeoutMilliseconds else {
            throw Error.invalidTimeout
        }

        // This path is used only when the player has no cached production
        // frame. It creates a separate authenticated client whose own lease
        // is completed after readback; it never borrows or replaces the
        // production Metal lease.
        let transport = try IOSurfaceDisplayTransport(
            serviceName: serviceName,
            expectedServerPID: expectedServerPID
        )
        defer { transport.stop() }

        guard let frame = try requestFrameUntilDeadline(
            timeoutMilliseconds: timeoutMilliseconds,
            request: { requestTimeoutMilliseconds in
                try transport.request(timeoutMilliseconds: requestTimeoutMilliseconds)
            }
        ) else {
            throw Error.noFrame
        }
        // The lease is completed only after readback and ImageIO publication.
        // No production Metal consumer shares this lease.
        defer { frame.complete() }

        let metadata = frame.metadata
        let layout = try validateSurface(
            frame.surface,
            metadata: metadata,
            limits: limits
        )
        let rgba = try copyRGBABytes(
            from: frame.surface,
            layout: layout,
            limits: limits
        )
        let image = try makeImage(width: layout.width, height: layout.height, rgba: rgba)
        let pngBytes = try writePNGCreateOnly(
            image,
            to: output,
            maxBytes: limits.maxPNGBytes
        )
        return Result(
            serviceName: serviceName,
            expectedServerPID: expectedServerPID,
            outputURL: output,
            width: layout.width,
            height: layout.height,
            bytesPerRow: layout.bytesPerRow,
            pixelFormat: layout.pixelFormat,
            sequence: metadata.sequence,
            generation: metadata.generation,
            rgbaBytes: rgba.count,
            pngBytes: pngBytes
        )
    }

    /// Captures a cached production frame without opening a second transport
    /// client.  The frame's readback pin holds the producer lease through the
    /// IOSurfaceLock and byte copy.  The pin is released before Core Graphics
    /// and ImageIO work so the producer slot is not held by PNG encoding.
    ///
    /// This is intentionally a diagnostic/editor operation.  It never enters
    /// the native Metal render loop and never requests a compatibility stream.
    public static func capture(
        frame: IOSurfaceDisplayFrame,
        outputURL: URL,
        limits: Limits = .default
    ) throws -> Result {
        guard let pin = frame.beginReadback() else {
            throw Error.noFrame
        }
        return try capture(
            frame: frame,
            readbackPin: pin,
            outputURL: outputURL,
            limits: limits
        )
    }

    /// Captures a cached production frame with a pin acquired by the caller.
    ///
    /// DisplayBridge acquires this pin synchronously while selecting the
    /// cached frame, before it starts detached readback work. That ordering
    /// closes the replacement/completion race: a frame observed in the store
    /// can never silently turn into a second transport subscriber between
    /// selection and the IOSurface lock. This method owns the supplied pin
    /// for the duration of the bounded copy and releases it before PNG work.
    public static func capture(
        frame: IOSurfaceDisplayFrame,
        readbackPin: IOSurfaceDisplayFrame.ReadbackPin,
        outputURL: URL,
        limits: Limits = .default
    ) throws -> Result {
        var pinReleased = false
        defer {
            if !pinReleased { readbackPin.release() }
        }

        let output = try validateOutputURL(outputURL)
        try validateLimits(limits)

        let metadata = frame.metadata
        let layout = try validateSurface(
            frame.surface,
            metadata: metadata,
            limits: limits
        )
        let rgba = try copyRGBABytes(
            from: frame.surface,
            layout: layout,
            limits: limits
        )
        // The producer lease is no longer needed once the owned bytes exist;
        // release it before Core Graphics/ImageIO encodes the buffer. The
        // defer above still covers validation/readback failures.
        readbackPin.release()
        pinReleased = true

        let image = try makeImage(width: layout.width, height: layout.height, rgba: rgba)
        let pngBytes = try writePNGCreateOnly(
            image,
            to: output,
            maxBytes: limits.maxPNGBytes
        )
        return Result(
            serviceName: "retained-display-frame",
            expectedServerPID: 0,
            outputURL: output,
            width: layout.width,
            height: layout.height,
            bytesPerRow: layout.bytesPerRow,
            pixelFormat: layout.pixelFormat,
            sequence: metadata.sequence,
            generation: metadata.generation,
            rgbaBytes: rgba.count,
            pngBytes: pngBytes
        )
    }

    /// Retries a diagnostic frame request when the producer reports that no
    /// frame is ready yet.  The deadline is measured from monotonic system
    /// uptime, so wall-clock changes cannot extend or shorten the bounded
    /// capture budget.  A short bounded pause prevents an immediately-empty
    /// transport from becoming a busy loop while still allowing a newly
    /// published frame to be observed before the deadline.
    internal static func requestFrameUntilDeadline<Frame>(
        timeoutMilliseconds: UInt32,
        request: (UInt32) throws -> Frame?,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws -> Frame? {
        guard timeoutMilliseconds > 0 else { return nil }

        let deadline = now() + (TimeInterval(timeoutMilliseconds) / 1_000)
        let maximumPause: TimeInterval = 0.010
        while true {
            let remaining = deadline - now()
            guard remaining >= 0.001 else { return nil }

            // Floor the remaining budget.  A request rounded up to the next
            // millisecond could exceed the caller's total deadline.
            let remainingMilliseconds = UInt32(
                min(
                    TimeInterval(timeoutMilliseconds),
                    floor(remaining * 1_000)
                )
            )
            guard remainingMilliseconds > 0 else { return nil }
            if let frame = try request(remainingMilliseconds) {
                return frame
            }

            let afterRequest = deadline - now()
            guard afterRequest >= 0.001 else { return nil }
            sleep(min(maximumPause, afterRequest))
        }
    }

    /// The IOSurface geometry used by the bounded readback.  This is internal
    /// so tests can exercise stride and budget validation without a live Mach
    /// service.
    internal struct SurfaceLayout: Equatable, Sendable {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixelFormat: UInt32
    }

    internal static func validateLayout(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        pixelFormat: UInt32,
        limits: Limits = .default
    ) throws -> SurfaceLayout {
        try validateLimits(limits)
        guard width > 0, height > 0,
              width <= limits.maxWidth, height <= limits.maxHeight else {
            throw Error.invalidDimensions
        }
        guard pixelFormat == rgbaPixelFormat || pixelFormat == bgraPixelFormat else {
            throw Error.unsupportedPixelFormat(pixelFormat)
        }
        let minimumRowBytes: Int
        let pixelCount: Int
        let sourceBytes: Int
        guard !width.multipliedReportingOverflow(by: 4).overflow else {
            throw Error.invalidRowStride
        }
        minimumRowBytes = width * 4
        guard bytesPerRow >= minimumRowBytes else {
            throw Error.invalidRowStride
        }
        guard !width.multipliedReportingOverflow(by: height).overflow else {
            throw Error.sourceTooLarge
        }
        pixelCount = width * height
        guard pixelCount <= limits.maxPixels,
              !bytesPerRow.multipliedReportingOverflow(by: height).overflow else {
            throw Error.sourceTooLarge
        }
        sourceBytes = bytesPerRow * height
        guard sourceBytes <= limits.maxSourceBytes else {
            throw Error.sourceTooLarge
        }
        return SurfaceLayout(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            pixelFormat: pixelFormat
        )
    }

    internal static func validateSurface(
        _ surface: IOSurfaceRef,
        metadata: IOSurfaceDisplayFrameMetadata,
        limits: Limits = .default
    ) throws -> SurfaceLayout {
        let layout = try validateLayout(
            width: IOSurfaceGetWidth(surface),
            height: IOSurfaceGetHeight(surface),
            bytesPerRow: IOSurfaceGetBytesPerRow(surface),
            pixelFormat: IOSurfaceGetPixelFormat(surface),
            limits: limits
        )
        let sourceBytes = layout.bytesPerRow * layout.height
        guard IOSurfaceGetAllocSize(surface) >= sourceBytes else {
            throw Error.sourceTooLarge
        }
        guard layout.width == metadata.width,
              layout.height == metadata.height,
              layout.bytesPerRow == metadata.bytesPerRow,
              layout.pixelFormat == metadata.pixelFormat else {
            throw Error.invalidDimensions
        }
        return layout
    }

    /// Copies a leased IOSurface into tightly packed, opaque RGBA bytes.  The
    /// native guest display config is RGBX (the producer writes alpha=0), so
    /// alpha is intentionally forced to 255 while preserving the source RGB
    /// channels.  The source row stride is read from the surface and never
    /// assumed to equal width*4. BGRA is converted while copying, so the
    /// resulting CGImage has one unambiguous byte order.
    internal static func copyRGBABytes(
        from surface: IOSurfaceRef,
        layout: SurfaceLayout,
        limits: Limits = .default
    ) throws -> Data {
        _ = try validateLayout(
            width: layout.width,
            height: layout.height,
            bytesPerRow: layout.bytesPerRow,
            pixelFormat: layout.pixelFormat,
            limits: limits
        )
        guard IOSurfaceGetWidth(surface) == layout.width,
              IOSurfaceGetHeight(surface) == layout.height,
              IOSurfaceGetBytesPerRow(surface) == layout.bytesPerRow,
              IOSurfaceGetPixelFormat(surface) == layout.pixelFormat else {
            throw Error.invalidDimensions
        }
        guard IOSurfaceGetAllocSize(surface) >= layout.bytesPerRow * layout.height else {
            throw Error.sourceTooLarge
        }
        let tightRowBytes = layout.width * 4
        guard !tightRowBytes.multipliedReportingOverflow(by: layout.height).overflow else {
            throw Error.sourceTooLarge
        }
        var output = Data(count: tightRowBytes * layout.height)
        let lockStatus = IOSurfaceLock(surface, .readOnly, nil)
        guard lockStatus == kIOReturnSuccess else {
            throw Error.lockFailed(lockStatus)
        }
        defer { _ = IOSurfaceUnlock(surface, .readOnly, nil) }
        let baseAddress = IOSurfaceGetBaseAddress(surface)
        guard baseAddress != UnsafeMutableRawPointer(bitPattern: 0) else {
            throw Error.missingBaseAddress
        }

        output.withUnsafeMutableBytes { destination in
            guard let destinationBase = destination.baseAddress else { return }
            let sourceBase = baseAddress.assumingMemoryBound(to: UInt8.self)
            let destinationBytes = destinationBase.assumingMemoryBound(to: UInt8.self)
            for row in 0..<layout.height {
                let sourceRow = sourceBase.advanced(by: row * layout.bytesPerRow)
                let destinationRow = destinationBytes.advanced(by: row * tightRowBytes)
                if layout.pixelFormat == rgbaPixelFormat {
                    memcpy(destinationRow, sourceRow, tightRowBytes)
                    for pixel in 0..<layout.width {
                        destinationRow[pixel * 4 + 3] = 255
                    }
                } else {
                    for pixel in 0..<layout.width {
                        let sourcePixel = sourceRow.advanced(by: pixel * 4)
                        let destinationPixel = destinationRow.advanced(by: pixel * 4)
                        destinationPixel[0] = sourcePixel[2]
                        destinationPixel[1] = sourcePixel[1]
                        destinationPixel[2] = sourcePixel[0]
                        destinationPixel[3] = 255
                    }
                }
            }
        }
        return output
    }

    internal static func makeImage(width: Int, height: Int, rgba: Data) throws -> CGImage {
        guard width > 0, height > 0 else {
            throw Error.imageCreationFailed
        }
        let rowBytesResult = width.multipliedReportingOverflow(by: 4)
        guard !rowBytesResult.overflow else { throw Error.imageCreationFailed }
        let totalBytesResult = rowBytesResult.partialValue.multipliedReportingOverflow(by: height)
        guard !totalBytesResult.overflow,
              totalBytesResult.partialValue == rgba.count else {
            throw Error.imageCreationFailed
        }
        let rowBytes = rowBytesResult.partialValue
        guard let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue
                ),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw Error.imageCreationFailed
        }
        return image
    }

    /// Encodes into a temporary sibling and publishes with `link(2)`.  A
    /// hard-link publish is atomic and fails if the requested destination was
    /// created by another process; no existing user file is replaced.
    internal static func writePNGCreateOnly(
        _ image: CGImage,
        to outputURL: URL,
        maxBytes: Int
    ) throws -> Int {
        let output = try validateOutputURL(outputURL)
        let parent = output.deletingLastPathComponent()
        let manager = FileManager.default
        // mkstemp reserves a unique sibling with O_EXCL before ImageIO opens
        // it.  ImageIO only needs the URL and the explicit UTType, so the
        // temporary name does not need a .png suffix.
        var template = Array(
            parent.appendingPathComponent(".meomeo-surface-XXXXXX").path.utf8
        ).map { CChar(bitPattern: $0) }
        template.append(0)
        let temporaryDescriptor = template.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let baseAddress = buffer.baseAddress else { return -1 }
            return mkstemp(baseAddress)
        }
        guard temporaryDescriptor >= 0 else {
            throw Error.outputWriteFailed(String(cString: strerror(errno)))
        }
        close(temporaryDescriptor)
        let temporaryPath = template.withUnsafeBufferPointer { buffer -> String in
            String(cString: buffer.baseAddress!)
        }
        let temporary = URL(fileURLWithPath: temporaryPath)
        defer { try? manager.removeItem(at: temporary) }

        guard let destination = CGImageDestinationCreateWithURL(
            temporary as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw Error.pngEncodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw Error.pngEncodingFailed
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try manager.attributesOfItem(atPath: temporary.path)
        } catch {
            throw Error.outputWriteFailed(error.localizedDescription)
        }
        guard let size = (attributes[.size] as? NSNumber)?.intValue,
              size >= 0 else {
            throw Error.outputWriteFailed("ImageIO did not report a valid temporary file size")
        }
        guard size <= maxBytes else { throw Error.pngTooLarge }

        let result = link(temporary.path, output.path)
        guard result == 0 else {
            if errno == EEXIST {
                throw Error.outputAlreadyExists
            }
            throw Error.outputWriteFailed(String(cString: strerror(errno)))
        }
        // The temporary path is now an additional hard link to the published
        // inode; remove only that name and leave the caller's output intact.
        try? manager.removeItem(at: temporary)
        return size
    }

    private static func validateOutputURL(_ outputURL: URL) throws -> URL {
        guard outputURL.isFileURL,
              outputURL.host == nil,
              outputURL.path.hasPrefix("/"),
              !outputURL.path.isEmpty else {
            throw Error.invalidOutputPath
        }
        let output = outputURL.standardizedFileURL
        let manager = FileManager.default
        var isDirectory = ObjCBool(false)
        let parent = output.deletingLastPathComponent()
        guard manager.fileExists(atPath: parent.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw Error.outputParentMissing
        }
        if manager.fileExists(atPath: output.path) {
            if (try? manager.attributesOfItem(atPath: output.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
                throw Error.outputIsSymbolicLink
            }
            throw Error.outputAlreadyExists
        }
        // Refuse a redirected parent or destination.  The parent must be
        // present before the command starts; this also prevents an accidental
        // write through a symlinked QA directory.
        guard parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.path,
              !((try? manager.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType) == .typeSymbolicLink) else {
            throw Error.outputIsSymbolicLink
        }
        return output
    }

    private static func validateLimits(_ limits: Limits) throws {
        guard limits.maxWidth > 0,
              limits.maxWidth <= absoluteMaxWidth,
              limits.maxHeight > 0,
              limits.maxHeight <= absoluteMaxHeight,
              limits.maxPixels > 0,
              limits.maxPixels <= absoluteMaxPixels,
              limits.maxSourceBytes > 0,
              limits.maxSourceBytes <= absoluteMaxSourceBytes,
              limits.maxPNGBytes > 0,
              limits.maxPNGBytes <= absoluteMaxPNGBytes else {
            throw Error.invalidLimits
        }
    }
}
