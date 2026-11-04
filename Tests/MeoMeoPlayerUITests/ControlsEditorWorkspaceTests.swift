import Foundation
import XCTest
@testable import OrbitApp

@MainActor
final class ControlsEditorWorkspaceTests: XCTestCase {
    func testToolPayloadIsScopedToDeviceAndEditorSession() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        workspace.begin()
        let payload = try XCTUnwrap(workspace.payload(for: .tap))
        XCTAssertTrue(workspace.accepts(payload))

        let foreignDevice = ControlToolPayload(
            deviceID: UUID(),
            sessionID: payload.sessionID,
            tool: .tap
        )
        XCTAssertFalse(workspace.accepts(foreignDevice))

        let foreignSession = ControlToolPayload(
            deviceID: workspace.deviceID,
            sessionID: UUID(),
            tool: .tap
        )
        XCTAssertFalse(workspace.accepts(foreignSession))

        workspace.end()
        XCTAssertFalse(workspace.accepts(payload), "A closed editor must reject stale drops")
    }

    func testGuestGeometryUsesAspectFitAndRejectsLetterbox() {
        let geometry = GuestControlGeometry(
            viewSize: CGSize(width: 1_000, height: 600),
            guestSize: CGSize(width: 1_600, height: 900)
        )

        XCTAssertEqual(geometry.contentRect.origin.x, 0, accuracy: 0.0001)
        XCTAssertEqual(geometry.contentRect.origin.y, 18.75, accuracy: 0.0001)
        XCTAssertNil(
            geometry.normalizedPoint(at: CGPoint(x: 500, y: 4)),
            "A drop in the host letterbox must not place a guest control"
        )

        guard let normalized = geometry.normalizedPoint(at: CGPoint(x: 500, y: 300)) else {
            return XCTFail("The center of the aspect-fit guest should be inside the content rectangle")
        }
        XCTAssertEqual(normalized.x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(normalized.y, 0.5, accuracy: 0.0001)

        let roundTrip = geometry.point(for: CGPoint(x: 0.2, y: 0.8))
        XCTAssertEqual(geometry.normalizedPoint(at: roundTrip)?.x ?? -1, 0.2, accuracy: 0.0001)
        XCTAssertEqual(geometry.normalizedPoint(at: roundTrip)?.y ?? -1, 0.8, accuracy: 0.0001)
    }

    func testMovingSwipeKeepsEndpointVectorAndClampsAtDisplayEdge() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        workspace.begin()
        let binding = try XCTUnwrap(workspace.add(tool: .swipe, at: CGPoint(x: 0.2, y: 0.25)))
        let initialVector = (
            x: binding.x2 - binding.x,
            y: binding.y2 - binding.y
        )

        XCTAssertTrue(workspace.move(bindingID: binding.id, to: CGPoint(x: 0.95, y: 0.25)))
        let moved = try XCTUnwrap(workspace.selectedBinding)
        XCTAssertEqual(moved.x2 - moved.x, initialVector.x, accuracy: 0.0001)
        XCTAssertEqual(moved.y2 - moved.y, initialVector.y, accuracy: 0.0001)
        XCTAssertEqual(moved.x2, 1, accuracy: 0.0001)

        XCTAssertTrue(
            workspace.moveEndpoint(
                bindingID: binding.id,
                endpoint: .end,
                to: CGPoint(x: 0.3, y: 0.75)
            )
        )
        XCTAssertEqual(workspace.selectedBinding?.x2 ?? -1, 0.3, accuracy: 0.0001)
        XCTAssertEqual(workspace.selectedBinding?.y2 ?? -1, 0.75, accuracy: 0.0001)
    }

    func testGestureToolsDefaultToNativeTriggersWithoutTextualDetails() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        workspace.begin()
        let scroll = try XCTUnwrap(workspace.add(tool: .scroll, at: CGPoint(x: 0.2, y: 0.3)))
        XCTAssertEqual(scroll.trigger, .scroll)
        XCTAssertTrue(scroll.triggerValue.isEmpty)
        XCTAssertTrue(scroll.isValid)

        let pinch = try XCTUnwrap(workspace.add(tool: .pinch, at: CGPoint(x: 0.7, y: 0.4)))
        XCTAssertEqual(pinch.trigger, .pinch)
        XCTAssertTrue(pinch.triggerValue.isEmpty)
        XCTAssertTrue(pinch.isValid)
    }

    func testInvalidDraftCannotSaveAndCancelRestoresLastSavedProfile() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        let saved = workspace.draft
        workspace.begin()
        _ = workspace.add(tool: .tap, at: CGPoint(x: 0.5, y: 0.5))

        XCTAssertTrue(workspace.hasChanges)
        XCTAssertFalse(workspace.canSave, "A palette item without a physical trigger is incomplete")
        XCTAssertThrowsError(try workspace.save()) { error in
            guard case .invalidProfile = error as? ControlsEditorWorkspaceError else {
                return XCTFail("Expected an invalid profile error, received \(error)")
            }
        }

        workspace.cancel()
        XCTAssertFalse(workspace.isEditing)
        XCTAssertFalse(workspace.hasChanges)
        XCTAssertEqual(workspace.draft, saved)
    }

    func testIDBoundInspectorProjectionSurvivesReorderDeletionAndCancel() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        workspace.begin()
        let first = try XCTUnwrap(workspace.add(tool: .tap, at: CGPoint(x: 0.2, y: 0.2)))
        workspace.draft.bindings[0].label = "First"
        workspace.draft.bindings[0].triggerValue = "a"
        let second = try XCTUnwrap(workspace.add(tool: .tap, at: CGPoint(x: 0.8, y: 0.8)))
        workspace.draft.bindings[1].label = "Second"
        workspace.draft.bindings[1].triggerValue = "b"
        _ = try workspace.save()

        let firstID = first.id
        let firstLabel = "First"
        let secondID = second.id
        let projection = workspace.binding(
            for: firstID,
            keyPath: \.label,
            fallback: firstLabel
        )

        // A retained SwiftUI binding must follow the control identity rather
        // than the array slot captured when the inspector was built.
        workspace.draft.bindings.reverse()
        XCTAssertEqual(projection.wrappedValue, firstLabel)
        projection.wrappedValue = "First edited"
        XCTAssertEqual(
            workspace.draft.bindings.first(where: { $0.id == firstID })?.label,
            "First edited"
        )
        XCTAssertEqual(
            workspace.draft.bindings.first(where: { $0.id == secondID })?.label,
            "Second"
        )

        // Removing the selected control leaves a stale Binding alive. Its
        // getter uses the captured fallback and its setter cannot touch the
        // remaining control.
        workspace.draft.bindings.removeAll(where: { $0.id == firstID })
        XCTAssertEqual(projection.wrappedValue, firstLabel)
        projection.wrappedValue = "Must not update another control"
        XCTAssertEqual(
            workspace.draft.bindings.first(where: { $0.id == secondID })?.label,
            "Second"
        )

        // Cancel replaces the whole draft, which is the lifecycle that
        // previously left the native Slider/TextField closures indexing stale
        // array positions.
        workspace.cancel()
        XCTAssertEqual(workspace.draft.bindings.count, 2)
        XCTAssertEqual(
            workspace.draft.bindings.first(where: { $0.id == firstID })?.label,
            firstLabel
        )
        XCTAssertEqual(projection.wrappedValue, firstLabel)
        // The original control is restored by Cancel, so an ID-bound
        // projection may safely address that restored control again.
        projection.wrappedValue = "First after cancel"
        XCTAssertEqual(
            workspace.draft.bindings.first(where: { $0.id == firstID })?.label,
            "First after cancel"
        )

        // A projection for an unsaved control must instead become a safe
        // fallback/no-op when Cancel removes that control from the draft.
        workspace.begin()
        let transient = try XCTUnwrap(workspace.add(tool: .pinch, at: CGPoint(x: 0.5, y: 0.5)))
        workspace.draft.bindings[2].label = "Transient"
        let transientProjection = workspace.binding(
            for: transient.id,
            keyPath: \.label,
            fallback: "Transient"
        )
        workspace.cancel()
        XCTAssertEqual(transientProjection.wrappedValue, "Transient")
        transientProjection.wrappedValue = "Must remain a no-op after cancel"
        XCTAssertNil(workspace.draft.bindings.first(where: { $0.id == transient.id }))
        XCTAssertEqual(
            workspace.draft.bindings.first(where: { $0.id == firstID })?.label,
            firstLabel
        )
    }

    func testDirtyDraftBlocksSwitchingToAnotherProfile() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        let originalID = workspace.draft.id
        let other = workspace.store.create(name: "Combat controls")
        workspace.store.select(originalID)
        workspace.begin()
        _ = workspace.add(tool: .tap, at: CGPoint(x: 0.5, y: 0.5))

        XCTAssertThrowsError(try workspace.selectProfile(other.id)) { error in
            XCTAssertEqual(error as? ControlsEditorWorkspaceError, .unsavedChanges)
        }
        XCTAssertEqual(workspace.draft.id, originalID)
        XCTAssertEqual(workspace.store.selectedID, originalID)
        XCTAssertTrue(workspace.hasChanges)
    }

    func testPersistenceFailureRollsBackStoreAndAllowsRetryAfterRepair() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        workspace.begin()
        let binding = try XCTUnwrap(workspace.add(tool: .tap, at: CGPoint(x: 0.4, y: 0.6)))
        workspace.draft.bindings[0].triggerValue = "space"
        let originalProfile = workspace.store.selected

        let profilesDirectory = root.appendingPathComponent("ControlProfiles", isDirectory: true)
        try FileManager.default.removeItem(at: profilesDirectory)
        XCTAssertTrue(
            FileManager.default.createFile(
                atPath: profilesDirectory.path,
                contents: Data("blocked".utf8)
            )
        )

        XCTAssertThrowsError(try workspace.save()) { error in
            guard case .persistenceFailed = error as? ControlsEditorWorkspaceError else {
                return XCTFail("Expected a persistence failure, received \(error)")
            }
        }
        XCTAssertTrue(workspace.isEditing)
        XCTAssertTrue(workspace.hasChanges)
        XCTAssertEqual(workspace.store.selected, originalProfile)
        XCTAssertFalse(workspace.store.error?.isEmpty ?? true)
        XCTAssertEqual(workspace.draft.bindings.first?.id, binding.id)

        try FileManager.default.removeItem(at: profilesDirectory)
        try FileManager.default.createDirectory(at: profilesDirectory, withIntermediateDirectories: true)
        let saved = try workspace.save()

        XCTAssertEqual(saved.bindings.first?.id, binding.id)
        XCTAssertTrue(workspace.isEditing)
        XCTAssertFalse(workspace.hasChanges)
        XCTAssertNil(workspace.store.error)
        XCTAssertEqual(workspace.store.selected?.bindings.first?.triggerValue, "space")
    }

    func testSavePersistsDraftAndLeavesWorkspaceOpen() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let deviceID = UUID()
        let workspace = ControlsEditorWorkspace(deviceID: deviceID, baseURL: root)
        workspace.begin()
        let binding = try XCTUnwrap(workspace.add(tool: .tap, at: CGPoint(x: 0.4, y: 0.6)))
        workspace.draft.bindings[0].triggerValue = "space"

        let saved = try workspace.save()
        XCTAssertEqual(saved.bindings.first?.id, binding.id)
        XCTAssertTrue(workspace.isEditing)
        XCTAssertFalse(workspace.hasChanges)

        let reloaded = ControlsEditorWorkspace(deviceID: deviceID, baseURL: root)
        XCTAssertEqual(reloaded.store.selected?.bindings.first?.id, binding.id)
        XCTAssertEqual(reloaded.store.selected?.bindings.first?.triggerValue, "space")
    }

    func testSavedStatusClearsWhenDraftBecomesInvalid() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = ControlsEditorWorkspace(deviceID: UUID(), baseURL: root)
        workspace.begin()
        _ = try XCTUnwrap(workspace.add(tool: .tap, at: CGPoint(x: 0.4, y: 0.6)))
        workspace.draft.bindings[0].triggerValue = "space"

        _ = try workspace.save()
        XCTAssertEqual(workspace.status, "Controls saved")
        XCTAssertFalse(workspace.hasChanges)

        workspace.draft.bindings[0].triggerValue = ""

        XCTAssertTrue(workspace.hasChanges)
        XCTAssertFalse(workspace.canSave)
        XCTAssertNil(workspace.status)
    }

    private func makeTemporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeoMeoControlsEditorTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
