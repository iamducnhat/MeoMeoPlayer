import XCTest
@testable import OrbitApp
import EmulatorCore

final class DeviceSettingsMergeTests: XCTestCase {
    func testThreeWayMergePreservesUneditedExternalConfigurationChanges() {
        let original = DeviceInstance(name: "Android Device")

        var draft = original
        draft.configuration.memoryMB = 6144
        draft.configuration.gpuProfile.customRenderer = "Draft renderer"
        draft.notes = "Keep this note"

        var latest = original
        latest.name = "Renamed in the instance app"
        latest.configuration.diskGB = 64
        latest.configuration.displayDPI = 320
        latest.configuration.gpuProfile.customVendor = "External vendor"

        let merged = DeviceSettingsMergePolicy.merge(
            draft: draft,
            original: original,
            latest: latest
        )

        XCTAssertEqual(merged.name, latest.name)
        XCTAssertEqual(merged.configuration.memoryMB, draft.configuration.memoryMB)
        XCTAssertEqual(merged.configuration.diskGB, latest.configuration.diskGB)
        XCTAssertEqual(merged.configuration.displayDPI, latest.configuration.displayDPI)
        XCTAssertEqual(merged.configuration.gpuProfile.customRenderer, draft.configuration.gpuProfile.customRenderer)
        XCTAssertEqual(merged.configuration.gpuProfile.customVendor, latest.configuration.gpuProfile.customVendor)
        XCTAssertEqual(merged.notes, draft.notes)
    }

    func testThreeWayMergeReconcilesAdvancedKeysIndependently() {
        var original = DeviceInstance()
        original.configuration.advanced = [
            "density_policy": .string("adaptive"),
            "renderer": .string("host")
        ]

        var draft = original
        draft.configuration.advanced["density_policy"] = .string("fixed")

        var latest = original
        latest.configuration.advanced["renderer"] = .string("native")

        let merged = DeviceSettingsMergePolicy.merge(
            draft: draft,
            original: original,
            latest: latest
        )

        XCTAssertEqual(merged.configuration.advanced["density_policy"], .string("fixed"))
        XCTAssertEqual(merged.configuration.advanced["renderer"], .string("native"))
    }

    func testThreeWayMergeLetsTheActiveSettingsDraftWinOnTheSameField() {
        var original = DeviceInstance()
        original.identity.model = "Pixel 5"

        var draft = original
        draft.identity.model = "Pixel 8"

        var latest = original
        latest.identity.model = "Pixel 7"

        let merged = DeviceSettingsMergePolicy.merge(
            draft: draft,
            original: original,
            latest: latest
        )

        XCTAssertEqual(merged.identity.model, draft.identity.model)
    }

    func testIdentityGenerationCannotRegressWhenSavingAnOlderDraft() {
        var original = DeviceInstance()
        original.identity.epoch = 2
        var draft = original
        draft.identity.model = "Edited model"
        draft.identity.epoch = 3
        var latest = original
        latest.identity.epoch = 7

        let merged = DeviceSettingsMergePolicy.merge(
            draft: draft, original: original, latest: latest
        )

        XCTAssertEqual(merged.identity.model, "Edited model")
        XCTAssertEqual(merged.identity.epoch, 7)
    }
}
