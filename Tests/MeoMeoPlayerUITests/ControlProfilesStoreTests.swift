import Foundation
import XCTest
@testable import OrbitApp
import EmulatorCore

@MainActor
final class ControlProfilesStoreTests: XCTestCase {
    func testGamepadBindingsPersistThroughReloadAndExportImport() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let deviceID = UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!
        let buttonID = UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!
        let stickID = UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!
        let button = HostControlBinding(
            id: buttonID,
            label: "Gamepad attack",
            trigger: .gamepadButton,
            triggerValue: GamepadButton.a.rawValue,
            action: .hold,
            x: 0.82,
            y: 0.73
        )
        let stick = HostControlBinding(
            id: stickID,
            label: "Gamepad move",
            trigger: .gamepadLeftStick,
            action: .analogStick,
            x: 0.5,
            y: 0.5,
            x2: 0.85,
            y2: 0.5,
            radius: 0.18
        )
        let store = ControlProfilesStore(deviceID: deviceID, baseURL: root)
        store.updateSelected { profile in
            profile.name = "Physical controller"
            profile.packageIdentifier = "com.example.game"
            profile.bindings = [button, stick]
        }

        let assertProjection: (HostControlProfile, String) -> Void = { profile, context in
            XCTAssertEqual(profile.bindings.count, 2, context)
            XCTAssertNil(profile.coreValidationMessage, context)
            XCTAssertNil(profile.gamepadValidationMessage, context)

            guard let coreButton = profile.coreProfile.bindings.first(where: { $0.id == buttonID }),
                  let coreStick = profile.coreProfile.bindings.first(where: { $0.id == stickID }) else {
                return XCTFail("missing typed core bindings after (context)")
            }
            XCTAssertEqual(coreButton.inputSource, .gamepadButton(.a), context)
            guard case .hold(let buttonPoint) = coreButton.action else {
                return XCTFail("gamepad button action lost its hold mapping after (context)")
            }
            XCTAssertEqual(buttonPoint.x, 0.82, accuracy: 0.000_001, context)
            XCTAssertEqual(buttonPoint.y, 0.73, accuracy: 0.000_001, context)

            XCTAssertEqual(coreStick.inputSource, .gamepadStick(.left), context)
            guard case .joystick(let center, let radius, let vector) = coreStick.action else {
                return XCTFail("left stick action lost its joystick mapping after (context)")
            }
            XCTAssertEqual(center.x, 0.5, accuracy: 0.000_001, context)
            XCTAssertEqual(center.y, 0.5, accuracy: 0.000_001, context)
            XCTAssertEqual(radius, 0.18, accuracy: 0.000_001, context)
            XCTAssertEqual(vector.x, 0.35, accuracy: 0.000_001, context)
            XCTAssertEqual(vector.y, 0, accuracy: 0.000_001, context)

            XCTAssertEqual(
                profile.gamepadProfile.buttons,
                [GamepadButtonMapping(button: .a, bindingID: buttonID)],
                context
            )
            XCTAssertEqual(
                profile.gamepadProfile.leftStick,
                GamepadStickMapping(bindingID: stickID, invertY: true, sensitivity: 1),
                context
            )
        }

        guard let saved = store.selected else {
            return XCTFail("profile was not selected after update")
        }
        assertProjection(saved, "initial save")

        let reloaded = ControlProfilesStore(deviceID: deviceID, baseURL: root)
        guard let reloadedProfile = reloaded.selected else {
            return XCTFail("saved gamepad profile did not reload")
        }
        assertProjection(reloadedProfile, "disk reload")

        let exportedURL = root.appendingPathComponent("gamepad-controls.json")
        try reloaded.exportSelected(to: exportedURL)
        let imported = ControlProfilesStore(
            deviceID: UUID(),
            baseURL: root.appendingPathComponent("imported")
        )
        try imported.importProfile(from: exportedURL)
        guard let importedProfile = imported.selected else {
            return XCTFail("exported gamepad profile did not import")
        }
        assertProjection(importedProfile, "export/import")

        let duplicate = HostControlProfile(
            name: "Duplicate gamepad buttons",
            bindings: [
                button,
                HostControlBinding(
                    id: UUID(),
                    label: "Second A",
                    trigger: .gamepadButton,
                    triggerValue: GamepadButton.a.rawValue,
                    action: .hold,
                    x: 0.2,
                    y: 0.2
                )
            ]
        )
        XCTAssertThrowsError(
            try duplicate.gamepadProfile.validated(against: duplicate.coreProfile)
        ) { error in
            XCTAssertEqual(error as? GamepadProfileValidationError, .duplicateButton(.a))
        }
        let duplicateURL = root.appendingPathComponent("duplicate-gamepad.json")
        try JSONEncoder.meoMeo.encode(duplicate).write(to: duplicateURL, options: .atomic)
        XCTAssertThrowsError(try imported.importProfile(from: duplicateURL)) { error in
            XCTAssertEqual(error as? ControlProfilesStoreError, .invalidProfile)
        }
    }

    func testExportImportRoundTripKeepsBindingsAndSelectsImportedCopy() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let deviceID = UUID()
        let store = ControlProfilesStore(deviceID: deviceID, baseURL: root)
        store.updateSelected { profile in
            profile.name = "Liên Quân"
            profile.packageIdentifier = "com.garena.game.kgvn"
            profile.bindings = [
                HostControlBinding(
                    label: "Attack",
                    trigger: .keyboard,
                    triggerValue: "a",
                    action: .touch,
                    x: 0.82,
                    y: 0.76
                ),
                HostControlBinding(
                    label: "Move",
                    trigger: .keyboard,
                    triggerValue: "w",
                    action: .hold,
                    x: 0.18,
                    y: 0.78
                )
            ]
        }

        let source = root.appendingPathComponent("exported-controls.json")
        try store.exportSelected(to: source)
        let exported = try JSONDecoder.meoMeo.decode(HostControlProfile.self, from: Data(contentsOf: source))
        XCTAssertEqual(exported.bindings.count, 2)
        XCTAssertEqual(exported.packageIdentifier, "com.garena.game.kgvn")

        let importedStore = ControlProfilesStore(deviceID: UUID(), baseURL: root.appendingPathComponent("other"))
        try importedStore.importProfile(from: source)
        XCTAssertEqual(importedStore.profiles.count, 2, "the imported copy should sit beside the default profile")
        XCTAssertEqual(importedStore.selected?.packageIdentifier, "com.garena.game.kgvn")
        XCTAssertEqual(importedStore.selected?.bindings.map(\.label), ["Attack", "Move"])
        XCTAssertNotEqual(importedStore.selected?.id, exported.id, "imports get a new local identity")
    }

    func testUnmatchedPackageDoesNotInheritSelectedAppScopedProfile() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ControlProfilesStore(deviceID: UUID(), baseURL: root)
        let defaultID = try XCTUnwrap(store.selected?.id)
        let appProfile = store.create(
            name: "TouchReceiptProbe QA",
            packageIdentifier: "dev.meomeoplayer.touchreceiptprobe"
        )
        store.updateSelected { profile in
            profile.bindings = [
                HostControlBinding(
                    label: "Pinch",
                    trigger: .keyboard,
                    triggerValue: "q",
                    action: .pinch
                )
            ]
        }

        XCTAssertEqual(
            store.profile(forPackageIdentifier: "dev.meomeoplayer.touchreceiptprobe")?.id,
            appProfile.id,
            "the exact package must still select its app-scoped profile"
        )
        XCTAssertEqual(
            store.profile(forPackageIdentifier: "com.android.systemui")?.id,
            defaultID,
            "SystemUI must fall back to the unscoped default, never the selected game profile"
        )
        XCTAssertEqual(
            store.profile(forPackageIdentifier: nil)?.id,
            defaultID,
            "an unknown foreground package must not inherit an app-scoped profile"
        )
    }

    func testSelectedUnscopedProfileRemainsExplicitGlobalFallback() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ControlProfilesStore(deviceID: UUID(), baseURL: root)
        let global = try XCTUnwrap(store.selected)
        store.updateSelected { profile in
            profile.name = "Manual controls"
        }
        let appProfile = store.create(
            name: "Game controls",
            packageIdentifier: "com.example.game"
        )
        store.select(global.id)

        XCTAssertEqual(
            store.profile(forPackageIdentifier: "com.example.other")?.id,
            global.id
        )
        XCTAssertEqual(store.profile(forPackageIdentifier: nil)?.id, global.id)
        XCTAssertEqual(
            store.profile(forPackageIdentifier: "com.example.game")?.id,
            appProfile.id,
            "an exact app match must take precedence over the global profile"
        )
    }

    func testUnmatchedPackageReturnsNilWhenNoUnscopedProfileExists() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ControlProfilesStore(deviceID: UUID(), baseURL: root)
        let defaultID = try XCTUnwrap(store.selected?.id)
        let appProfile = store.create(
            name: "Game controls",
            packageIdentifier: "com.example.game"
        )
        store.select(defaultID)
        store.deleteSelected()

        XCTAssertEqual(store.selected?.id, appProfile.id)
        XCTAssertNil(store.profile(forPackageIdentifier: "com.android.systemui"))
        XCTAssertNil(store.profile(forPackageIdentifier: nil))
        XCTAssertEqual(
            store.profile(forPackageIdentifier: "com.example.game")?.id,
            appProfile.id
        )
    }

    func testInvalidImportedProfileIsRejectedWithoutChangingLibrary() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("invalid-controls.json")
        let invalid = HostControlProfile(
            name: "Missing Android output",
            bindings: [
                HostControlBinding(
                    label: "Physical W to Android key",
                    trigger: .keyboard,
                    triggerValue: "w",
                    action: .key,
                    targetKey: ""
                )
            ]
        )
        try JSONEncoder.meoMeo.encode(invalid).write(to: source, options: .atomic)

        let store = ControlProfilesStore(deviceID: UUID(), baseURL: root.appendingPathComponent("library"))
        let originalIDs = store.profiles.map(\.id)
        XCTAssertThrowsError(try store.importProfile(from: source)) { error in
            XCTAssertEqual(error as? ControlProfilesStoreError, .invalidProfile)
        }
        XCTAssertEqual(store.profiles.map(\.id), originalIDs)
        XCTAssertNil(store.error, "a rejected import must remain a caller-visible throw, not corrupt the store status")
    }

    func testCoreProjectionKeepsManyBindingsAndLeavesCapacityToThePlanner() {
        let bindings = Array("abcdefghijk").enumerated().map { index, character in
            HostControlBinding(
                label: "Control \(index + 1)",
                trigger: .keyboard,
                triggerValue: String(character),
                action: .hold
            )
        }
        let profile = HostControlProfile(name: "Overflow", bindings: bindings)

        XCTAssertEqual(profile.coreProfile.bindings.count, 11)
        XCTAssertNil(profile.coreValidationMessage)
        XCTAssertEqual(
            profile.coreProfile.bindings.compactMap(\.contactID).count,
            ControlContactID.mappingRange.count
        )
    }

    func testMappingEnabledIncludesRichCoreBindings() {
        let richProfile = HostControlProfile(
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
                )
            ]
        )

        XCTAssertTrue(richProfile.mappingEnabled, "rich controls must enable the shared core input path")
        XCTAssertFalse(HostControlProfile().mappingEnabled)
        XCTAssertFalse(
            HostControlProfile(
                name: "Incomplete control",
                bindings: [HostControlBinding()]
            ).mappingEnabled,
            "an invalid projected profile must not turn the shared input path on"
        )
        XCTAssertTrue(
            HostControlProfile(
                name: "Guest key",
                bindings: [
                    HostControlBinding(
                        label: "Back",
                        trigger: .keyboard,
                        triggerValue: "escape",
                        action: .key,
                        targetKey: "back"
                    )
                ]
            ).mappingEnabled
        )
    }

    func testSameDeviceIDStoresRemainBoundToTheirProvidedBaseURL() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let deviceID = UUID()
        let firstRoot = root.appendingPathComponent("first", isDirectory: true)
        let secondRoot = root.appendingPathComponent("second", isDirectory: true)
        let first = ControlProfilesStore(deviceID: deviceID, baseURL: firstRoot)
        first.updateSelected { profile in
            profile.name = "First store"
            profile.bindings = [
                HostControlBinding(
                    label: "Attack",
                    trigger: .keyboard,
                    triggerValue: "a",
                    action: .touch,
                    x: 0.8,
                    y: 0.7
                )
            ]
        }

        let second = ControlProfilesStore(deviceID: deviceID, baseURL: secondRoot)
        XCTAssertEqual(first.selected?.name, "First store")
        XCTAssertEqual(second.profiles.count, 1)
        XCTAssertEqual(second.selected?.name, "Default controls")
        XCTAssertNotEqual(first.baseURL.standardizedFileURL, second.baseURL.standardizedFileURL)
        let filename = "\(deviceID.uuidString.lowercased()).json"
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstRoot.appendingPathComponent("ControlProfiles").appendingPathComponent(filename).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondRoot.appendingPathComponent("ControlProfiles").appendingPathComponent(filename).path))
    }

    func testDirectionalAndNamedKeyFieldsRoundTripAndProjectSeparately() throws {
        let directionalID = UUID()
        let keyID = UUID()
        let profile = HostControlProfile(
            name: "Liên Quân controls",
            bindings: [
                HostControlBinding(
                    id: directionalID,
                    label: "Move",
                    trigger: .keyboard,
                    triggerValue: "w",
                    action: .analogStick,
                    x: 0.2,
                    y: 0.8,
                    x2: 0.3,
                    y2: 0.8,
                    directionalKeys: .init(up: "w", down: "s", left: "a", right: "d")
                ),
                HostControlBinding(
                    id: keyID,
                    label: "Cast",
                    trigger: .keyboard,
                    triggerValue: "return",
                    action: .key,
                    targetKey: "dpad_up"
                )
            ]
        )

        XCTAssertTrue(profile.bindings.allSatisfy(\.isValid))
        XCTAssertNil(profile.coreValidationMessage)
        let projected = profile.coreProfile
        XCTAssertEqual(projected.bindings.count, 2)

        guard let movement = projected.bindings.first(where: { $0.id == directionalID }),
              let cast = projected.bindings.first(where: { $0.id == keyID }) else {
            return XCTFail("host bindings did not project into the core profile")
        }
        guard case .directionalKeys(let group) = movement.trigger else {
            return XCTFail("movement trigger lost its directional key group")
        }
        XCTAssertEqual(group, ControlDirectionalKeyGroup(up: "w", down: "s", left: "a", right: "d"))
        guard case .directionalJoystick = movement.action else {
            return XCTFail("movement action was not projected as a continuous joystick")
        }
        guard case .guestKey(let output) = cast.action else {
            return XCTFail("Android key output was not projected")
        }
        XCTAssertEqual(output, "dpad_up")

        let data = try JSONEncoder.meoMeo.encode(profile)
        let decoded = try JSONDecoder.meoMeo.decode(HostControlProfile.self, from: data)
        // The product's ISO-8601 persistence format intentionally stores
        // dates at whole-second precision. Compare the profile semantically,
        // then verify that the timestamp stayed within that serialization
        // boundary instead of requiring the discarded fractional seconds.
        var expected = profile
        expected.updatedAt = decoded.updatedAt
        XCTAssertEqual(decoded, expected)
        XCTAssertLessThan(abs(decoded.updatedAt.timeIntervalSince(profile.updatedAt)), 1.0)
    }

    func testSystemKeyAliasesProjectToCanonicalNamedActionsAndRejectGuestKeys() {
        let aliases: [(String, ControlSystemKey)] = [
            ("back", .goBack),
            ("GoBack", .goBack),
            ("home", .goHome),
            ("GoHome", .goHome),
            ("recent", .appSwitch),
            ("recent apps", .appSwitch),
            ("AppSwitch", .appSwitch),
            ("Power", .power)
        ]

        for (alias, expected) in aliases {
            let binding = HostControlBinding(
                label: "System \(alias)",
                trigger: .keyboard,
                triggerValue: "f",
                action: .systemKey,
                targetKey: alias
            )
            let profile = HostControlProfile(name: "System keys", bindings: [binding])
            XCTAssertTrue(binding.isValid, "system alias should be accepted: \(alias)")
            XCTAssertNil(profile.coreValidationMessage, "system alias should validate: \(alias)")
            guard let action = profile.coreProfile.bindings.first?.action,
                  case .systemKey(let key) = action else {
                return XCTFail("system alias did not project as a typed system key: \(alias)")
            }
            XCTAssertEqual(key, expected)
        }

        let unsupported = HostControlBinding(
            label: "Not a system action",
            trigger: .keyboard,
            triggerValue: "f",
            action: .systemKey,
            targetKey: "dpad_up"
        )
        XCTAssertFalse(unsupported.isValid)
        XCTAssertTrue(unsupported.validationMessage?.contains("GoBack") == true)
    }

    func testNativeGestureTriggersProjectWithoutFakeTriggerDetails() throws {
        let scroll = HostControlBinding(
            label: "Native scroll",
            trigger: .scroll,
            triggerValue: "",
            action: .scroll,
            x: 0.2,
            y: 0.3,
            x2: 0,
            y2: 120
        )
        let pinch = HostControlBinding(
            label: "Native pinch",
            trigger: .pinch,
            triggerValue: "",
            action: .pinch,
            x: 0.7,
            y: 0.4,
            radius: 0.1,
            value: 1.2
        )
        let keyboardScroll = HostControlBinding(
            label: "Keyboard scroll",
            trigger: .keyboard,
            triggerValue: "space",
            action: .scroll,
            x: 0.5,
            y: 0.5,
            x2: 0,
            y2: 60
        )
        let keyboardPinch = HostControlBinding(
            label: "Keyboard pinch",
            trigger: .keyboard,
            triggerValue: "p",
            action: .pinch,
            x: 0.5,
            y: 0.5,
            radius: 0.08,
            value: 1.1
        )
        let profile = HostControlProfile(
            name: "Native gestures",
            bindings: [scroll, pinch, keyboardScroll, keyboardPinch]
        )

        XCTAssertTrue(profile.bindings.allSatisfy(\.isValid))
        XCTAssertNil(profile.coreValidationMessage)
        guard let projectedScroll = profile.coreProfile.bindings.first(where: { $0.id == scroll.id }),
              let projectedPinch = profile.coreProfile.bindings.first(where: { $0.id == pinch.id }),
              let projectedKeyboardScroll = profile.coreProfile.bindings.first(where: { $0.id == keyboardScroll.id }),
              let projectedKeyboardPinch = profile.coreProfile.bindings.first(where: { $0.id == keyboardPinch.id }) else {
            return XCTFail("gesture bindings did not project")
        }
        XCTAssertEqual(projectedScroll.trigger, .scroll)
        XCTAssertEqual(projectedPinch.trigger, .pinch)
        XCTAssertEqual(projectedKeyboardScroll.trigger, .key("space"))
        XCTAssertEqual(projectedKeyboardPinch.trigger, .key("p"))

        let invalidPair = HostControlBinding(
            label: "Invalid native pair",
            trigger: .scroll,
            action: .pinch
        )
        XCTAssertFalse(invalidPair.isValid)
        XCTAssertTrue(invalidPair.validationMessage?.contains("native scroll") == true)

        let duplicateNative = HostControlProfile(
            name: "Duplicate native",
            bindings: [scroll, HostControlBinding(
                label: "Second scroll",
                trigger: .scroll,
                action: .scroll
            )]
        )
        XCTAssertTrue(duplicateNative.bindings.allSatisfy(\.isValid))
        XCTAssertNotNil(duplicateNative.coreValidationMessage)
    }

    func testLegacyKeyProfileUsesTriggerAsAndroidOutputWhenFieldIsAbsent() throws {
        let id = UUID()
        let legacy = """
        {
          "id": "\(id.uuidString)",
          "name": "Legacy",
          "packageIdentifier": null,
          "bindings": [{
            "id": "\(UUID().uuidString)",
            "label": "Jump",
            "trigger": "keyboard",
            "triggerValue": "space",
            "action": "key",
            "x": 0.5, "y": 0.5, "x2": 0.7, "y2": 0.5,
            "radius": 0.12, "duration": 0.25, "repeatCount": 1, "value": 1
          }],
          "overlay": {"isVisible": true, "showLabels": true, "showGuides": true, "opacity": 0.84},
          "updatedAt": "1970-01-01T00:00:00Z"
        }
        """
        let decoded = try JSONDecoder.meoMeo.decode(HostControlProfile.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.bindings.first?.targetKey, "space")
        XCTAssertNil(decoded.bindings.first?.directionalKeys)
    }

    func testSemanticKeyCodecAcceptsNamedPhysicalKeysAndRejectsHostShortcuts() {
        XCTAssertEqual(MeoControlKeyCodec.normalized("↩"), "return")
        XCTAssertEqual(MeoControlKeyCodec.normalized("⇥"), "tab")
        XCTAssertTrue(MeoControlKeyCodec.isValid("return"))
        XCTAssertTrue(MeoControlKeyCodec.isValid("f12"))
        XCTAssertTrue(MeoControlKeyCodec.isValid("dpad_up"))
        XCTAssertFalse(MeoControlKeyCodec.isValid("⌘K"))
        XCTAssertFalse(MeoControlKeyCodec.isValid(""))
    }

    private func makeTemporaryStore() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeoMeoPlayer-ControlProfiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

private extension JSONEncoder {
    static var meoMeo: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var meoMeo: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
