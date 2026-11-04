import Foundation

/// The affine used by the native Metal vertex shader to sample a raw guest
/// texture in logical display order.  The transform changes texture
/// coordinates only; it never rotates or copies the guest pixels on the CPU.
public struct GuestDisplayUVAffine: Equatable, Sendable {
    public let origin: SIMD2<Float>
    public let axisU: SIMD2<Float>
    public let axisV: SIMD2<Float>

    public init(
        origin: SIMD2<Float>,
        axisU: SIMD2<Float>,
        axisV: SIMD2<Float>
    ) {
        self.origin = origin
        self.axisU = axisU
        self.axisV = axisV
    }

    public static let identity = Self(
        origin: SIMD2(0, 0),
        axisU: SIMD2(1, 0),
        axisV: SIMD2(0, 1)
    )

    public init(rotation: GuestDisplayRotation) {
        switch rotation {
        case .r0:
            self = .identity
        case .r90:
            self.init(
                origin: SIMD2(1, 0),
                axisU: SIMD2(0, 1),
                axisV: SIMD2(-1, 0)
            )
        case .r180:
            self.init(
                origin: SIMD2(1, 1),
                axisU: SIMD2(-1, 0),
                axisV: SIMD2(0, -1)
            )
        case .r270:
            self.init(
                origin: SIMD2(0, 1),
                axisU: SIMD2(0, -1),
                axisV: SIMD2(1, 0)
            )
        }
    }

    public func sampleCoordinate(u: Float, v: Float) -> SIMD2<Float> {
        origin + u * axisU + v * axisV
    }
}

/// A validated mapping between the current native frame and the guest's
/// logical display.  The raw dimensions are captured with the orientation
/// event so a stale transform can never silently be used after a resize.
public struct GuestDisplayPresentationTransform: Equatable, Sendable {
    public let generation: UInt64
    public let rotation: GuestDisplayRotation
    public let rawSize: GuestDisplaySize
    public let logicalSize: GuestDisplaySize
    public let uvAffine: GuestDisplayUVAffine

    public init?(rawSize: GuestDisplaySize, state: GuestDisplayOrientationState) {
        guard state.schemaVersion == GuestDisplayOrientationDecoder.schemaVersion,
              state.event != .unavailable,
              state.displayID == 0,
              state.generation > 0,
              let rotation = state.rotation,
              let logicalSize = state.logicalSize,
              rawSize.width > 0,
              rawSize.height > 0,
              rawSize.width <= GuestDisplayOrientationGeometry.maxDimension,
              rawSize.height <= GuestDisplayOrientationGeometry.maxDimension,
              let expectedSize = try? GuestDisplayOrientationGeometry.logicalSize(
                rawWidth: rawSize.width,
                rawHeight: rawSize.height,
                rotation: rotation
              ),
              expectedSize == logicalSize else {
            return nil
        }
        self.generation = state.generation
        self.rotation = rotation
        self.rawSize = rawSize
        self.logicalSize = logicalSize
        self.uvAffine = GuestDisplayUVAffine(rotation: rotation)
    }

    /// Converts a logical guest pixel to the raw physical pixel expected by
    /// the RuntimeBridge input protocol.  Endpoints use `size - 1`, matching
    /// the existing host input convention and keeping the four corners stable.
    public func physicalPixelPoint(x: Int, y: Int) -> (x: Int, y: Int) {
        let logicalX = max(0, min(logicalSize.width - 1, x))
        let logicalY = max(0, min(logicalSize.height - 1, y))
        let u = logicalSize.width > 1
            ? Double(logicalX) / Double(logicalSize.width - 1)
            : 0
        let v = logicalSize.height > 1
            ? Double(logicalY) / Double(logicalSize.height - 1)
            : 0
        guard let point = try? GuestDisplayNormalizedPoint(u: u, v: v) else {
            return (0, 0)
        }
        let physical = (try? GuestDisplayOrientationGeometry.physicalNormalizedPoint(
            fromLogical: point,
            rotation: rotation
        )) ?? point
        return (
            Int((physical.u * Double(max(0, rawSize.width - 1))).rounded()),
            Int((physical.v * Double(max(0, rawSize.height - 1))).rounded())
        )
    }

    public func physicalTouchPoint(_ point: TouchPoint) -> TouchPoint {
        let physical = physicalPixelPoint(x: point.x, y: point.y)
        var mapped = point
        mapped.x = physical.x
        mapped.y = physical.y
        return mapped
    }
}
