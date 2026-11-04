import Foundation
import XCTest
@testable import EmulatorCore

final class GuestGPUProfileTests: XCTestCase {
    func testLegacyConfigurationDefaultsToAutomaticGuestGPUIdentity() throws {
        let encoded = try JSONEncoder().encode(DeviceConfiguration())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "gpuProfile")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(DeviceConfiguration.self, from: legacyData)
        XCTAssertEqual(decoded.gpuProfile, GuestGPUProfile())
        XCTAssertEqual(try decoded.gpuProfile.validatedOverride(), nil)
        XCTAssertEqual(try decoded.gpuProfile.validatedTargetPackages(), [])
        XCTAssertEqual(
            try decoded.gpuProfile.validatedActivation().status,
            .automatic
        )
    }

    func testCatalogHasRequestedFamiliesAndUsesTierDefaults() throws {
        XCTAssertGreaterThanOrEqual(GuestGPUProfile.allPresets.count, 28)
        XCTAssertEqual(GuestGPUProfile.defaultPreset(for: .low)?.id, "adreno_610")
        XCTAssertEqual(GuestGPUProfile.defaultPreset(for: .medium)?.id, "adreno_650")
        XCTAssertEqual(GuestGPUProfile.defaultPreset(for: .high)?.id, "adreno_740")
        XCTAssertEqual(GuestGPUProfile.defaultPreset(for: .ultra)?.id, "adreno_850")
        XCTAssertNil(GuestGPUProfile.defaultPreset(for: .automatic))
        XCTAssertNil(GuestGPUProfile.defaultPreset(for: .custom))

        for id in [
            "adreno_610", "adreno_612", "adreno_618", "adreno_619", "adreno_620",
            "adreno_640", "adreno_650", "adreno_660", "adreno_730", "adreno_735",
            "adreno_740", "adreno_750", "adreno_830", "adreno_840", "adreno_850",
            "mali_g57", "mali_g68", "mali_g710", "immortalis_g715", "mali_g720",
            "immortalis_g720", "immortalis_g925", "mali_g1_ultra_mc12", "mali_g2_ultra_nx",
            "xclipse_920", "xclipse_940", "xclipse_950", "xclipse_960"
        ] {
            XCTAssertNotNil(GuestGPUProfile.preset(id: id), "Missing catalog entry \(id)")
        }
    }

    func testEveryTierDefaultCanBeSelectedAndSaved() throws {
        for mode in GuestGPUProfile.Mode.allCases where mode.requiresPreset {
            let preset = try XCTUnwrap(GuestGPUProfile.defaultPreset(for: mode))
            XCTAssertTrue(GuestGPUProfile.presets(in: mode).contains(preset))
            var configuration = DeviceConfiguration()
            configuration.gpuProfile = GuestGPUProfile(mode: mode, presetID: preset.id)
            XCTAssertNoThrow(try configuration.validate(), "Default for \(mode.rawValue) must be valid")
            XCTAssertEqual(try configuration.gpuProfile.validatedOverride()?.renderer, preset.renderer)
        }
    }

    func testPresetResolvesRendererAndVendorWithoutChangingHostBackend() throws {
        var configuration = DeviceConfiguration()
        let originalBackend = configuration.graphics
        configuration.gpuProfile = GuestGPUProfile(mode: .high, presetID: "adreno_740")

        let override = try XCTUnwrap(configuration.gpuProfile.validatedOverride())
        XCTAssertEqual(override.renderer, "Adreno (TM) 740")
        XCTAssertEqual(override.vendor, "Qualcomm")
        XCTAssertEqual(configuration.graphics, originalBackend)

        configuration.maxFPS = 240
        XCTAssertEqual(configuration.maxFPS, 240)
        XCTAssertTrue(configuration.changedFields(from: DeviceConfiguration()).contains(.gpuProfile))
        XCTAssertTrue(DeviceConfigurationField.gpuProfile.requiresStopped)
        XCTAssertThrowsError(try configuration.validateChange(from: DeviceConfiguration(), phase: .running)) { error in
            guard case let DeviceConfigurationValidationError.requiresStopped(fields, phase) = error else {
                return XCTFail("Expected stopped-device validation, got \(error)")
            }
            XCTAssertEqual(fields, [.maxFPS, .gpuProfile])
            XCTAssertEqual(phase, .running)
        }
    }

    func testGuestGPUProfileRoundTripsAndPreservesInactiveCustomValues() throws {
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            customRenderer: "  Vendor private renderer  ",
            customVendor: "  Vendor private  ",
            targetPackages: ["com.example.game", "com.example.overlay"]
        )
        let decoded = try JSONDecoder().decode(
            GuestGPUProfile.self,
            from: JSONEncoder().encode(profile)
        )
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(decoded.targetPackages, ["com.example.game", "com.example.overlay"])
        XCTAssertEqual(try decoded.validatedOverride()?.renderer, "Adreno (TM) 740")

        let custom = GuestGPUProfile(
            mode: .custom,
            presetID: "not-used-while-custom",
            customRenderer: "  Renderer Δ  ",
            customVendor: "   "
        )
        let customOverride = try XCTUnwrap(custom.validatedOverride())
        XCTAssertEqual(customOverride.renderer, "Renderer Δ")
        XCTAssertNil(customOverride.vendor)
    }

    func testAutomaticDoesNotValidateInactiveOrStaleFields() throws {
        let automatic = GuestGPUProfile(
            mode: .automatic,
            presetID: "missing-preset",
            customRenderer: String(repeating: "x", count: 300),
            customVendor: "line\nvalue"
        )
        XCTAssertNil(try automatic.validatedOverride())
    }

    func testLegacyExplicitProfileWithoutTargetsIsInactiveAndKeepsNativeBoot() throws {
        let legacy = GuestGPUProfile(mode: .ultra, presetID: "adreno_850")
        XCTAssertEqual(try legacy.validatedTargetPackages(), [])
        XCTAssertEqual(try legacy.validatedActivation().status, .inactiveNoTargets)
    }

    func testTargetedProfileCanonicalizesPackagesAndPreservesOneIdentity() throws {
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            targetPackages: ["com.example.game", "com.example.overlay"]
        )
        XCTAssertEqual(
            try profile.validatedTargetPackages(),
            ["com.example.game", "com.example.overlay"]
        )
        guard case let .targeted(packages, override) = try profile.validatedActivation() else {
            return XCTFail("Expected a targeted activation")
        }
        XCTAssertEqual(packages, ["com.example.game", "com.example.overlay"])
        XCTAssertEqual(override.renderer, "Adreno (TM) 740")
        XCTAssertEqual(override.vendor, "Qualcomm")
    }

    func testTargetPackageValidationRejectsAmbiguousOrUnsafeValues() throws {
        for package in [
            "com.example.game:com.example.other",
            " com.example.game",
            "com",
            "com..example.game",
            "com.example/game"
        ] {
            XCTAssertThrowsError(
                try GuestGPUProfile(
                    mode: .high,
                    presetID: "adreno_740",
                    targetPackages: [package]
                ).validatedTargetPackages(),
                "Expected invalid target \(package) to be rejected"
            ) { error in
                guard let typed = error as? GuestGPUProfileValidationError,
                      case .invalidTargetPackage(package) = typed else {
                    return XCTFail("Unexpected error for \(package): \(error)")
                }
            }
        }

        XCTAssertThrowsError(
            try GuestGPUProfile(
                mode: .high,
                presetID: "adreno_740",
                targetPackages: ["com.example.game", "com.example.game"]
            ).validatedTargetPackages()
        ) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .duplicateTargetPackage("com.example.game")
            )
        }
    }

    func testTargetPackageBoundsAndAutomaticRetainsTargetsWithoutActivatingThem() throws {
        let tooMany = (0..<GuestGPUProfile.maxTargetPackageCount + 1).map {
            "com.example.game\($0)"
        }
        XCTAssertThrowsError(
            try GuestGPUProfile(
                mode: .high,
                presetID: "adreno_740",
                targetPackages: tooMany
            ).validatedTargetPackages()
        ) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .tooManyTargetPackages(maximum: GuestGPUProfile.maxTargetPackageCount)
            )
        }

        let automaticWithPreference = GuestGPUProfile(
            targetPackages: ["com.example.game"]
        )
        XCTAssertEqual(try automaticWithPreference.validatedTargetPackages(), ["com.example.game"])
        XCTAssertEqual(try automaticWithPreference.validatedActivation().status, .automatic)

        XCTAssertThrowsError(
            try GuestGPUProfile(targetPackages: ["not-a-package"]).validatedActivation()
        ) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .invalidTargetPackage("not-a-package")
            )
        }

        let longPackages = (0..<GuestGPUProfile.maxTargetPackageCount).map {
            "com.example.\(String(repeating: "a", count: 150))\($0)"
        }
        XCTAssertThrowsError(
            try GuestGPUProfile(
                mode: .high,
                presetID: "adreno_740",
                targetPackages: longPackages
            ).validatedTargetPackages()
        ) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .targetPackageListTooLong(maximumBytes: GuestGPUProfile.maxTargetPackageListBytes)
            )
        }
    }

    func testCustomValidationTrimsAndRejectsEmptyControlsAndByteLimits() throws {
        XCTAssertThrowsError(try GuestGPUProfile(mode: .custom, customRenderer: "   ").validatedOverride()) { error in
            XCTAssertEqual(error as? GuestGPUProfileValidationError, .missingCustomRenderer)
        }
        XCTAssertThrowsError(try GuestGPUProfile(mode: .custom, customRenderer: "renderer\nname").validatedOverride()) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .customValueContainsControlCharacters(field: "renderer")
            )
        }
        XCTAssertThrowsError(try GuestGPUProfile(mode: .custom, customRenderer: "renderer\u{2028}name").validatedOverride()) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .customValueContainsControlCharacters(field: "renderer")
            )
        }
        XCTAssertThrowsError(try GuestGPUProfile(mode: .custom, customRenderer: "ok", customVendor: String(repeating: "v", count: 129)).validatedOverride()) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .customValueTooLong(field: "vendor", maximumBytes: 128)
            )
        }
        XCTAssertThrowsError(try GuestGPUProfile(mode: .custom, customRenderer: String(repeating: "界", count: 86)).validatedOverride()) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .customValueTooLong(field: "renderer", maximumBytes: 255)
            )
        }
    }

    func testPresetUnknownAndTierMismatchAreReadableAndInactivePresetIsIgnored() throws {
        let unknown = GuestGPUProfile(mode: .ultra, presetID: "does-not-exist")
        XCTAssertThrowsError(try unknown.validatedOverride()) { error in
            XCTAssertEqual(error as? GuestGPUProfileValidationError, .unknownPreset(id: "does-not-exist"))
            XCTAssertTrue(error.localizedDescription.contains("no longer available"))
        }

        let mismatch = GuestGPUProfile(mode: .low, presetID: "adreno_740")
        XCTAssertThrowsError(try mismatch.validatedOverride()) { error in
            XCTAssertEqual(
                error as? GuestGPUProfileValidationError,
                .presetTierMismatch(presetID: "adreno_740", expected: .low, actual: .high)
            )
            XCTAssertTrue(error.localizedDescription.contains("matching preset"))
        }

        var configuration = DeviceConfiguration()
        configuration.gpuProfile = mismatch
        XCTAssertTrue(configuration.validationErrors().contains { error in
            if case .invalidGPUProfile = error { return true }
            return false
        })

        configuration.gpuProfile.mode = .automatic
        XCTAssertNoThrow(try configuration.validate())
    }
}
