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
        bridge.key(code: 30, type: .keydown, codeType: .evdev)
        bridge.key(code: 30, type: .keyup, codeType: .evdev)
        bridge.touch([TouchPoint(identifier: 7, x: 20, y: 30, pressure: 1)])
        bridge.touch([TouchPoint(identifier: 7, x: 20, y: 30, pressure: 0)])
        bridge.scroll(x: 20, y: 30, dx: 4, dy: -5)
        bridge.text("hello")
        bridge.systemKey("GoBack")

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
}
