import CryptoKit
import Foundation
import XCTest
@testable import EmulatorCore

final class BoundedFileSHA256Tests: XCTestCase {
    func testHashesAcrossMultipleChunksWithTheExpectedDigest() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-file-sha256-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }

        var bytes = Data(repeating: 0x5a, count: 3 * 64 * 1024 + 17)
        bytes.replaceSubrange(64 * 1024 ..< 64 * 1024 + 4, with: Data([0, 1, 2, 3]))
        try bytes.write(to: url, options: .atomic)

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let actual = try BoundedFileSHA256.hexDigest(from: handle, chunkBytes: 64 * 1024)
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        XCTAssertEqual(actual, expected)
    }

    func testRejectsNonPositiveChunkSizeBeforeReading() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-file-sha256-invalid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("fixture".utf8).write(to: url, options: .atomic)

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        XCTAssertThrowsError(try BoundedFileSHA256.digest(from: handle, chunkBytes: 0)) { error in
            XCTAssertEqual(error as? BoundedFileSHA256.Error, .invalidChunkSize(0))
        }
    }
}
