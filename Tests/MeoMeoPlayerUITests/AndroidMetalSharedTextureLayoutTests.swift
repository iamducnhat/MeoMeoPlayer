import EmulatorPlatform
import Darwin
import Foundation
import Metal
import XCTest
@testable import OrbitApp

private final class MetalNoCopyDeallocatorProbe: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func signal() {
        semaphore.signal()
    }

    func wait(timeout: DispatchTime = .now() + .seconds(1)) -> Bool {
        semaphore.wait(timeout: timeout) == .success
    }
}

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

    func testOwnedFrameNoCopyRequiresExplicitOptIn() {
        XCTAssertFalse(AndroidMetalOwnedFrameNoCopyConfiguration.enabled(from: [:]))
        XCTAssertFalse(AndroidMetalOwnedFrameNoCopyConfiguration.enabled(from: [
            AndroidMetalOwnedFrameNoCopyConfiguration.environmentKey: "0"
        ]))
        XCTAssertTrue(AndroidMetalOwnedFrameNoCopyConfiguration.enabled(from: [
            AndroidMetalOwnedFrameNoCopyConfiguration.environmentKey: "1"
        ]))
    }

    func testPageAlignedNoCopyBufferTextureReadsBackAfterGPUCompletion() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("The test host has no hardware Metal device.")
        }
        let pageSize = max(1, Int(getpagesize()))
        let alignment = device.minimumLinearTextureAlignment(for: .rgba8Unorm)
        let width = max(1, alignment / 4)
        let bytesPerRow = width * 4
        guard bytesPerRow % alignment == 0 else {
            throw XCTSkip("The device's rgba8 linear alignment is not divisible by four.")
        }
        let height = 2
        let payloadLength = bytesPerRow * height
        let capacity = ((payloadLength + pageSize - 1) / pageSize) * pageSize
        var allocation: UnsafeMutableRawPointer?
        XCTAssertEqual(Darwin.posix_memalign(&allocation, pageSize, capacity), 0)
        let pointer = try XCTUnwrap(allocation)
        defer { Darwin.free(pointer) }

        var expected = Data(count: payloadLength)
        expected.withUnsafeMutableBytes { bytes in
            for index in 0..<payloadLength {
                bytes[index] = UInt8((index * 17 + 3) & 0xff)
            }
            memcpy(pointer, bytes.baseAddress!, payloadLength)
        }

        let probe = MetalNoCopyDeallocatorProbe()
        var sourceBuffer: MTLBuffer?
        var sourceTexture: MTLTexture?
        var readbackBuffer: MTLBuffer?
        var commandBuffer: MTLCommandBuffer?
        autoreleasepool {
            sourceBuffer = device.makeBuffer(
                bytesNoCopy: pointer,
                length: capacity,
                options: .storageModeShared,
                deallocator: { _, _ in probe.signal() }
            )
            guard let sourceBuffer else { return }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .shared
            sourceTexture = sourceBuffer.makeTexture(
                descriptor: descriptor,
                offset: 0,
                bytesPerRow: bytesPerRow
            )
            guard let sourceTexture,
                  let queue = device.makeCommandQueue(),
                  let nextCommandBuffer = queue.makeCommandBuffer(),
                  let blit = nextCommandBuffer.makeBlitCommandEncoder(),
                  let nextReadbackBuffer = device.makeBuffer(
                      length: payloadLength,
                      options: .storageModeShared
                  ) else { return }
            readbackBuffer = nextReadbackBuffer
            commandBuffer = nextCommandBuffer
            blit.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: nextReadbackBuffer,
                destinationOffset: 0,
                destinationBytesPerRow: bytesPerRow,
                destinationBytesPerImage: payloadLength
            )
            blit.endEncoding()
            nextCommandBuffer.commit()
            nextCommandBuffer.waitUntilCompleted()
            XCTAssertEqual(nextCommandBuffer.status, .completed)
            let actual = Data(bytes: nextReadbackBuffer.contents(), count: payloadLength)
            XCTAssertEqual(actual, expected)

            // Reuse the same external allocation only after the first GPU
            // completion. A second command must observe the replacement
            // bytes, which is the bounded overwrite contract used by a pool
            // slot after its render fence returns it to `.free`.
            var replacement = Data(count: payloadLength)
            replacement.withUnsafeMutableBytes { bytes in
                for index in 0..<payloadLength {
                    bytes[index] = UInt8((index * 29 + 11) & 0xff)
                }
                memcpy(pointer, bytes.baseAddress!, payloadLength)
            }
            guard let secondCommandBuffer = queue.makeCommandBuffer(),
                  let secondBlit = secondCommandBuffer.makeBlitCommandEncoder(),
                  let secondReadbackBuffer = device.makeBuffer(
                      length: payloadLength,
                      options: .storageModeShared
                  ) else { return }
            secondBlit.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: secondReadbackBuffer,
                destinationOffset: 0,
                destinationBytesPerRow: bytesPerRow,
                destinationBytesPerImage: payloadLength
            )
            secondBlit.endEncoding()
            secondCommandBuffer.commit()
            secondCommandBuffer.waitUntilCompleted()
            XCTAssertEqual(secondCommandBuffer.status, .completed)
            let replacementActual = Data(
                bytes: secondReadbackBuffer.contents(),
                count: payloadLength
            )
            XCTAssertEqual(replacementActual, replacement)
        }
        // Drop all resource references after the GPU completion fence. The
        // no-copy deallocator must then run without requiring a second copy or
        // freeing the pointer before Metal has finished using it.
        commandBuffer = nil
        sourceTexture = nil
        sourceBuffer = nil
        readbackBuffer = nil
        XCTAssertTrue(probe.wait(), "Metal did not release the no-copy buffer after completion")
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
