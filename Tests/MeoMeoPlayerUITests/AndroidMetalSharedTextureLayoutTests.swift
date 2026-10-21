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
}
