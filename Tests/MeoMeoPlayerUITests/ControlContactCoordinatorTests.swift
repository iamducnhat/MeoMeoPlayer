import XCTest
@testable import OrbitApp
import EmulatorCore
import EmulatorPlatform

@MainActor
final class ControlContactCoordinatorTests: XCTestCase {
    func testProfileMappingsAndMacrosUseDisjointPhysicalSlots() {
        let bindings = Array("abcdefghij").map { key in
            HostControlBinding(
                label: "Hold \(key)",
                trigger: .keyboard,
                triggerValue: String(key),
                action: .hold
            )
        }
        let profile = HostControlProfile(name: "Full mapping", bindings: bindings)
        let coordinator = ControlContactCoordinator()
        coordinator.sync(profile: profile.coreProfile)

        let mappingIDs = coordinator.allocations.compactMap { owner, physicalID -> Int? in
            guard case .mapping = owner else { return nil }
            return physicalID
        }
        XCTAssertEqual(Set(mappingIDs), Set(ControlContactID.mappingRange))
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), ControlContactID.macroRange.lowerBound)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 1), ControlContactID.macroRange.upperBound)
        XCTAssertNil(coordinator.acquireMacro(logicalID: 2), "the third macro must fail instead of reusing a mapping slot")
    }

    func testReleasingOneOwnerDoesNotReleaseAnotherOwner() {
        let coordinator = ControlContactCoordinator()
        let mappingID = UUID()
        XCTAssertEqual(coordinator.acquireMapping(mappingID), ControlContactID.mappingRange.lowerBound)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), ControlContactID.macroRange.lowerBound)

        coordinator.releaseMapping(mappingID)

        XCTAssertNil(coordinator.allocations[.mapping(mappingID)])
        XCTAssertEqual(coordinator.allocations[.macro(0)], ControlContactID.macroRange.lowerBound)
    }

    func testWideMacroLogicalIDsMapToPhysicalSlotsAndRespectActiveLimit() {
        let coordinator = ControlContactCoordinator()

        XCTAssertEqual(coordinator.acquireMacro(logicalID: 1_024), ControlContactID.macroRange.lowerBound)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), ControlContactID.macroRange.upperBound)
        XCTAssertNil(coordinator.acquireMacro(logicalID: 1_025))
        XCTAssertEqual(coordinator.activeContactCount, 2)

        for logicalID in 1...8 {
            XCTAssertNotNil(coordinator.acquireMacro(logicalID: logicalID))
        }
        XCTAssertEqual(coordinator.activeContactCount, ControlContactAllocator.defaultMaximumActiveContacts)
        XCTAssertNil(coordinator.acquireMacro(logicalID: 9), "the eleventh active contact must be rejected")

        coordinator.releaseMacro(logicalID: 1_024)
        XCTAssertEqual(coordinator.activeContactCount, ControlContactAllocator.defaultMaximumActiveContacts - 1)
        XCTAssertNotNil(coordinator.acquireMacro(logicalID: 9))
    }

    func testPlannerAndManualContactsConsumeMacroBudgetAndAvoidLivePlannerIDs() {
        let coordinator = ControlContactCoordinator()
        coordinator.updatePlannerActiveContacts([14, 15])
        XCTAssertEqual(coordinator.activeContactCount, 2)

        let macroID = coordinator.acquireMacro(logicalID: 77)
        XCTAssertNotNil(macroID)
        XCTAssertFalse([14, 15].contains(macroID ?? -1))

        XCTAssertTrue(coordinator.setManualContact(ControlContactID.manualPrimary, active: true))
        XCTAssertEqual(coordinator.activeContactCount, 4)
        XCTAssertTrue(coordinator.setManualContact(ControlContactID.manualPrimary, active: false))
        XCTAssertEqual(coordinator.activeContactCount, 3)
    }

    func testPlannerCandidateIncludesActiveMacrosAndCanBeRetriedAfterCleanup() {
        let coordinator = ControlContactCoordinator()
        let eightPlannerIDs = Set(4...11)
        coordinator.updatePlannerActiveContacts(eightPlannerIDs)

        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), ControlContactID.macroRange.lowerBound)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 1), ControlContactID.macroRange.upperBound)
        XCTAssertEqual(coordinator.activeContactCount, 10)

        // The ninth planner ID fits in its own wire frame, but not alongside
        // the two macro owners. Rejection leaves the committed planner set
        // unchanged so the candidate can be retried after cleanup.
        XCTAssertFalse(coordinator.canAdmitPlannerContacts(Set(4...12)))
        XCTAssertTrue(coordinator.canAdmitPlannerContacts(eightPlannerIDs))
        XCTAssertEqual(coordinator.activeContactCount, 10)

        coordinator.releaseMacro(logicalID: 0)
        coordinator.releaseMacro(logicalID: 1)
        XCTAssertTrue(coordinator.canAdmitPlannerContacts(Set(4...12)))
        coordinator.updatePlannerActiveContacts(Set(4...12))
        XCTAssertEqual(coordinator.activeContactCount, 9)
    }

    func testManualContactCannotReusePlannerOwnedReservedID() {
        let coordinator = ControlContactCoordinator()
        // Profile pinch plans use the reserved 0/1 IDs. The manual path must
        // reject an overlapping ID even though the union count would not grow.
        coordinator.updatePlannerActiveContacts([ControlContactID.manualPrimary])

        XCTAssertFalse(coordinator.setManualContact(ControlContactID.manualPrimary, active: true))
        XCTAssertEqual(coordinator.activeContactCount, 1)
        XCTAssertTrue(coordinator.setManualContact(ControlContactID.manualSecondary, active: true))
        XCTAssertEqual(coordinator.activeContactCount, 2)
    }

    func testPlannerUsesCoordinatorAssignmentAfterMacroUsesMappingFallback() throws {
        let coordinator = ControlContactCoordinator()
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), 14)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 1), 15)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 2), 4)

        let bindingID = UUID(uuidString: "D0000000-0000-0000-0000-000000000001")!
        let profile = ControlProfile(
            name: "Macro assignment",
            bindings: [
                ControlBinding(
                    id: bindingID,
                    label: "Hold",
                    trigger: .key("H"),
                    action: .hold(at: .center),
                    contactID: ControlContactID.mappingRange.lowerBound
                )
            ]
        )
        let assignments = try XCTUnwrap(coordinator.sync(profile: profile))
        XCTAssertEqual(assignments[bindingID], 5)
        XCTAssertEqual(coordinator.allocations[.mapping(bindingID)], 5)

        var planner = try ControlPlanner(profile: profile, assignedContactIDs: assignments)
        let plan = planner.step(.keyDown("h"), at: 0)
        guard case .touchFrame(let active, _) = plan.commands.first else {
            return XCTFail("the assigned hold did not produce a touch frame")
        }
        XCTAssertEqual(active.map(\.identifier), [5])
        XCTAssertTrue(coordinator.canAdmitPlannerContacts([5]))
    }

    func testProfileSyncDefersAtomicallyWhenMacroFallbackConsumesMappingCapacity() {
        let coordinator = ControlContactCoordinator()
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 0), 14)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 1), 15)
        XCTAssertEqual(coordinator.acquireMacro(logicalID: 2), 4)

        let bindings = Array("abcdefghij").map { key in
            HostControlBinding(
                label: "Hold \(key)",
                trigger: .keyboard,
                triggerValue: String(key),
                action: .hold
            )
        }
        let profile = HostControlProfile(name: "Deferred mapping", bindings: bindings)
        XCTAssertNil(coordinator.sync(profile: profile.coreProfile))
        XCTAssertEqual(coordinator.allocations[.macro(0)], 14)
        XCTAssertEqual(coordinator.allocations[.macro(1)], 15)
        XCTAssertEqual(coordinator.allocations[.macro(2)], 4)
        XCTAssertTrue(coordinator.allocations.keys.allSatisfy {
            if case .mapping = $0 { return false }
            return true
        })

        coordinator.releaseMacro(logicalID: 2)
        guard let assignments = coordinator.sync(profile: profile.coreProfile) else {
            return XCTFail("the profile should fit after the fallback macro releases")
        }
        XCTAssertEqual(Set(assignments.values), Set(4...13))
    }

    func testTenActiveMappingsRejectAnotherManualContact() {
        let coordinator = ControlContactCoordinator()
        for _ in 0..<10 {
            XCTAssertNotNil(coordinator.acquireMapping(UUID()))
        }

        XCTAssertEqual(coordinator.activeContactCount, 10)
        XCTAssertFalse(coordinator.setManualContact(ControlContactID.manualPrimary, active: true))
        XCTAssertFalse(coordinator.setManualContact(ControlContactID.manualPrimary, active: true))
        XCTAssertEqual(coordinator.activeContactCount, 10)
    }

    func testNineActiveMappingsRejectPinchAtomicallyAndReleaseTogether() {
        let coordinator = ControlContactCoordinator()
        var mappingIDs: [UUID] = []
        for _ in 0..<9 {
            let id = UUID()
            mappingIDs.append(id)
            XCTAssertNotNil(coordinator.acquireMapping(id))
        }

        XCTAssertEqual(coordinator.activeContactCount, 9)
        XCTAssertFalse(coordinator.setManualContacts(
            [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
            active: true
        ))
        XCTAssertEqual(coordinator.activeContactCount, 9)

        coordinator.releaseMapping(mappingIDs[0])
        XCTAssertEqual(coordinator.activeContactCount, 8)
        XCTAssertTrue(coordinator.setManualContacts(
            [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
            active: true
        ))
        XCTAssertEqual(coordinator.activeContactCount, 10)
        XCTAssertTrue(coordinator.setManualContacts(
            [ControlContactID.pinchFirst, ControlContactID.pinchSecond],
            active: false
        ))
        XCTAssertEqual(coordinator.activeContactCount, 8)
    }

    func testPlannerAdmissionRejectsOverCapacityWithoutEmittingOrChangingCandidate() {
        let manual = [TouchPoint(identifier: 0, x: 100, y: 200, pressure: 1)]
        let ninePlanner = (1...9).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        let accepted = AndroidTouchFrameAdmission.batches(
            manual: manual,
            planner: ninePlanner,
            released: []
        )
        XCTAssertEqual(accepted?.count, 1)
        XCTAssertEqual(accepted?.first?.count, 10)

        // Adding the tenth planner contact would require eleven active
        // points. Admission is pure, so the caller can leave its committed
        // planner table and coordinator untouched and retry on a later key
        // event instead of stranding the new contact.
        let tenPlanner = (1...10).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        XCTAssertNil(AndroidTouchFrameAdmission.batches(
            manual: manual,
            planner: tenPlanner,
            released: []
        ))

        // The rejected candidate must not replace the committed nine-contact
        // planner table. A subsequent mouse-up can therefore still release
        // its physical ID alongside the old planner state.
        let mouseUp = try! XCTUnwrap(AndroidTouchFrameAdmission.batches(
            manual: [],
            planner: ninePlanner,
            released: [TouchPoint(identifier: 0, x: 100, y: 200, pressure: 0)]
        ))
        XCTAssertTrue(mouseUp.flatMap { $0 }.contains {
            $0.identifier == 0 && $0.pressure == 0
        })
    }

    func testPlannerAdmissionSendsReleasesInSeparateBoundedFrames() {
        let previousIDs = Set(0...11)
        let manual = [TouchPoint(identifier: 0, x: 10, y: 10, pressure: 1)]
        let activePlanner = (1...9).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        let released = [
            TouchPoint(identifier: 10, x: 100, y: 100, pressure: 0),
            TouchPoint(identifier: 11, x: 110, y: 110, pressure: 0)
        ]
        let frames = try! XCTUnwrap(AndroidTouchFrameAdmission.batches(
            manual: manual,
            planner: activePlanner,
            released: released
        ))

        XCTAssertTrue(frames.allSatisfy { $0.count <= ControlContactAllocator.defaultMaximumActiveContacts })
        XCTAssertEqual(
            Set(frames.first!.filter { $0.pressure == 0 }.map(\.identifier)),
            Set([10, 11])
        )

        var guestIDs = previousIDs
        for frame in frames {
            for point in frame {
                if point.pressure > 0 { guestIDs.insert(point.identifier) }
                else { guestIDs.remove(point.identifier) }
            }
        }
        XCTAssertEqual(guestIDs, Set(0...9))
    }

    func testRejectedPlannerAdmissionDoesNotStrandPinchRelease() {
        let pinch = [
            TouchPoint(identifier: ControlContactID.pinchFirst, x: 20, y: 20, pressure: 1),
            TouchPoint(identifier: ControlContactID.pinchSecond, x: 40, y: 20, pressure: 1)
        ]
        let eightPlanner = (4...11).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        let ninePlanner = (4...12).map {
            TouchPoint(identifier: $0, x: $0 * 10, y: $0 * 10, pressure: 1)
        }
        XCTAssertNotNil(AndroidTouchFrameAdmission.batches(
            manual: pinch,
            planner: eightPlanner,
            released: []
        ))
        XCTAssertNil(AndroidTouchFrameAdmission.batches(
            manual: pinch,
            planner: ninePlanner,
            released: []
        ))

        let pinchEnd = try! XCTUnwrap(AndroidTouchFrameAdmission.batches(
            manual: [],
            planner: eightPlanner,
            released: pinch.map {
                TouchPoint(identifier: $0.identifier, x: $0.x, y: $0.y, pressure: 0)
            }
        ))
        let releasedIDs = Set(pinchEnd.flatMap { $0 }.filter { $0.pressure == 0 }.map(\.identifier))
        XCTAssertEqual(
            releasedIDs,
            Set([ControlContactID.pinchFirst, ControlContactID.pinchSecond])
        )
        XCTAssertTrue(pinchEnd.allSatisfy { $0.count <= ControlContactAllocator.defaultMaximumActiveContacts })
    }

    func testTouchDeliveryRetainsBoundedUnionAfterPartialEnqueueAndClearsOnRetry() {
        var delivery = AndroidTouchFrameDelivery()
        let committed = [
            0: TouchPoint(identifier: 0, x: 10, y: 10, pressure: 1)
        ]
        let candidate = [
            1: TouchPoint(identifier: 1, x: 20, y: 20, pressure: 1)
        ]
        let released = [
            TouchPoint(identifier: 0, x: 10, y: 10, pressure: 0)
        ]
        let frames = [
            released,
            Array(candidate.values)
        ]
        var attempts = 0
        let partial = delivery.send(
            frames: frames,
            committedActive: committed,
            candidateActive: candidate,
            released: released,
            sendFrame: { _ in
                attempts += 1
                return attempts == 1
            }
        )
        XCTAssertFalse(partial)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(Set(delivery.recoveryActive.keys), Set([0, 1]))
        XCTAssertEqual(delivery.recoveryReleasePoints.map(\.identifier), [0, 1])

        attempts = 0
        XCTAssertTrue(delivery.send(
            frames: frames,
            committedActive: committed,
            candidateActive: candidate,
            released: released,
            sendFrame: { _ in
                attempts += 1
                return true
            }
        ))
        XCTAssertEqual(delivery.recoveryActive, [:])
        XCTAssertEqual(delivery.recoveryReleased, [:])
    }

    func testFailedDownTerminalRecoveryBlocksNextGestureUntilFreshAdmission() {
        // This drives the same sendAfterRecovery seam used by
        // AndroidInputView.sendTouchTransition: a failed down has no committed
        // host contact, so the later terminal event must still flush its
        // bounded recovery ledger.
        var delivery = AndroidTouchFrameDelivery()
        let failedDown = TouchPoint(identifier: 0, x: 40, y: 50, pressure: 1)
        let nextDown = TouchPoint(identifier: 1, x: 80, y: 90, pressure: 1)
        var sent: [[TouchPoint]] = []

        XCTAssertFalse(delivery.sendAfterRecovery(
            frames: [[failedDown]],
            committedActive: [:],
            candidateActive: [failedDown.identifier: failedDown],
            released: [],
            sendFrame: { frame in
                sent.append(frame)
                return false
            }
        ))
        XCTAssertTrue(delivery.hasPendingRecovery)
        XCTAssertEqual(delivery.recoveryReleasePoints.map(\.identifier), [0])

        // A mouse-up/native-end recovery is terminal. It consumes that event
        // and must not append a new down to the same transport transaction.
        XCTAssertFalse(delivery.sendAfterRecovery(
            frames: [[nextDown]],
            committedActive: [:],
            candidateActive: [nextDown.identifier: nextDown],
            released: [],
            sendFrame: { frame in
                sent.append(frame)
                return true
            }
        ))
        XCTAssertFalse(delivery.hasPendingRecovery)
        XCTAssertEqual(sent.map { $0.map(\.identifier) }, [[0], [0]])

        // Only a subsequent began/down is admitted after cleanup succeeded.
        XCTAssertTrue(delivery.sendAfterRecovery(
            frames: [[nextDown]],
            committedActive: [:],
            candidateActive: [nextDown.identifier: nextDown],
            released: [],
            sendFrame: { frame in
                sent.append(frame)
                return true
            }
        ))
        XCTAssertEqual(sent.map { $0.map(\.identifier) }, [[0], [0], [1]])
    }

    func testNativeEndRecoveryRemainsFailClosedWhenReleaseRetryFails() {
        var delivery = AndroidTouchFrameDelivery()
        let plannerContact = TouchPoint(identifier: 7, x: 100, y: 120, pressure: 1)
        XCTAssertFalse(delivery.sendAfterRecovery(
            frames: [[plannerContact]],
            committedActive: [:],
            candidateActive: [plannerContact.identifier: plannerContact],
            released: [],
            sendFrame: { _ in false }
        ))
        XCTAssertTrue(delivery.hasPendingRecovery)

        // The native ended/cancelled path cannot claim cleanup when the
        // release itself is rejected; the ledger remains for a bounded retry.
        XCTAssertFalse(delivery.finishTerminal(sendFrame: { _ in false }))
        XCTAssertTrue(delivery.hasPendingRecovery)
        XCTAssertFalse(delivery.sendAfterRecovery(
            frames: [[TouchPoint(identifier: 8, x: 2, y: 3, pressure: 1)]],
            committedActive: [:],
            candidateActive: [8: TouchPoint(identifier: 8, x: 2, y: 3, pressure: 1)],
            released: [],
            sendFrame: { _ in false }
        ))
        XCTAssertTrue(delivery.hasPendingRecovery)

        XCTAssertTrue(delivery.finishTerminal(sendFrame: { _ in true }))
        XCTAssertFalse(delivery.hasPendingRecovery)
    }

    func testFailedKeyDownRetainsUncertainCommandAndRequiresFreshDownAfterRecovery() {
        var ledger = AndroidKeyDeliveryLedger()
        let command = AndroidKeyDeliveryLedger.Command.physical(code: 12, codeType: KeyCodeType.mac.rawValue)
        var delivered: [(AndroidKeyDeliveryLedger.Command, AndroidKeyDeliveryLedger.Phase)] = []

        XCTAssertFalse(ledger.keyDown(command) { command, phase in
            delivered.append((command, phase))
            return false
        })
        XCTAssertTrue(ledger.blocked)
        XCTAssertEqual(ledger.uncertain, [command])

        // The event that performs terminal recovery is consumed by the view;
        // a later key-down is the first fresh admission.
        XCTAssertEqual(
            ledger.consumeRecovery { command, phase in
                delivered.append((command, phase))
                return true
            },
            .recovered
        )
        XCTAssertTrue(ledger.keyDown(command) { command, phase in
            delivered.append((command, phase))
            return true
        })
        XCTAssertEqual(delivered.count, 3)
        XCTAssertEqual(ledger.held, [command])
    }

    func testFailedKeyUpRetainsOwnershipAndExhaustsAtThreeRetries() {
        var ledger = AndroidKeyDeliveryLedger()
        let command = AndroidKeyDeliveryLedger.Command.physical(code: 12, codeType: KeyCodeType.mac.rawValue)
        XCTAssertTrue(ledger.keyDown(command) { _, _ in true })
        XCTAssertFalse(ledger.keyUp(command) { _, _ in false })
        XCTAssertEqual(ledger.held, [command], "a rejected release must keep the key logically held")
        XCTAssertEqual(ledger.uncertain, [command])

        XCTAssertEqual(ledger.retry { _, _ in false }, .pending(attempt: 1, unresolved: 1))
        XCTAssertEqual(ledger.retry { _, _ in false }, .pending(attempt: 2, unresolved: 1))
        XCTAssertEqual(ledger.retry { _, _ in false }, .exhausted(unresolved: 1))
        XCTAssertEqual(ledger.retry { _, _ in true }, .exhausted(unresolved: 1))
        XCTAssertTrue(ledger.blocked, "an exhausted release remains fail-closed until session reset")
        XCTAssertFalse(ledger.keyDown(.physical(code: 13, codeType: KeyCodeType.mac.rawValue)) { _, _ in true })

        ledger.reset()
        XCTAssertTrue(ledger.keyDown(command) { _, _ in true })
    }

    func testModifierAndSystemEscapeFailuresShareBoundedRecoveryLedger() {
        var ledger = AndroidKeyDeliveryLedger()
        let modifier = AndroidKeyDeliveryLedger.Command.physical(code: 59, codeType: KeyCodeType.mac.rawValue)
        let escape = AndroidKeyDeliveryLedger.Command.system(name: "GoBack")

        XCTAssertTrue(ledger.keyDown(modifier) { _, _ in true })
        XCTAssertFalse(ledger.keyUp(modifier) { _, _ in false })
        XCTAssertEqual(ledger.retry { _, _ in true }, .recovered)
        XCTAssertTrue(ledger.held.isEmpty)

        XCTAssertFalse(ledger.systemKey(escape) { _, _ in false })
        XCTAssertTrue(ledger.blocked)
        XCTAssertEqual(ledger.retry { _, _ in true }, .recovered)
        XCTAssertFalse(ledger.hasPendingRecovery)
    }

    func testCancellationRetainsUncertainKeyUntilTerminalRetrySucceeds() {
        var ledger = AndroidKeyDeliveryLedger()
        let command = AndroidKeyDeliveryLedger.Command.physical(code: 48, codeType: KeyCodeType.mac.rawValue)
        XCTAssertTrue(ledger.keyDown(command) { _, _ in true })

        XCTAssertEqual(ledger.cancel { _, _ in false }, .pending(attempt: 1, unresolved: 1))
        XCTAssertTrue(ledger.blocked)
        XCTAssertEqual(ledger.uncertain, [command])
        XCTAssertEqual(ledger.cancel { _, _ in true }, .recovered)
        XCTAssertTrue(ledger.held.isEmpty)
        XCTAssertTrue(ledger.uncertain.isEmpty)
    }

    func testDelayedRecoveryAfterCancellationClearsHostKeyLedgers() {
        var ledger = AndroidKeyDeliveryLedger()
        let command = AndroidKeyDeliveryLedger.Command.physical(code: 12, codeType: KeyCodeType.mac.rawValue)
        var modifierKeys: Set<UInt16> = [59]
        var rawKeys: Set<UInt16> = [12]
        var profileKeyDowns: [UInt16: String] = [12: "space"]
        var didReportKeyDeliveryFailure = true

        XCTAssertTrue(ledger.keyDown(command) { _, _ in true })
        XCTAssertEqual(ledger.cancel { _, _ in false }, .pending(attempt: 1, unresolved: 1))
        XCTAssertTrue(ledger.blocked)
        XCTAssertFalse(modifierKeys.isEmpty)
        XCTAssertFalse(rawKeys.isEmpty)
        XCTAssertFalse(profileKeyDowns.isEmpty)

        // The later AppKit event completes the bounded terminal retry. The
        // production view invokes this same shared cleanup immediately after
        // observing `.recovered`, rather than waiting for another key event.
        XCTAssertEqual(ledger.consumeRecovery { _, _ in true }, .recovered)
        AndroidKeyDeliveryState.clearAfterSuccessfulRecovery(
            modifierKeys: &modifierKeys,
            rawKeys: &rawKeys,
            profileKeyDowns: &profileKeyDowns,
            didReportKeyDeliveryFailure: &didReportKeyDeliveryFailure
        )
        XCTAssertTrue(modifierKeys.isEmpty)
        XCTAssertTrue(rawKeys.isEmpty)
        XCTAssertTrue(profileKeyDowns.isEmpty)
        XCTAssertFalse(didReportKeyDeliveryFailure)
    }

    func testSessionBoundaryDiscardsOldKeyAndTouchRecoveryWithoutSendingToNewSession() {
        var ledger = AndroidKeyDeliveryLedger()
        let command = AndroidKeyDeliveryLedger.Command.physical(code: 12, codeType: KeyCodeType.mac.rawValue)
        XCTAssertTrue(ledger.keyDown(command) { _, _ in true })
        XCTAssertFalse(ledger.keyUp(command) { _, _ in false })

        var modifierKeys: Set<UInt16> = [59]
        var rawKeys: Set<UInt16> = [12]
        var profileKeyDowns: [UInt16: String] = [12: "space"]
        var textKeys: Set<UInt16> = [36]
        var didReportKeyDeliveryFailure = true

        var delivery = AndroidTouchFrameDelivery()
        let oldContact = TouchPoint(identifier: 4, x: 80, y: 90, pressure: 1)
        var sendCount = 0
        XCTAssertFalse(delivery.send(
            frames: [[oldContact]],
            committedActive: [:],
            candidateActive: [oldContact.identifier: oldContact],
            released: [],
            sendFrame: { _ in
                sendCount += 1
                return false
            }
        ))
        XCTAssertTrue(delivery.hasPendingRecovery)

        AndroidKeyDeliveryState.resetForSessionBoundary(
            keyDeliveryLedger: &ledger,
            modifierKeys: &modifierKeys,
            rawKeys: &rawKeys,
            profileKeyDowns: &profileKeyDowns,
            textKeys: &textKeys,
            didReportKeyDeliveryFailure: &didReportKeyDeliveryFailure
        )
        delivery.resetForSessionBoundary()

        XCTAssertTrue(ledger.held.isEmpty)
        XCTAssertTrue(ledger.uncertain.isEmpty)
        XCTAssertFalse(ledger.blocked)
        XCTAssertTrue(modifierKeys.isEmpty)
        XCTAssertTrue(rawKeys.isEmpty)
        XCTAssertTrue(profileKeyDowns.isEmpty)
        XCTAssertTrue(textKeys.isEmpty)
        XCTAssertFalse(didReportKeyDeliveryFailure)
        XCTAssertFalse(delivery.hasPendingRecovery)

        let freshContact = TouchPoint(identifier: 5, x: 100, y: 110, pressure: 1)
        XCTAssertTrue(delivery.sendAfterRecovery(
            frames: [[freshContact]],
            committedActive: [:],
            candidateActive: [freshContact.identifier: freshContact],
            released: [],
            sendFrame: { _ in
                sendCount += 1
                return true
            }
        ))
        XCTAssertEqual(sendCount, 2, "session reset must not emit an old-session release frame")
    }

    func testCommandKeyUpDefersOnlyUntrackedNativeOwnership() {
        XCTAssertTrue(AndroidCommandKeyUpPolicy.shouldDeferToNativeHost(
            hasCommandModifier: true,
            hasProfileOwnership: false,
            hasMappedOwnership: false,
            hasRawOwnership: false,
            hasTextOwnership: false
        ))
        XCTAssertFalse(AndroidCommandKeyUpPolicy.shouldDeferToNativeHost(
            hasCommandModifier: true,
            hasProfileOwnership: false,
            hasMappedOwnership: true,
            hasRawOwnership: false,
            hasTextOwnership: false
        ), "a Command-modified mapped-key release must reach Android")
        XCTAssertFalse(AndroidCommandKeyUpPolicy.shouldDeferToNativeHost(
            hasCommandModifier: true,
            hasProfileOwnership: false,
            hasMappedOwnership: false,
            hasRawOwnership: true,
            hasTextOwnership: false
        ), "a Command-modified raw-key release must reach Android")
        XCTAssertFalse(AndroidCommandKeyUpPolicy.shouldDeferToNativeHost(
            hasCommandModifier: true,
            hasProfileOwnership: true,
            hasMappedOwnership: false,
            hasRawOwnership: false,
            hasTextOwnership: false
        ), "a held profile key must release before native deferral")
        XCTAssertFalse(AndroidCommandKeyUpPolicy.shouldDeferToNativeHost(
            hasCommandModifier: true,
            hasProfileOwnership: false,
            hasMappedOwnership: false,
            hasRawOwnership: false,
            hasTextOwnership: true
        ), "a Command-modified text key still belongs to the text path")
        XCTAssertFalse(AndroidCommandKeyUpPolicy.shouldDeferToNativeHost(
            hasCommandModifier: false,
            hasProfileOwnership: false,
            hasMappedOwnership: false,
            hasRawOwnership: false,
            hasTextOwnership: false
        ))
    }

    func testDisplayFocusRestorationRequiresNewRequestAndKeyboardCapture() {
        XCTAssertFalse(
            AndroidDisplayFocusPolicy.shouldRestoreFocus(
                previousRequest: 4,
                currentRequest: 4,
                keyboardCapture: true
            ),
            "an unchanged request must not steal focus during ordinary view updates"
        )
        XCTAssertTrue(
            AndroidDisplayFocusPolicy.shouldRestoreFocus(
                previousRequest: 4,
                currentRequest: 5,
                keyboardCapture: true
            ),
            "a toolbar navigation request must return focus to the Android input view"
        )
        XCTAssertFalse(
            AndroidDisplayFocusPolicy.shouldRestoreFocus(
                previousRequest: 4,
                currentRequest: 5,
                keyboardCapture: false
            ),
            "disabled keyboard capture must not reclaim a native first responder"
        )
    }

    func testCommandEditingShortcutPolicyLeavesModifiedCommandsToHostMenus() {
        XCTAssertTrue(
            AndroidCommandShortcutPolicy.shouldInterceptEditingShortcut(.command),
            "plain Command-A/C/V/X stays available to the guest editing path"
        )
        XCTAssertTrue(
            AndroidCommandShortcutPolicy.shouldInterceptEditingShortcut([.command, .capsLock]),
            "Caps Lock changes letter casing but does not create a host shortcut variant"
        )
        XCTAssertFalse(
            AndroidCommandShortcutPolicy.shouldInterceptEditingShortcut([.command, .shift]),
            "Shift-Command-A must remain available to the native host menu"
        )
        XCTAssertFalse(
            AndroidCommandShortcutPolicy.shouldInterceptEditingShortcut([.command, .option]),
            "Option-Command-V must remain available to the native host menu"
        )
        XCTAssertFalse(
            AndroidCommandShortcutPolicy.shouldInterceptEditingShortcut([.command, .control]),
            "Control-Command-C must remain available to the native host menu"
        )
        XCTAssertFalse(
            AndroidCommandShortcutPolicy.shouldInterceptEditingShortcut([]),
            "a key without Command must continue through the guest input path"
        )
    }
}
