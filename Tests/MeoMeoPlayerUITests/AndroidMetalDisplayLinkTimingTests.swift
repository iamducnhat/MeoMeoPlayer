import XCTest
@testable import OrbitApp

final class AndroidMetalDisplayLinkTimingTests: XCTestCase {
    func testTimingConfigurationIsOffByDefaultAndAcceptsExplicitOptIn() {
        XCTAssertFalse(
            AndroidMetalDisplayLinkTimingConfiguration(environment: [:]).enabled
        )
        XCTAssertFalse(
            AndroidMetalDisplayLinkTimingConfiguration(
                environment: [AndroidMetalDisplayLinkTimingConfiguration.environmentKey: "0"]
            ).enabled
        )
        XCTAssertTrue(
            AndroidMetalDisplayLinkTimingConfiguration(
                environment: [AndroidMetalDisplayLinkTimingConfiguration.environmentKey: " yes "]
            ).enabled
        )
        XCTAssertTrue(
            AndroidMetalDisplayLinkTimingConfiguration(
                environment: [AndroidMetalDisplayLinkTimingConfiguration.environmentKey: "TRUE"]
            ).enabled
        )
        XCTAssertFalse(
            AndroidMetalDisplayLinkTimingConfiguration(
                environment: [AndroidMetalDisplayLinkTimingConfiguration.environmentKey: "2"]
            ).enabled
        )
    }

    func testTimingBufferSerializesOneCallbackLifecycleAndTransitions() throws {
        var buffer = AndroidMetalDisplayLinkTimingBuffer()
        buffer.reset(generation: 4)

        let id = try XCTUnwrap(
            buffer.beginCallback(
                generation: 4,
                targetTimestamp: 100,
                targetPresentationTimestamp: 100.5,
                callbackAt: 99
            )
        )
        XCTAssertTrue(buffer.recordAdmission(id: id, sequence: 42, generation: 4, at: 100.1))
        XCTAssertTrue(buffer.recordSubmission(id: id, generation: 4, at: 100.2))
        XCTAssertTrue(buffer.recordGPUCompletion(id: id, generation: 4, at: 100.8))
        XCTAssertTrue(buffer.recordMainRearm(id: id, generation: 4, at: 100.9))
        XCTAssertTrue(
            buffer.recordTransition(
                generation: 4,
                sequence: 42,
                paused: true,
                at: 100.21
            )
        )
        XCTAssertTrue(
            buffer.recordTransition(
                generation: 4,
                sequence: 42,
                paused: false,
                at: 100.91
            )
        )

        let sample = try XCTUnwrap(buffer.samples.first)
        XCTAssertEqual(sample.id, id)
        XCTAssertEqual(sample.generation, 4)
        XCTAssertEqual(sample.targetTimestamp, 100)
        XCTAssertEqual(sample.targetPresentationTimestamp, 100.5)
        XCTAssertEqual(sample.callbackAt, 99)
        XCTAssertEqual(sample.sequence, 42)
        XCTAssertEqual(sample.admittedAt, 100.1)
        XCTAssertEqual(sample.submittedAt, 100.2)
        XCTAssertEqual(sample.gpuCompletedAt, 100.8)
        XCTAssertEqual(sample.mainRearmAt, 100.9)
        XCTAssertNil(sample.presentedTime)
        XCTAssertEqual(buffer.transitions.count, 2)

        let encodedSamples = try JSONEncoder().encode(buffer.samples)
        let decodedSamples = try JSONDecoder().decode(
            [AndroidMetalDisplayLinkTimingSample].self,
            from: encodedSamples
        )
        XCTAssertEqual(decodedSamples, buffer.samples)

        let encodedTransitions = try JSONEncoder().encode(buffer.transitions)
        let decodedTransitions = try JSONDecoder().decode(
            [AndroidMetalDisplayLinkTimingTransition].self,
            from: encodedTransitions
        )
        XCTAssertEqual(decodedTransitions, buffer.transitions)
    }

    func testTimingBufferIsBoundedAndRejectsStaleGenerations() throws {
        var buffer = AndroidMetalDisplayLinkTimingBuffer()
        buffer.reset(generation: 7)

        let firstID = try XCTUnwrap(
            buffer.beginCallback(
                generation: 7,
                targetTimestamp: 1,
                targetPresentationTimestamp: 1.1,
                callbackAt: 0.9
            )
        )
        for offset in 0...(AndroidMetalDisplayLinkTimingBuffer.capacity + 2) {
            _ = buffer.beginCallback(
                generation: 7,
                targetTimestamp: Double(offset + 2),
                targetPresentationTimestamp: Double(offset) + 2.1,
                callbackAt: Double(offset) + 1.9
            )
        }

        XCTAssertEqual(buffer.samples.count, AndroidMetalDisplayLinkTimingBuffer.capacity)
        XCTAssertGreaterThan(buffer.droppedSamples, 0)
        XCTAssertFalse(
            buffer.recordSubmission(
                id: firstID,
                generation: 7,
                at: 20
            )
        )
        XCTAssertFalse(
            buffer.recordTransition(
                generation: 6,
                sequence: nil,
                paused: true,
                at: 20
            )
        )

        buffer.reset(generation: 8)
        XCTAssertTrue(buffer.samples.isEmpty)
        XCTAssertTrue(buffer.transitions.isEmpty)
        XCTAssertEqual(buffer.droppedSamples, 0)
        XCTAssertEqual(buffer.droppedTransitions, 0)
        XCTAssertFalse(
            buffer.recordSubmission(
                id: firstID,
                generation: 7,
                at: 21
            )
        )

        for offset in 0...AndroidMetalDisplayLinkTimingBuffer.capacity {
            XCTAssertTrue(
                buffer.recordTransition(
                    generation: 8,
                    sequence: UInt64(offset),
                    paused: offset.isMultiple(of: 2),
                    at: Double(offset)
                )
            )
        }
        XCTAssertEqual(buffer.transitions.count, AndroidMetalDisplayLinkTimingBuffer.capacity)
        XCTAssertGreaterThan(buffer.droppedTransitions, 0)
    }

    func testTimingBufferCorrelatesPresentedTimeAndPreservesZeroVsMissing() throws {
        var buffer = AndroidMetalDisplayLinkTimingBuffer()
        buffer.reset(generation: 9)

        let presentedID = try XCTUnwrap(
            buffer.beginCallback(
                generation: 9,
                targetTimestamp: 20,
                targetPresentationTimestamp: 20.5,
                callbackAt: 19
            )
        )
        let zeroID = try XCTUnwrap(
            buffer.beginCallback(
                generation: 9,
                targetTimestamp: 21,
                targetPresentationTimestamp: 21.5,
                callbackAt: 20
            )
        )
        let missingID = try XCTUnwrap(
            buffer.beginCallback(
                generation: 9,
                targetTimestamp: 22,
                targetPresentationTimestamp: 22.5,
                callbackAt: 21
            )
        )

        XCTAssertTrue(
            buffer.recordPresentation(
                id: presentedID,
                generation: 9,
                presentedTime: 20.75
            )
        )
        XCTAssertTrue(
            buffer.recordPresentation(
                id: zeroID,
                generation: 9,
                presentedTime: 0
            )
        )
        XCTAssertFalse(
            buffer.recordPresentation(
                id: missingID,
                generation: 8,
                presentedTime: 22.75
            )
        )

        let samples = buffer.samples
        XCTAssertEqual(samples[0].presentedTime, 20.75)
        XCTAssertEqual(samples[1].presentedTime, 0)
        XCTAssertNil(samples[2].presentedTime)
        XCTAssertFalse(
            buffer.recordPresentation(
                id: presentedID,
                generation: 8,
                presentedTime: 21
            )
        )
    }
}
