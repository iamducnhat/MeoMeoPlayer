import Foundation
import XCTest
@testable import EmulatorCore

final class IdentityStoreTests: XCTestCase {
    func testGeneratedIdentityIsFormatValidAndRoundTrips() throws {
        let preset = try XCTUnwrap(DevicePreset.all.first(where: { $0.id == "pixel_5" }))
        let identity = DeviceIdentity.generated(preset: preset)

        XCTAssertEqual(identity.presetID, preset.id)
        XCTAssertEqual(identity.brand, preset.brand)
        XCTAssertTrue(IdentityTools.validateIMEI(identity.imei1))
        XCTAssertTrue(IdentityTools.validateIMEI(identity.imei2))
        XCTAssertTrue(IdentityTools.validateIMEISV(identity.imeisv))
        XCTAssertTrue(IdentityTools.validateMAC(identity.wifiMAC))
        XCTAssertTrue(IdentityTools.validateMAC(identity.bluetoothMAC))
        XCTAssertFalse(identity.serial.isEmpty)
        XCTAssertEqual(identity.epoch, 1)

        let data = try JSONEncoder().encode(identity)
        let decoded = try JSONDecoder().decode(DeviceIdentity.self, from: data)
        XCTAssertEqual(decoded, identity)
    }

    func testSeededIdentifiersAreStableAndPresetOnlyChangesPresentationFields() {
        let preset = DevicePreset.xiaomi13
        let seed = Data("identity-test-seed".utf8)
        let firstIMEI = IdentityTools.generateIMEI(seed: seed)
        let secondIMEI = IdentityTools.generateIMEI(seed: seed)
        XCTAssertEqual(firstIMEI, secondIMEI)
        XCTAssertTrue(IdentityTools.validateIMEI(firstIMEI))
        XCTAssertEqual(
            IdentityTools.generateLocalMAC(seed: seed, kind: "wifi"),
            IdentityTools.generateLocalMAC(seed: seed, kind: "wifi")
        )
        XCTAssertNotEqual(
            IdentityTools.generateLocalMAC(seed: seed, kind: "wifi"),
            IdentityTools.generateLocalMAC(seed: seed, kind: "bluetooth")
        )

        var existing = DeviceIdentity.generated(preset: .pixel5)
        let oldIMEI = existing.imei1
        existing = IdentityTools.applyPreset(preset, to: existing)
        XCTAssertEqual(existing.presetID, preset.id)
        XCTAssertEqual(existing.model, preset.model)
        XCTAssertEqual(existing.imei1, oldIMEI)
    }

    func testStoreSaveLoadMetadataAndDeviceDirectory() throws {
        let root = try makeTemporaryDirectory()
        let store = DeviceStore(baseURL: root)
        var device = DeviceInstance(name: "Primary", identity: .generated(preset: .pixel5))
        device.configuration.devicePreset = DevicePreset.pixel5.id

        try store.save([device])
        let loaded = try store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].id, device.id)
        XCTAssertEqual(loaded[0].identity, device.identity)
        XCTAssertEqual(loaded[0].configuration, device.configuration)

        let metadata = try store.metadata()
        XCTAssertEqual(metadata.schemaVersion, 1)
        XCTAssertEqual(metadata.deviceCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("devices.json").path))
        XCTAssertEqual(
            store.directory(for: device.id).path,
            root.appendingPathComponent("devices", isDirectory: true)
                .appendingPathComponent(device.id.uuidString.lowercased(), isDirectory: true).path
        )
    }

    func testCloneAndResetCreateFreshIdentityWhilePreservingTheOriginal() throws {
        let root = try makeTemporaryDirectory()
        let store = DeviceStore(baseURL: root)
        let device = DeviceInstance(name: "Primary", identity: .generated(preset: .pixel7))
        try store.save([device])

        let clone = try store.cloneNewIdentity(device)
        XCTAssertNotEqual(clone.id, device.id)
        XCTAssertNotEqual(clone.identity.imei1, device.identity.imei1)
        XCTAssertNotEqual(clone.identity.serial, device.identity.serial)
        XCTAssertGreaterThan(clone.identity.epoch, device.identity.epoch)
        XCTAssertEqual(clone.name, "Primary Copy")

        let afterClone = try store.load()
        let originalAfterClone = try XCTUnwrap(afterClone.first(where: { $0.id == device.id }))
        XCTAssertEqual(originalAfterClone.identity, device.identity)

        let reset = try store.resetIdentity(device)
        XCTAssertEqual(reset.id, device.id)
        XCTAssertNotEqual(reset.identity.imei1, device.identity.imei1)
        XCTAssertGreaterThan(reset.identity.epoch, device.identity.epoch)

        try store.delete(clone.id)
        XCTAssertEqual(try store.load().count, 1)
        XCTAssertThrowsError(try store.delete(clone.id)) { error in
            guard case DeviceStoreError.deviceNotFound(clone.id) = error else {
                return XCTFail("Expected deviceNotFound, got \(error)")
            }
        }
    }

    func testCloneCanUseManagedImageWithoutChangingLegacySourceOrSettings() throws {
        let store = DeviceStore(baseURL: try makeTemporaryDirectory())
        var source = DeviceInstance(name: "Legacy", identity: .generated(preset: .pixel5))
        source.configuration.imagePackage = "system-images;android-36;google_apis;arm64-v8a"
        source.configuration.memoryMB = 6144
        try store.save([source])

        let targetImage = DeviceConfiguration().imagePackage
        let clone = try store.cloneNewIdentity(source, imagePackage: targetImage)
        XCTAssertEqual(clone.configuration.imagePackage, targetImage)
        XCTAssertEqual(clone.configuration.memoryMB, source.configuration.memoryMB)
        XCTAssertNotEqual(clone.id, source.id)
        XCTAssertNotEqual(clone.identity.imei1, source.identity.imei1)
        let original = try XCTUnwrap(store.load().first(where: { $0.id == source.id }))
        XCTAssertEqual(original.configuration, source.configuration)
        XCTAssertEqual(original.identity, source.identity)
    }

    func testCloneUsesLatestCanonicalSourceWhenCallerSnapshotIsStale() throws {
        let store = DeviceStore(baseURL: try makeTemporaryDirectory())
        var source = DeviceInstance(name: "Original", identity: .generated(preset: .pixel5))
        source.configuration.memoryMB = 4096
        source.configuration.imagePackage = "system-images;android-35;default;arm64-v8a"
        try store.save([source])

        let staleCaller = source
        var canonicalIdentity = source.identity
        canonicalIdentity.isCustom = true
        canonicalIdentity.brand = "Acme"
        canonicalIdentity.manufacturer = "Acme Devices"
        canonicalIdentity.marketingName = "Acme Test Phone"
        canonicalIdentity.model = "ACME-1"
        canonicalIdentity.epoch = 7

        _ = try store.update(source.id) { stored in
            stored.name = "Canonical Source"
            stored.configuration.memoryMB = 8192
            stored.configuration.imagePackage = "system-images;android-36;google_apis;arm64-v8a"
            stored.identity = canonicalIdentity
        }

        let clone = try store.cloneNewIdentity(staleCaller)

        XCTAssertEqual(clone.name, "Canonical Source Copy")
        XCTAssertEqual(clone.configuration.memoryMB, 8192)
        XCTAssertEqual(clone.configuration.imagePackage, "system-images;android-36;google_apis;arm64-v8a")
        XCTAssertTrue(clone.identity.isCustom)
        XCTAssertEqual(clone.identity.brand, "Acme")
        XCTAssertEqual(clone.identity.manufacturer, "Acme Devices")
        XCTAssertEqual(clone.identity.marketingName, "Acme Test Phone")
        XCTAssertEqual(clone.identity.model, "ACME-1")
        XCTAssertEqual(clone.identity.epoch, 8)
        XCTAssertNotEqual(clone.id, source.id)
        XCTAssertNotEqual(clone.identity.serial, canonicalIdentity.serial)
        XCTAssertNotEqual(clone.identity.imei1, canonicalIdentity.imei1)
        XCTAssertTrue(clone.avdName.hasPrefix("orbit_"))

        let saved = try store.load()
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.first(where: { $0.id == source.id })?.name, "Canonical Source")
    }

    func testCorruptStoreIsPreservedAndReportsARecoverableError() throws {
        let root = try makeTemporaryDirectory()
        let storeURL = root.appendingPathComponent("devices.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = Data("{ this is not valid JSON".utf8)
        try original.write(to: storeURL)

        XCTAssertThrowsError(try DeviceStore(baseURL: root).load()) { error in
            guard case let DeviceStoreError.corruptFile(path, preservedPath, reason) = error else {
                return XCTFail("Expected corruptFile, got \(error)")
            }
            XCTAssertEqual(path, storeURL.path)
            XCTAssertTrue(reason.isEmpty == false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: preservedPath))
            XCTAssertEqual(try? Data(contentsOf: URL(fileURLWithPath: preservedPath)), original)
            XCTAssertTrue(error.localizedDescription.contains("corrupt"))
        }
        XCTAssertEqual(try Data(contentsOf: storeURL), original)
    }

    func testConfigurationBoundsAndStoppedOnlyChanges() throws {
        var invalid = DeviceConfiguration()
        invalid.cpuCount = 0
        invalid.memoryMB = 256
        invalid.diskGB = 2
        invalid.displayWidth = 200
        invalid.displayHeight = 100
        invalid.displayDPI = 32
        invalid.maxFPS = 0
        invalid.windowScale = 4
        XCTAssertGreaterThanOrEqual(invalid.validationErrors().count, 8)
        XCTAssertThrowsError(try invalid.validate())

        var stoppedOnlyChange = DeviceConfiguration()
        stoppedOnlyChange.cpuCount = 8
        XCTAssertThrowsError(
            try stoppedOnlyChange.validateChange(from: DeviceConfiguration(), phase: .running)
        ) { error in
            guard case let DeviceConfigurationValidationError.requiresStopped(fields, phase) = error else {
                return XCTFail("Expected requiresStopped, got \(error)")
            }
            XCTAssertEqual(fields, [.cpuCount])
            XCTAssertEqual(phase, .running)
        }

        var liveChange = DeviceConfiguration()
        liveChange.maxFPS = 120
        XCTAssertThrowsError(
            try liveChange.validateChange(from: DeviceConfiguration(), phase: .running)
        ) { error in
            guard case let DeviceConfigurationValidationError.requiresStopped(fields, phase) = error else {
                return XCTFail("Expected requiresStopped, got \(error)")
            }
            XCTAssertEqual(fields, [.maxFPS])
            XCTAssertEqual(phase, .running)
        }
        XCTAssertTrue(DeviceConfigurationField.cpuCount.requiresStopped)
        XCTAssertTrue(DeviceConfigurationField.maxFPS.requiresStopped)
    }

    func testMemoryMinimumIsExplicitAndRejectsTheFormer512MBValue() throws {
        XCTAssertEqual(DeviceConfiguration.minimumMemoryMB, 1_024)

        var tooSmall = DeviceConfiguration()
        tooSmall.memoryMB = 512
        let errors = tooSmall.validationErrors()
        guard case let .invalidValue(field, value, allowed) = errors.first else {
            return XCTFail("Expected a memory validation error, got \(errors)")
        }
        XCTAssertEqual(field, .memoryMB)
        XCTAssertEqual(value, "512")
        XCTAssertEqual(allowed, "1024...131072")
        XCTAssertEqual(
            errors.first?.localizedDescription,
            "Android needs at least 1 GB of memory to start. The current setting is 512 MB; choose 1024 MB or more, then try again."
        )

        var minimum = DeviceConfiguration()
        minimum.memoryMB = DeviceConfiguration.minimumMemoryMB
        XCTAssertNoThrow(try minimum.validate())

        var tooLarge = DeviceConfiguration()
        tooLarge.memoryMB = DeviceConfiguration.memoryMBRange.upperBound + 1
        let upperBoundErrors = tooLarge.validationErrors()
        XCTAssertEqual(
            upperBoundErrors.first?.localizedDescription,
            "Android supports at most 131072 MB of memory. The current setting is 131073 MB; choose 131072 MB or less, then try again."
        )
    }

    func testDisplayRangeErrorsUseReadableLabelsAndPreserveBounds() {
        var width = DeviceConfiguration()
        width.displayWidth = 200
        XCTAssertEqual(
            width.validationErrors().first?.localizedDescription,
            "Display width must be between 320 and 7680 pixels. The current value is 200."
        )

        var height = DeviceConfiguration()
        height.displayHeight = 100
        XCTAssertEqual(
            height.validationErrors().first?.localizedDescription,
            "Display height must be between 240 and 4320 pixels. The current value is 100."
        )

        var dpi = DeviceConfiguration()
        dpi.displayDPI = 32
        XCTAssertEqual(
            dpi.validationErrors().first?.localizedDescription,
            "Display DPI must be between 72 and 640. The current value is 32."
        )

        var fontScale = DeviceConfiguration()
        fontScale.fontScale = 2.01
        XCTAssertEqual(
            fontScale.validationErrors().first?.localizedDescription,
            "Font scale must be between 0.85 and 2.0. The current value is 2.01."
        )
    }

    func testStoppedChangeErrorUsesReadableDisplayLabels() throws {
        var changed = DeviceConfiguration()
        changed.displayWidth = 1_280
        changed.fontScale = 1.5

        XCTAssertThrowsError(try changed.validateChange(from: DeviceConfiguration(), phase: .running)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "Changing display width, font scale requires a stopped device; current phase is running."
            )
        }
    }

    func testLogicalWorkspacePolicyPreservesSupportedDensityEnvelope() throws {
        let supported: [(width: Int, height: Int, dpi: Int)] = [
            (320, 240, 72),       // Low physical resolution, large logical workspace.
            (1600, 900, 480),     // Documented compact landscape workspace.
            (1600, 900, 640),     // Smallest documented landscape edge: 225dp.
            (900, 1600, 640),     // Portrait equivalent: 225dp short edge.
            (900, 900, 640),      // Exact square 225dp boundary.
        ]

        for display in supported {
            var configuration = DeviceConfiguration()
            configuration.displayWidth = display.width
            configuration.displayHeight = display.height
            configuration.displayDPI = display.dpi
            XCTAssertNoThrow(
                try configuration.validate(),
                "Expected \(display.width)x\(display.height)@\(display.dpi) to remain within the logical workspace envelope."
            )
        }
    }

    func testLogicalWorkspacePolicyRejectsTooSmallDerivedDisplay() throws {
        var configuration = DeviceConfiguration()
        configuration.displayWidth = 320
        configuration.displayHeight = 240
        configuration.displayDPI = 640

        let errors = configuration.validationErrors()
        guard case let .logicalWorkspaceTooSmall(widthDP, heightDP, minimumDP) = errors.first else {
            return XCTFail("Expected a derived logical workspace validation error, got \(errors)")
        }
        XCTAssertEqual(widthDP, 80.0, accuracy: 0.001)
        XCTAssertEqual(heightDP, 60.0, accuracy: 0.001)
        XCTAssertEqual(minimumDP, 225.0, accuracy: 0.001)
        XCTAssertTrue(errors.first?.localizedDescription.contains("selected resolution and DPI") == true)
        XCTAssertTrue(errors.first?.localizedDescription.contains("MeoMeoPlayer needs at least 225.0 dp") == true)
        XCTAssertTrue(errors.first?.localizedDescription.contains("Increase the resolution or lower the DPI") == true)
        XCTAssertThrowsError(try configuration.validate())
    }

    func testLogicalWorkspacePolicyRejectsJustBelowBoundaryInEitherOrientation() throws {
        for display in [(899, 900), (900, 899)] {
            var configuration = DeviceConfiguration()
            configuration.displayWidth = display.0
            configuration.displayHeight = display.1
            configuration.displayDPI = 640
            XCTAssertTrue(
                configuration.validationErrors().contains {
                    if case .logicalWorkspaceTooSmall = $0 { return true }
                    return false
                },
                "Expected \(display.0)x\(display.1)@640 to fall below the 225dp logical edge."
            )
        }
    }

    func testKeyboardMappingsRequireSingleUniqueCaseInsensitiveKeys() throws {
        var invalid = DeviceConfiguration()
        invalid.keyMappings = [
            KeyMapping(key: "", x: 0.1, y: 0.1),
            KeyMapping(key: "Space", x: 0.2, y: 0.2),
            KeyMapping(key: "W", x: 0.3, y: 0.3),
            KeyMapping(key: "w", x: 0.4, y: 0.4),
        ]

        let errors = invalid.validationErrors()
        XCTAssertEqual(errors.count, 3)
        guard case let DeviceConfigurationValidationError.invalidKeyMapping(row, _, issue) = errors[0] else {
            return XCTFail("Expected the empty mapping key to be rejected")
        }
        XCTAssertEqual(row, 1)
        XCTAssertEqual(issue, .requiresSingleCharacter)
        XCTAssertTrue(errors[0].localizedDescription.contains("row 1"))
        guard case let DeviceConfigurationValidationError.invalidKeyMapping(spaceRow, _, spaceIssue) = errors[1] else {
            return XCTFail("Expected the multi-character mapping key to be rejected")
        }
        XCTAssertEqual(spaceRow, 2)
        XCTAssertEqual(spaceIssue, .requiresSingleCharacter)
        guard case let DeviceConfigurationValidationError.invalidKeyMapping(duplicateRow, _, duplicateIssue) = errors[2] else {
            return XCTFail("Expected case-insensitive duplicate mapping keys to be rejected")
        }
        XCTAssertEqual(duplicateRow, 4)
        XCTAssertEqual(duplicateIssue, .duplicate(ofRow: 3))
        XCTAssertThrowsError(try invalid.validate())

        var valid = DeviceConfiguration()
        valid.keyMappings = [
            KeyMapping(key: "W", x: 0.1, y: 0.1),
            KeyMapping(key: "a", x: 0.2, y: 0.2),
            KeyMapping(key: " ", x: 0.3, y: 0.3),
            KeyMapping(key: "đ", x: 0.4, y: 0.4),
            KeyMapping(key: "🛡️", x: 0.5, y: 0.5),
        ]
        XCTAssertNoThrow(try valid.validate())
    }

    func testTimeZoneValidationMatchesRuntimeIdentifierContract() throws {
        var valid = DeviceConfiguration()
        valid.timeZone = "America/Los_Angeles"
        XCTAssertNoThrow(try valid.validate())

        // AndroidRuntime leaves an empty value unset, which keeps the host
        // default behavior. The model must preserve that option.
        valid.timeZone = ""
        XCTAssertNoThrow(try valid.validate())

        var invalid = DeviceConfiguration()
        invalid.timeZone = "Mars/Olympus"
        let errors = invalid.validationErrors()
        guard case let .invalidValue(field, value, allowed) = errors.first(where: {
            guard case let .invalidValue(field, _, _) = $0 else { return false }
            return field == .timeZone
        }) else {
            return XCTFail("Expected an invalid time-zone validation error")
        }
        XCTAssertEqual(field, .timeZone)
        XCTAssertEqual(value, "Mars/Olympus")
        XCTAssertEqual(allowed, "an IANA identifier or empty")
        XCTAssertTrue(invalid.validationErrors().contains {
            if case .invalidValue(field: .timeZone, value: "Mars/Olympus", allowed: _) = $0 { return true }
            return false
        })
        XCTAssertThrowsError(try invalid.validate())
    }

    func testLegacyKeyMappingCoordinatesRequireFiniteValuesWithoutAddingRangeLimits() throws {
        var valid = DeviceConfiguration()
        valid.keyMappings = [
            KeyMapping(key: "W", x: 0.25, y: 0.75),
            KeyMapping(key: "A", x: 800, y: 450),
            // Finite pixel coordinates outside the display are still accepted
            // here; ControlModels clamps them after pixel conversion.
            KeyMapping(key: "S", x: -10, y: 2_000),
        ]
        XCTAssertNoThrow(try valid.validate())

        valid.keyMappings[0].x = .nan
        valid.keyMappings[1].y = .infinity
        valid.keyMappings[2].x = -.infinity
        let errors = valid.validationErrors()
        let coordinateErrors = errors.compactMap { error -> Int? in
            guard case let .invalidKeyMapping(row, _, issue) = error,
                  issue == .coordinatesMustBeFinite else { return nil }
            return row
        }
        XCTAssertEqual(coordinateErrors, [1, 2, 3])
        XCTAssertEqual(coordinateErrors.count, 3)
        XCTAssertTrue(errors.contains {
            $0.localizedDescription == "Keyboard mapping row 1 needs finite x and y coordinates."
        })
        XCTAssertThrowsError(try valid.validate())
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Orbit-IdentityStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }
}
