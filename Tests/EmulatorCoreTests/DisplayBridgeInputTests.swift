import Foundation
import XCTest
import EmulatorCore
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
    func testDigitalTouchFactoryUsesFullAEMUActivePressureWithoutNormalizingRawPoints() {
        let digital = TouchPoint.digital(identifier: 4, x: 20, y: 30)
        XCTAssertEqual(digital.pressure, TouchPoint.digitalActivePressure)

        // DisplayBridge.touch remains a raw transport API.  A caller that
        // supplies an explicit pressure must retain it for analog input.
        XCTAssertEqual(TouchPoint(identifier: 4, x: 20, y: 30, pressure: 1).pressure, 1)
        XCTAssertEqual(TouchPoint(identifier: 4, x: 20, y: 30, pressure: 0).pressure, 0)
    }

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
        XCTAssertTrue(bridge.systemKey("AppSwitch"))

        let deadline = Date().addingTimeInterval(3)
        while observations.count < 8 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(observations.count, 8)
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
        XCTAssertTrue(observations.contains {
            if case .systemKey("AppSwitch") = $0.payload { return true }
            return false
        })

        let wireDeadline = Date().addingTimeInterval(3)
        var lines: [Substring] = []
        while Date() < wireDeadline {
            lines = (try? String(contentsOf: log, encoding: .utf8))?.split(whereSeparator: \.isNewline) ?? []
            if lines.count >= 8 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual(lines.count, 8)
        let commands = lines.compactMap { line -> [String: Any]? in
            guard let data = String(line).data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        XCTAssertEqual(
            commands.filter {
                ($0["type"] as? String) == "key_named"
                    && ($0["key"] as? String) == "AppSwitch"
            }.count,
            1
        )
        XCTAssertFalse(commands.contains {
            ($0["type"] as? String) == "key"
                && ($0["code"] as? Int) == 580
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

    @MainActor
    func testMotionSensorCommandsSerializeUnitsAndPublishServiceResponses() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-sensor-input-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        let log = directory.appendingPathComponent("sensor.jsonl")
        try #"""
        import json, os, struct, sys

        log_path = os.environ["ORBIT_SENSOR_LOG"]

        def send(header):
            raw = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            sys.stdout.buffer.write(struct.pack(">I", len(raw)) + raw)
            sys.stdout.buffer.flush()

        for line in sys.stdin:
            command = json.loads(line)
            with open(log_path, "a", encoding="utf-8") as output:
                output.write(json.dumps(command, ensure_ascii=False) + "\n")
                output.flush()
            if command.get("type") == "stop":
                break
            if command.get("type") != "sensor":
                continue
            sensor = command.get("sensor")
            operation = command.get("operation")
            unit = "m/s²" if sensor == "acceleration" else "rad/s"
            if operation == "get" and sensor == "gyroscope":
                send(dict(
                    type="sensor", request_id=command["request_id"],
                    operation=operation, sensor=sensor, unit=unit,
                    status="error", rpc_code="DISABLED",
                    message="getSensor returned DISABLED for gyroscope",
                ))
                continue
            values = command.get("values")
            if operation == "get":
                values = [1.5, 0.0, 9.8]
            if operation == "shake":
                values = [0.0, 9.81, 0.0]
            send(dict(
                type="sensor", request_id=command["request_id"],
                operation=operation, sensor=sensor, unit=unit,
                status="ok", values=values,
                message="fixture service response",
            ))
        """#.write(to: script, atomically: true, encoding: .utf8)

        let oldLog = ProcessInfo.processInfo.environment["ORBIT_SENSOR_LOG"]
        setenv("ORBIT_SENSOR_LOG", log.path, 1)
        defer {
            if let oldLog {
                setenv("ORBIT_SENSOR_LOG", oldLog, 1)
            } else {
                unsetenv("ORBIT_SENSOR_LOG")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        let runtimePython = try materializedFixturePython()
        var responses: [MotionSensorBridgeResponse] = []
        bridge.sensorObserver = { responses.append($0) }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: runtimePython
        )
        let acceleration = try MotionSensorReading(sensor: .acceleration, x: 1.5, y: 0, z: 9.8)
        let pulse = try MotionSensorShakePulse(
            amplitude: try MotionSensorVector(x: 3, y: -1, z: 0),
            durationMilliseconds: 10,
            rateHz: 60
        )
        XCTAssertTrue(bridge.setSensor(acceleration))
        XCTAssertTrue(bridge.getSensor(.acceleration))
        XCTAssertTrue(bridge.getSensor(.gyroscope))
        XCTAssertTrue(bridge.shake(pulse))

        let deadline = Date().addingTimeInterval(3)
        while responses.count < 4 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(responses.count, 4)
        XCTAssertEqual(responses[0].operation, .set)
        XCTAssertEqual(responses[0].reading?.unit, .metersPerSecondSquared)
        XCTAssertEqual(responses[1].reading?.vector.components, [1.5, 0, 9.8])
        XCTAssertEqual(responses[2].status, .error)
        XCTAssertEqual(responses[2].rpcCode, "DISABLED")
        XCTAssertEqual(responses[3].operation, .shake)
        XCTAssertEqual(responses[3].reading?.vector.components, [0.0, 9.81, 0.0])
        XCTAssertEqual(bridge.lastSensorResponse, responses.last)
        XCTAssertNil(bridge.lastSensorError)

        let wireDeadline = Date().addingTimeInterval(3)
        var commands: [[String: Any]] = []
        while Date() < wireDeadline {
            let lines = (try? String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)) ?? []
            commands = lines.compactMap { line in
                guard let data = String(line).data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data),
                      let dictionary = object as? [String: Any] else { return nil }
                return dictionary
            }
            if commands.filter({ ($0["type"] as? String) == "sensor" }).count >= 4 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let sensorCommands = commands.filter { ($0["type"] as? String) == "sensor" }
        XCTAssertEqual(sensorCommands.count, 4)
        XCTAssertEqual(sensorCommands[0]["unit"] as? String, "m/s²")
        XCTAssertEqual(
            (sensorCommands[0]["values"] as? [NSNumber])?.map(\.doubleValue),
            [1.5, 0, 9.8]
        )
        XCTAssertEqual(sensorCommands[1]["operation"] as? String, "get")
        XCTAssertEqual((sensorCommands[3]["rate_hz"] as? NSNumber)?.doubleValue, 60)
        XCTAssertEqual(sensorCommands[3]["duration_ms"] as? Int, 10)
    }

    @MainActor
    func testSensorRequestIDTracksAcceptedQueueAndResponsesExactly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-sensor-request-id-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        try #"""
        import json, struct, sys

        def send(header):
            raw = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            sys.stdout.buffer.write(struct.pack(">I", len(raw)) + raw)
            sys.stdout.buffer.flush()

        for line in sys.stdin:
            command = json.loads(line)
            if command.get("type") == "stop":
                break
            if command.get("type") != "sensor":
                continue
            sensor = command["sensor"]
            send(dict(
                type="sensor", request_id=command["request_id"],
                operation=command["operation"], sensor=sensor,
                unit="m/s²" if sensor == "acceleration" else "rad/s",
                status="ok", values=[0.0, 9.81, 0.0],
                message="request-id fixture response",
            ))
        """#.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: directory) }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        let runtimePython = try materializedFixturePython()
        var responses: [MotionSensorBridgeResponse] = []
        bridge.sensorObserver = { responses.append($0) }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: runtimePython
        )

        XCTAssertTrue(bridge.getSensor(.acceleration))
        guard let acceptedRequestID = bridge.lastEnqueuedSensorRequestID else {
            return XCTFail("An accepted sensor enqueue must publish its request ID")
        }

        let deadline = Date().addingTimeInterval(3)
        while responses.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(responses.first?.requestID, acceptedRequestID)

        bridge.stop()
        XCTAssertFalse(bridge.getSensor(.acceleration))
        XCTAssertEqual(bridge.lastEnqueuedSensorRequestID, acceptedRequestID)
        XCTAssertNotEqual(bridge.lastSensorResponse?.requestID, acceptedRequestID)
        XCTAssertEqual(bridge.lastSensorResponse?.status, .error)
    }

    @MainActor
    func testStoppingCancelsPendingSensorResponsesWithoutLeavingAHostTimer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-sensor-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture.py")
        try #"""
        import json, sys
        for line in sys.stdin:
            if json.loads(line).get("type") == "stop":
                break
        """#.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: directory) }

        let bridge = DisplayBridge()
        let runtimePython = try materializedFixturePython()
        var responses: [MotionSensorBridgeResponse] = []
        bridge.sensorObserver = { responses.append($0) }
        try await bridge.start(
            grpcPort: 12345,
            tokenFile: nil,
            discoveryDirectory: nil,
            preferMMap: false,
            runtimeBridgeScript: script,
            runtimePython: runtimePython
        )
        XCTAssertTrue(bridge.getSensor(.acceleration))
        bridge.stop()

        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(responses[0].status, .cancelled)
        XCTAssertEqual(responses[0].rpcCode, "CANCELLED")
        XCTAssertEqual(bridge.lastSensorResponse, responses[0])
        XCTAssertEqual(bridge.lastSensorError, .cancelled)
    }
}
