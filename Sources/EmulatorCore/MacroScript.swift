import Foundation

/// A display-independent point used by macros. Coordinates are normalized to
/// the emulator's current display, so a script survives a window resize or a
/// change from one supported device profile to another.
public struct MacroPoint: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite, (0.0...1.0).contains(x), (0.0...1.0).contains(y) else {
            throw MacroScriptError.invalidValue(
                line: nil,
                column: nil,
                field: "coordinates",
                message: "coordinates must be finite values between 0 and 1"
            )
        }
        self.x = x
        self.y = y
    }

    public static let center = try! MacroPoint(x: 0.5, y: 0.5)
}

/// The intentionally small command vocabulary exposed to the emulator. It
/// maps directly to authenticated emulator input operations; it is not an
/// AppleScript interpreter and never evaluates host code.
public enum MacroCommand: Codable, Equatable, Sendable {
    case tap(at: MacroPoint)
    case swipe(from: MacroPoint, to: MacroPoint, duration: TimeInterval)
    case touch(id: Int, at: MacroPoint, pressure: Double)
    case scroll(at: MacroPoint, deltaX: Double, deltaY: Double)
    case key(String)
    case keyDown(String)
    case keyUp(String)
    case type(String)
    case wait(TimeInterval)
    case launch(String)
    case hold(key: String, duration: TimeInterval)
    case repeatCommands(count: Int, commands: [MacroCommand])

    private enum CodingKeys: String, CodingKey {
        case kind, point, from, to, duration, value, packageID, key, count, commands
    }

    private enum Kind: String, Codable {
        case tap, swipe, touch, scroll, key, keyDown, keyUp, type, wait, launch, hold, repeatCommands
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .tap(let point):
            try container.encode(Kind.tap, forKey: .kind)
            try container.encode(point, forKey: .point)
        case .swipe(let from, let to, let duration):
            try container.encode(Kind.swipe, forKey: .kind)
            try container.encode(from, forKey: .from)
            try container.encode(to, forKey: .to)
            try container.encode(duration, forKey: .duration)
        case .touch(let id, let point, let pressure):
            try container.encode(Kind.touch, forKey: .kind)
            try container.encode(id, forKey: .value)
            try container.encode(point, forKey: .point)
            try container.encode(pressure, forKey: .duration)
        case .scroll(let point, let deltaX, let deltaY):
            try container.encode(Kind.scroll, forKey: .kind)
            try container.encode(point, forKey: .point)
            try container.encode(deltaX, forKey: .from)
            try container.encode(deltaY, forKey: .to)
        case .key(let value):
            try container.encode(Kind.key, forKey: .kind)
            try container.encode(value, forKey: .value)
        case .keyDown(let value):
            try container.encode(Kind.keyDown, forKey: .kind)
            try container.encode(value, forKey: .value)
        case .keyUp(let value):
            try container.encode(Kind.keyUp, forKey: .kind)
            try container.encode(value, forKey: .value)
        case .type(let value):
            try container.encode(Kind.type, forKey: .kind)
            try container.encode(value, forKey: .value)
        case .wait(let duration):
            try container.encode(Kind.wait, forKey: .kind)
            try container.encode(duration, forKey: .duration)
        case .launch(let packageID):
            try container.encode(Kind.launch, forKey: .kind)
            try container.encode(packageID, forKey: .packageID)
        case .hold(let key, let duration):
            try container.encode(Kind.hold, forKey: .kind)
            try container.encode(key, forKey: .key)
            try container.encode(duration, forKey: .duration)
        case .repeatCommands(let count, let commands):
            try container.encode(Kind.repeatCommands, forKey: .kind)
            try container.encode(count, forKey: .count)
            try container.encode(commands, forKey: .commands)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .tap:
            self = .tap(at: try container.decode(MacroPoint.self, forKey: .point))
        case .swipe:
            self = .swipe(
                from: try container.decode(MacroPoint.self, forKey: .from),
                to: try container.decode(MacroPoint.self, forKey: .to),
                duration: try container.decode(TimeInterval.self, forKey: .duration)
            )
        case .touch:
            self = .touch(
                id: try container.decode(Int.self, forKey: .value),
                at: try container.decode(MacroPoint.self, forKey: .point),
                pressure: try container.decode(Double.self, forKey: .duration)
            )
        case .scroll:
            self = .scroll(
                at: try container.decode(MacroPoint.self, forKey: .point),
                deltaX: try container.decode(Double.self, forKey: .from),
                deltaY: try container.decode(Double.self, forKey: .to)
            )
        case .key:
            self = .key(try container.decode(String.self, forKey: .value))
        case .keyDown:
            self = .keyDown(try container.decode(String.self, forKey: .value))
        case .keyUp:
            self = .keyUp(try container.decode(String.self, forKey: .value))
        case .type:
            self = .type(try container.decode(String.self, forKey: .value))
        case .wait:
            self = .wait(try container.decode(TimeInterval.self, forKey: .duration))
        case .launch:
            self = .launch(try container.decode(String.self, forKey: .packageID))
        case .hold:
            self = .hold(
                key: try container.decode(String.self, forKey: .key),
                duration: try container.decode(TimeInterval.self, forKey: .duration)
            )
        case .repeatCommands:
            self = .repeatCommands(
                count: try container.decode(Int.self, forKey: .count),
                commands: try container.decode([MacroCommand].self, forKey: .commands)
            )
        }
    }
}

public struct MacroLimits: Equatable, Sendable {
    public var maximumRepeatCount: Int
    public var maximumExpandedCommands: Int
    public var maximumDuration: TimeInterval
    public var maximumNestingDepth: Int
    public var maximumTextLength: Int

    public init(
        maximumRepeatCount: Int = 1_000,
        maximumExpandedCommands: Int = 10_000,
        maximumDuration: TimeInterval = 3_600,
        maximumNestingDepth: Int = 32,
        maximumTextLength: Int = 1_048_576
    ) {
        self.maximumRepeatCount = maximumRepeatCount
        self.maximumExpandedCommands = maximumExpandedCommands
        self.maximumDuration = maximumDuration
        self.maximumNestingDepth = maximumNestingDepth
        self.maximumTextLength = maximumTextLength
    }

    public static let `default` = MacroLimits()
}

public enum MacroScriptError: LocalizedError, Equatable, Sendable {
    case emptySource
    case invalidSyntax(line: Int?, column: Int?, message: String)
    case invalidValue(line: Int?, column: Int?, field: String, message: String)
    case resourceLimit(message: String)
    case cancelled
    case staleSession
    case executionFailed(message: String)

    public var errorDescription: String? {
        switch self {
        case .emptySource:
            return "The macro is empty."
        case .invalidSyntax(let line, let column, let message):
            return Self.location(line: line, column: column, message: message)
        case .invalidValue(let line, let column, let field, let message):
            return Self.location(line: line, column: column, message: "Invalid \(field): \(message)")
        case .resourceLimit(let message):
            return "Macro limit exceeded: \(message)"
        case .cancelled:
            return "Macro playback was cancelled."
        case .staleSession:
            return "Macro playback stopped because the emulator session changed."
        case .executionFailed(let message):
            return "Macro playback failed: \(message)"
        }
    }

    private static func location(line: Int?, column: Int?, message: String) -> String {
        switch (line, column) {
        case let (.some(line), .some(column)):
            return "Line \(line), column \(column): \(message)"
        case let (.some(line), nil):
            return "Line \(line): \(message)"
        default:
            return message
        }
    }
}

/// A parsed script retains its original source for persistence and editing.
/// `application` is populated when the optional AppleScript-like wrapper is
/// used:
///
///     tell application "com.example.game"
///       tap at 0.5, 0.5
///     end tell
public struct MacroScript: Codable, Equatable, Sendable {
    public let source: String
    public let application: String?
    public let commands: [MacroCommand]

    public init(source: String, application: String? = nil, commands: [MacroCommand]) throws {
        let validated = try MacroScriptValidator.validate(commands: commands, limits: .default)
        guard validated > 0 else { throw MacroScriptError.emptySource }
        self.source = source
        self.application = application
        self.commands = commands
    }

    public static func parse(_ source: String, limits: MacroLimits = .default) throws -> MacroScript {
        let parser = MacroParser(source: source, limits: limits)
        return try parser.parse()
    }

    /// Re-validates a decoded/persisted AST before it is played.
    public func validated(limits: MacroLimits = .default) throws -> MacroScript {
        _ = try MacroScriptValidator.validate(commands: commands, limits: limits)
        return self
    }
}

public struct MacroSessionFence: Equatable, Sendable, Codable {
    public let id: UUID
    public init(id: UUID = UUID()) { self.id = id }
}

/// The narrow bridge between the safe DSL and a concrete emulator session.
/// Implementations should reject commands when their runtime epoch no longer
/// matches the supplied fence. There is deliberately no shell/AppleScript
/// escape hatch in this protocol.
public protocol MacroExecutionSink: Sendable {
    func isSessionValid(_ fence: MacroSessionFence) async -> Bool
    func tap(at point: MacroPoint) async throws
    func swipe(from: MacroPoint, to: MacroPoint, duration: TimeInterval) async throws
    func touch(id: Int, at point: MacroPoint, pressure: Double) async throws
    func scroll(at point: MacroPoint, deltaX: Double, deltaY: Double) async throws
    func key(_ key: String) async throws
    func keyDown(_ key: String) async throws
    func keyUp(_ key: String) async throws
    func type(_ text: String) async throws
    func launch(_ packageID: String) async throws
    func hold(key: String, duration: TimeInterval) async throws
}

public extension MacroExecutionSink {
    func isSessionValid(_ fence: MacroSessionFence) async -> Bool { true }
    func touch(id: Int, at point: MacroPoint, pressure: Double) async throws {
        if pressure > 0 { try await tap(at: point) }
    }
    func scroll(at point: MacroPoint, deltaX: Double, deltaY: Double) async throws {}
    func keyDown(_ key: String) async throws { try await self.key(key) }
    func keyUp(_ key: String) async throws {}
}

public protocol MacroClock: Sendable {
    func sleep(for duration: TimeInterval) async throws
}

public struct ContinuousMacroClock: MacroClock {
    public init() {}

    public func sleep(for duration: TimeInterval) async throws {
        guard duration > 0 else { return }
        let nanoseconds = UInt64(min(duration, 3_600) * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

public struct MacroPlaybackResult: Equatable, Sendable {
    public let commandsExecuted: Int
    public let waitsElapsed: TimeInterval

    public init(commandsExecuted: Int, waitsElapsed: TimeInterval) {
        self.commandsExecuted = commandsExecuted
        self.waitsElapsed = waitsElapsed
    }
}

/// Actor-isolated playback state gives the UI a cheap, race-free cancel
/// operation. A new playback invalidates the previous generation as well.
public actor MacroPlaybackController {
    private let sink: any MacroExecutionSink
    private let clock: any MacroClock
    private let limits: MacroLimits
    private var generation: UInt64 = 0
    private var cancelled = false

    public init(
        sink: any MacroExecutionSink,
        clock: any MacroClock = ContinuousMacroClock(),
        limits: MacroLimits = .default
    ) {
        self.sink = sink
        self.clock = clock
        self.limits = limits
    }

    public func cancel() {
        generation &+= 1
        cancelled = true
    }

    public func play(_ script: MacroScript, session: MacroSessionFence) async throws -> MacroPlaybackResult {
        let validated = try script.validated(limits: limits)
        generation &+= 1
        let runGeneration = generation
        cancelled = false
        var state = PlaybackState()
        do {
            try await execute(
                commands: validated.commands,
                session: session,
                runGeneration: runGeneration,
                state: &state,
                depth: 0
            )
        } catch is CancellationError {
            throw MacroScriptError.cancelled
        }
        return MacroPlaybackResult(commandsExecuted: state.commands, waitsElapsed: state.waits)
    }

    private struct PlaybackState {
        var commands = 0
        var waits: TimeInterval = 0
    }

    private func execute(
        commands: [MacroCommand],
        session: MacroSessionFence,
        runGeneration: UInt64,
        state: inout PlaybackState,
        depth: Int
    ) async throws {
        guard depth <= limits.maximumNestingDepth else {
            throw MacroScriptError.resourceLimit(message: "maximum nesting depth is \(limits.maximumNestingDepth)")
        }
        for command in commands {
            try check(runGeneration: runGeneration)
            guard await sink.isSessionValid(session) else { throw MacroScriptError.staleSession }
            switch command {
            case .tap(let point):
                try await sink.tap(at: point)
                state.commands += 1
            case .swipe(let from, let to, let duration):
                try await sink.swipe(from: from, to: to, duration: duration)
                state.commands += 1
            case .touch(let id, let point, let pressure):
                try await sink.touch(id: id, at: point, pressure: pressure)
                state.commands += 1
            case .scroll(let point, let deltaX, let deltaY):
                try await sink.scroll(at: point, deltaX: deltaX, deltaY: deltaY)
                state.commands += 1
            case .key(let key):
                try await sink.key(key)
                state.commands += 1
            case .keyDown(let key):
                try await sink.keyDown(key)
                state.commands += 1
            case .keyUp(let key):
                try await sink.keyUp(key)
                state.commands += 1
            case .type(let text):
                try await sink.type(text)
                state.commands += 1
            case .wait(let duration):
                try await clock.sleep(for: duration)
                state.waits += duration
                state.commands += 1
            case .launch(let packageID):
                try await sink.launch(packageID)
                state.commands += 1
            case .hold(let key, let duration):
                try await sink.hold(key: key, duration: duration)
                state.commands += 1
            case .repeatCommands(let count, let nested):
                for _ in 0..<count {
                    try await execute(
                        commands: nested,
                        session: session,
                        runGeneration: runGeneration,
                        state: &state,
                        depth: depth + 1
                    )
                }
            }
        }
    }

    private func check(runGeneration: UInt64) throws {
        if cancelled || generation != runGeneration || Task.isCancelled {
            throw MacroScriptError.cancelled
        }
    }
}

public enum MacroEvent: Equatable, Sendable {
    case tap(MacroPoint)
    case swipe(from: MacroPoint, to: MacroPoint, duration: TimeInterval)
    case touch(id: Int, at: MacroPoint, pressure: Double)
    case scroll(at: MacroPoint, deltaX: Double, deltaY: Double)
    case key(String)
    case keyDown(String)
    case keyUp(String)
    case type(String)
    case wait(TimeInterval)
    case launch(String)
    case hold(key: String, duration: TimeInterval)
}

/// Converts low-level recorded input events into editable, persisted DSL.
/// Events are intentionally kept in order; compression into repeats can be a
/// later editor feature and should never change recorded timing by accident.
public enum MacroRecorder {
    public static func script(
        from events: [MacroEvent],
        application: String? = nil,
        limits: MacroLimits = .default
    ) throws -> MacroScript {
        let commands = events.map { event -> MacroCommand in
            switch event {
            case .tap(let point): return .tap(at: point)
            case .swipe(let from, let to, let duration): return .swipe(from: from, to: to, duration: duration)
            case .touch(let id, let point, let pressure): return .touch(id: id, at: point, pressure: pressure)
            case .scroll(let point, let deltaX, let deltaY): return .scroll(at: point, deltaX: deltaX, deltaY: deltaY)
            case .key(let value): return .key(value)
            case .keyDown(let value): return .keyDown(value)
            case .keyUp(let value): return .keyUp(value)
            case .type(let value): return .type(value)
            case .wait(let duration): return .wait(duration)
            case .launch(let packageID): return .launch(packageID)
            case .hold(let key, let duration): return .hold(key: key, duration: duration)
            }
        }
        let source = source(for: commands, application: application)
        _ = try MacroScriptValidator.validate(commands: commands, limits: limits)
        return try MacroScript(source: source, application: application, commands: commands)
    }

    public static func source(for events: [MacroEvent], application: String? = nil) -> String {
        let commands = events.map { event -> MacroCommand in
            switch event {
            case .tap(let point): return .tap(at: point)
            case .swipe(let from, let to, let duration): return .swipe(from: from, to: to, duration: duration)
            case .touch(let id, let point, let pressure): return .touch(id: id, at: point, pressure: pressure)
            case .scroll(let point, let deltaX, let deltaY): return .scroll(at: point, deltaX: deltaX, deltaY: deltaY)
            case .key(let value): return .key(value)
            case .keyDown(let value): return .keyDown(value)
            case .keyUp(let value): return .keyUp(value)
            case .type(let value): return .type(value)
            case .wait(let duration): return .wait(duration)
            case .launch(let packageID): return .launch(packageID)
            case .hold(let key, let duration): return .hold(key: key, duration: duration)
            }
        }
        return source(for: commands, application: application)
    }

    public static func source(for commands: [MacroCommand], application: String? = nil) -> String {
        var lines: [String] = []
        let indentation = application == nil ? "" : "  "
        if let application {
            lines.append("tell application \"\(escape(application))\"")
        }
        append(commands: commands, to: &lines, indentation: indentation)
        if application != nil { lines.append("end tell") }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    private static func append(commands: [MacroCommand], to lines: inout [String], indentation: String) {
        for command in commands {
            switch command {
            case .tap(let point):
                lines.append("\(indentation)tap at \(number(point.x)), \(number(point.y))")
            case .swipe(let from, let to, let duration):
                lines.append("\(indentation)swipe from \(number(from.x)), \(number(from.y)) to \(number(to.x)), \(number(to.y)) duration \(number(duration)) seconds")
            case .touch(let id, let point, let pressure):
                lines.append("\(indentation)touch \(id) at \(number(point.x)), \(number(point.y)) pressure \(number(pressure))")
            case .scroll(let point, let deltaX, let deltaY):
                lines.append("\(indentation)scroll at \(number(point.x)), \(number(point.y)) by \(number(deltaX)), \(number(deltaY))")
            case .key(let value):
                lines.append("\(indentation)key \"\(escape(value))\"")
            case .keyDown(let value):
                lines.append("\(indentation)key \"\(escape(value))\" down")
            case .keyUp(let value):
                lines.append("\(indentation)key \"\(escape(value))\" up")
            case .type(let value):
                lines.append("\(indentation)type \"\(escape(value))\"")
            case .wait(let duration):
                lines.append("\(indentation)wait \(number(duration)) seconds")
            case .launch(let packageID):
                lines.append("\(indentation)launch \"\(escape(packageID))\"")
            case .hold(let key, let duration):
                lines.append("\(indentation)hold \"\(escape(key))\" for \(number(duration)) seconds")
            case .repeatCommands(let count, let nested):
                lines.append("\(indentation)repeat \(count) times")
                append(commands: nested, to: &lines, indentation: indentation + "  ")
                lines.append("\(indentation)end repeat")
            }
        }
    }

    private static func number(_ value: Double) -> String {
        var text = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.last == "0" { text.removeLast() }
            if text.last == "." { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }

    private static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}

private enum MacroScriptValidator {
    static func validate(commands: [MacroCommand], limits: MacroLimits) throws -> Int {
        guard limits.maximumRepeatCount > 0, limits.maximumExpandedCommands > 0,
              limits.maximumDuration.isFinite, limits.maximumDuration >= 0,
              limits.maximumNestingDepth >= 0, limits.maximumTextLength >= 0 else {
            throw MacroScriptError.resourceLimit(message: "limits must be positive and finite")
        }
        return try validate(commands: commands, limits: limits, depth: 0)
    }

    private static func validate(commands: [MacroCommand], limits: MacroLimits, depth: Int) throws -> Int {
        guard depth <= limits.maximumNestingDepth else {
            throw MacroScriptError.resourceLimit(message: "maximum nesting depth is \(limits.maximumNestingDepth)")
        }
        var expanded = 0
        for command in commands {
            let cost: Int
            switch command {
            case .tap(let point):
                try validate(point: point)
                cost = 1
            case .swipe(let from, let to, let duration):
                try validate(point: from); try validate(point: to)
                try validate(duration: duration, field: "swipe duration", limits: limits)
                cost = 1
            case .touch(let id, let point, let pressure):
                guard (0...1_024).contains(id) else {
                    throw MacroScriptError.invalidValue(line: nil, column: nil, field: "touch ID", message: "must be between 0 and 1024")
                }
                try validate(point: point)
                guard pressure.isFinite, (0...1).contains(pressure) else {
                    throw MacroScriptError.invalidValue(line: nil, column: nil, field: "touch pressure", message: "must be finite and between 0 and 1")
                }
                cost = 1
            case .scroll(let point, let deltaX, let deltaY):
                try validate(point: point)
                guard deltaX.isFinite, deltaY.isFinite, abs(deltaX) <= 2_048, abs(deltaY) <= 2_048 else {
                    throw MacroScriptError.invalidValue(line: nil, column: nil, field: "scroll delta", message: "must be finite and within ±2048")
                }
                cost = 1
            case .key(let key):
                try validate(string: key, field: "key", maxLength: 256)
                cost = 1
            case .keyDown(let key), .keyUp(let key):
                try validate(string: key, field: "key", maxLength: 256)
                cost = 1
            case .type(let text):
                try validate(string: text, field: "text", maxLength: limits.maximumTextLength)
                cost = 1
            case .wait(let duration):
                try validate(duration: duration, field: "wait duration", limits: limits)
                cost = 1
            case .launch(let packageID):
                try validate(string: packageID, field: "package ID", maxLength: 256)
                cost = 1
            case .hold(let key, let duration):
                try validate(string: key, field: "key", maxLength: 256)
                try validate(duration: duration, field: "hold duration", limits: limits)
                cost = 1
            case .repeatCommands(let count, let nested):
                guard (1...limits.maximumRepeatCount).contains(count) else {
                    throw MacroScriptError.resourceLimit(message: "repeat count must be between 1 and \(limits.maximumRepeatCount)")
                }
                let nestedCost = try validate(commands: nested, limits: limits, depth: depth + 1)
                guard nestedCost > 0 else { throw MacroScriptError.invalidSyntax(line: nil, column: nil, message: "repeat block cannot be empty") }
                guard nestedCost <= limits.maximumExpandedCommands / count else {
                    throw MacroScriptError.resourceLimit(message: "expanded command count exceeds \(limits.maximumExpandedCommands)")
                }
                cost = nestedCost * count
            }
            guard expanded <= limits.maximumExpandedCommands - cost else {
                throw MacroScriptError.resourceLimit(message: "expanded command count exceeds \(limits.maximumExpandedCommands)")
            }
            expanded += cost
        }
        return expanded
    }

    private static func validate(point: MacroPoint) throws {
        guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else {
            throw MacroScriptError.invalidValue(line: nil, column: nil, field: "coordinates", message: "must be finite values between 0 and 1")
        }
    }

    private static func validate(duration: TimeInterval, field: String, limits: MacroLimits) throws {
        guard duration.isFinite, duration >= 0, duration <= limits.maximumDuration else {
            throw MacroScriptError.invalidValue(line: nil, column: nil, field: field, message: "must be finite and between 0 and \(limits.maximumDuration) seconds")
        }
    }

    private static func validate(string: String, field: String, maxLength: Int) throws {
        guard !string.isEmpty, string.count <= maxLength else {
            throw MacroScriptError.invalidValue(line: nil, column: nil, field: field, message: "must be non-empty and at most \(maxLength) characters")
        }
    }
}

private struct MacroToken {
    enum Kind { case identifier, number, string, comma }
    let kind: Kind
    let value: String
    let line: Int
    let column: Int
}

private final class MacroParser {
    private let lines: [String]
    private let limits: MacroLimits
    private var index = 0

    init(source: String, limits: MacroLimits) {
        self.lines = source.components(separatedBy: .newlines)
        self.limits = limits
    }

    func parse() throws -> MacroScript {
        guard lines.contains(where: { !((try? tokenize($0, line: 1)) ?? []).isEmpty }) else {
            throw MacroScriptError.emptySource
        }
        var application: String?
        let first = try nextMeaningfulLine()
        if let first, startsWith(first.tokens, keyword: "tell") {
            application = try parseTell(first.tokens)
            let commands = try parseBlock(until: .tell)
            _ = try MacroScriptValidator.validate(commands: commands, limits: limits)
            return try MacroScript(source: lines.joined(separator: "\n"), application: application, commands: commands)
        }
        // Rewind after peeking so a top-level repeat block is handled by the
        // block parser just like any other command.
        index = 0
        let commands = try parseBlock(until: nil)
        _ = try MacroScriptValidator.validate(commands: commands, limits: limits)
        return try MacroScript(source: lines.joined(separator: "\n"), commands: commands)
    }

    private enum EndKind { case `repeat`, tell }
    private struct MeaningfulLine { let tokens: [MacroToken]; let line: Int; let nextIndex: Int }

    private func nextMeaningfulLine() throws -> MeaningfulLine? {
        while index < lines.count {
            let lineNumber = index + 1
            let tokens = try tokenize(lines[index], line: lineNumber)
            index += 1
            if !tokens.isEmpty { return MeaningfulLine(tokens: tokens, line: lineNumber, nextIndex: index) }
        }
        return nil
    }

    private func parseTell(_ tokens: [MacroToken]) throws -> String {
        guard tokens.count == 3, lower(tokens[0]) == "tell", lower(tokens[1]) == "application", tokens[2].kind == .string else {
            throw syntax(tokens.first, "expected tell application \"package.id\"")
        }
        return tokens[2].value
    }

    private func parseBlock(until end: EndKind?) throws -> [MacroCommand] {
        var commands: [MacroCommand] = []
        while let line = try nextMeaningfulLine() {
            if isEnd(line.tokens, kind: "repeat") {
                guard end == .repeat else { throw syntax(line.tokens.first, "unexpected end repeat") }
                return commands
            }
            if isEnd(line.tokens, kind: "tell") {
                guard end == .tell else { throw syntax(line.tokens.first, "unexpected end tell") }
                return commands
            }
            if startsWith(line.tokens, keyword: "repeat") {
                let (count, lineNumber) = try parseRepeatHeader(line.tokens)
                let nested = try parseBlock(until: .repeat)
                guard !nested.isEmpty else { throw syntax(line.tokens.first, "repeat block cannot be empty") }
                commands.append(.repeatCommands(count: count, commands: nested))
                _ = lineNumber
            } else if startsWith(line.tokens, keyword: "tell") {
                throw syntax(line.tokens.first, "tell application is only allowed at the start of a script")
            } else {
                commands.append(try parseCommand(line.tokens, line: line.line))
            }
        }
        if end != nil {
            throw MacroScriptError.invalidSyntax(line: lines.count, column: 1, message: "missing end \(end == .repeat ? "repeat" : "tell")")
        }
        return commands
    }

    private func parseRepeatHeader(_ tokens: [MacroToken]) throws -> (Int, Int) {
        guard tokens.count == 3, lower(tokens[0]) == "repeat", tokens[1].kind == .number, lower(tokens[2]) == "times" else {
            throw syntax(tokens.first, "expected repeat count times")
        }
        guard let count = Int(tokens[1].value) else { throw syntax(tokens[1], "repeat count must be an integer") }
        guard (1...limits.maximumRepeatCount).contains(count) else {
            throw MacroScriptError.resourceLimit(message: "repeat count must be between 1 and \(limits.maximumRepeatCount)")
        }
        return (count, tokens[0].line)
    }

    private func parseCommand(_ tokens: [MacroToken], line: Int) throws -> MacroCommand {
        guard let first = tokens.first else { throw syntax(nil, "empty command") }
        let command = lower(first)
        switch command {
        case "tap":
            guard tokens.count == 5, lower(tokens[1]) == "at", tokens[2].kind == .number, tokens[3].kind == .comma, tokens[4].kind == .number else {
                throw syntax(first, "expected tap at x, y")
            }
            return .tap(at: try point(x: tokens[2], y: tokens[4]))
        case "swipe":
            guard tokens.count == 12, lower(tokens[1]) == "from", tokens[2].kind == .number, tokens[3].kind == .comma,
                  tokens[4].kind == .number, lower(tokens[5]) == "to", tokens[6].kind == .number, tokens[7].kind == .comma,
                  tokens[8].kind == .number, lower(tokens[9]) == "duration", tokens[10].kind == .number,
                  lower(tokens[11]) == "seconds" else {
                throw syntax(first, "expected swipe from x, y to x, y duration seconds")
            }
            return .swipe(
                from: try point(x: tokens[2], y: tokens[4]),
                to: try point(x: tokens[6], y: tokens[8]),
                duration: try duration(tokens[10], field: "swipe duration")
            )
        case "touch":
            guard tokens.count == 8, tokens[1].kind == .number, lower(tokens[2]) == "at",
                  tokens[3].kind == .number, tokens[4].kind == .comma, tokens[5].kind == .number,
                  lower(tokens[6]) == "pressure", tokens[7].kind == .number else {
                throw syntax(first, "expected touch id at x, y pressure 0..1")
            }
            guard let id = Int(tokens[1].value), (0...1_024).contains(id) else {
                throw MacroScriptError.invalidValue(line: tokens[1].line, column: tokens[1].column, field: "touch ID", message: "must be an integer between 0 and 1024")
            }
            guard let pressure = Double(tokens[7].value), pressure.isFinite, (0...1).contains(pressure) else {
                throw MacroScriptError.invalidValue(line: tokens[7].line, column: tokens[7].column, field: "touch pressure", message: "must be finite and between 0 and 1")
            }
            return .touch(id: id, at: try point(x: tokens[3], y: tokens[5]), pressure: pressure)
        case "scroll":
            guard tokens.count == 9, lower(tokens[1]) == "at", tokens[2].kind == .number, tokens[3].kind == .comma,
                  tokens[4].kind == .number, lower(tokens[5]) == "by", tokens[6].kind == .number,
                  tokens[7].kind == .comma, tokens[8].kind == .number else {
                throw syntax(first, "expected scroll at x, y by dx, dy")
            }
            return try parseScroll(tokens, first: first)
        case "key":
            guard (tokens.count == 2 || tokens.count == 3), [.string, .identifier].contains(tokens[1].kind) else { throw syntax(first, "expected key \"name\" [down|up]") }
            try nonEmpty(tokens[1], field: "key", maxLength: 256)
            if tokens.count == 3 {
                guard tokens[2].kind == .identifier, lower(tokens[2]) == "down" || lower(tokens[2]) == "up" else {
                    throw syntax(tokens[2], "key action must be down or up")
                }
                return lower(tokens[2]) == "down" ? .keyDown(tokens[1].value) : .keyUp(tokens[1].value)
            }
            return .key(tokens[1].value)
        case "type":
            guard tokens.count == 2, tokens[1].kind == .string else { throw syntax(first, "expected type \"text\"") }
            try nonEmpty(tokens[1], field: "text", maxLength: limits.maximumTextLength)
            return .type(tokens[1].value)
        case "wait":
            guard (tokens.count == 2 || tokens.count == 3), tokens[1].kind == .number,
                  tokens.count == 2 || lower(tokens[2]) == "seconds" else { throw syntax(first, "expected wait seconds") }
            return .wait(try duration(tokens[1], field: "wait duration"))
        case "launch":
            guard tokens.count == 2, tokens[1].kind == .string else { throw syntax(first, "expected launch \"package.id\"") }
            try nonEmpty(tokens[1], field: "package ID", maxLength: 256)
            return .launch(tokens[1].value)
        case "hold":
            guard tokens.count == 5, [.string, .identifier].contains(tokens[1].kind), lower(tokens[2]) == "for",
                  tokens[3].kind == .number, lower(tokens[4]) == "seconds" else {
                throw syntax(first, "expected hold \"key\" for seconds")
            }
            try nonEmpty(tokens[1], field: "key", maxLength: 256)
            return .hold(key: tokens[1].value, duration: try duration(tokens[3], field: "hold duration"))
        default:
            throw MacroScriptError.invalidSyntax(line: line, column: first.column, message: "unknown command \"\(first.value)\"")
        }
    }

    private func point(x: MacroToken, y: MacroToken) throws -> MacroPoint {
        guard let xValue = Double(x.value), let yValue = Double(y.value), xValue.isFinite, yValue.isFinite else {
            throw MacroScriptError.invalidValue(line: x.line, column: x.column, field: "coordinates", message: "must be finite numbers")
        }
        guard (0...1).contains(xValue), (0...1).contains(yValue) else {
            throw MacroScriptError.invalidValue(line: x.line, column: x.column, field: "coordinates", message: "must be between 0 and 1")
        }
        return try MacroPoint(x: xValue, y: yValue)
    }

    private func duration(_ token: MacroToken, field: String) throws -> TimeInterval {
        guard let value = Double(token.value), value.isFinite, value >= 0 else {
            throw MacroScriptError.invalidValue(line: token.line, column: token.column, field: field, message: "must be a finite non-negative number")
        }
        guard value <= limits.maximumDuration else {
            throw MacroScriptError.resourceLimit(message: "\(field) exceeds \(limits.maximumDuration) seconds at line \(token.line)")
        }
        return value
    }

    private func parseScroll(_ tokens: [MacroToken], first: MacroToken) throws -> MacroCommand {
        guard let deltaX = Double(tokens[6].value), let deltaY = Double(tokens[8].value),
              deltaX.isFinite, deltaY.isFinite, abs(deltaX) <= 2_048, abs(deltaY) <= 2_048 else {
            throw MacroScriptError.invalidValue(line: first.line, column: first.column, field: "scroll delta", message: "must be finite and within ±2048")
        }
        return .scroll(at: try point(x: tokens[2], y: tokens[4]), deltaX: deltaX, deltaY: deltaY)
    }

    private func nonEmpty(_ token: MacroToken, field: String, maxLength: Int) throws {
        guard !token.value.isEmpty, token.value.count <= maxLength else {
            throw MacroScriptError.invalidValue(line: token.line, column: token.column, field: field, message: "must be non-empty and at most \(maxLength) characters")
        }
    }

    private func tokenize(_ line: String, line lineNumber: Int) throws -> [MacroToken] {
        var tokens: [MacroToken] = []
        let scalars = Array(line.unicodeScalars)
        var i = 0
        while i < scalars.count {
            while i < scalars.count, CharacterSet.whitespaces.contains(scalars[i]) { i += 1 }
            if i >= scalars.count { break }
            if scalars[i] == "-", i + 1 < scalars.count, scalars[i + 1] == "-" { break }
            let column = i + 1
            if scalars[i] == "," {
                tokens.append(MacroToken(kind: .comma, value: ",", line: lineNumber, column: column)); i += 1; continue
            }
            if scalars[i] == "\"" {
                let (value, next) = try parseString(scalars, start: i, line: lineNumber)
                tokens.append(MacroToken(kind: .string, value: value, line: lineNumber, column: column)); i = next; continue
            }
            if isNumber(scalars[i]) || scalars[i] == "." || scalars[i] == "+" || scalars[i] == "-" {
                var end = i + 1
                while end < scalars.count, "0123456789.eE+-".unicodeScalars.contains(scalars[end]) { end += 1 }
                let value = String(String.UnicodeScalarView(scalars[i..<end]))
                guard Double(value) != nil else { throw MacroScriptError.invalidSyntax(line: lineNumber, column: column, message: "invalid number \"\(value)\"") }
                tokens.append(MacroToken(kind: .number, value: value, line: lineNumber, column: column)); i = end; continue
            }
            if isLetter(scalars[i]) || scalars[i] == "_" {
                var end = i + 1
                while end < scalars.count,
                      isLetter(scalars[end]) || isNumber(scalars[end]) || scalars[end] == "_" || scalars[end] == "-" || scalars[end] == "." { end += 1 }
                let value = String(String.UnicodeScalarView(scalars[i..<end]))
                tokens.append(MacroToken(kind: .identifier, value: value, line: lineNumber, column: column)); i = end; continue
            }
            throw MacroScriptError.invalidSyntax(line: lineNumber, column: column, message: "unexpected character \"\(scalars[i])\"")
        }
        return tokens
    }

    private func parseString(_ scalars: [Unicode.Scalar], start: Int, line: Int) throws -> (String, Int) {
        var output = String.UnicodeScalarView()
        var i = start + 1
        while i < scalars.count {
            let scalar = scalars[i]
            if scalar == "\"" { return (String(output), i + 1) }
            if scalar != "\\" { output.append(scalar); i += 1; continue }
            i += 1
            guard i < scalars.count else { throw MacroScriptError.invalidSyntax(line: line, column: start + 1, message: "unterminated string") }
            switch scalars[i] {
            case "n": output.append("\n"); i += 1
            case "r": output.append("\r"); i += 1
            case "t": output.append("\t"); i += 1
            case "\\": output.append("\\"); i += 1
            case "\"": output.append("\""); i += 1
            case "u":
                let (scalar, next) = try parseUnicodeEscape(scalars, start: i + 1, line: line)
                output.append(scalar); i = next
            default:
                throw MacroScriptError.invalidSyntax(line: line, column: i + 1, message: "unsupported string escape")
            }
        }
        throw MacroScriptError.invalidSyntax(line: line, column: start + 1, message: "unterminated string")
    }

    private func parseUnicodeEscape(_ scalars: [Unicode.Scalar], start: Int, line: Int) throws -> (Unicode.Scalar, Int) {
        var i = start
        var hex = ""
        if i < scalars.count, scalars[i] == "{" {
            i += 1
            while i < scalars.count, scalars[i] != "}" { hex.append(String(scalars[i])); i += 1 }
            guard i < scalars.count, scalars[i] == "}", (1...6).contains(hex.count) else {
                throw MacroScriptError.invalidSyntax(line: line, column: start + 1, message: "invalid Unicode escape")
            }
            i += 1
        } else {
            guard i + 4 <= scalars.count else { throw MacroScriptError.invalidSyntax(line: line, column: start + 1, message: "invalid Unicode escape") }
            hex = String(String.UnicodeScalarView(scalars[i..<(i + 4)])); i += 4
        }
        guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else {
            throw MacroScriptError.invalidSyntax(line: line, column: start + 1, message: "invalid Unicode escape")
        }
        return (scalar, i)
    }

    private func lower(_ token: MacroToken) -> String { token.value.lowercased() }
    private func startsWith(_ tokens: [MacroToken], keyword: String) -> Bool { tokens.first.map { lower($0) == keyword } ?? false }
    private func isEnd(_ tokens: [MacroToken], kind: String) -> Bool { tokens.count == 2 && lower(tokens[0]) == "end" && lower(tokens[1]) == kind }
    private func syntax(_ token: MacroToken?, _ message: String) -> MacroScriptError { .invalidSyntax(line: token?.line, column: token?.column, message: message) }
    private func isNumber(_ scalar: Unicode.Scalar) -> Bool { CharacterSet.decimalDigits.contains(scalar) }
    private func isLetter(_ scalar: Unicode.Scalar) -> Bool { CharacterSet.letters.contains(scalar) }
}

