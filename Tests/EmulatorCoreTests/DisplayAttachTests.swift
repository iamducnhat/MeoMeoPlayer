import Darwin
import Foundation
import XCTest
@testable import EmulatorPlatform

/// Opt-in smoke coverage for the real native reader/RuntimeBridge ACK path.
///
/// This is skipped during ordinary unit runs. Set
/// `MEOMEOPLAYER_RUN_DISPLAY_ATTACH=1` and optionally
/// `MEOMEOPLAYER_DISPLAY_SESSION=/path/to/session.json` when an owned guest is
/// already running. The test only reads the session metadata, verifies that
/// its recorded process is alive, attaches the display, and stops its own
/// bridge process; it does not issue ADB or game input commands.
final class DisplayAttachTests: XCTestCase {
    private struct SessionRecord: Decodable {
        struct RuntimeSession: Decodable {
            let grpcPort: Int
            let processID: Int32
        }

        let session: RuntimeSession
    }

    @MainActor
    func testOptInNativeDisplayAttachReceivesMultipleFrames() async throws {
        guard ProcessInfo.processInfo.environment["MEOMEOPLAYER_RUN_DISPLAY_ATTACH"] == "1" else {
            throw XCTSkip("Set MEOMEOPLAYER_RUN_DISPLAY_ATTACH=1 to attach to an owned running guest")
        }
        let defaultPath = NSHomeDirectory()
            + "/Library/Application Support/MeoMeoPlayer/Runtime/instances/9078FD8A-507F-43B3-80A0-74912EF8BD02/runtime/session.json"
        let sessionPath = ProcessInfo.processInfo.environment["MEOMEOPLAYER_DISPLAY_SESSION"] ?? defaultPath
        let sessionURL = URL(fileURLWithPath: sessionPath)
        guard FileManager.default.isReadableFile(atPath: sessionURL.path) else {
            throw XCTSkip("Running guest session metadata is missing: \(sessionURL.path)")
        }
        let record = try JSONDecoder().decode(SessionRecord.self, from: Data(contentsOf: sessionURL))
        guard kill(record.session.processID, 0) == 0 else {
            throw XCTSkip("Recorded emulator process is no longer alive")
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let discoveryURL = caches.appendingPathComponent("TemporaryItems/avd/running/pid_\(record.session.processID).ini")
        guard FileManager.default.isReadableFile(atPath: discoveryURL.path) else {
            throw XCTSkip("Matching gRPC discovery file is missing: \(discoveryURL.path)")
        }

        let bridge = DisplayBridge()
        defer { bridge.stop() }
        try await bridge.start(
            grpcPort: record.session.grpcPort,
            tokenFile: discoveryURL,
            discoveryDirectory: nil,
            preferMMap: true
        )
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            // fps is published at most 4 Hz, so a positive sample after a
            // non-empty frame proves that at least two frames crossed the
            // reader and native image path without relying on a UI callback.
            if bridge.usesSharedMemory, bridge.frameSize != .zero, bridge.image != nil, bridge.fps > 0 {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(bridge.usesSharedMemory, "Display attach fell back to pipe: \(bridge.status); \(bridge.lastError ?? "no diagnostic")")
        XCTFail("Native display attach did not receive multiple frames: \(bridge.status); \(bridge.lastError ?? "no diagnostic")")
    }
}
