import Foundation

/// The rotation reported by the guest display watcher.
///
/// The value is the clockwise quarter-turn applied to the raw physical
/// display image when presenting the guest's logical display.
public enum GuestDisplayRotation: Int, Codable, CaseIterable, Sendable {
    case r0 = 0
    case r90 = 1
    case r180 = 2
    case r270 = 3

    /// The next clockwise quarter-turn used by the player toolbar's rotate
    /// action. Keeping this transition on the typed orientation value avoids
    /// scattering integer modulo arithmetic across host UI code.
    public var nextClockwise: Self {
        switch self {
        case .r0: return .r90
        case .r90: return .r180
        case .r180: return .r270
        case .r270: return .r0
        }
    }
}

/// Selects the display transports that have an authenticated guest orientation
/// contract.  Native IOSurface sessions advertise their surface explicitly;
/// the managed distribution also ships the verified orientation metadata and
/// watcher needed by its legacy-compatible MMAP/gRPC capture path.  An
/// unmanaged legacy session must remain on the identity path because its
/// producer and display bridge have no trusted orientation contract.
public enum GuestDisplayOrientationTransportPolicy {
    public static func requiresWatcher(
        hasNativeSurface: Bool,
        hasVerifiedManagedDistribution: Bool
    ) -> Bool {
        hasNativeSurface || hasVerifiedManagedDistribution
    }
}

/// The kind of state transition carried by a display-watcher event.
public enum GuestDisplayOrientationEvent: String, Codable, Sendable {
    case initial
    /// The guest helper's wire spelling is "changed"; the Swift case remains
    /// singular because it represents the state transition kind.
    case change = "changed"
    case unavailable
}

/// A validated logical display size reported by the guest.
public struct GuestDisplaySize: Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// A normalized point in the logical or physical display coordinate space.
///
/// The public initializer accepts the closed unit square so edge and corner
/// mapping can be tested explicitly. Callers that sample a texture should
/// keep their usual half-open convention for the interior of the image.
public struct GuestDisplayNormalizedPoint: Equatable, Sendable {
    public let u: Double
    public let v: Double

    public init(u: Double, v: Double) throws {
        guard u.isFinite, v.isFinite, (0.0...1.0).contains(u), (0.0...1.0).contains(v) else {
            throw GuestDisplayOrientationError.invalidCoordinate
        }
        self.u = u
        self.v = v
    }
}

/// Pure coordinate and size transformations for a rotated Android display.
///
/// Evidence from the Android runtime shows that a rotation of one produces a
/// raw physical image rotated 90 degrees clockwise relative to logical input.
/// Therefore logical `(u, v)` samples raw `(1-v, u)` for rotation one. These
/// transforms describe coordinate spaces only; they do not claim that an
/// orientation event is atomically paired with any frame pixels.
public enum GuestDisplayOrientationGeometry {
    /// The maximum dimension accepted by the native display configuration.
    /// This bounds the event decoder and prevents unbounded allocations by a
    /// producer that consumes the metadata.
    public static let maxDimension = 8_192

    public static func logicalSize(
        rawWidth: Int,
        rawHeight: Int,
        rotation: GuestDisplayRotation
    ) throws -> GuestDisplaySize {
        guard validDimension(rawWidth), validDimension(rawHeight) else {
            throw GuestDisplayOrientationError.invalidRawDimensions
        }

        switch rotation {
        case .r0, .r180:
            return GuestDisplaySize(width: rawWidth, height: rawHeight)
        case .r90, .r270:
            return GuestDisplaySize(width: rawHeight, height: rawWidth)
        }
    }

    /// Converts logical normalized input/UV coordinates to raw physical
    /// normalized coordinates.
    public static func physicalNormalizedPoint(
        fromLogical point: GuestDisplayNormalizedPoint,
        rotation: GuestDisplayRotation
    ) throws -> GuestDisplayNormalizedPoint {
        switch rotation {
        case .r0:
            return point
        case .r90:
            return try GuestDisplayNormalizedPoint(u: 1.0 - point.v, v: point.u)
        case .r180:
            return try GuestDisplayNormalizedPoint(u: 1.0 - point.u, v: 1.0 - point.v)
        case .r270:
            return try GuestDisplayNormalizedPoint(u: point.v, v: 1.0 - point.u)
        }
    }

    /// Converts raw physical normalized coordinates back to logical
    /// normalized coordinates. This is the inverse of
    /// `physicalNormalizedPoint(fromLogical:rotation:)`.
    public static func logicalNormalizedPoint(
        fromPhysical point: GuestDisplayNormalizedPoint,
        rotation: GuestDisplayRotation
    ) throws -> GuestDisplayNormalizedPoint {
        switch rotation {
        case .r0:
            return point
        case .r90:
            return try GuestDisplayNormalizedPoint(u: point.v, v: 1.0 - point.u)
        case .r180:
            return try GuestDisplayNormalizedPoint(u: 1.0 - point.u, v: 1.0 - point.v)
        case .r270:
            return try GuestDisplayNormalizedPoint(u: 1.0 - point.v, v: point.u)
        }
    }

    private static func validDimension(_ value: Int) -> Bool {
        (1...maxDimension).contains(value)
    }
}

/// Errors raised while decoding or transforming orientation metadata.
public enum GuestDisplayOrientationError: Error, Equatable, LocalizedError, Sendable {
    case emptyLine
    case lineTooLong(maxBytes: Int)
    case lineContainsNewline
    case malformedJSON
    case unknownField(String)
    case missingField(String)
    case malformedField(String)
    case unsupportedSchema(String)
    case unknownEvent(String)
    case invalidGeneration
    case heartbeatBeforeState
    case generationNotMonotonic(previous: UInt64, received: UInt64)
    case firstEventMustBeInitialOrUnavailable
    case initialAfterAvailableState
    case changeWithoutAvailableState
    case invalidDisplayID(Int)
    case invalidRotation(Int)
    case invalidGeometry
    case unavailableMustNotContainGeometry
    case invalidUptime
    case invalidRawDimensions
    case invalidCoordinate

    public var errorDescription: String? {
        switch self {
        case .emptyLine:
            return "The display orientation event is empty."
        case let .lineTooLong(maxBytes):
            return "The display orientation event exceeds the \(maxBytes)-byte limit."
        case .lineContainsNewline:
            return "The display orientation event must contain exactly one NDJSON line."
        case .malformedJSON:
            return "The display orientation event is not valid JSON."
        case let .unknownField(field):
            return "The display orientation event contains an unknown field: \(field)."
        case let .missingField(field):
            return "The display orientation event is missing \(field)."
        case let .malformedField(field):
            return "The display orientation event has an invalid \(field) field."
        case let .unsupportedSchema(version):
            return "The display orientation schema version \(version) is unsupported."
        case let .unknownEvent(event):
            return "The display orientation event type \(event) is unsupported."
        case .invalidGeneration:
            return "The display orientation generation must be greater than zero."
        case .heartbeatBeforeState:
            return "A display orientation heartbeat cannot precede the first state."
        case let .generationNotMonotonic(previous, received):
            return "The display orientation generation must increase (previous \(previous), received \(received))."
        case .firstEventMustBeInitialOrUnavailable:
            return "The first display orientation event must be initial or unavailable."
        case .initialAfterAvailableState:
            return "An initial display orientation event cannot follow an available state."
        case .changeWithoutAvailableState:
            return "A display orientation change requires an available initial state."
        case let .invalidDisplayID(displayID):
            return "Only the main display with ID 0 is supported; received \(displayID)."
        case let .invalidRotation(rotation):
            return "The display rotation \(rotation) is outside the supported range 0...3."
        case .invalidGeometry:
            return "The logical display geometry is outside the supported range."
        case .unavailableMustNotContainGeometry:
            return "An unavailable display event must carry null rotation and geometry."
        case .invalidUptime:
            return "Guest monotonic uptime must be finite and non-negative."
        case .invalidRawDimensions:
            return "The raw display dimensions are outside the supported range."
        case .invalidCoordinate:
            return "Normalized display coordinates must be finite and within 0...1."
        }
    }
}

/// Immutable, validated state for the guest's main logical display.
public struct GuestDisplayOrientationState: Equatable, Sendable {
    public let schemaVersion: Int
    public let event: GuestDisplayOrientationEvent
    /// This generation is scoped to the watcher process that emitted it. It
    /// is not a global counter and must be reset when a new watcher starts.
    public let generation: UInt64
    public let displayID: Int
    public let rotation: GuestDisplayRotation?
    public let logicalSize: GuestDisplaySize?
    public let guestUptimeMilliseconds: Double
    public let unavailabilityReason: String?

    public var isAvailable: Bool {
        logicalSize != nil && rotation != nil
    }

    public var logicalWidth: Int? {
        logicalSize?.width
    }

    public var logicalHeight: Int? {
        logicalSize?.height
    }
}

/// A decoded line from the display watcher. Heartbeats prove that the
/// watcher is still alive but do not describe a new orientation state.
public enum GuestDisplayOrientationStreamEvent: Equatable, Sendable {
    case state(GuestDisplayOrientationState)
    case heartbeat(generation: UInt64, guestUptimeMilliseconds: Double)
}

/// Strict, bounded decoder for one display-watcher NDJSON stream.
///
/// Instantiate one decoder for each watcher process. The decoder deliberately
/// owns its generation fence; no process-global generation state is used.
public struct GuestDisplayOrientationDecoder: Sendable {
    /// The wire schema emitted by the DisplayWatcher guest helper.
    public static let schema = "meomeoplayer.guest-display-orientation.v1"
    public static let schemaVersion = 1
    public static let maxLineBytes = 4_096

    private var lastGeneration: UInt64?
    private var hasAvailableState = false

    public init() {}

    public mutating func decode(line: String) throws -> GuestDisplayOrientationStreamEvent {
        guard !line.isEmpty else {
            throw GuestDisplayOrientationError.emptyLine
        }
        guard !line.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) else {
            throw GuestDisplayOrientationError.lineContainsNewline
        }
        guard line.utf8.count <= Self.maxLineBytes else {
            throw GuestDisplayOrientationError.lineTooLong(maxBytes: Self.maxLineBytes)
        }
        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GuestDisplayOrientationError.emptyLine
        }

        let raw: RawEvent
        do {
            raw = try JSONDecoder().decode(RawEvent.self, from: Data(line.utf8))
        } catch let error as GuestDisplayOrientationError {
            throw error
        } catch {
            throw GuestDisplayOrientationError.malformedJSON
        }

        guard raw.schema == Self.schema else {
            throw GuestDisplayOrientationError.unsupportedSchema(raw.schema)
        }
        guard raw.generation > 0 else {
            throw GuestDisplayOrientationError.invalidGeneration
        }
        guard raw.displayID == 0 else {
            throw GuestDisplayOrientationError.invalidDisplayID(raw.displayID)
        }
        guard raw.guestUptimeMilliseconds.isFinite, raw.guestUptimeMilliseconds >= 0 else {
            throw GuestDisplayOrientationError.invalidUptime
        }

        if raw.event == "heartbeat" {
            guard !raw.hasRotation, !raw.hasLogicalWidth, !raw.hasLogicalHeight, !raw.hasReason else {
                throw GuestDisplayOrientationError.malformedField("heartbeat")
            }
            guard let lastGeneration, raw.generation == lastGeneration else {
                throw GuestDisplayOrientationError.heartbeatBeforeState
            }
            return .heartbeat(
                generation: raw.generation,
                guestUptimeMilliseconds: raw.guestUptimeMilliseconds
            )
        }

        let event: GuestDisplayOrientationEvent
        switch raw.event {
        case "initial":
            event = .initial
        case "changed":
            event = .change
        case "unavailable":
            event = .unavailable
        default:
            throw GuestDisplayOrientationError.unknownEvent(raw.event)
        }

        let rotation: GuestDisplayRotation?
        let logicalSize: GuestDisplaySize?
        switch event {
        case .initial, .change:
            guard raw.hasRotation else {
                throw GuestDisplayOrientationError.missingField("rotation")
            }
            guard raw.hasLogicalWidth else {
                throw GuestDisplayOrientationError.missingField("logical_width")
            }
            guard raw.hasLogicalHeight else {
                throw GuestDisplayOrientationError.missingField("logical_height")
            }
            guard raw.hasReason else {
                throw GuestDisplayOrientationError.missingField("reason")
            }
            guard let rawRotation = raw.rotation,
                  let rawWidth = raw.logicalWidth,
                  let rawHeight = raw.logicalHeight,
                  raw.reason == nil else {
                throw GuestDisplayOrientationError.invalidGeometry
            }
            guard let validatedRotation = GuestDisplayRotation(rawValue: rawRotation) else {
                throw GuestDisplayOrientationError.invalidRotation(rawRotation)
            }
            guard (1...GuestDisplayOrientationGeometry.maxDimension).contains(rawWidth),
                  (1...GuestDisplayOrientationGeometry.maxDimension).contains(rawHeight) else {
                throw GuestDisplayOrientationError.invalidGeometry
            }
            rotation = validatedRotation
            logicalSize = GuestDisplaySize(width: rawWidth, height: rawHeight)
        case .unavailable:
            guard raw.hasRotation else {
                throw GuestDisplayOrientationError.missingField("rotation")
            }
            guard raw.hasLogicalWidth else {
                throw GuestDisplayOrientationError.missingField("logical_width")
            }
            guard raw.hasLogicalHeight else {
                throw GuestDisplayOrientationError.missingField("logical_height")
            }
            guard raw.hasReason else {
                throw GuestDisplayOrientationError.missingField("reason")
            }
            guard raw.rotation == nil, raw.logicalWidth == nil, raw.logicalHeight == nil,
                  let reason = raw.reason, !reason.isEmpty else {
                throw GuestDisplayOrientationError.unavailableMustNotContainGeometry
            }
            rotation = nil
            logicalSize = nil
        }

        if let lastGeneration {
            guard raw.generation > lastGeneration else {
                throw GuestDisplayOrientationError.generationNotMonotonic(
                    previous: lastGeneration,
                    received: raw.generation
                )
            }
        } else if event != .initial && event != .unavailable {
            throw GuestDisplayOrientationError.firstEventMustBeInitialOrUnavailable
        }

        if event == .initial, hasAvailableState {
            throw GuestDisplayOrientationError.initialAfterAvailableState
        }
        if event == .change, !hasAvailableState {
            throw GuestDisplayOrientationError.changeWithoutAvailableState
        }

        let state = GuestDisplayOrientationState(
            schemaVersion: Self.schemaVersion,
            event: event,
            generation: raw.generation,
            displayID: raw.displayID,
            rotation: rotation,
            logicalSize: logicalSize,
            guestUptimeMilliseconds: raw.guestUptimeMilliseconds,
            unavailabilityReason: raw.reason
        )

        // Commit the fence only after every field and transition has passed.
        lastGeneration = raw.generation
        hasAvailableState = state.isAvailable
        return .state(state)
    }

    /// Decodes a line and returns a new orientation state when one is
    /// present. A watcher heartbeat returns nil and does not alter the
    /// orientation generation fence.
    public mutating func decodeState(line: String) throws -> GuestDisplayOrientationState? {
        switch try decode(line: line) {
        case let .state(state):
            return state
        case .heartbeat:
            return nil
        }
    }

    private struct RawEvent: Decodable {
        let schema: String
        let event: String
        let generation: UInt64
        let displayID: Int
        let rotation: Int?
        let logicalWidth: Int?
        let logicalHeight: Int?
        let guestUptimeMilliseconds: Double
        let reason: String?
        let hasRotation: Bool
        let hasLogicalWidth: Bool
        let hasLogicalHeight: Bool
        let hasReason: Bool

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: AnyCodingKey.self)
            let allowedFields: Set<String> = [
                "schema",
                "event",
                "generation",
                "display_id",
                "rotation",
                "logical_width",
                "logical_height",
                "guest_uptime_ms",
                "reason"
            ]
            if let unknownField = container.allKeys.first(where: { !allowedFields.contains($0.stringValue) }) {
                throw GuestDisplayOrientationError.unknownField(unknownField.stringValue)
            }

            schema = try Self.required(String.self, key: "schema", from: container)
            event = try Self.required(String.self, key: "event", from: container)
            generation = try Self.required(UInt64.self, key: "generation", from: container)
            displayID = try Self.required(Int.self, key: "display_id", from: container)
            guestUptimeMilliseconds = try Self.required(Double.self, key: "guest_uptime_ms", from: container)
            let rotationValue = try Self.optionalNullable(Int.self, key: "rotation", from: container)
            let widthValue = try Self.optionalNullable(Int.self, key: "logical_width", from: container)
            let heightValue = try Self.optionalNullable(Int.self, key: "logical_height", from: container)
            let reasonValue = try Self.optionalNullable(String.self, key: "reason", from: container)
            hasRotation = rotationValue.present
            hasLogicalWidth = widthValue.present
            hasLogicalHeight = heightValue.present
            hasReason = reasonValue.present
            rotation = rotationValue.value
            logicalWidth = widthValue.value
            logicalHeight = heightValue.value
            reason = reasonValue.value
        }

        private static func required<T: Decodable>(
            _ type: T.Type,
            key name: String,
            from container: KeyedDecodingContainer<AnyCodingKey>
        ) throws -> T {
            let key = AnyCodingKey(name)
            guard container.contains(key) else {
                throw GuestDisplayOrientationError.missingField(name)
            }
            do {
                return try container.decode(type, forKey: key)
            } catch {
                throw GuestDisplayOrientationError.malformedField(name)
            }
        }

        private static func optionalNullable<T: Decodable>(
            _ type: T.Type,
            key name: String,
            from container: KeyedDecodingContainer<AnyCodingKey>
        ) throws -> (present: Bool, value: T?) {
            let key = AnyCodingKey(name)
            guard container.contains(key) else {
                return (false, nil)
            }
            do {
                if try container.decodeNil(forKey: key) {
                    return (true, nil)
                }
                return (true, try container.decode(type, forKey: key))
            } catch let error as GuestDisplayOrientationError {
                throw error
            } catch {
                throw GuestDisplayOrientationError.malformedField(name)
            }
        }
    }

    private struct AnyCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init(_ string: String) {
            self.stringValue = string
            self.intValue = nil
        }

        init?(stringValue: String) {
            self.init(stringValue)
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }
}
