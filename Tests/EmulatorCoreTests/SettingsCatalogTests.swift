import Foundation
import XCTest
@testable import EmulatorCore

final class SettingsCatalogTests: XCTestCase {
    private func catalogURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/OrbitApp/Resources/settings-catalog.json")
    }

    func testBundledCatalogHasStableCoverage() throws {
        let catalog = try SettingsCatalog.load(from: catalogURL())
        XCTAssertEqual(catalog.schemaVersion, 1)
        XCTAssertEqual(catalog.groups.count, 20)
        XCTAssertNil(catalog.setting(id: "android_api_level"))
        XCTAssertNil(catalog.setting(id: "system_image_source"))
        XCTAssertEqual(catalog.settings.count, 159)
        XCTAssertEqual(Set(catalog.settings.map(\.id)).count, 159)

        for group in catalog.groups {
            XCTAssertEqual(group.key, group.id)
            XCTAssertFalse(group.title.isEmpty)
            for setting in group.settings {
                XCTAssertEqual(setting.group, group.id)
                XCTAssertEqual(setting.key, "\(group.id).\(setting.id)")
                XCTAssertFalse(setting.title.isEmpty)
                XCTAssertFalse(setting.description.isEmpty)
            }
        }
    }

    func testStructuredDefaultsAndLookupPreserveJSONValueShape() throws {
        let catalog = try SettingsCatalog.load(from: catalogURL())

        let resolution = try XCTUnwrap(catalog.setting(id: "guest_resolution"))
        guard case .object(let resolutionObject) = resolution.defaultValue else {
            return XCTFail("guest_resolution should retain its width/height object")
        }
        XCTAssertEqual(resolutionObject["width"], .number(1600))
        XCTAssertEqual(resolutionObject["height"], .number(900))

        let identity = try XCTUnwrap(catalog.setting(key: "identity_telephony.identity_telephony_bundle"))
        guard case .object(let identityObject) = identity.defaultValue else {
            return XCTFail("IdentityBundleSpec should retain its structured default")
        }
        XCTAssertNotNil(identityObject["field_input_policies"])
        XCTAssertEqual(identity.applicationCapability, .configOnly)
        XCTAssertEqual(identity.mutability, .editable)

        let appSet = try XCTUnwrap(catalog.setting(id: "external_identifier_status"))
        XCTAssertEqual(appSet.applicationCapability, .providerObservation)
        XCTAssertEqual(appSet.mutability, .readOnly)
    }

    func testCapabilityClassificationSeparatesAutonomousAutomationFromInputPlayback() throws {
        let catalog = try SettingsCatalog.load(from: catalogURL())
        let blockedIDs = ["memory_write_or_injection", "force_fps_unlock"]
        for id in blockedIDs {
            let setting = try XCTUnwrap(catalog.setting(id: id))
            XCTAssertEqual(setting.applicationCapability, .unavailable, id)
            XCTAssertFalse(setting.editorEnabled, id)
        }

        let autonomous = try XCTUnwrap(catalog.setting(id: "automation_macro_engine"))
        XCTAssertEqual(autonomous.mutability, .readOnly)
        XCTAssertEqual(autonomous.valueType, .enumeration)
        XCTAssertEqual(autonomous.defaultValue, .string("blocked"))
        XCTAssertEqual(autonomous.options?.first?.value, .string("blocked"))
        XCTAssertEqual(autonomous.applicationCapability, .unavailable)
        XCTAssertFalse(autonomous.editorEnabled)

        let inputPlayback = try XCTUnwrap(catalog.setting(id: "input_macro_playback"))
        XCTAssertEqual(inputPlayback.mutability, .readOnly)
        XCTAssertEqual(inputPlayback.valueType, .enumeration)
        XCTAssertEqual(inputPlayback.applicationCapability, .implemented)
        XCTAssertEqual(inputPlayback.defaultValue, .string("available"))
        XCTAssertFalse(inputPlayback.editorEnabled)

        for setting in catalog.settings where setting.applicationCapability == .providerObservation {
            XCTAssertEqual(setting.mutability, .readOnly, setting.id)
            XCTAssertFalse(setting.editorEnabled, setting.id)
        }

        for setting in catalog.settings where setting.mutability == .readOnly {
            XCTAssertFalse(setting.editorEnabled, setting.id)
        }

        for setting in catalog.settings where setting.valueType == .enumeration {
            guard setting.defaultValue != .null, let options = setting.options else { continue }
            XCTAssertTrue(options.contains { $0.value == setting.defaultValue }, setting.id)
        }
    }

    func testFontScaleDescriptorMatchesTheStartupReadbackContract() throws {
        let catalog = try SettingsCatalog.load(from: catalogURL())
        let fontScale = try XCTUnwrap(catalog.setting(id: "font_scale"))
        let range = try XCTUnwrap(fontScale.range)
        XCTAssertEqual(fontScale.applicationCapability, .implemented)
        XCTAssertEqual(fontScale.applyPhase, "startup")
        XCTAssertEqual(range.min ?? .null, .number(0.85))
        XCTAssertEqual(range.max ?? .null, .number(2.0))
        XCTAssertTrue(fontScale.description.contains("reads the value back"))
        XCTAssertTrue(fontScale.notes?.contains("without silent clamping") == true)
    }

    func testLoadDataIsIndependentOfBundleLocation() throws {
        let data = try Data(contentsOf: catalogURL())
        let catalog = try SettingsCatalog.load(data: data)
        XCTAssertEqual(catalog.settings.count, 159)
    }
}
