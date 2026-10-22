import AppKit
import XCTest
@testable import OrbitApp
import EmulatorCore

final class PlayerWindowGeometryDiagnosticsTests: XCTestCase {
    func testWriterIsInertWithoutOptInEnvironment() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }

        PlayerWindowGeometryDiagnosticWriter(environment: [:]).write(payload())

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWriterReplacesOneFileAndDeduplicatesUnchangedGeometry() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = PlayerWindowGeometryDiagnosticWriter(
            environment: ["ORBIT_PLAYER_GEOMETRY_LOG_PATH": url.path]
        )

        let firstPayload = payload(frameOriginX: 10)
        writer.write(firstPayload)
        let firstData = try Data(contentsOf: url)

        writer.write(firstPayload)
        XCTAssertEqual(try Data(contentsOf: url), firstData)

        writer.write(payload(frameOriginX: 20))
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        let frame = try XCTUnwrap(object["actualFrameScreen"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(frame["x"] as? Double), 20)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("player-geometry-\(UUID().uuidString).json")
    }

    private func payload(frameOriginX: Double = 10) -> PlayerWindowGeometryDiagnosticPayload {
        let rect = PlayerWindowGeometryDiagnosticRect(
            NSRect(x: frameOriginX, y: 20, width: 1600, height: 1124)
        )
        let contentRect = PlayerWindowGeometryDiagnosticRect(
            NSRect(x: 0, y: 0, width: 1600, height: 1124)
        )
        let layoutRect = PlayerWindowGeometryDiagnosticRect(
            NSRect(x: 0, y: 0, width: 1600, height: 1020)
        )
        let chrome = PlayerWindowGeometryDiagnosticChrome(PlayerWindowChrome(top: 104))
        let size = PlayerWindowGeometryDiagnosticSize(PlayerWindowSize(width: 1600, height: 900))

        return PlayerWindowGeometryDiagnosticPayload(
            schemaVersion: 1,
            actualFrameScreen: rect,
            contentRectScreen: contentRect,
            contentRectWindow: contentRect,
            contentLayoutRectWindow: layoutRect,
            nativeInsets: chrome,
            swiftUIChrome: chrome,
            combinedChrome: chrome,
            guestSize: size,
            actualContentSize: size,
            fittedCanvasSize: size,
            desiredContentSize: size,
            desiredFrameSize: size,
            minimumContentSize: size,
            actualContentMinSize: size,
            maximumCanvasSize: size
        )
    }
}
