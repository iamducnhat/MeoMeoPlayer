import Foundation
import XCTest
import EmulatorCore
@testable import OrbitApp

@MainActor
final class InstanceManagementModelTests: XCTestCase {
    func testDeleteRequestAndCancellationNeverEraseData() throws {
        let root = try isolatedRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(role: .manager)
        let device = try XCTUnwrap(model.devices.first)
        let marker = model.store.directory(for: device.id).appendingPathComponent("keep.txt")
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: marker)

        model.confirmDelete(device.id)
        XCTAssertEqual(model.destructiveRequest?.deviceIDs, [device.id])
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
        model.destructiveRequest = nil
        XCTAssertTrue(try model.store.load().contains { $0.id == device.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testRunningSelectionRejectsCloneAndBatchDeletion() throws {
        let root = try isolatedRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(role: .manager)
        let device = try XCTUnwrap(model.devices.first)
        model.phases[device.id] = .running

        model.requestClone(device.id)
        XCTAssertNil(model.libraryRequest)
        XCTAssertNotNil(model.error)
        model.confirmDelete(ids: [device.id])
        XCTAssertNil(model.destructiveRequest)
        XCTAssertEqual(try model.store.load().count, 1)
    }

    func testRenameAndFavoritePersistWithoutChangingIdentity() throws {
        let root = try isolatedRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(role: .manager)
        let original = try XCTUnwrap(model.devices.first)

        try model.rename(original.id, to: "  Daily Android  ")
        model.setFavorite(original.id, true)
        let saved = try XCTUnwrap(model.store.load().first)
        XCTAssertEqual(saved.name, "Daily Android")
        XCTAssertTrue(saved.isFavorite)
        XCTAssertEqual(saved.identity, original.identity)
        XCTAssertEqual(saved.avdName, original.avdName)
        XCTAssertThrowsError(try model.rename(original.id, to: "\n\t"))
        XCTAssertEqual(try model.store.load().first?.name, "Daily Android")
    }

    func testDeleteRemovesOnlyOwnedInstanceAppArtifacts() throws {
        let root = try isolatedRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(role: .manager)
        let device = try XCTUnwrap(model.devices.first)
        let apps = root.appendingPathComponent("Instances", isDirectory: true)
        let owned = apps.appendingPathComponent(device.id.uuidString.lowercased(), isDirectory: true)
        let neighbor = apps.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        for directory in [owned, neighbor] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: directory.appendingPathComponent("manifest.json"))
        }

        model.confirmDelete(device.id)
        let request = try XCTUnwrap(model.destructiveRequest)
        model.performDestructiveRequest(request)
        XCTAssertNil(model.error)
        XCTAssertFalse(try model.store.load().contains { $0.id == device.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: neighbor.appendingPathComponent("manifest.json").path))
    }

    private func isolatedRoot() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["ORBIT_DATA_DIR"], !raw.isEmpty else {
            throw XCTSkip("Set ORBIT_DATA_DIR inside /tmp for instance management model tests.")
        }
        let root = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let allowed = [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/tmp", isDirectory: true)]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        guard allowed.contains(where: { root.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else {
            throw XCTSkip("Instance management model tests require a disposable temporary store.")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
