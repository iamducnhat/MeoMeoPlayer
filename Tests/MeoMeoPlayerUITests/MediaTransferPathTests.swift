import XCTest
@testable import OrbitApp
import EmulatorPlatform

final class MediaTransferPathTests: XCTestCase {
    func testSanitizesTraversalAndShellPunctuationWithoutDroppingUnicodeLetters() {
        let result = MediaTransferPath.sanitizedFilename("../../ảnh chụp;$(touch nope).png")

        XCTAssertFalse(result.contains("/"))
        XCTAssertFalse(result.contains("\\"))
        XCTAssertFalse(result.contains(";"))
        XCTAssertFalse(result.contains("$"))
        XCTAssertFalse(result.contains(".."))
        XCTAssertTrue(result.contains("ảnh"))
        XCTAssertTrue(result.hasSuffix(".png"))
    }

    func testEmptyAndHiddenNamesBecomeSafeNonTraversalFiles() {
        XCTAssertEqual(MediaTransferPath.sanitizedFilename(""), "file")
        XCTAssertEqual(MediaTransferPath.sanitizedFilename(".."), "file")
        XCTAssertFalse(MediaTransferPath.sanitizedFilename(".secret").hasPrefix("."))
    }

    func testRemoteListingAcceptsOnlyDirectChildrenOfOwnedFolder() {
        let root = MediaTransferPath.guestRoot

        XCTAssertTrue(MediaTransferPath.isDirectChild("\(root)/photo.png"))
        XCTAssertFalse(MediaTransferPath.isDirectChild("\(root)"))
        XCTAssertFalse(MediaTransferPath.isDirectChild("\(root)/.."))
        XCTAssertFalse(MediaTransferPath.isDirectChild("\(root)/."))
        XCTAssertFalse(MediaTransferPath.isDirectChild("\(root)/nested/photo.png"))
        XCTAssertFalse(MediaTransferPath.isDirectChild("\(root)/../other.png"))
        XCTAssertFalse(MediaTransferPath.isDirectChild("/sdcard/Download/photo.png"))
    }

    func testMissingOwnedFolderIsAnEmptyStateOnlyForThatFolder() {
        let missingOwnedFolder = ADBClientError.commandFailed(
            arguments: ["shell", "find"],
            exitCode: 1,
            stderr: "find: '\(MediaTransferPath.guestRoot)': No such file or directory"
        )
        let missingOtherPath = ADBClientError.commandFailed(
            arguments: ["shell", "find"],
            exitCode: 1,
            stderr: "find: '/sdcard/Download/OtherApp': No such file or directory"
        )
        let permissionFailure = ADBClientError.commandFailed(
            arguments: ["shell", "find"],
            exitCode: 1,
            stderr: "find: '\(MediaTransferPath.guestRoot)': Permission denied"
        )

        XCTAssertTrue(MediaTransferPath.isMissingFolderListingError(missingOwnedFolder))
        XCTAssertFalse(MediaTransferPath.isMissingFolderListingError(missingOtherPath))
        XCTAssertFalse(MediaTransferPath.isMissingFolderListingError(permissionFailure))
    }

    func testClassifiesCommonMediaExtensions() {
        XCTAssertEqual(MediaTransferPath.fileKind(for: "ảnh.webp"), .image)
        XCTAssertEqual(MediaTransferPath.fileKind(for: "match.mp4"), .video)
        XCTAssertEqual(MediaTransferPath.fileKind(for: "notes.txt"), .other)
    }
}

