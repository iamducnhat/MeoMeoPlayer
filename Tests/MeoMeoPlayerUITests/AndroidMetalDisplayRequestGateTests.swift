import XCTest
@testable import OrbitApp

final class AndroidMetalDisplayRequestGateTests: XCTestCase {
    func testSameGenerationRequestsShareOnePendingAdmission() {
        var gate = AndroidMetalDisplayRequestGate()

        let first = gate.request(generation: 7)
        let duplicate = gate.request(generation: 7)

        XCTAssertNotNil(first)
        XCTAssertNil(duplicate)
        XCTAssertEqual(gate.scheduledGeneration, 7)
    }

    func testConsumedAdmissionAllowsTheNextMainTurnRequest() throws {
        var gate = AndroidMetalDisplayRequestGate()

        let first = try XCTUnwrap(gate.request(generation: 7))
        XCTAssertTrue(gate.consume(generation: 7, token: first))

        let next = try XCTUnwrap(gate.request(generation: 7))
        XCTAssertNotEqual(first, next)
    }

    func testNewGenerationSupersedesOlderAdmission() throws {
        var gate = AndroidMetalDisplayRequestGate()

        let oldToken = try XCTUnwrap(gate.request(generation: 7))
        let newToken = try XCTUnwrap(gate.request(generation: 8))

        XCTAssertFalse(gate.consume(generation: 7, token: oldToken))
        XCTAssertTrue(gate.consume(generation: 8, token: newToken))
        XCTAssertNil(gate.scheduledGeneration)
    }

    func testInvalidationRejectsQueuedClosureAndAllowsNextRequest() throws {
        var gate = AndroidMetalDisplayRequestGate()

        let oldToken = try XCTUnwrap(gate.request(generation: 3))
        gate.invalidate()

        XCTAssertFalse(gate.consume(generation: 3, token: oldToken))
        let nextToken = try XCTUnwrap(gate.request(generation: 3))
        XCTAssertTrue(gate.consume(generation: 3, token: nextToken))
    }

    func testWrongTokenCannotConsumeCurrentAdmission() throws {
        var gate = AndroidMetalDisplayRequestGate()

        _ = try XCTUnwrap(gate.request(generation: 2))

        XCTAssertFalse(gate.consume(generation: 2, token: 999))
        XCTAssertEqual(gate.scheduledGeneration, 2)
    }
}
