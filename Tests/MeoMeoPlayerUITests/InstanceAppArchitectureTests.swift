import Foundation
import XCTest
@testable import OrbitApp
import EmulatorCore
@testable import EmulatorPlatform

final class InstanceAppArchitectureTests: XCTestCase {
    func testInstanceControlChannelRejectsWrongNonceAndKeepsAtomicStatus() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-instance-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let channel = try InstanceControlChannel(storeBase: root, instanceID: id, nonce: "nonce-a")

        try channel.write(.start)
        let commands = channel.readCommands()
        XCTAssertEqual(commands.map(\.command), [.start])

        try channel.write(.settings)
        XCTAssertEqual(channel.readCommands().map(\.command), [.settings])

        let now = Date()
        try channel.write(.pause, issuedAt: now.addingTimeInterval(2))
        try channel.write(.stop, issuedAt: now.addingTimeInterval(1))
        XCTAssertEqual(channel.readCommands().map(\.command), [.stop, .pause])
        try channel.write(.start, issuedAt: now.addingTimeInterval(-121))
        XCTAssertTrue(channel.readCommands().isEmpty)

        let lifecycleIntentID = UUID()
        try channel.write(status: InstanceStatusEnvelope(
            id: id,
            phase: .running,
            processID: 42,
            runtimeEpoch: UUID(),
            updatedAt: Date(),
            message: nil,
            lifecycleIntentID: lifecycleIntentID
        ))
        XCTAssertEqual(channel.readStatus()?.phase, .running)
        XCTAssertEqual(channel.readStatus()?.lifecycleIntentID, lifecycleIntentID)

        let foreign = InstanceCommandEnvelope(id: id, command: .stop, nonce: "nonce-b", issuedAt: Date())
        let foreignData = try JSONEncoder.meoMeo.encode(foreign)
        try foreignData.write(to: channel.directory.appendingPathComponent("command-foreign.json"), options: .atomic)
        XCTAssertTrue(channel.readCommands().isEmpty)
    }

    func testInstanceCommandPollerSerializesConcurrentPollsAndPreservesOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-command-poller-order-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let id = UUID()
        let channel = try InstanceControlChannel(storeBase: root, instanceID: id, nonce: "nonce")
        let now = Date()
        try channel.write(.open, issuedAt: now.addingTimeInterval(-3))
        try channel.write(.settings, issuedAt: now.addingTimeInterval(-2))
        try channel.write(.controls, issuedAt: now.addingTimeInterval(-1))
        let poller = InstanceCommandPoller(channel: channel)

        // Several scheduled ticks must still produce one serialized drain:
        // one caller consumes the batch and all later callers observe the
        // empty queue. The batch itself keeps the channel's issuedAt order.
        let batches = await withTaskGroup(of: [InstanceCommandEnvelope].self, returning: [[InstanceCommandEnvelope]].self) { group in
            for _ in 0..<4 {
                group.addTask { await poller.poll() }
            }
            var result: [[InstanceCommandEnvelope]] = []
            for await batch in group { result.append(batch) }
            return result
        }

        let nonEmpty = batches.filter { !$0.isEmpty }
        XCTAssertEqual(nonEmpty.count, 1)
        XCTAssertEqual(nonEmpty[0].map(\.command), [.open, .settings, .controls])
        XCTAssertTrue(channel.readCommands().isEmpty)
    }

    func testCancelledInstanceCommandPollerDoesNotConsumeAQueuedCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-command-poller-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let id = UUID()
        let channel = try InstanceControlChannel(storeBase: root, instanceID: id, nonce: "nonce")
        try channel.write(.settings)
        let poller = InstanceCommandPoller(channel: channel)
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            return await poller.poll()
        }

        // Yielding after cancellation releases a task that is guaranteed to
        // enter poll() with its cancellation flag set. The actor must leave
        // the command for a replacement monitor rather than consuming it.
        task.cancel()
        gate.continuation.yield(())
        gate.continuation.finish()
        let cancelledBatch = await task.value
        XCTAssertTrue(cancelledBatch.isEmpty)
        XCTAssertEqual(channel.readCommands().map(\.command), [.settings])
    }

    func testRuntimeControlsRequireAnEpoch() {
        XCTAssertTrue(InstanceCommand.stop.requiresRuntimeEpoch)
        XCTAssertTrue(InstanceCommand.pause.requiresRuntimeEpoch)
        XCTAssertTrue(InstanceCommand.resume.requiresRuntimeEpoch)
        XCTAssertFalse(InstanceCommand.start.requiresRuntimeEpoch)
        XCTAssertFalse(InstanceCommand.settings.requiresRuntimeEpoch)
        XCTAssertFalse(InstanceCommand.controls.requiresRuntimeEpoch)
        XCTAssertFalse(InstanceCommand.open.requiresRuntimeEpoch)
    }

    func testManualStopFenceRejectsLateStartButAllowsNewExplicitStart() {
        var fence = InstanceLifecycleFence()
        let stop = Date(timeIntervalSince1970: 10_000)

        XCTAssertTrue(fence.acceptsStartCommand(issuedAt: stop.addingTimeInterval(-1)))
        fence.markManualStop(at: stop)

        XCTAssertFalse(fence.acceptsStartCommand(issuedAt: stop.addingTimeInterval(-1)))
        XCTAssertFalse(fence.acceptsStartCommand(issuedAt: stop))
        XCTAssertTrue(fence.acceptsStartCommand(issuedAt: stop.addingTimeInterval(0.001)))

        let stoppedGeneration = fence.generation
        fence.beginExplicitStart()
        XCTAssertGreaterThan(fence.generation, stoppedGeneration)
    }

    func testManualStopFenceKeepsNewestStopTimestampWhenCommandsArriveOutOfOrder() {
        var fence = InstanceLifecycleFence()
        let newerStop = Date(timeIntervalSince1970: 20_000)
        fence.markManualStop(at: newerStop)
        fence.markManualStop(at: newerStop.addingTimeInterval(-1))

        XCTAssertEqual(fence.lastManualStopIssuedAt, newerStop)
        XCTAssertFalse(fence.acceptsStartCommand(issuedAt: newerStop))
        XCTAssertTrue(fence.acceptsStartCommand(issuedAt: newerStop.addingTimeInterval(1)))
    }

    func testLifecycleIntentBindsStartupStopAndRejectsReplacement() {
        var fence = InstanceLifecycleFence()
        let first = fence.beginExplicitStart(intentID: UUID())

        XCTAssertTrue(fence.acceptsStopCommand(intentID: first))
        XCTAssertFalse(fence.acceptsStopCommand(intentID: UUID()))

        let replacement = fence.beginExplicitStart(intentID: UUID())
        XCTAssertFalse(fence.acceptsStopCommand(intentID: first))
        XCTAssertTrue(fence.acceptsStopCommand(intentID: replacement))

        fence.finishStop()
        XCTAssertFalse(fence.acceptsStopCommand(intentID: replacement))
    }

    func testPreRuntimeStopUsesExactIntentOrManualStopOrdering() {
        let issuedAt = Date(timeIntervalSince1970: 40_000)
        let tombstoneIntent = UUID()
        var unclaimedFence = InstanceLifecycleFence()

        // A child that has not claimed an intent yet can consume the manager's
        // pre-runtime tombstone. The Stop handler records the manual-stop
        // fence immediately after this gate accepts it.
        XCTAssertTrue(unclaimedFence.acceptsPreRuntimeStopCommand(
            intentID: tombstoneIntent,
            issuedAt: issuedAt
        ))
        unclaimedFence.markManualStop(at: issuedAt)
        XCTAssertFalse(unclaimedFence.acceptsStartCommand(issuedAt: issuedAt))
        XCTAssertTrue(unclaimedFence.acceptsStartCommand(issuedAt: issuedAt.addingTimeInterval(0.001)))

        var claimedFence = InstanceLifecycleFence()
        let activeIntent = claimedFence.beginExplicitStart(intentID: tombstoneIntent)
        XCTAssertTrue(claimedFence.acceptsPreRuntimeStopCommand(
            intentID: activeIntent,
            issuedAt: issuedAt
        ))
        XCTAssertFalse(claimedFence.acceptsPreRuntimeStopCommand(
            intentID: UUID(),
            issuedAt: issuedAt
        ))
    }

    func testPendingStartCancellationRequiresUnobservedStoppedChildAbsence() {
        let intent = InstanceStartIntentRecord(
            id: UUID(),
            issuedAt: Date(timeIntervalSince1970: 41_000)
        )

        XCTAssertTrue(InstancePendingStartCancellationPolicy.shouldCancel(
            pendingIntent: intent,
            statusPhase: .stopped,
            statusRuntimeEpoch: nil,
            statusLifecycleIntentID: nil,
            childIsRunning: false
        ))
        XCTAssertFalse(InstancePendingStartCancellationPolicy.shouldCancel(
            pendingIntent: InstanceStartIntentRecord(
                id: intent.id,
                issuedAt: intent.issuedAt,
                commandPublished: true,
                observedActive: true
            ),
            statusPhase: .stopped,
            statusRuntimeEpoch: nil,
            statusLifecycleIntentID: nil,
            childIsRunning: false
        ))
        XCTAssertFalse(InstancePendingStartCancellationPolicy.shouldCancel(
            pendingIntent: intent,
            statusPhase: .starting,
            statusRuntimeEpoch: nil,
            statusLifecycleIntentID: nil,
            childIsRunning: false
        ))
        XCTAssertFalse(InstancePendingStartCancellationPolicy.shouldCancel(
            pendingIntent: intent,
            statusPhase: .stopped,
            statusRuntimeEpoch: UUID(),
            statusLifecycleIntentID: nil,
            childIsRunning: false
        ))
        XCTAssertFalse(InstancePendingStartCancellationPolicy.shouldCancel(
            pendingIntent: intent,
            statusPhase: .stopped,
            statusRuntimeEpoch: nil,
            statusLifecycleIntentID: UUID(),
            childIsRunning: false
        ))
        XCTAssertFalse(InstancePendingStartCancellationPolicy.shouldCancel(
            pendingIntent: intent,
            statusPhase: .stopped,
            statusRuntimeEpoch: nil,
            statusLifecycleIntentID: nil,
            childIsRunning: true
        ))
    }

    func testDeferredExplicitStartReplaysOnlyAfterTheSameStopGenerationIsTerminal() {
        var fence = InstanceLifecycleFence()
        let firstIntent = fence.beginExplicitStart(intentID: UUID())
        fence.markManualStop(at: Date(timeIntervalSince1970: 42_000))
        let replacementIntent = UUID()
        fence.beginExplicitStart(intentID: replacementIntent)
        let pending = InstanceDeferredExplicitStart(
            intentID: replacementIntent,
            generation: fence.generation
        )

        // Stop A still owns the child while it is draining. Start B must wait
        // for the terminal transition rather than racing a second runtime.
        XCTAssertFalse(InstanceDeferredExplicitStartPolicy.canResume(
            pending: pending,
            activeIntentID: replacementIntent,
            currentGeneration: fence.generation,
            phase: .stopping,
            autoStartSuppressed: false
        ))
        XCTAssertTrue(InstanceDeferredExplicitStartPolicy.canResume(
            pending: pending,
            activeIntentID: replacementIntent,
            currentGeneration: fence.generation,
            phase: .stopped,
            autoStartSuppressed: false
        ))
        XCTAssertTrue(InstanceDeferredExplicitStartPolicy.owns(
            pending: pending,
            activeIntentID: replacementIntent,
            currentGeneration: fence.generation,
            phase: .stopped
        ))

        // A replacement or a later manual Stop invalidates B's exact fence;
        // the old terminal callback must not replay it.
        XCTAssertFalse(InstanceDeferredExplicitStartPolicy.canResume(
            pending: pending,
            activeIntentID: firstIntent,
            currentGeneration: fence.generation,
            phase: .stopped,
            autoStartSuppressed: false
        ))
        XCTAssertFalse(InstanceDeferredExplicitStartPolicy.canResume(
            pending: pending,
            activeIntentID: replacementIntent,
            currentGeneration: fence.generation &+ 1,
            phase: .stopped,
            autoStartSuppressed: false
        ))
        XCTAssertFalse(InstanceDeferredExplicitStartPolicy.canResume(
            pending: pending,
            activeIntentID: replacementIntent,
            currentGeneration: fence.generation,
            phase: .stopped,
            autoStartSuppressed: true
        ))
        // Suppression postpones B; it must not make the exact ownership
        // record disappear before a later explicit launch opportunity.
        XCTAssertTrue(InstanceDeferredExplicitStartPolicy.owns(
            pending: pending,
            activeIntentID: replacementIntent,
            currentGeneration: fence.generation,
            phase: .stopped
        ))
    }

    func testGeneratedAVDOwnershipPredicateCatchesQEMUWithoutSessionMetadata() {
        let id = UUID()
        let compactID = id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let avdName = "orbit_" + compactID
        let avdHome = URL(fileURLWithPath: "/tmp/meomeo-" + id.uuidString + "/avd-home", isDirectory: true)
        let avdDirectory = avdHome.appendingPathComponent(avdName + ".avd", isDirectory: true)
        let executable = URL(fileURLWithPath: "/tmp/meomeo-qemu", isDirectory: false)

        // There is deliberately no session.json or other metadata in this
        // fixture. The process command line itself is the conservative
        // conflict fence used for a crashed child.
        let qemu = AndroidRuntime.ProcessSnapshot(
            pid: 8123,
            uid: 501,
            startSignature: "Thu Oct 30 17:00:00 2026",
            executablePath: executable,
            arguments: executable.path + " -avd " + avdName
        )
        XCTAssertTrue(AndroidRuntime.matchesGeneratedAVDProcess(
            qemu,
            avdName: avdName,
            avdHome: avdHome,
            avdDirectory: avdDirectory
        ))

        let unrelated = AndroidRuntime.ProcessSnapshot(
            pid: 8124,
            uid: 501,
            startSignature: qemu.startSignature,
            executablePath: executable,
            arguments: executable.path + " -avd orbit_other_instance"
        )
        XCTAssertFalse(AndroidRuntime.matchesGeneratedAVDProcess(
            unrelated,
            avdName: avdName,
            avdHome: avdHome,
            avdDirectory: avdDirectory
        ))
    }

    func testFreshAVDOwnershipScanReportsAbsentForUnusedGeneratedDevice() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-avd-scan-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = await MainActor.run {
            AndroidRuntime(baseDirectory: root)
        }
        let result = try await runtime.checkAVDOwnership(
            for: DeviceInstance(id: UUID(), name: "Unused ownership fixture")
        )
        XCTAssertEqual(result, .absent)
    }

    func testLifecycleIntentCommandRoundTripSupportsStopBeforeRuntimeEpoch() throws {
        let id = UUID()
        let lifecycleIntentID = UUID()
        let envelope = InstanceCommandEnvelope(
            id: id,
            command: .stop,
            nonce: "nonce",
            issuedAt: Date(),
            runtimeEpoch: nil,
            lifecycleIntentID: lifecycleIntentID
        )
        let data = try JSONEncoder.meoMeo.encode(envelope)
        let decoded = try JSONDecoder.meoMeo.decode(InstanceCommandEnvelope.self, from: data)

        XCTAssertEqual(decoded.command, .stop)
        XCTAssertNil(decoded.runtimeEpoch)
        XCTAssertEqual(decoded.lifecycleIntentID, lifecycleIntentID)
    }

    func testAcceptedTerminalStatusClearsOnlyTheOpenAttemptItWasSampledFor() {
        let stopped = InstanceStatusEnvelope(
            id: UUID(),
            phase: .stopped,
            processID: nil,
            runtimeEpoch: nil,
            updatedAt: Date(),
            message: nil
        )
        let active = InstanceStatusEnvelope(
            id: stopped.id,
            phase: .running,
            processID: 42,
            runtimeEpoch: UUID(),
            updatedAt: Date(),
            message: "Ready"
        )
        let attemptA = UUID()
        let attemptB = UUID()

        XCTAssertTrue(
            InstanceOpenAttemptDecision.shouldClearAcceptedTerminal(
                status: stopped,
                statusWasAccepted: true,
                attemptTokenBeforeApply: attemptA,
                currentAttemptToken: attemptA
            )
        )
        XCTAssertFalse(
            InstanceOpenAttemptDecision.shouldClearAcceptedTerminal(
                status: stopped,
                statusWasAccepted: false,
                attemptTokenBeforeApply: attemptA,
                currentAttemptToken: attemptA
            ),
            "A stale heartbeat rejected by the lifecycle fence must not clear a newer open attempt."
        )
        XCTAssertFalse(
            InstanceOpenAttemptDecision.shouldClearAcceptedTerminal(
                status: stopped,
                statusWasAccepted: true,
                attemptTokenBeforeApply: attemptA,
                currentAttemptToken: attemptB
            ),
            "A replacement attempt must survive a status sampled before it was installed."
        )
        XCTAssertFalse(
            InstanceOpenAttemptDecision.shouldClearAcceptedTerminal(
                status: active,
                statusWasAccepted: true,
                attemptTokenBeforeApply: attemptA,
                currentAttemptToken: attemptA
            )
        )
    }

    func testLifecycleDateCodingPreservesSubsecondStopStartOrderingAndLegacyDates() throws {
        let id = UUID()
        let stopDate = Date(timeIntervalSince1970: 10_000.250)
        let startDate = Date(timeIntervalSince1970: 10_000.750)
        let stop = InstanceCommandEnvelope(
            id: id,
            command: .stop,
            nonce: "nonce",
            issuedAt: stopDate
        )
        let start = InstanceCommandEnvelope(
            id: id,
            command: .start,
            nonce: "nonce",
            issuedAt: startDate
        )

        let encodedStop = try JSONEncoder.meoMeo.encode(stop)
        let encodedStart = try JSONEncoder.meoMeo.encode(start)
        let decodedStop = try JSONDecoder.meoMeo.decode(
            InstanceCommandEnvelope.self,
            from: encodedStop
        )
        let decodedStart = try JSONDecoder.meoMeo.decode(
            InstanceCommandEnvelope.self,
            from: encodedStart
        )

        XCTAssertEqual(
            decodedStop.issuedAt.timeIntervalSince1970,
            stopDate.timeIntervalSince1970,
            accuracy: 0.000001
        )
        XCTAssertEqual(
            decodedStart.issuedAt.timeIntervalSince1970,
            startDate.timeIntervalSince1970,
            accuracy: 0.000001
        )
        XCTAssertNotEqual(encodedStop, encodedStart)

        var fence = InstanceLifecycleFence()
        fence.markManualStop(at: decodedStop.issuedAt)
        XCTAssertTrue(fence.acceptsStartCommand(issuedAt: decodedStart.issuedAt))

        var legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedStop) as? [String: Any]
        )
        legacyObject["issuedAt"] = "1970-01-01T02:46:40Z"
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let legacyDecoded = try JSONDecoder.meoMeo.decode(
            InstanceCommandEnvelope.self,
            from: legacyData
        )
        XCTAssertEqual(legacyDecoded.issuedAt.timeIntervalSince1970, 10_000, accuracy: 0.000001)
    }

    func testPendingStartRejectsOlderActiveAndTerminalHeartbeats() {
        let olderIntent = UUID()
        let pendingIntent = UUID()

        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: olderIntent,
            statusIsTerminal: false,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil
        ))
        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: olderIntent,
            statusIsTerminal: true,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: pendingIntent,
            acknowledgedRuntimeEpoch: UUID()
        ))
        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusIsTerminal: true,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil,
            acknowledgedRuntimeEpoch: UUID()
        ))
        XCTAssertTrue(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: pendingIntent,
            statusIsTerminal: false,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil
        ))
    }

    func testPendingStartAcceptsChildTerminalOnlyWithObservedIntentAndEpoch() {
        let pendingIntent = UUID()
        let foreignIntent = UUID()
        let observedEpoch = UUID()

        XCTAssertTrue(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusRuntimeEpoch: observedEpoch,
            statusIsTerminal: true,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil,
            observedIntentID: pendingIntent,
            observedRuntimeEpoch: observedEpoch
        ))
        XCTAssertTrue(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusStopObservationSessionEpoch: observedEpoch,
            statusIsTerminal: true,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil,
            observedIntentID: pendingIntent,
            observedRuntimeEpoch: observedEpoch
        ))
        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusRuntimeEpoch: observedEpoch,
            statusIsTerminal: true,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil,
            observedIntentID: foreignIntent,
            observedRuntimeEpoch: observedEpoch
        ))
        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusRuntimeEpoch: foreignIntent,
            statusIsTerminal: true,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil,
            observedIntentID: pendingIntent,
            observedRuntimeEpoch: observedEpoch
        ))
        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusRuntimeEpoch: observedEpoch,
            statusIsTerminal: false,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: nil,
            observedIntentID: pendingIntent,
            observedRuntimeEpoch: observedEpoch
        ))
        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusRuntimeEpoch: observedEpoch,
            statusIsTerminal: true,
            pendingIntentID: pendingIntent,
            acknowledgedIntentID: foreignIntent,
            acknowledgedRuntimeEpoch: observedEpoch,
            observedIntentID: pendingIntent,
            observedRuntimeEpoch: observedEpoch
        ))
    }

    func testObservedLifecycleMarkerRejectsAStaleTerminalHeartbeat() {
        let olderIntent = UUID()
        let acceptedIntent = UUID()
        let acceptedEpoch = UUID()

        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: olderIntent,
            statusIsTerminal: true,
            pendingIntentID: nil,
            acknowledgedIntentID: nil,
            observedIntentID: acceptedIntent,
            observedRuntimeEpoch: acceptedEpoch
        ))
        XCTAssertTrue(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusStopObservationSessionEpoch: acceptedEpoch,
            statusIsTerminal: true,
            pendingIntentID: nil,
            acknowledgedIntentID: nil,
            observedIntentID: acceptedIntent,
            observedRuntimeEpoch: acceptedEpoch
        ))
    }

    func testTerminalStopAcceptsOnlyTheAcknowledgedRuntimeObservation() {
        let intent = UUID()
        let runtimeEpoch = UUID()
        let foreignEpoch = UUID()

        XCTAssertTrue(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusStopObservationSessionEpoch: runtimeEpoch,
            statusIsTerminal: true,
            pendingIntentID: intent,
            acknowledgedIntentID: intent,
            acknowledgedRuntimeEpoch: runtimeEpoch
        ))
        XCTAssertFalse(InstanceLifecycleStatusFence.accepts(
            statusLifecycleIntentID: nil,
            statusStopObservationSessionEpoch: foreignEpoch,
            statusIsTerminal: true,
            pendingIntentID: intent,
            acknowledgedIntentID: intent,
            acknowledgedRuntimeEpoch: runtimeEpoch
        ))
    }

    func testStartEnvelopePublishesIntentBeforeRuntimeEpochExists() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-start-intent-order-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let id = UUID()
        let intent = UUID()
        let channel = try InstanceControlChannel(storeBase: root, instanceID: id, nonce: "nonce")
        try channel.write(
            .start,
            issuedAt: Date(),
            runtimeEpoch: nil,
            lifecycleIntentID: intent
        )

        let command = try XCTUnwrap(channel.readCommands().first)
        XCTAssertEqual(command.command, .start)
        XCTAssertNil(command.runtimeEpoch)
        XCTAssertEqual(command.lifecycleIntentID, intent)
    }

    func testManualStopInvalidatesDeferredReadinessLaunchUntilExplicitStart() {
        var fence = InstanceLifecycleFence()
        let waitingGeneration = fence.generation

        XCTAssertTrue(fence.acceptsDeferredLaunch(
            generation: waitingGeneration,
            suppressed: false,
            phaseIsActive: false
        ))

        fence.markManualStop(at: Date(timeIntervalSince1970: 30_000))
        XCTAssertFalse(fence.acceptsDeferredLaunch(
            generation: waitingGeneration,
            suppressed: false,
            phaseIsActive: false
        ))

        let newGeneration = fence.generation
        fence.beginExplicitStart(intentID: UUID())
        XCTAssertGreaterThan(fence.generation, newGeneration)
        XCTAssertTrue(fence.acceptsDeferredLaunch(
            generation: fence.generation,
            suppressed: false,
            phaseIsActive: false
        ))
    }

    func testInstanceStatusCarriesRemoteObservationAndReadsLegacyHeartbeat() throws {
        let id = UUID()
        var observation = RuntimeObservation()
        observation.bootID = "boot-1"
        observation.model = "Pixel 5"
        observation.androidVersion = "16"
        observation.sdkVersion = "36"
        observation.rootUID = "0"
        observation.imei = "860130047165554"
        observation.renderer = "host"
        observation.screenSize = "1600x900"
        let epoch = UUID()
        let stopObservation = InstanceStopObservation(
            sessionEpoch: epoch,
            processID: 42,
            exitStatus: 0,
            observedAt: Date(),
            source: .orderlyStop,
            waitedForExit: true,
            terminationMode: .graceful,
            terminationReason: .exit
        )
        let status = InstanceStatusEnvelope(
            id: id,
            phase: .running,
            processID: 42,
            runtimeEpoch: epoch,
            updatedAt: Date(),
            message: "Ready",
            remoteObservation: observation,
            adbSerial: "emulator-5556",
            frameFPS: 59.8,
            stopObservation: stopObservation
        )
        let encoded = try JSONEncoder.meoMeo.encode(status)
        let decoded = try JSONDecoder.meoMeo.decode(InstanceStatusEnvelope.self, from: encoded)
        XCTAssertEqual(decoded.remoteObservation, observation)
        XCTAssertEqual(decoded.adbSerial, "emulator-5556")
        XCTAssertEqual(decoded.frameFPS, 59.8)
        let decodedStopObservation = try XCTUnwrap(decoded.stopObservation)
        XCTAssertEqual(decodedStopObservation.sessionEpoch, stopObservation.sessionEpoch)
        XCTAssertEqual(decodedStopObservation.processID, stopObservation.processID)
        XCTAssertEqual(decodedStopObservation.exitStatus, stopObservation.exitStatus)
        XCTAssertEqual(decodedStopObservation.source, stopObservation.source)
        XCTAssertEqual(decodedStopObservation.waitedForExit, stopObservation.waitedForExit)
        XCTAssertEqual(decodedStopObservation.terminationMode, stopObservation.terminationMode)
        XCTAssertEqual(decodedStopObservation.terminationReason, stopObservation.terminationReason)
        XCTAssertEqual(
            Int(decodedStopObservation.observedAt.timeIntervalSince1970),
            Int(stopObservation.observedAt.timeIntervalSince1970)
        )

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "remoteObservation")
        legacy.removeValue(forKey: "adbSerial")
        legacy.removeValue(forKey: "frameFPS")
        legacy.removeValue(forKey: "stopObservation")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let legacyDecoded = try JSONDecoder.meoMeo.decode(InstanceStatusEnvelope.self, from: legacyData)
        XCTAssertNil(legacyDecoded.remoteObservation)
        XCTAssertNil(legacyDecoded.adbSerial)
        XCTAssertNil(legacyDecoded.frameFPS)
        XCTAssertNil(legacyDecoded.stopObservation)
    }

    func testInstanceStatusWriterFlushesNewestSnapshotAcrossStopAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-status-writer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let id = UUID()
        let channel = try InstanceControlChannel(storeBase: root, instanceID: id, nonce: "nonce")
        let writer = InstanceStatusWriter(channel: channel)
        let firstEpoch = UUID()
        let restartedEpoch = UUID()

        // A heartbeat captured before stop may still be queued while the
        // terminal state is sampled.  The barrier must leave the newest
        // terminal snapshot in the channel.
        _ = writer.enqueue(InstanceStatusEnvelope(
            id: id,
            phase: .running,
            processID: 42,
            runtimeEpoch: firstEpoch,
            updatedAt: Date(),
            message: "old runtime"
        ))
        await writer.flush(InstanceStatusEnvelope(
            id: id,
            phase: .stopped,
            processID: nil,
            runtimeEpoch: nil,
            updatedAt: Date(),
            message: nil,
            stopObservation: InstanceStopObservation(
                sessionEpoch: firstEpoch,
                processID: 42,
                exitStatus: 0,
                observedAt: Date(),
                source: .orderlyStop,
                waitedForExit: true,
                terminationMode: .graceful,
                terminationReason: .exit
            )
        ))
        XCTAssertEqual(channel.readStatus()?.phase, .stopped)
        XCTAssertNil(channel.readStatus()?.runtimeEpoch)
        XCTAssertEqual(channel.readStatus()?.stopObservation?.sessionEpoch, firstEpoch)
        XCTAssertEqual(channel.readStatus()?.stopObservation?.terminationMode, .graceful)

        // A later boot must not be overwritten by a status from the previous
        // runtime epoch after the terminal flush has completed.
        await writer.flush(InstanceStatusEnvelope(
            id: id,
            phase: .running,
            processID: 43,
            runtimeEpoch: restartedEpoch,
            updatedAt: Date(),
            message: "new runtime"
        ))
        let status = try XCTUnwrap(channel.readStatus())
        XCTAssertEqual(status.phase, .running)
        XCTAssertEqual(status.runtimeEpoch, restartedEpoch)
        XCTAssertEqual(status.message, "new runtime")
        XCTAssertNil(status.stopObservation, "A new running epoch must not carry the prior terminal observation")
    }

    func testInstanceBundleHasUniqueBundleIdentityAndDoesNotDuplicateResources() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meomeo-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = root.appendingPathComponent("MeoMeoPlayer.app", isDirectory: true)
        let managerContents = manager.appendingPathComponent("Contents", isDirectory: true)
        let managerMacOS = managerContents.appendingPathComponent("MacOS", isDirectory: true)
        let managerResources = managerContents.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: managerMacOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managerResources, withIntermediateDirectories: true)
        let testExecutable = try XCTUnwrap(Bundle(for: InstanceAppArchitectureTests.self).executableURL)
        try FileManager.default.copyItem(at: testExecutable, to: managerMacOS.appendingPathComponent("MeoMeoPlayer"))
        try Data("resource".utf8).write(to: managerResources.appendingPathComponent("bridge.dat"))
        let managerIcon = managerResources
            .appendingPathComponent("OrbitAppResources/Phosphor", isDirectory: true)
            .appendingPathComponent("house.pdf")
        try FileManager.default.createDirectory(at: managerIcon.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("manager-icon".utf8).write(to: managerIcon)
        let bridgeResource = managerResources.appendingPathComponent("RuntimeBridge", isDirectory: true)
        let pythonResource = bridgeResource.appendingPathComponent("python/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: pythonResource, withIntermediateDirectories: true)
        try Data("#!/usr/bin/env python3\n".utf8).write(to: bridgeResource.appendingPathComponent("runtime_bridge.py"))
        try FileManager.default.copyItem(at: testExecutable, to: pythonResource.appendingPathComponent("python3.13"))
        let info: [String: Any] = [
            "CFBundleIdentifier": "dev.meomeoplayer.emulator",
            "CFBundleExecutable": "MeoMeoPlayer",
            "CFBundlePackageType": "APPL",
            "LSMinimumSystemVersion": "27.0",
            // The manager owns the Player icon. A generated child must not
            // inherit these keys when its private Device icon is absent or
            // when the child icon is applied below.
            "CFBundleIconName": "Player",
            "CFBundleIconFile": "Player"
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: managerContents.appendingPathComponent("Info.plist"))

        // Preserve the old fixture behavior: a manager without the compiled
        // icon directory produces a signable child with no Resources tree and
        // no inherited manager icon keys.
        let legacyDevice = DeviceInstance(id: UUID(), name: "Legacy Device")
        let legacy = try InstanceAppBundle.make(device: legacyDevice, storeBase: root, managerBundle: manager)
        let legacyInfo = try XCTUnwrap(Bundle(path: legacy.url.path)?.infoDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.url.appendingPathComponent("Contents/Resources").path))
        XCTAssertNil(legacyInfo["CFBundleIconName"])
        XCTAssertNil(legacyInfo["CFBundleIconFile"])

        // This is the exact compiled output that the macOS 27 packaging step
        // places in the manager. The child may copy only these two files.
        let instanceIconDirectory = managerResources.appendingPathComponent("InstanceAppIcon", isDirectory: true)
        try FileManager.default.createDirectory(at: instanceIconDirectory, withIntermediateDirectories: true)
        try Data("compiled-assets-car".utf8).write(to: instanceIconDirectory.appendingPathComponent("Assets.car"))
        try Data("compiled-device-icns".utf8).write(to: instanceIconDirectory.appendingPathComponent("Device.icns"))

        let device = DeviceInstance(id: UUID(), name: "Android Device 1")
        let generated = try InstanceAppBundle.make(device: device, storeBase: root, managerBundle: manager)
        let childInfo = try XCTUnwrap(Bundle(path: generated.url.path)?.infoDictionary)
        XCTAssertEqual(childInfo[InstanceAppBundle.roleKey] as? String, "instance")
        XCTAssertEqual(childInfo[InstanceAppBundle.idKey] as? String, device.id.uuidString)
        XCTAssertEqual(childInfo["CFBundleDisplayName"] as? String, "MeoMeo Android Device 1")
        XCTAssertEqual(InstanceAppBundle.dockDisplayName(for: "Liên Quân"), "MeoMeo Android Device Liên Quân")
        XCTAssertEqual(InstanceAppBundle.dockDisplayName(for: "MeoMeo Android"), "MeoMeo Android Device")
        XCTAssertNil(childInfo["CFBundleDocumentTypes"])
        XCTAssertEqual(childInfo["LSMinimumSystemVersion"] as? String, "27.0")
        XCTAssertTrue((childInfo["CFBundleIdentifier"] as? String)?.hasPrefix("dev.meomeoplayer.instance.") == true)
        XCTAssertEqual(childInfo["CFBundleIconName"] as? String, "Device")
        XCTAssertEqual(childInfo["CFBundleIconFile"] as? String, "Device")
        // The child owns only the small compiled icon payload. Runtime
        // resources still stay in the manager bundle.
        let childResources = generated.url.appendingPathComponent("Contents/Resources", isDirectory: true)
        let childResourceNames = try FileManager.default.contentsOfDirectory(atPath: childResources.path).sorted()
        XCTAssertEqual(childResourceNames, ["Assets.car", "Device.icns"])
        XCTAssertEqual(
            try Data(contentsOf: childResources.appendingPathComponent("Assets.car")),
            Data("compiled-assets-car".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: childResources.appendingPathComponent("Device.icns")),
            Data("compiled-device-icns".utf8)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: generated.url.appendingPathComponent("Contents/MacOS/MeoMeoPlayer").path))

        // The child Resources directory contains only its compiled icon
        // payload; Phosphor still resolves from the validated manager tree.
        // The fallback closure models a generated Bundle.module accessor and
        // must remain unevaluated when that packaged resource succeeds.
        let packagedIcon = try XCTUnwrap(InstanceAppBundle.resourceURL(
            forResource: "house",
            withExtension: "pdf",
            subdirectory: "OrbitAppResources/Phosphor",
            managerBundle: manager
        ))
        XCTAssertEqual(packagedIcon.path, managerIcon.path)
        var fallbackEvaluated = false
        let loadedIcon = InstanceAppBundle.firstAvailableResource(
            preferred: packagedIcon,
            fallback: {
                fallbackEvaluated = true
                return []
            },
            load: { try? Data(contentsOf: $0) }
        )
        XCTAssertEqual(loadedIcon, Data("manager-icon".utf8))
        XCTAssertFalse(fallbackEvaluated)

        // A stopped child is regenerated in place. Its outer bundle mtime
        // must move forward after the contents and signature are complete so
        // Finder/LaunchServices refreshes the cached Device icon.
        let oldBundleDate = Date(timeIntervalSince1970: 1)
        try FileManager.default.setAttributes(
            [.modificationDate: oldBundleDate],
            ofItemAtPath: generated.url.path
        )
        let refreshed = try InstanceAppBundle.make(device: device, storeBase: root, managerBundle: manager)
        let refreshedAttributes = try FileManager.default.attributesOfItem(atPath: refreshed.url.path)
        let refreshedBundleDate = try XCTUnwrap(refreshedAttributes[.modificationDate] as? Date)
        XCTAssertTrue(refreshedBundleDate > oldBundleDate)

        let duplicate = DeviceInstance(id: UUID(), name: device.name)
        let second = try InstanceAppBundle.make(device: duplicate, storeBase: root, managerBundle: manager)
        XCTAssertNotEqual(generated.url, second.url)
        XCTAssertEqual(generated.url.deletingLastPathComponent().lastPathComponent, device.id.uuidString.lowercased())
        XCTAssertEqual(second.url.deletingLastPathComponent().lastPathComponent, duplicate.id.uuidString.lowercased())
        XCTAssertEqual(InstanceAppBundle.existingURL(storeBase: root, instanceID: device.id, deviceName: device.name), generated.url)
        XCTAssertEqual(InstanceAppBundle.existingURL(storeBase: root, instanceID: duplicate.id, deviceName: duplicate.name), second.url)

        let script = try XCTUnwrap(InstanceAppBundle.runtimeBridgeScriptURL(from: manager))
        let python = try XCTUnwrap(InstanceAppBundle.runtimePythonURL(from: manager))
        XCTAssertEqual(script.path, bridgeResource.appendingPathComponent("runtime_bridge.py").path)
        XCTAssertEqual(python.path, pythonResource.appendingPathComponent("python3.13").path)

        // A present but partial compiler output fails explicitly instead of
        // generating a bundle that LaunchServices cannot render correctly.
        try FileManager.default.removeItem(at: instanceIconDirectory.appendingPathComponent("Device.icns"))
        let partialDevice = DeviceInstance(id: UUID(), name: "Partial Icon Device")
        XCTAssertThrowsError(try InstanceAppBundle.make(device: partialDevice, storeBase: root, managerBundle: manager)) { error in
            XCTAssertTrue(error.localizedDescription.contains("incomplete"))
            XCTAssertTrue(error.localizedDescription.contains("Assets.car"))
            XCTAssertTrue(error.localizedDescription.contains("Device.icns"))
        }
    }
}
