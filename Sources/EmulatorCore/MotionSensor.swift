import Foundation

/// The two motion sensors that the RuntimeBridge exposes as typed values.
/// The unit is part of the sensor kind so callers cannot accidentally send a
/// gyroscope value in acceleration units (or the reverse).
public enum MotionSensorKind: String, Codable, CaseIterable, Hashable, Sendable {
    case acceleration
    case gyroscope

    public var unit: MotionSensorUnit {
        switch self {
        case .acceleration:
            return .metersPerSecondSquared
        case .gyroscope:
            return .radiansPerSecond
        }
    }

    public var maximumAbsoluteComponent: Double {
        switch self {
        case .acceleration:
            return MotionSensorLimits.maximumAccelerationMetersPerSecondSquared
        case .gyroscope:
            return MotionSensorLimits.maximumGyroscopeRadiansPerSecond
        }
    }
}

/// Physical units used by the emulator SensorValue proto.
public enum MotionSensorUnit: String, Codable, Hashable, Sendable {
    case metersPerSecondSquared = "m/s²"
    case radiansPerSecond = "rad/s"
}

/// Bounds shared by the host API and the finite RuntimeBridge command.
///
/// The proto carries only three float values; it has no rate or duration
/// fields. Rate and pulse duration therefore belong to the host's bounded
/// manual-pulse command, while the vector bounds apply to every set/get
/// value. A 20 g acceleration limit and a 2,000 degree/s angular-rate limit
/// leave room for device-like values while rejecting malformed or runaway
/// commands before they reach gRPC.
public enum MotionSensorLimits {
    public static let minimumRateHz = 1.0
    public static let maximumRateHz = 120.0
    public static let minimumPulseDurationMilliseconds = 1
    public static let maximumPulseDurationMilliseconds = 500
    public static let maximumAccelerationMetersPerSecondSquared = 196.2
    public static let maximumGyroscopeRadiansPerSecond = 34.90658503988659

    public static func maximumAbsoluteComponent(for sensor: MotionSensorKind) -> Double {
        sensor.maximumAbsoluteComponent
    }
}

/// A finite three-axis sensor vector. The vector itself is unit-agnostic;
/// `MotionSensorReading` attaches the explicit m/s² or rad/s unit.
public struct MotionSensorVector: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let z: Double

    public init(x: Double, y: Double, z: Double) throws {
        try Self.validateFinite(x: x, y: y, z: z)
        self.x = x
        self.y = y
        self.z = z
    }

    public var components: [Double] { [x, y, z] }

    public static let zero = try! MotionSensorVector(x: 0, y: 0, z: 0)

    fileprivate static func validateFinite(x: Double, y: Double, z: Double) throws {
        for (name, value) in [("x", x), ("y", y), ("z", z)] {
            guard value.isFinite else {
                throw MotionSensorError.nonFiniteVector(component: name, value: value)
            }
        }
    }
}

/// A bounded host-side sensor rate for the finite manual shake pulse.
public struct MotionSensorRate: Codable, Equatable, Hashable, Sendable {
    public let hz: Double

    public init(hz: Double) throws {
        guard hz.isFinite,
              hz >= MotionSensorLimits.minimumRateHz,
              hz <= MotionSensorLimits.maximumRateHz else {
            throw MotionSensorError.invalidRate(hz)
        }
        self.hz = hz
    }
}

/// A validated acceleration or gyroscope sample. The unit is derived from
/// `sensor` and is deliberately exposed to make serialization and diagnostics
/// explicit at the API boundary.
public struct MotionSensorReading: Codable, Equatable, Hashable, Sendable {
    public let sensor: MotionSensorKind
    public let vector: MotionSensorVector

    public var unit: MotionSensorUnit { sensor.unit }

    public init(sensor: MotionSensorKind, vector: MotionSensorVector) throws {
        self.sensor = sensor
        self.vector = vector
        try validate()
    }

    public init(sensor: MotionSensorKind, x: Double, y: Double, z: Double) throws {
        try self.init(sensor: sensor, vector: MotionSensorVector(x: x, y: y, z: z))
    }

    public func validate() throws {
        let maximum = sensor.maximumAbsoluteComponent
        for (name, value) in [("x", vector.x), ("y", vector.y), ("z", vector.z)] {
            guard value.isFinite else {
                throw MotionSensorError.nonFiniteVector(component: name, value: value)
            }
            guard abs(value) <= maximum else {
                throw MotionSensorError.componentOutOfRange(
                    sensor: sensor,
                    component: name,
                    value: value,
                    maximum: maximum
                )
            }
        }
    }

    public static func zero(for sensor: MotionSensorKind) -> MotionSensorReading {
        // The zero vector is within the fixed per-sensor bounds by definition.
        try! MotionSensorReading(sensor: sensor, vector: .zero)
    }
}

/// A finite, bounded acceleration pulse. RuntimeBridge reads the actual
/// acceleration value first, emits a finite number of setSensor RPCs at
/// `rate`, then restores that captured value. Zero acceleration is free-fall,
/// so it is never presented as the normal post-shake baseline.
public struct MotionSensorShakePulse: Codable, Equatable, Hashable, Sendable {
    public let amplitude: MotionSensorVector
    public let durationMilliseconds: Int
    public let rate: MotionSensorRate

    public var rateHz: Double { rate.hz }

    public init(
        amplitude: MotionSensorVector,
        durationMilliseconds: Int = 120,
        rateHz: Double = 60
    ) throws {
        guard (MotionSensorLimits.minimumPulseDurationMilliseconds...MotionSensorLimits.maximumPulseDurationMilliseconds)
            .contains(durationMilliseconds) else {
            throw MotionSensorError.invalidPulseDuration(durationMilliseconds)
        }
        _ = try MotionSensorReading(sensor: .acceleration, vector: amplitude)
        self.amplitude = amplitude
        self.durationMilliseconds = durationMilliseconds
        self.rate = try MotionSensorRate(hz: rateHz)
    }

    public var reading: MotionSensorReading {
        try! MotionSensorReading(sensor: .acceleration, vector: amplitude)
    }
}

public enum MotionSensorOperation: String, Codable, Hashable, Sendable {
    case set
    case get
    case shake
}

public enum MotionSensorResponseStatus: String, Codable, Hashable, Sendable {
    case ok
    case cancelled
    case error
}

/// One actual RuntimeBridge response. `error` is represented as a typed
/// service failure in the response rather than being confused with local
/// command enqueue success.
public struct MotionSensorBridgeResponse: Codable, Equatable, Hashable, Sendable {
    public let requestID: String
    public let operation: MotionSensorOperation
    public let sensor: MotionSensorKind
    public let status: MotionSensorResponseStatus
    public let reading: MotionSensorReading?
    public let rpcCode: String?
    public let message: String?

    public init(
        requestID: String,
        operation: MotionSensorOperation,
        sensor: MotionSensorKind,
        status: MotionSensorResponseStatus,
        reading: MotionSensorReading? = nil,
        rpcCode: String? = nil,
        message: String? = nil
    ) {
        self.requestID = requestID
        self.operation = operation
        self.sensor = sensor
        self.status = status
        self.reading = reading
        self.rpcCode = rpcCode
        self.message = message
    }

    public var unit: MotionSensorUnit { sensor.unit }
    public var succeeded: Bool { status == .ok }
}

public enum MotionSensorError: LocalizedError, Equatable, Sendable {
    case nonFiniteVector(component: String, value: Double)
    case componentOutOfRange(sensor: MotionSensorKind, component: String, value: Double, maximum: Double)
    case invalidRate(Double)
    case invalidPulseDuration(Int)
    case malformedResponse(String)
    case serviceFailure(code: String, message: String)
    case notConnected
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .nonFiniteVector(let component, _):
            return "Motion sensor \(component) must be finite."
        case .componentOutOfRange(let sensor, let component, let value, let maximum):
            return "\(sensor.rawValue) \(component)=\(value) exceeds the bound ±\(maximum)."
        case .invalidRate(let rate):
            return "Motion sensor rate \(rate) Hz is outside the allowed 1–120 Hz range."
        case .invalidPulseDuration(let duration):
            return "Motion sensor pulse duration \(duration) ms is outside the allowed 1–500 ms range."
        case .malformedResponse(let message):
            return "Malformed motion sensor response: \(message)"
        case .serviceFailure(let code, let message):
            return "Motion sensor service failed (\(code)): \(message)"
        case .notConnected:
            return "The Android motion sensor bridge is not connected."
        case .cancelled:
            return "The motion sensor command was cancelled."
        }
    }
}

// Short aliases keep the public API readable for callers that describe the
// values as vectors or samples while retaining one validation implementation.
public typealias MotionSensorVector3 = MotionSensorVector
public typealias MotionSensorSample = MotionSensorReading
public typealias MotionSensorValue = MotionSensorReading
public typealias AccelerationVector = MotionSensorVector
public typealias GyroscopeVector = MotionSensorVector
