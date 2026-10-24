import EmulatorPlatform
import Metal
import XCTest
@testable import OrbitApp

final class AndroidMetalSharedTextureLayoutTests: XCTestCase {
    func testUploadModeDefaultsToUnifiedSharedAndHonorsExplicitOverrides() {
        XCTAssertEqual(
            AndroidMetalUploadMode.requested(from: [:], hasUnifiedMemory: false),
            .privateGPU
        )
        XCTAssertEqual(
            AndroidMetalUploadMode.requested(from: [:], hasUnifiedMemory: true),
            .shared
        )
        XCTAssertEqual(
            AndroidMetalUploadMode.requested(
                from: ["MEOMEOPLAYER_METAL_UPLOAD_MODE": " private "],
                hasUnifiedMemory: true
            ),
            .privateGPU
        )
        XCTAssertEqual(
            AndroidMetalUploadMode.requested(
                from: ["MEOMEOPLAYER_METAL_UPLOAD_MODE": " shared "],
                hasUnifiedMemory: false
            ),
            .shared
        )
    }

    func testRowsArePaddedToTheDeviceAlignmentAndRingBytesUsePaddedRows() throws {
        let layout = try XCTUnwrap(
            AndroidMetalSharedTextureLayout.make(
                width: 5,
                height: 7,
                alignment: 64,
                slotCount: 3
            )
        )

        XCTAssertEqual(layout.sourceBytesPerRow, 20)
        XCTAssertEqual(layout.bytesPerRow, 64)
        XCTAssertEqual(layout.bytesPerSlot, 448)
        XCTAssertEqual(layout.requestedAllocationBytes, 1_344)
        XCTAssertEqual(layout.bytesPerRow % layout.alignment, 0)
        XCTAssertGreaterThanOrEqual(layout.bytesPerRow, layout.sourceBytesPerRow)
    }

    func testAlreadyAlignedRowsDoNotGainExtraPadding() throws {
        let layout = try XCTUnwrap(
            AndroidMetalSharedTextureLayout.make(
                width: 16,
                height: 2,
                alignment: 64,
                slotCount: 3
            )
        )

        XCTAssertEqual(layout.sourceBytesPerRow, 64)
        XCTAssertEqual(layout.bytesPerRow, layout.sourceBytesPerRow)
        XCTAssertEqual(layout.requestedAllocationBytes, 384)
    }

    func testInvalidOrOverflowingLayoutIsRejected() {
        XCTAssertNil(AndroidMetalSharedTextureLayout.make(width: 0, height: 1, alignment: 64, slotCount: 3))
        XCTAssertNil(AndroidMetalSharedTextureLayout.make(width: 1, height: 1, alignment: 0, slotCount: 3))
        XCTAssertNil(AndroidMetalSharedTextureLayout.make(width: Int.max, height: 1, alignment: 64, slotCount: 3))
    }

    func testProductionShaderReadbackMapsAllGuestRotationsWithoutCpuRotation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("The test host has no hardware Metal device.")
        }

        let rawWidth = 4
        let rawHeight = 3
        var source = [UInt8]()
        source.reserveCapacity(rawWidth * rawHeight * 4)
        for y in 0..<rawHeight {
            for x in 0..<rawWidth {
                // BGRA values are deliberately unique per source pixel. The
                // expected index tables below are independent of the shader
                // transform, so a wrong UV origin/axis or width/height swap
                // cannot make the test pass by agreeing with itself.
                source.append(UInt8(10 + x))
                source.append(UInt8(40 + y))
                source.append(UInt8(80 + x + y))
                source.append(255)
            }
        }
        let sourceData = Data(source)

        for (index, rotation) in GuestDisplayRotation.allCases.enumerated() {
            let logicalSize = try XCTUnwrap(
                try? GuestDisplayOrientationGeometry.logicalSize(
                    rawWidth: rawWidth,
                    rawHeight: rawHeight,
                    rotation: rotation
                )
            )
            // Build the state through the public watcher decoder rather than
            // exposing an initializer solely for a UI-test target. This also
            // keeps the fixture on the same wire contract as the guest
            // DisplayWatcher.
            let line = "{\"schema\":\"\(GuestDisplayOrientationDecoder.schema)\",\"event\":\"initial\",\"generation\":\(index + 1),\"display_id\":0,\"rotation\":\(rotation.rawValue),\"logical_width\":\(logicalSize.width),\"logical_height\":\(logicalSize.height),\"guest_uptime_ms\":1,\"reason\":null}"
            var decoder = GuestDisplayOrientationDecoder()
            let state = try XCTUnwrap(decoder.decodeState(line: line))
            let transform = try XCTUnwrap(
                GuestDisplayPresentationTransform(
                    rawSize: GuestDisplaySize(width: rawWidth, height: rawHeight),
                    state: state
                )
            )
            let result = try AndroidMetalSurface.renderProductionShaderReadback(
                sourceData: sourceData,
                sourceWidth: rawWidth,
                sourceHeight: rawHeight,
                transform: transform,
                device: device
            )
            XCTAssertEqual(result.width, logicalSize.width)
            XCTAssertEqual(result.height, logicalSize.height)

            let expectedSourceIndices: [Int]
            switch rotation {
            case .r0:
                expectedSourceIndices = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
            case .r90:
                expectedSourceIndices = [3, 7, 11, 2, 6, 10, 1, 5, 9, 0, 4, 8]
            case .r180:
                expectedSourceIndices = [11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]
            case .r270:
                expectedSourceIndices = [8, 4, 0, 9, 5, 1, 10, 6, 2, 11, 7, 3]
            }
            let rendered = [UInt8](result.data)
            for y in 0..<logicalSize.height {
                for x in 0..<logicalSize.width {
                    let sourceIndex = expectedSourceIndices[y * logicalSize.width + x]
                    let sourceOffset = sourceIndex * 4
                    let outputOffset = (y * logicalSize.width + x) * 4
                    let expected = source[sourceOffset..<(sourceOffset + 4)]
                    let actual = rendered[outputOffset..<(outputOffset + 4)]
                    XCTAssertEqual(
                        actual.count,
                        expected.count,
                        "rotation \(rotation.rawValue) output bounds"
                    )
                    for (channel, (actualByte, expectedByte)) in zip(actual, expected).enumerated() {
                        XCTAssertLessThanOrEqual(
                            abs(Int(actualByte) - Int(expectedByte)),
                            2,
                            "rotation \(rotation.rawValue) pixel \(x),\(y) channel \(channel)"
                        )
                    }
                }
            }
        }
    }
}
