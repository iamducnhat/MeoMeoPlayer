import Foundation
import XCTest
@testable import EmulatorPlatform

final class AndroidEngineAcceptanceTests: XCTestCase {
    func testCompletePassedReportVerifiesAgainstReceiptEvidence() throws {
        let fixture = try AcceptanceFixture()
        defer { fixture.remove() }

        let accepted = try AndroidEngineAcceptanceVerifier.loadVerified(
            from: fixture.reportURL,
            against: fixture.engine
        )

        XCTAssertEqual(accepted.reportURL, fixture.reportURL.standardizedFileURL)
        XCTAssertEqual(accepted.receiptURL, fixture.engine.receiptURL)
        XCTAssertEqual(accepted.engineURL, fixture.engine.engineURL)
        XCTAssertEqual(accepted.engineSHA256, fixture.engine.engineSHA256)
    }

    func testReportMustMatchReceiptAndEnginePathsAndHashes() throws {
        let fixture = try AcceptanceFixture()
        defer { fixture.remove() }

        try fixture.writeReport(receiptPath: fixture.parent.appendingPathComponent("other-receipt.json").path)
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.pathMismatch("receipt path") = error else {
                return XCTFail("Expected receipt path mismatch, got \(error)")
            }
        }

        try fixture.writeReport(engineSHA256: String(repeating: "0", count: 64))
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.hashMismatch("engine") = error else {
                return XCTFail("Expected engine hash mismatch, got \(error)")
            }
        }
    }

    func testRootAndMemoryProbesAreRequired() throws {
        let fixture = try AcceptanceFixture()
        defer { fixture.remove() }

        try fixture.writeReport(rootUID: nil)
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.rootNotVerified = error else {
                return XCTFail("Expected missing root evidence, got \(error)")
            }
        }

        try fixture.writeReport(memoryRead: nil)
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.memoryNotVerified = error else {
                return XCTFail("Expected missing memory evidence, got \(error)")
            }
        }
    }

    func testTouchAndCleanupProbesAreRequired() throws {
        let fixture = try AcceptanceFixture()
        defer { fixture.remove() }

        try fixture.writeReport(nativeTouchVerified: false)
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.nativeTouchNotVerified = error else {
                return XCTFail("Expected missing native touch evidence, got \(error)")
            }
        }

        try fixture.writeReport(runtimeCleaned: false)
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.cleanupNotVerified("runtime") = error else {
                return XCTFail("Expected runtime cleanup failure, got \(error)")
            }
        }

        try fixture.writeReport(avdCleaned: false)
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.cleanupNotVerified("AVD") = error else {
                return XCTFail("Expected AVD cleanup failure, got \(error)")
            }
        }
    }

    func testIncompleteStatusAndProhibitedClaimsCannotUnlockEngine() throws {
        let fixture = try AcceptanceFixture()
        defer { fixture.remove() }

        try fixture.writeReport(status: "booting")
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.statusNotPassed("booting") = error else {
                return XCTFail("Expected incomplete report status, got \(error)")
            }
        }

        try fixture.writeReport(playIntegrity: true)
        XCTAssertThrowsError(try AndroidEngineAcceptanceVerifier.loadVerified(from: fixture.reportURL, against: fixture.engine)) { error in
            guard case AndroidEngineAcceptanceError.prohibitedClaim("play_integrity") = error else {
                return XCTFail("Expected prohibited integrity claim, got \(error)")
            }
        }
    }
}

private final class AcceptanceFixture {
    let parent: URL
    let reportURL: URL
    let engine: VerifiedAndroidEngine

    init() throws {
        parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeoplayer-acceptance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let receiptURL = parent.appendingPathComponent("android-engine-receipt.json")
        let engineURL = parent.appendingPathComponent("engine/emulator")
        let receipt = AndroidEngineReceipt(
            archiveRoot: parent.path,
            enginePath: engineURL.path,
            engineRelativePath: "engine/emulator",
            engineSHA256: String(repeating: "a", count: 64),
            zipSHA256: String(repeating: "b", count: 64),
            sourceProvenancePath: parent.appendingPathComponent("source.json").path,
            sourceProvenanceSHA256: String(repeating: "c", count: 64),
            pinnedManifestPath: parent.appendingPathComponent("manifest.json").path,
            pinnedManifestSHA256: String(repeating: "d", count: 64)
        )
        engine = VerifiedAndroidEngine(
            receipt: receipt,
            receiptURL: receiptURL,
            archiveRoot: parent,
            engineURL: engineURL,
            engineSHA256: String(repeating: "a", count: 64),
            zipSHA256: String(repeating: "b", count: 64),
            sourceProvenanceSHA256: String(repeating: "c", count: 64),
            pinnedManifestSHA256: String(repeating: "d", count: 64),
            target: "darwin_aarch64",
            configuration: "release"
        )
        reportURL = parent.appendingPathComponent("android-engine-smoke.json")
        try writeReport()
    }

    func writeReport(
        status: String = "passed",
        receiptPath: String? = nil,
        enginePath: String? = nil,
        engineSHA256: String? = nil,
        sourceProvenanceSHA256: String? = nil,
        pinnedManifestSHA256: String? = nil,
        rootUID: Int? = 0,
        memoryRead: [String: Any]? = [
            "status": "complete",
            "bytes": 32,
            "prefix": "7f454c46",
        ],
        nativeTouchVerified: Bool = true,
        runtimeCleaned: Bool = true,
        avdCleaned: Bool = true,
        playIntegrity: Bool = false
    ) throws {
        var report: [String: Any] = [
            "schema": AndroidEngineAcceptanceReport.currentSchema,
            "status": status,
            "receipt_path": receiptPath ?? engine.receiptURL.path,
            "engine_path": enginePath ?? engine.engineURL.path,
            "engine_sha256": engineSHA256 ?? engine.engineSHA256,
            "source_provenance_sha256": sourceProvenanceSHA256 ?? engine.sourceProvenanceSHA256,
            "pinned_manifest_sha256": pinnedManifestSHA256 ?? engine.pinnedManifestSHA256,
            "display_transport": "mmap",
            "display_frame_verified": true,
            "native_touch_verified": nativeTouchVerified,
            "runtime_cleaned": runtimeCleaned,
            "avd_cleaned": avdCleaned,
            "custom_guest_built": false,
            "game_compatibility": false,
            "play_store": false,
            "play_integrity": playIntegrity,
        ]
        if let rootUID { report["root_uid"] = rootUID }
        if let memoryRead { report["memory_read"] = memoryRead }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        try data.write(to: reportURL, options: .atomic)
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }
}
