import Foundation
import XCTest
@testable import OrbitApp
import EmulatorCore

@MainActor
final class AppModelControlProfileTests: XCTestCase {
    func testApplyingProfilePreservesExplicitMappingPreference() throws {
        let root = try temporaryModelRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let profile = HostControlProfile(
            name: "Rich controls",
            bindings: [
                HostControlBinding(
                    label: "Move",
                    trigger: .keyboard,
                    triggerValue: "w",
                    action: .analogStick,
                    x: 0.2,
                    y: 0.8,
                    x2: 0.3,
                    y2: 0.8,
                    directionalKeys: .wasd
                ),
                HostControlBinding(
                    label: "Attack",
                    trigger: .keyboard,
                    triggerValue: "x",
                    action: .touch,
                    x: 0.7,
                    y: 0.8
                )
            ]
        )
        XCTAssertTrue(profile.mappingEnabled)
        XCTAssertEqual(profile.legacyKeyMappings.count, 1)

        for enabled in [false, true] {
            try apply(profile, withMappingEnabled: enabled, in: root)
        }
    }

    private func apply(
        _ profile: HostControlProfile,
        withMappingEnabled enabled: Bool,
        in root: URL
    ) throws {
        let model = AppModel()
        XCTAssertEqual(model.store.baseURL.standardizedFileURL, root.standardizedFileURL)
        let id = UUID()
        var device = DeviceInstance(id: id, name: "Mapping preference fixture")
        device.configuration.keyMappingEnabled = enabled

        // Keep the real AppModel/store path under an explicitly supplied
        // temporary ORBIT_DATA_DIR.  The model's default bootstrap device is
        // replaced by this isolated fixture before applying the profile.
        try model.store.save([device])
        model.devices = [device]
        model.activeConfigurations[id] = device.configuration

        model.applyControlsProfile(profile, to: id)

        XCTAssertNil(model.error)
        XCTAssertEqual(model.device(id)?.configuration.keyMappingEnabled, enabled)
        XCTAssertEqual(model.device(id)?.configuration.keyMappings, profile.legacyKeyMappings)
        XCTAssertEqual(model.activeConfigurations[id]?.keyMappingEnabled, enabled)
        XCTAssertEqual(model.activeConfigurations[id]?.keyMappings, profile.legacyKeyMappings)

        let persisted = try XCTUnwrap(model.store.load().first(where: { $0.id == id }))
        XCTAssertEqual(persisted.configuration.keyMappingEnabled, enabled)
        XCTAssertEqual(persisted.configuration.keyMappings, profile.legacyKeyMappings)
    }

    private func temporaryModelRoot() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["ORBIT_DATA_DIR"], !raw.isEmpty else {
            throw XCTSkip("Set ORBIT_DATA_DIR to an explicit temporary directory for AppModel store tests.")
        }

        let directory = URL(fileURLWithPath: raw, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let allowedRoots = [
            FileManager.default.temporaryDirectory,
            URL(fileURLWithPath: "/tmp", isDirectory: true)
        ].map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        guard allowedRoots.contains(where: { root in
            directory.path == root || directory.path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }) else {
            throw XCTSkip("ORBIT_DATA_DIR must point inside the macOS temporary directory.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
