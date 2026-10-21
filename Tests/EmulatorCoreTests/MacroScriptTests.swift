import XCTest
@testable import EmulatorCore

final class MacroScriptTests: XCTestCase {
    func testParsesAppleScriptLikeWrapperCommentsRepeatAndEscapedUnicode() throws {
        let source = #"""
        -- This comment is ignored.
        tell application "dev.game"
          launch "dev.game"
          repeat 2 times
            tap at 0.5, .25 -- normalized coordinates
            type "技能 \u{1F525} \"ready\""
            wait 0.01 seconds
          end repeat
        end tell
        """#

        let script = try MacroScript.parse(source)
        XCTAssertEqual(script.application, "dev.game")
        XCTAssertEqual(script.commands.count, 2)
        guard case .repeatCommands(let count, let nested) = script.commands[1] else {
            return XCTFail("expected repeat block")
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(nested.count, 3)
        guard case .tap(let point) = nested[0] else { return XCTFail("expected tap") }
        XCTAssertEqual(point, try MacroPoint(x: 0.5, y: 0.25))
        guard case .type(let text) = nested[1] else { return XCTFail("expected type") }
        XCTAssertEqual(text, "技能 🔥 \"ready\"")
    }

    func testRejectsMalformedSyntaxCoordinatesAndNonFiniteDuration() {
        XCTAssertThrowsError(try MacroScript.parse("tap at 0.5 0.5")) { error in
            guard case MacroScriptError.invalidSyntax(let line, _, _) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(line, 1)
        }
        XCTAssertThrowsError(try MacroScript.parse("tap at 1.1, 0.5")) { error in
            guard case MacroScriptError.invalidValue(_, _, let field, _) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(field, "coordinates")
        }
        XCTAssertThrowsError(try MacroScript.parse("wait 1e999 seconds")) { error in
            guard case MacroScriptError.invalidValue(_, _, let field, _) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(field, "wait duration")
        }
        XCTAssertThrowsError(try MacroScript.parse("wait -1 seconds"))
        XCTAssertThrowsError(try MacroPoint(x: .nan, y: 0.5))
    }

    func testRepeatAndDurationBudgetsAreEnforced() {
        let source = "repeat 1001 times\ntap at 0, 0\nend repeat"
        XCTAssertThrowsError(try MacroScript.parse(source)) { error in
            guard case MacroScriptError.resourceLimit = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        let nested = "repeat 1000 times\nrepeat 1000 times\ntap at 0, 0\nend repeat\nend repeat"
        XCTAssertThrowsError(try MacroScript.parse(nested)) { error in
            guard case MacroScriptError.resourceLimit = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(try MacroScript.parse("wait 3601 seconds")) { error in
            guard case MacroScriptError.resourceLimit = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testRecorderProducesRoundTrippableSourceAndStableNormalizedCoordinates() throws {
        let events: [MacroEvent] = [
            .tap(try MacroPoint(x: 0, y: 1)),
            .swipe(
                from: try MacroPoint(x: 0.1, y: 0.2),
                to: try MacroPoint(x: 0.9, y: 0.8),
                duration: 0.25
            ),
            .type("Xin chào 🔥"),
            .key("home")
        ]
        let script = try MacroRecorder.script(from: events, application: "dev.game")
        XCTAssertTrue(script.source.contains("tell application \"dev.game\""))
        XCTAssertEqual(try MacroScript.parse(script.source), script)
        XCTAssertTrue(script.source.contains("tap at 0, 1"))
    }

    func testRawTouchScrollAndPhysicalKeyEdgesStayOrdered() throws {
        let script = try MacroScript.parse("""
        touch 0 at 0.1, 0.2 pressure 1
        touch 1 at 0.8, 0.2 pressure 1
        scroll at 0.5, 0.5 by 0, 120
        key "mac:13" down
        key "mac:13" up
        touch 0 at 0.1, 0.2 pressure 0
        """)
        XCTAssertEqual(script.commands.count, 6)
        guard case .touch(let firstID, _, let firstPressure) = script.commands[0],
              case .touch(let secondID, _, let secondPressure) = script.commands[1],
              case .scroll(_, let deltaX, let deltaY) = script.commands[2],
              case .keyDown(let down) = script.commands[3],
              case .keyUp(let up) = script.commands[4],
              case .touch(let releaseID, _, let releasePressure) = script.commands[5] else {
            return XCTFail("raw input commands did not parse")
        }
        XCTAssertEqual([firstID, secondID, releaseID], [0, 1, 0])
        XCTAssertEqual([firstPressure, secondPressure, releasePressure], [1, 1, 0])
        XCTAssertEqual(deltaX, 0)
        XCTAssertEqual(deltaY, 120)
        XCTAssertEqual(down, "mac:13")
        XCTAssertEqual(up, "mac:13")
    }

    func testMacroTouchUsesWideLogicalNamespace() throws {
        let script = try MacroScript.parse("touch 1024 at 0.5, 0.5 pressure 1")
        guard case .touch(let id, _, _) = script.commands.first else {
            return XCTFail("expected a touch command")
        }
        XCTAssertEqual(id, 1_024)
        XCTAssertThrowsError(try MacroScript.parse("touch 1025 at 0.5, 0.5 pressure 1"))
    }

    func testPlaybackPreservesOrderAndUsesSessionFence() async throws {
        let sink = RecordingSink()
        let clock = RecordingClock()
        let controller = MacroPlaybackController(sink: sink, clock: clock)
        let fence = MacroSessionFence()
        let script = try MacroScript.parse("""
        launch "dev.game"
        tap at 0.25, 0.5
        type "hello"
        wait 0.05 seconds
        repeat 2 times
          key "home"
        end repeat
        """)

        let result = try await controller.play(script, session: fence)
        XCTAssertEqual(result.commandsExecuted, 6)
        XCTAssertEqual(result.waitsElapsed, 0.05, accuracy: 0.000_001)
        let events = await sink.events
        XCTAssertEqual(events, [
            "launch:dev.game", "tap:0.25,0.5", "type:hello", "key:home", "key:home"
        ])
        let sleeps = await clock.sleeps
        XCTAssertEqual(sleeps, [0.05])

        await sink.invalidate()
        do {
            _ = try await controller.play(script, session: fence)
            XCTFail("stale session unexpectedly played")
        } catch {
            XCTAssertEqual(error as? MacroScriptError, .staleSession)
        }
    }

    func testCancellationStopsBeforeNextCommand() async throws {
        let sink = RecordingSink(delay: 0.03)
        let controller = MacroPlaybackController(sink: sink)
        let fence = MacroSessionFence()
        let script = try MacroScript.parse("tap at 0.1, 0.1\ntap at 0.2, 0.2")
        let task = Task { try await controller.play(script, session: fence) }
        try await Task.sleep(nanoseconds: 1_000_000)
        await controller.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled playback unexpectedly completed")
        } catch let error as MacroScriptError {
            XCTAssertEqual(error, .cancelled)
        }
        let events = await sink.events
        XCTAssertEqual(events, ["tap:0.1,0.1"])
    }
}

private actor RecordingSink: MacroExecutionSink {
    private(set) var events: [String] = []
    private var valid = true
    private let delay: TimeInterval

    init(delay: TimeInterval = 0) { self.delay = delay }

    func isSessionValid(_ fence: MacroSessionFence) async -> Bool { valid }
    func invalidate() { valid = false }

    func tap(at point: MacroPoint) async throws {
        try await pauseIfNeeded()
        events.append("tap:\(point.x),\(point.y)")
    }
    func swipe(from: MacroPoint, to: MacroPoint, duration: TimeInterval) async throws {
        try await pauseIfNeeded(); events.append("swipe")
    }
    func key(_ key: String) async throws { try await pauseIfNeeded(); events.append("key:\(key)") }
    func type(_ text: String) async throws { try await pauseIfNeeded(); events.append("type:\(text)") }
    func launch(_ packageID: String) async throws { try await pauseIfNeeded(); events.append("launch:\(packageID)") }
    func hold(key: String, duration: TimeInterval) async throws { try await pauseIfNeeded(); events.append("hold:\(key)") }

    private func pauseIfNeeded() async throws {
        guard delay > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }
}

private actor RecordingClock: MacroClock {
    private(set) var sleeps: [TimeInterval] = []
    func sleep(for duration: TimeInterval) async throws { sleeps.append(duration) }
}
