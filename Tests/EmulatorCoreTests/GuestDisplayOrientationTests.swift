import XCTest
@testable import EmulatorPlatform

final class GuestDisplayOrientationTests: XCTestCase {
    func testLogicalSizePreservesLandscapeAndSwapsPortraitForQuarterTurns() throws {
        XCTAssertEqual(
            try GuestDisplayOrientationGeometry.logicalSize(
                rawWidth: 1_600,
                rawHeight: 900,
                rotation: .r0
            ),
            GuestDisplaySize(width: 1_600, height: 900)
        )
        XCTAssertEqual(
            try GuestDisplayOrientationGeometry.logicalSize(
                rawWidth: 1_600,
                rawHeight: 900,
                rotation: .r180
            ),
            GuestDisplaySize(width: 1_600, height: 900)
        )
        XCTAssertEqual(
            try GuestDisplayOrientationGeometry.logicalSize(
                rawWidth: 1_600,
                rawHeight: 900,
                rotation: .r90
            ),
            GuestDisplaySize(width: 900, height: 1_600)
        )
        XCTAssertEqual(
            try GuestDisplayOrientationGeometry.logicalSize(
                rawWidth: 1_600,
                rawHeight: 900,
                rotation: .r270
            ),
            GuestDisplaySize(width: 900, height: 1_600)
        )
    }

    func testLogicalToPhysicalMappingCoversAllCorners() throws {
        let corners = try [
            GuestDisplayNormalizedPoint(u: 0, v: 0),
            GuestDisplayNormalizedPoint(u: 1, v: 0),
            GuestDisplayNormalizedPoint(u: 1, v: 1),
            GuestDisplayNormalizedPoint(u: 0, v: 1)
        ]
        let expected: [GuestDisplayRotation: [GuestDisplayNormalizedPoint]] = [
            .r0: corners,
            .r90: try [
                GuestDisplayNormalizedPoint(u: 1, v: 0),
                GuestDisplayNormalizedPoint(u: 1, v: 1),
                GuestDisplayNormalizedPoint(u: 0, v: 1),
                GuestDisplayNormalizedPoint(u: 0, v: 0)
            ],
            .r180: try [
                GuestDisplayNormalizedPoint(u: 1, v: 1),
                GuestDisplayNormalizedPoint(u: 0, v: 1),
                GuestDisplayNormalizedPoint(u: 0, v: 0),
                GuestDisplayNormalizedPoint(u: 1, v: 0)
            ],
            .r270: try [
                GuestDisplayNormalizedPoint(u: 0, v: 1),
                GuestDisplayNormalizedPoint(u: 0, v: 0),
                GuestDisplayNormalizedPoint(u: 1, v: 0),
                GuestDisplayNormalizedPoint(u: 1, v: 1)
            ]
        ]

        for rotation in GuestDisplayRotation.allCases {
            let actual = try corners.map {
                try GuestDisplayOrientationGeometry.physicalNormalizedPoint(
                    fromLogical: $0,
                    rotation: rotation
                )
            }
            XCTAssertEqual(actual, expected[rotation], "rotation \(rotation.rawValue)")
        }
    }

    func testCenterIsFixedAndMappingRoundTripsForEveryRotation() throws {
        let center = try GuestDisplayNormalizedPoint(u: 0.5, v: 0.5)
        let sample = try GuestDisplayNormalizedPoint(u: 0.23, v: 0.77)

        for rotation in GuestDisplayRotation.allCases {
            XCTAssertEqual(
                try GuestDisplayOrientationGeometry.physicalNormalizedPoint(
                    fromLogical: center,
                    rotation: rotation
                ),
                center,
                "center rotation \(rotation.rawValue)"
            )

            let physical = try GuestDisplayOrientationGeometry.physicalNormalizedPoint(
                fromLogical: sample,
                rotation: rotation
            )
            let logical = try GuestDisplayOrientationGeometry.logicalNormalizedPoint(
                fromPhysical: physical,
                rotation: rotation
            )
            XCTAssertEqual(logical.u, sample.u, accuracy: 1e-12, "round trip U rotation \(rotation.rawValue)")
            XCTAssertEqual(logical.v, sample.v, accuracy: 1e-12, "round trip V rotation \(rotation.rawValue)")
        }
    }

    func testDecoderAcceptsInitialChangeUnavailableAndKeepsGenerationProcessLocal() throws {
        var decoder = GuestDisplayOrientationDecoder()
        let initial = try XCTUnwrap(decoder.decodeState(line: Self.event(
            event: "initial",
            generation: 1,
            rotation: 0,
            width: 1_600,
            height: 900,
            uptime: 100
        )))
        XCTAssertEqual(initial.event, .initial)
        XCTAssertEqual(initial.logicalSize, GuestDisplaySize(width: 1_600, height: 900))
        XCTAssertTrue(initial.isAvailable)

        let change = try XCTUnwrap(decoder.decodeState(line: Self.event(
            event: "changed",
            generation: 2,
            rotation: 1,
            width: 900,
            height: 1_600,
            uptime: 200
        )))
        XCTAssertEqual(change.rotation, .r90)
        XCTAssertEqual(change.logicalWidth, 900)
        XCTAssertEqual(change.logicalHeight, 1_600)

        let unavailable = try XCTUnwrap(
            decoder.decodeState(line: Self.unavailableEvent(generation: 3, uptime: 300))
        )
        XCTAssertEqual(unavailable.event, .unavailable)
        XCTAssertFalse(unavailable.isAvailable)
        XCTAssertNil(unavailable.rotation)
        XCTAssertNil(unavailable.logicalSize)

        let reappeared = try XCTUnwrap(decoder.decodeState(line: Self.event(
            event: "initial",
            generation: 4,
            rotation: 0,
            width: 900,
            height: 1_600,
            uptime: 400
        )))
        XCTAssertTrue(reappeared.isAvailable)

        // A generation belongs to this decoder/watcher process, so a new
        // watcher may legitimately begin at generation one.
        var newWatcherDecoder = GuestDisplayOrientationDecoder()
        XCTAssertNoThrow(
            try newWatcherDecoder.decodeState(line: Self.event(
                event: "initial",
                generation: 1,
                rotation: 0,
                width: 1_600,
                height: 900,
                uptime: 1
            ))
        )
    }

    func testDecoderAllowsUnavailableAsFirstEventButRejectsChangeWithoutGeometry() throws {
        var decoder = GuestDisplayOrientationDecoder()
        XCTAssertNoThrow(
            try decoder.decodeState(line: Self.unavailableEvent(generation: 1, uptime: 10))
        )
        XCTAssertThrowsError(
            try decoder.decodeState(line: Self.event(
                event: "changed",
                generation: 2,
                rotation: 0,
                width: 1_600,
                height: 900,
                uptime: 20
            ))
        ) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .changeWithoutAvailableState)
        }
        XCTAssertNoThrow(
            try decoder.decodeState(line: Self.event(
                event: "initial",
                generation: 3,
                rotation: 0,
                width: 1_600,
                height: 900,
                uptime: 30
            ))
        )
    }

    func testDecoderTreatsHeartbeatAsLivenessWithoutChangingOrientationGeneration() throws {
        var decoder = GuestDisplayOrientationDecoder()
        let initial = try decoder.decode(line: Self.event(
            event: "initial",
            generation: 7,
            rotation: 0,
            width: 1_600,
            height: 900,
            uptime: 100
        ))
        XCTAssertEqual(
            initial,
            .state(
                GuestDisplayOrientationState(
                    schemaVersion: GuestDisplayOrientationDecoder.schemaVersion,
                    event: .initial,
                    generation: 7,
                    displayID: 0,
                    rotation: .r0,
                    logicalSize: GuestDisplaySize(width: 1_600, height: 900),
                    guestUptimeMilliseconds: 100,
                    unavailabilityReason: nil
                )
            )
        )

        XCTAssertEqual(
            try decoder.decode(line: Self.heartbeat(generation: 7, uptime: 105)),
            .heartbeat(generation: 7, guestUptimeMilliseconds: 105)
        )
        XCTAssertNil(try decoder.decodeState(line: Self.heartbeat(generation: 7, uptime: 106)))
        XCTAssertThrowsError(try decoder.decode(line: Self.heartbeat(generation: 6, uptime: 107))) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .heartbeatBeforeState)
        }
    }

    func testDecoderRejectsMalformedLinesAndOutOfRangeValues() throws {
        let valid = Self.event(
            event: "initial",
            generation: 1,
            rotation: 0,
            width: 1_600,
            height: 900,
            uptime: 100
        )
        var decoder = GuestDisplayOrientationDecoder()

        XCTAssertThrowsError(try decoder.decodeState(line: "")) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .emptyLine)
        }
        XCTAssertThrowsError(try decoder.decodeState(line: "   ")) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .emptyLine)
        }
        XCTAssertThrowsError(try decoder.decodeState(line: "{\"schema\":\"meomeoplayer.guest-display-orientation.v1\"")) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .malformedJSON)
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid + "\n")) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .lineContainsNewline)
        }
        let oversized = String(repeating: " ", count: GuestDisplayOrientationDecoder.maxLineBytes + 1)
        XCTAssertThrowsError(try decoder.decodeState(line: oversized)) { error in
            XCTAssertEqual(
                error as? GuestDisplayOrientationError,
                .lineTooLong(maxBytes: GuestDisplayOrientationDecoder.maxLineBytes)
            )
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid.replacingOccurrences(
            of: "\"guest_uptime_ms\":100",
            with: "\"extra\":true,\"guest_uptime_ms\":100"
        ))) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .unknownField("extra"))
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid.replacingOccurrences(
            of: "\"schema\":\"meomeoplayer.guest-display-orientation.v1\"",
            with: "\"schema\":\"meomeoplayer.guest-display-orientation.v2\""
        ))) { error in
            XCTAssertEqual(
                error as? GuestDisplayOrientationError,
                .unsupportedSchema("meomeoplayer.guest-display-orientation.v2")
            )
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid.replacingOccurrences(
            of: "\"event\":\"initial\"",
            with: "\"event\":\"ready\""
        ))) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .unknownEvent("ready"))
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid.replacingOccurrences(
            of: "\"display_id\":0",
            with: "\"display_id\":1"
        ))) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidDisplayID(1))
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid.replacingOccurrences(
            of: "\"rotation\":0",
            with: "\"rotation\":4"
        ))) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidRotation(4))
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid.replacingOccurrences(
            of: "\"logical_width\":1600",
            with: "\"logical_width\":8193"
        ))) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidGeometry)
        }
        XCTAssertThrowsError(try decoder.decodeState(line: valid.replacingOccurrences(
            of: "\"guest_uptime_ms\":100",
            with: "\"guest_uptime_ms\":-1"
        ))) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidUptime)
        }
        XCTAssertThrowsError(try decoder.decodeState(line: Self.unavailableEvent(
            generation: 1,
            uptime: 100,
            rotation: 0
        ))) { error in
            XCTAssertEqual(
                error as? GuestDisplayOrientationError,
                .unavailableMustNotContainGeometry
            )
        }
    }

    func testDecoderRequiresAllGeometryFieldsForAvailableEvents() throws {
        let missingWidth = """
        {\"schema\":\"meomeoplayer.guest-display-orientation.v1\",\"event\":\"initial\",\"generation\":1,\"display_id\":0,\"rotation\":0,\"logical_height\":900,\"guest_uptime_ms\":1}
        """
        var decoder = GuestDisplayOrientationDecoder()
        XCTAssertThrowsError(try decoder.decodeState(line: missingWidth)) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .missingField("logical_width"))
        }
    }

    func testGenerationMustIncreaseAndInvalidEventsDoNotAdvanceFence() throws {
        var decoder = GuestDisplayOrientationDecoder()
        XCTAssertNoThrow(
            try decoder.decodeState(line: Self.event(
                event: "initial",
                generation: 10,
                rotation: 0,
                width: 1_600,
                height: 900,
                uptime: 10
            ))
        )
        for generation in [10, 9] {
            XCTAssertThrowsError(
                try decoder.decodeState(line: Self.event(
                    event: "changed",
                    generation: UInt64(generation),
                    rotation: 1,
                    width: 900,
                    height: 1_600,
                    uptime: 11
                ))
            ) { error in
                XCTAssertEqual(
                    error as? GuestDisplayOrientationError,
                    .generationNotMonotonic(previous: 10, received: UInt64(generation))
                )
            }
        }
        XCTAssertNoThrow(
            try decoder.decodeState(line: Self.event(
                event: "changed",
                generation: 11,
                rotation: 1,
                width: 900,
                height: 1_600,
                uptime: 12
            ))
        )
    }

    func testNormalizedPointRejectsNonFiniteCoordinates() {
        XCTAssertThrowsError(try GuestDisplayNormalizedPoint(u: .nan, v: 0.5)) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidCoordinate)
        }
        XCTAssertThrowsError(try GuestDisplayNormalizedPoint(u: 0.5, v: .infinity)) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidCoordinate)
        }
        XCTAssertThrowsError(try GuestDisplayNormalizedPoint(u: -0.01, v: 0.5)) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidCoordinate)
        }
        XCTAssertThrowsError(try GuestDisplayNormalizedPoint(u: 0.5, v: 1.01)) { error in
            XCTAssertEqual(error as? GuestDisplayOrientationError, .invalidCoordinate)
        }
    }

    private static func event(
        event: String,
        generation: UInt64,
        rotation: Int,
        width: Int,
        height: Int,
        uptime: Double
    ) -> String {
        """
        {\"schema\":\"meomeoplayer.guest-display-orientation.v1\",\"event\":\"\(event)\",\"generation\":\(generation),\"display_id\":0,\"rotation\":\(rotation),\"logical_width\":\(width),\"logical_height\":\(height),\"guest_uptime_ms\":\(uptime),\"reason\":null}
        """
    }

    private static func unavailableEvent(
        generation: UInt64,
        uptime: Double,
        rotation: Int? = nil
    ) -> String {
        let rotationField = rotation.map(String.init) ?? "null"
        return """
        {\"schema\":\"meomeoplayer.guest-display-orientation.v1\",\"event\":\"unavailable\",\"generation\":\(generation),\"display_id\":0,\"rotation\":\(rotationField),\"logical_width\":null,\"logical_height\":null,\"guest_uptime_ms\":\(uptime),\"reason\":\"test\"}
        """
    }

    private static func heartbeat(generation: UInt64, uptime: Double) -> String {
        """
        {\"schema\":\"meomeoplayer.guest-display-orientation.v1\",\"event\":\"heartbeat\",\"generation\":\(generation),\"display_id\":0,\"guest_uptime_ms\":\(uptime)}
        """
    }
}
