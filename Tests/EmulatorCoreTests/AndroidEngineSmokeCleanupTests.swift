import Foundation
import XCTest
@testable import EmulatorPlatform

final class AndroidEngineSmokeCleanupTests: XCTestCase {
    func testNegativeProcessIDIsRejectedBeforeRuntimeInspection() throws {
        let fixture = try CleanupFixture(processID: -7)
        defer { fixture.remove() }

        XCTAssertThrowsError(try AndroidEngineSmokeCleanup.loadAndValidate(reportURL: fixture.reportURL)) { error in
            guard case AndroidEngineSmokeCleanupError.invalidProcessID(-7) = error else {
                return XCTFail("Expected negative process_id rejection, got \(error)")
            }
        }
    }

    func testRuntimeBaseMustBeTheDerivedPrivateTempNamespace() throws {
        let fixture = try CleanupFixture(runtimeBase: "/tmp/meomeoplayer-old-namespace")
        defer { fixture.remove() }

        XCTAssertThrowsError(try AndroidEngineSmokeCleanup.loadAndValidate(reportURL: fixture.reportURL)) { error in
            guard case AndroidEngineSmokeCleanupError.runtimeNamespaceRejected(_) = error else {
                return XCTFail("Expected private namespace rejection, got \(error)")
            }
        }
    }

    func testApplicationSupportUserdataIsNeverAValidCleanupTarget() throws {
        let fixture = try CleanupFixture(
            runtimeBase: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/MeoMeoPlayer/instances/old-userdata", isDirectory: true)
                .path
        )
        defer { fixture.remove() }

        XCTAssertThrowsError(try AndroidEngineSmokeCleanup.loadAndValidate(reportURL: fixture.reportURL)) { error in
            guard case AndroidEngineSmokeCleanupError.runtimeNamespaceRejected(_) = error else {
                return XCTFail("Expected old userdata namespace rejection, got \(error)")
            }
        }
    }

    func testSymlinkedPrivateRuntimeBaseIsRejected() throws {
        let fixture = try CleanupFixture()
        defer { fixture.remove() }

        let target = fixture.parent.appendingPathComponent("redirect-target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: fixture.expectedRuntimeBase, withDestinationURL: target)

        XCTAssertThrowsError(try AndroidEngineSmokeCleanup.loadAndValidate(reportURL: fixture.reportURL)) { error in
            guard case AndroidEngineSmokeCleanupError.symlinkRejected(let url) = error else {
                return XCTFail("Expected symlink rejection, got \(error)")
            }
            XCTAssertEqual(url.standardizedFileURL.path, fixture.expectedRuntimeBase.path)
        }
    }

    func testValidStaleReportReturnsNoOwnedGuestWithoutDeletingData() async throws {
        let fixture = try CleanupFixture()
        defer { fixture.remove() }

        let result = try await AndroidEngineSmokeCleanup.cleanup(reportURL: fixture.reportURL)

        XCTAssertEqual(result.status, .noOwnedRunningGuest)
        XCTAssertEqual(result.instanceID, fixture.instanceID)
        XCTAssertEqual(result.runtimeBase, fixture.expectedRuntimeBase.path)
        XCTAssertNil(result.processID)
        XCTAssertFalse(result.customGuestBuilt)
        XCTAssertFalse(result.gameCompatibility)
        XCTAssertFalse(result.playStore)
        XCTAssertFalse(result.playIntegrity)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.reportURL.path))
    }
}

private final class CleanupFixture {
    let parent: URL
    let reportURL: URL
    let instanceID: UUID
    let expectedRuntimeBase: URL

    init(processID: Int32? = nil, runtimeBase: String? = nil) throws {
        let fileManager = FileManager.default
        parent = fileManager.temporaryDirectory
            .appendingPathComponent("meomeoplayer-cleanup-test-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: false)
        instanceID = UUID()
        expectedRuntimeBase = fileManager.temporaryDirectory
            .standardizedFileURL
            .appendingPathComponent("meomeoplayer-android-engine-smoke-\(instanceID.uuidString)", isDirectory: true)
            .standardizedFileURL
        reportURL = parent.appendingPathComponent("android-engine-smoke.json", isDirectory: false)

        var report: [String: Any] = [
            "schema": AndroidEngineSmokeCleanupReport.currentSchema,
            "status": "failed",
            "instance_id": instanceID.uuidString,
            "runtime_base": runtimeBase ?? expectedRuntimeBase.path,
            "custom_guest_built": false,
            "game_compatibility": false,
            "play_store": false,
            "play_integrity": false,
            "claims": [
                "customGuestBuilt": false,
                "game": false,
                "store": false,
                "integrity": false,
            ],
        ]
        if let processID { report["process_id"] = processID }
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            .write(to: reportURL, options: .atomic)
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
        // The fixture may have created a private namespace symlink.  Removing
        // the link is safe and never traverses into its target.
        try? FileManager.default.removeItem(at: expectedRuntimeBase)
    }
}
