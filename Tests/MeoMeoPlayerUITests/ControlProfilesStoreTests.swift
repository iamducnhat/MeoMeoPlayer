import Foundation
import XCTest
@testable import OrbitApp
import EmulatorCore

@MainActor
final class ControlProfilesStoreTests: XCTestCase {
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

    func testInvalidImportedProfileIsRejectedWithoutChangingLibrary() throws {
        let root = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("invalid-controls.json")
        let bindings = Array("abcdefghijk").enumerated().map { index, character in
            HostControlBinding(
                label: "Control \(index + 1)",
                trigger: .keyboard,
                triggerValue: String(character),
                action: .hold,
                x: Double(index % 5) / 4,
                y: Double(index / 5) / 2
            )
        }
        let invalid = HostControlProfile(name: "Too many contacts", bindings: bindings)
        try JSONEncoder.meoMeo.encode(invalid).write(to: source, options: .atomic)

        let store = ControlProfilesStore(deviceID: UUID(), baseURL: root.appendingPathComponent("library"))
        let originalIDs = store.profiles.map(\.id)
        XCTAssertThrowsError(try store.importProfile(from: source)) { error in
            XCTAssertEqual(error as? ControlProfilesStoreError, .invalidProfile)
        }
        XCTAssertEqual(store.profiles.map(\.id), originalIDs)
        XCTAssertNil(store.error, "a rejected import must remain a caller-visible throw, not corrupt the store status")
    }

    func testCoreProjectionReportsContactOverflowInsteadOfDroppingBinding() {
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
        XCTAssertNotNil(profile.coreValidationMessage)
        XCTAssertTrue(profile.coreValidationMessage?.contains("mapping contacts") == true)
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
