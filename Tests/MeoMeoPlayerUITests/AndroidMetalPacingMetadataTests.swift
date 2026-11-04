import XCTest
@testable import OrbitApp

final class AndroidMetalPacingMetadataTests: XCTestCase {
    func testPreferredFramesPerSecondConfigurationKeepsDefaultWhenAbsentOrInvalid() {
        XCTAssertNil(
            AndroidMetalPreferredFramesPerSecondConfiguration(
                environment: [:]
            ).requested
        )
        XCTAssertNil(
            AndroidMetalPreferredFramesPerSecondConfiguration(
                environment: [AndroidMetalPreferredFramesPerSecondConfiguration.environmentKey: "90"]
            ).requested
        )
        XCTAssertNil(
            AndroidMetalPreferredFramesPerSecondConfiguration(
                environment: [AndroidMetalPreferredFramesPerSecondConfiguration.environmentKey: "120fps"]
            ).requested
        )
    }

    func testPreferredFramesPerSecondConfigurationAcceptsOnly60Or120AndTrimsWhitespace() {
        XCTAssertEqual(
            AndroidMetalPreferredFramesPerSecondConfiguration(
                environment: [AndroidMetalPreferredFramesPerSecondConfiguration.environmentKey: " 60 "]
            ).requested,
            60
        )
        XCTAssertEqual(
            AndroidMetalPreferredFramesPerSecondConfiguration(
                environment: [AndroidMetalPreferredFramesPerSecondConfiguration.environmentKey: "120"]
            ).requested,
            120
        )
    }

    func testPreferredFramesPerSecondConfigurationCapsToObservedScreenMaximum() {
        let configuration = AndroidMetalPreferredFramesPerSecondConfiguration(
            environment: [AndroidMetalPreferredFramesPerSecondConfiguration.environmentKey: "120"]
        )

        XCTAssertEqual(configuration.effective(screenMaximumFramesPerSecond: 60), 60)
        XCTAssertEqual(configuration.effective(screenMaximumFramesPerSecond: 90), 90)
        XCTAssertEqual(configuration.effective(screenMaximumFramesPerSecond: nil), 120)
        XCTAssertEqual(configuration.effective(screenMaximumFramesPerSecond: 0), 120)
    }

    func testPacingMetadataRoundTripsLayerAndDisplayFacts() throws {
        let drawableSize = try XCTUnwrap(
            AndroidMetalDiagnosticSize(CGSize(width: 3_200, height: 1_800))
        )
        let metadata = AndroidMetalPacingMetadata(
            layerDisplaySyncEnabled: true,
            layerMaximumDrawableCount: 3,
            layerPresentsWithTransaction: false,
            layerAllowsNextDrawableTimeout: true,
            preferredFramesPerSecond: 120,
            drawableSize: drawableSize,
            screenMaximumFramesPerSecond: 120,
            displayLinkEnabled: true,
            displayLinkContinuousEnabled: true,
            displayLinkActive: true,
            displayLinkPaused: false,
            displayLinkPendingSequence: 42,
            displayLinkInFlightSequence: nil
        )

        let encoded = try JSONEncoder().encode(metadata)
        let decoded = try JSONDecoder().decode(AndroidMetalPacingMetadata.self, from: encoded)

        XCTAssertEqual(decoded, metadata)
    }

    func testUnavailablePacingFactsEncodeAsAnEmptyDiagnosticObject() throws {
        let metadata = AndroidMetalPacingMetadata()
        let encoded = try JSONEncoder().encode(metadata)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )

        XCTAssertTrue(object.isEmpty)
    }
}
