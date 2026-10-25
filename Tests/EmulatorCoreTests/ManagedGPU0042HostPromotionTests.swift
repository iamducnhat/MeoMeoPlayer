import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedGPU0042HostPromotionTests: XCTestCase {
    private static let candidatePath = URL(fileURLWithPath: "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/meomeo-gpu0042-host050-home0919-sdk361-c74816c-20261025.meomeosystem")

    func testGPU0042SchemaIsSeparateFromCurrentAndRequiresNativeEvidence() {
        XCTAssertNotEqual(
            ManagedHostPromotion.gpu0042Schema,
            ManagedHostPromotion.currentSchema
        )
        XCTAssertEqual(
            ManagedHostPromotion.gpu0042Schema,
            "meomeoplayer.managed-host-gpu0042-promotion.v3"
        )
    }

    func testGPU0042StaticReviewStaysIneligibleAndMalformedProofIsRejected() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.candidatePath.path))

        let snapshot = try ManagedHostPromotion.PackageSnapshot.load(from: Self.candidatePath)
        let staticReview = try ManagedHostPromotion.reviewGPU0042(candidate: snapshot)
        XCTAssertFalse(staticReview.eligible)
        XCTAssertNil(staticReview.runtime)
        XCTAssertNil(staticReview.nativeEvidence)
        XCTAssertEqual(staticReview.backendSHA256, "df788ea5b67d9e26b22534a71018eacc15b34dbc55a1934c6422e72637d47d94")

        let proofURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpu0042-malformed-proof-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: proofURL) }
        try Data(#"{"schema":"meomeoplayer.managed-android-long-lifecycle.v1","status":"passed","stage":"complete"}"#.utf8)
            .write(to: proofURL, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedHostPromotion.reviewGPU0042(
                candidate: snapshot,
                runtimeProof: proofURL
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("managed_system") ||
                          String(describing: error).contains("canonical") ||
                          String(describing: error).contains("package_path") ||
                          String(describing: error).contains("GPU0042"))
        }
    }
}
