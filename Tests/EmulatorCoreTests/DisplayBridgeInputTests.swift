import Foundation
import XCTest
@testable import EmulatorPlatform

private func materializedFixturePython() throws -> URL {
    let fileManager = FileManager.default
    let candidates = [
        URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
        URL(fileURLWithPath: "/usr/local/bin/python3"),
        URL(fileURLWithPath: "/usr/bin/python3"),
    ]
    if let python = candidates.first(where: { fileManager.isExecutableFile(atPath: $0.path) }) {
        return python
    }
    throw XCTSkip("No materialized host Python interpreter is available for the input fixture")
}

final class DisplayBridgeInputTests: XCTestCase {
    @MainActor
    func testAcceptedInputObservationsCarrySessionGenerationAndTypedPayloads() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-input-observer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let log = directory.appendingPathComponent("input.jsonl")
        try #"""
        import json, os, sys
        path = os.environ["ORBIT_INPUT_LOG"]
        for line in sys.stdin:
            with open(path, "a", encoding="utf-8") as output:
                output.write(line)
                output.flush()
            try:
                if json.loads(line).get("type") == "stop":
                    break
            except json.JSONDecodeError:
                pass
        """#.write(to: script, atomically: true, encoding: .utf8)

        let oldLog = ProcessInfo.processInfo.environment["ORBIT_INPUT_LOG"]
        setenv("ORBIT_INPUT_LOG", log.path, 1)
        defer {
            if let oldLog { setenv("ORBIT_INPUT_LOG", oldLog, 1) } else { unsetenv("ORBIT_INPUT_LOG") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        let runtimePython = try materializedFixturePython()
        var observations: [InputObservation] = []
        bridge.inputObserver = { observations.append($0) }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: runtimePython
        )
        let generation = bridge.sessionGeneration
        XCTAssertTrue(bridge.key(code: 30, type: .keydown, codeType: .evdev))
        XCTAssertTrue(bridge.key(code: 30, type: .keyup, codeType: .evdev))
        bridge.touch([TouchPoint(identifier: 7, x: 20, y: 30, pressure: 1)])
        bridge.touch([TouchPoint(identifier: 7, x: 20, y: 30, pressure: 0)])
        bridge.scroll(x: 20, y: 30, dx: 4, dy: -5)
        bridge.text("hello")
        XCTAssertTrue(bridge.systemKey("GoBack"))

        let deadline = Date().addingTimeInterval(3)
        while observations.count < 7 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(observations.count, 7)
        XCTAssertTrue(observations.allSatisfy { $0.sessionGeneration == generation })
        XCTAssertTrue(observations.contains {
            if case .key(code: 30, type: .keydown, codeType: .evdev) = $0.payload { return true }
            return false
        })
        XCTAssertTrue(observations.contains {
            if case .touch(let points, _) = $0.payload { return points.contains { $0.identifier == 7 && $0.pressure == 0 } }
            return false
        })
        XCTAssertTrue(observations.contains {
            if case .scroll(x: 20, y: 30, dx: 4, dy: -5) = $0.payload { return true }
            return false
        })
        XCTAssertTrue(observations.contains {
            if case .text("hello") = $0.payload { return true }
            return false
        })
        XCTAssertTrue(observations.contains {
            if case .systemKey("GoBack") = $0.payload { return true }
            return false
        })

        let wireDeadline = Date().addingTimeInterval(3)
        while Date() < wireDeadline {
            let lines = (try? String(contentsOf: log, encoding: .utf8))?.split(whereSeparator: \.isNewline) ?? []
            if lines.count >= 7 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual((try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).count), 7)
    }

    @MainActor
    func testAppSwitchUsesOneTypedEvdevKeypressWithoutNamedDuplicate() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-app-switch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let log = directory.appendingPathComponent("input.jsonl")
        try #"""
        import os, sys
        path = os.environ["ORBIT_INPUT_LOG"]
        for line in sys.stdin:
            with open(path, "a", encoding="utf-8") as output:
                output.write(line)
                output.flush()
        """#.write(to: script, atomically: true, encoding: .utf8)

        let oldLog = ProcessInfo.processInfo.environment["ORBIT_INPUT_LOG"]
        setenv("ORBIT_INPUT_LOG", log.path, 1)
        defer {
            if let oldLog { setenv("ORBIT_INPUT_LOG", oldLog, 1) } else { unsetenv("ORBIT_INPUT_LOG") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        let runtimePython = try materializedFixturePython()
        var observations: [InputObservation] = []
        bridge.inputObserver = { observations.append($0) }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: runtimePython
        )

        XCTAssertTrue(bridge.systemKey("AppSwitch"))

        let deadline = Date().addingTimeInterval(3)
        var lines: [Substring] = []
        while lines.isEmpty && Date() < deadline {
            lines = (try? String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)) ?? []
            if lines.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertFalse(lines.isEmpty)

        let commands = lines.compactMap { line -> [String: Any]? in
            guard let data = String(line).data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let keyCommands = commands.filter { ($0["type"] as? String) == "key" }
        let namedCommands = commands.filter { ($0["type"] as? String) == "key_named" }
        XCTAssertEqual(keyCommands.count, 1)
        XCTAssertTrue(namedCommands.isEmpty)
        XCTAssertEqual(keyCommands.first?["code"] as? Int, 580)
        XCTAssertEqual(keyCommands.first?["code_type"] as? String, "evdev")
        XCTAssertEqual(keyCommands.first?["event_type"] as? String, "keypress")
        XCTAssertTrue(observations.contains {
            if case .systemKey("AppSwitch") = $0.payload { return true }
            return false
        })
    }

    @MainActor
    func testKeyAndSystemKeyReportRejectedEnqueueAfterStop() {
        let bridge = DisplayBridge()

        XCTAssertFalse(bridge.key(code: 30, type: .keydown, codeType: .evdev))
        XCTAssertFalse(bridge.systemKey("GoBack"))
    }

    @MainActor
    func testUnicodeInputPreservesNFCNFDAndCJKAcrossObservationAndWireJSON() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-unicode-input-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let log = directory.appendingPathComponent("input.jsonl")
        try #"""
        import json, os, sys
        path = os.environ["ORBIT_INPUT_LOG"]
        for line in sys.stdin:
            with open(path, "a", encoding="utf-8") as output:
                output.write(line)
                output.flush()
            try:
                if json.loads(line).get("type") == "stop":
                    break
            except json.JSONDecodeError:
                pass
        """#.write(to: script, atomically: true, encoding: .utf8)

        let oldLog = ProcessInfo.processInfo.environment["ORBIT_INPUT_LOG"]
        setenv("ORBIT_INPUT_LOG", log.path, 1)
        defer {
            if let oldLog { setenv("ORBIT_INPUT_LOG", oldLog, 1) } else { unsetenv("ORBIT_INPUT_LOG") }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        let runtimePython = try materializedFixturePython()
        var observations: [InputObservation] = []
        bridge.inputObserver = { observations.append($0) }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: runtimePython
        )

        // Keep an ASCII control in the same transaction so the Unicode case
        // cannot accidentally pass by changing the ordinary text route.
        let ascii = "ascii-control"
        let unicode = "NFC: Chào | NFD: Cha\u{0300}o | CJK: 你好"
        XCTAssertTrue(unicode.unicodeScalars.contains { $0.value == 0x0300 })
        XCTAssertTrue(unicode.contains("你好"))
        bridge.text(ascii)
        bridge.text(unicode)

        let deadline = Date().addingTimeInterval(3)
        while observations.count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let observedTexts = observations.compactMap { observation -> String? in
            if case .text(let value) = observation.payload { return value }
            return nil
        }
        XCTAssertEqual(observedTexts, [ascii, unicode])
        guard observedTexts.count == 2 else {
            return XCTFail("Expected ASCII and Unicode text observations")
        }
        XCTAssertEqual(Array(observedTexts[1].utf8), Array(unicode.utf8))
        XCTAssertEqual(Array(observedTexts[1].unicodeScalars), Array(unicode.unicodeScalars))

        let wireDeadline = Date().addingTimeInterval(3)
        while Date() < wireDeadline {
            let lineCount = (try? String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).count) ?? 0
            if lineCount >= 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let lines = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
        let wireObjects = lines.compactMap { line -> [String: Any]? in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let dictionary = object as? [String: Any]
            else { return nil }
            return dictionary
        }
        let wireTexts = wireObjects.compactMap { $0["text"] as? String }
        XCTAssertEqual(wireTexts, [ascii, unicode])
        guard wireTexts.count == 2 else {
            return XCTFail("Expected ASCII and Unicode text commands on the wire")
        }
        XCTAssertEqual(Array(wireTexts[1].utf8), Array(unicode.utf8))
        XCTAssertEqual(Array(wireTexts[1].unicodeScalars), Array(unicode.unicodeScalars))
    }
}
