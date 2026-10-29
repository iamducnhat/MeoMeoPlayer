import CryptoKit
import Foundation
import XCTest
@testable import EmulatorPlatform

final class ManagedAndroidSystemTests: XCTestCase {
    func testLoadsOnlyTheFixedMeoMeoPackage() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let verified = try ManagedAndroidSystem.load(from: fixture.root)

        XCTAssertEqual(verified.releaseID, "test-release-1")
        XCTAssertEqual(verified.root, fixture.root.standardizedFileURL)
        XCTAssertEqual(verified.packageRoot, fixture.root.standardizedFileURL)
        XCTAssertEqual(verified.sdk.root, fixture.root.standardizedFileURL)
        XCTAssertEqual(verified.sdk.emulator, fixture.root.appendingPathComponent("emulator/emulator"))
        XCTAssertEqual(verified.sdk.adb, fixture.root.appendingPathComponent("platform-tools/adb"))
        XCTAssertNil(verified.sdk.avdmanager)
        XCTAssertNil(verified.sdk.sdkmanager)
        XCTAssertEqual(verified.image.package, ManagedAndroidSystem.packageID)
        XCTAssertEqual(verified.image.apiLevel, 36)
        XCTAssertEqual(verified.image.variant, "meomeo")
        XCTAssertEqual(verified.image.abi, "arm64-v8a")
        XCTAssertEqual(
            verified.image.directory,
            fixture.root.appendingPathComponent("system-images/android-36/meomeo/arm64-v8a")
        )
        XCTAssertEqual(verified.engineSHA256, fixture.engineSHA256)
        XCTAssertEqual(verified.manifestSHA256, fixture.manifestSHA256)
        XCTAssertEqual(verified.distributionMode, .googlePrebaked)
        XCTAssertFalse(
            verified.nativeIOSurfaceTransportVerified,
            "A managed fixture without the production marker must remain on the legacy display path."
        )
    }

    func testLoadsExplicitAOSPOnlyDistributionWithBoundAudit() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        try fixture.convertToAOSPOnlyDistribution()

        let verified = try ManagedAndroidSystem.load(from: fixture.root)

        XCTAssertEqual(verified.distributionMode, .aospOnly)
        XCTAssertEqual(verified.image.apiLevel, 36)
    }

    func testAOSPOnlyDistributionRejectsMissingAuditFromInventory() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        try fixture.convertToAOSPOnlyDistribution()
        try FileManager.default.removeItem(
            at: fixture.root.appendingPathComponent(ManagedAndroidSystem.aospOnlyAuditRelativePath)
        )
        try fixture.rewriteManifest { _ in fixture.manifest() }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(_, let reason) = error else {
                return XCTFail("Expected a missing AOSP-only audit rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("distribution audit is missing from the package inventory"))
        }
    }

    func testAOSPOnlyDistributionRejectsFailedAuditStatus() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        try fixture.convertToAOSPOnlyDistribution()
        try fixture.rewriteAOSPOnlyAudit { audit in
            var audit = audit
            audit["status"] = "FAILED"
            return audit
        }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(_, let reason) = error else {
                return XCTFail("Expected a failed AOSP-only audit rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("status must equal PASSED"))
        }
    }

    func testAOSPOnlyDistributionRejectsGooglePackageEvidence() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        try fixture.convertToAOSPOnlyDistribution()
        try fixture.rewriteAOSPOnlyAudit { audit in
            var audit = audit
            audit["google_package_names"] = ["com.google.android.gms"]
            return audit
        }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(_, let reason) = error else {
                return XCTFail("Expected Google package evidence rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("google_package_names"))
        }
    }

    func testAOSPOnlyDistributionRejectsImageChangedAfterAudit() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        try fixture.convertToAOSPOnlyDistribution()

        let image = fixture.root.appendingPathComponent(
            "system-images/android-36/meomeo/arm64-v8a/system.img"
        )
        try Data("changed after audit".utf8).write(to: image, options: [.atomic])
        try fixture.rewriteManifest { _ in fixture.manifest() }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(_, let reason) = error else {
                return XCTFail("Expected an image payload binding rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("guest_image_files"))
        }
    }

    func testUnknownGuestGoogleBundleStatusIsRejected() throws {
        let fixture = try ManagedSystemFixture(googleBundleStatus: "UNKNOWN")
        defer { fixture.remove() }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(_, let reason) = error else {
                return XCTFail("Expected unknown Google bundle status rejection, got \(error)")
            }
            XCTAssertTrue(reason.contains("PREBAKED_IN_GUEST"))
            XCTAssertTrue(reason.contains("EXCLUDED_FROM_BUILD"))
        }
    }

    func testLoadInstalledWithoutPromotionReceiptPreservesLegacyCapability() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        XCTAssertNil(try ManagedAndroidSystem.promotionReceiptIfPresent(for: fixture.root))
        let verified = try ManagedAndroidSystem.loadInstalled(from: fixture.root)

        XCTAssertFalse(
            verified.nativeIOSurfaceTransportVerified,
            "An installed package without a sibling receipt must retain the legacy transport capability."
        )
    }

    func testLoadInstalledRejectsDanglingPromotionReceiptBeforeLoadingPackage() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let receipt = ManagedAndroidSystemInstaller.promotionReceiptURL(for: fixture.root)
        let missingTarget = fixture.parent.appendingPathComponent("missing-receipt.json")
        try FileManager.default.createSymbolicLink(at: receipt, withDestinationURL: missingTarget)

        XCTAssertThrowsError(try ManagedAndroidSystem.loadInstalled(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(let path, let reason) = error else {
                return XCTFail("Expected a dangling receipt rejection, got \(error)")
            }
            XCTAssertEqual(path, receipt.path)
            XCTAssertTrue(reason.contains("regular file"))
        }
    }

    func testLoadInstalledRejectsSpecialPromotionReceiptBeforeLoadingPackage() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let receipt = ManagedAndroidSystemInstaller.promotionReceiptURL(for: fixture.root)
        try FileManager.default.createDirectory(at: receipt, withIntermediateDirectories: false)

        XCTAssertThrowsError(try ManagedAndroidSystem.loadInstalled(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(let path, let reason) = error else {
                return XCTFail("Expected a non-regular receipt rejection, got \(error)")
            }
            XCTAssertEqual(path, receipt.path)
            XCTAssertTrue(reason.contains("regular file"))
        }
    }

    func testLoadInstalledRejectsTamperedPromotionReceiptInsteadOfFallingBack() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let receipt = ManagedAndroidSystemInstaller.promotionReceiptURL(for: fixture.root)
        try Data(#"{"schema":"meomeoplayer.managed-host-current-promotion.v2","eligible":true}"#.utf8)
            .write(to: receipt, options: [.atomic])

        XCTAssertThrowsError(try ManagedAndroidSystem.loadInstalled(from: fixture.root)) { error in
            guard case ManagedHostPromotion.Error.runtimeProof = error else {
                return XCTFail("Expected the present but invalid receipt to fail closed, got \(error)")
            }
        }
    }

    func testLoadInstalledUsesAcceptedReceiptForAvailableCurrentPackage() throws {
        let package = URL(
            fileURLWithPath: "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/host036-normal-v2-20261024/Systems/MeoMeoAndroid.meomeosystem",
            isDirectory: true
        )
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: package.path),
            "The disposable host QA package is not available on this machine."
        )
        let receipt = ManagedAndroidSystemInstaller.promotionReceiptURL(for: package)
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: receipt.path),
            "The disposable host QA promotion receipt is not available on this machine."
        )

        let verified = try ManagedAndroidSystem.loadInstalled(from: package)

        XCTAssertTrue(
            verified.nativeIOSurfaceTransportVerified,
            "The installed loader must preserve native transport only after revalidating the sibling acceptance receipt."
        )
    }

    func testLoadsAcceptedIOSurfaceTransportFromSyntheticFixture() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        try fixture.addSyntheticIOSurfaceTransport()

        let verified = try ManagedAndroidSystem.load(from: fixture.root)

        XCTAssertTrue(
            verified.nativeIOSurfaceTransportVerified,
            "A package whose accepted IOSurface layer and delta/backend bindings agree must opt into native transport."
        )
    }

    func testExternalPromotionReceiptMustBeValidBeforeLoaderCanExposeTransport() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        let receipt = fixture.parent.appendingPathComponent("invalid-promotion.json")
        try Data("{}\n".utf8).write(to: receipt, options: .atomic)

        XCTAssertThrowsError(
            try ManagedAndroidSystem.load(
                from: fixture.root,
                acceptedPromotionReceipt: receipt
            )
        ) { error in
            guard case ManagedHostPromotion.Error.runtimeProof(let reason) = error else {
                return XCTFail("Expected the external promotion receipt gate, got (error)")
            }
            XCTAssertTrue(reason.contains("not a valid managed-host review"))
        }
        XCTAssertFalse(try ManagedAndroidSystem.load(from: fixture.root).nativeIOSurfaceTransportVerified)
    }

    func testRejectsAcceptedIOSurfaceTransportWhenBackendBindingIsTampered() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }
        try fixture.addSyntheticIOSurfaceTransport(tamperBackendBinding: true)

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(_, let reason) = error,
                  reason.contains("derived_backend_sha256") else {
                return XCTFail("Expected the accepted IOSurface layer/backend binding to be rejected, got \(error)")
            }
        }
    }

    func testRejectsUnsupportedOrMalformedAndroidAPIVersionMetadata() throws {
        let cases = [
            (sourceAPI: "37.1", buildAPI: "36.1", reason: "major must be 36"),
            (sourceAPI: "36.2", buildAPI: "36.1", reason: "does not match build.prop full SDK API"),
            (sourceAPI: "36.x", buildAPI: "36.1", reason: "major[.minor] decimal form"),
        ]

        for item in cases {
            let fixture = try ManagedSystemFixture()
            defer { fixture.remove() }
            try fixture.rewriteImageAPIMetadata(sourceAPI: item.sourceAPI, buildAPI: item.buildAPI)

            XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
                guard case ManagedAndroidSystemError.invalidSourceProperties(let reason) = error,
                      reason.contains(item.reason) else {
                    return XCTFail("Expected source.properties rejection for \(item.sourceAPI), got \(error)")
                }
            }
        }
    }

    func testInventoryRejectsTraversalBeforeResolvingFilesystemPaths() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        try fixture.rewriteManifest { manifest in
            var files = manifest.files
            let original = try XCTUnwrap(files.first)
            files[0] = ManagedAndroidSystemFile(
                path: "../escape",
                kind: original.kind,
                size: original.size,
                sha256: original.sha256,
                target: original.target
            )
            return fixture.manifest(files: files)
        }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidRelativePath("../escape") = error else {
                return XCTFail("Expected traversal rejection, got \(error)")
            }
        }
    }

    func testSymlinkToOutsidePackageIsRejectedEvenWhenListed() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let outside = fixture.parent.appendingPathComponent("outside.bin")
        try Data("outside".utf8).write(to: outside, options: .atomic)
        let link = fixture.root.appendingPathComponent("outside-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try fixture.rewriteManifest { _ in
            fixture.manifest(files: fixture.inventoryIncludingSymlinks())
        }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.symlinkEscapesRoot(path: "outside-link", _) = error else {
                return XCTFail("Expected symlink escape rejection, got \(error)")
            }
        }
    }

    func testRegularFileHashMismatchIsRejected() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        try fixture.rewriteManifest { _ in
            let files = fixture.inventory().map { entry in
                guard entry.path == "emulator/emulator" else { return entry }
                return ManagedAndroidSystemFile(
                    path: entry.path,
                    kind: entry.kind,
                    size: entry.size,
                    sha256: String(repeating: "0", count: 64),
                    target: entry.target
                )
            }
            return fixture.manifest(files: files)
        }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.hashMismatch(path: "emulator/emulator", _, _) = error else {
                return XCTFail("Expected engine hash mismatch, got \(error)")
            }
        }
    }

    func testStockAndroidProductIdentityIsRejected() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        try fixture.rewriteManifest { _ in
            fixture.manifest(productID: "sdk_phone64_arm64")
        }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.productMismatch(
                field: "product_id",
                expected: "meomeo_arm64",
                actual: "sdk_phone64_arm64"
            ) = error else {
                return XCTFail("Expected stock product rejection, got \(error)")
            }
        }
    }

    func testDevelopmentGuestWithoutGoogleBundleCannotBeLoadedAsNormalProduct() throws {
        let fixture = try ManagedSystemFixture(googleBundleStatus: "NOT_PROVIDED")
        defer { fixture.remove() }

        XCTAssertThrowsError(try ManagedAndroidSystem.load(from: fixture.root)) { error in
            guard case ManagedAndroidSystemError.invalidProvenance(let path, let reason) = error,
                  path.hasSuffix("provenance/guest-source.json"),
                  reason.contains("google_bundle_status"),
                  reason.contains("PREBAKED_IN_GUEST") else {
                return XCTFail("Expected development guest rejection, got \(error)")
            }
        }
    }

    func testInternalSymlinkIsAcceptedOnlyWhenListed() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let directory = fixture.root.appendingPathComponent("lib", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let target = directory.appendingPathComponent("target.bin")
        try Data("internal target".utf8).write(to: target, options: .atomic)
        let link = directory.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try fixture.rewriteManifest { _ in
            fixture.manifest(files: fixture.inventoryIncludingSymlinks())
        }

        let verified = try ManagedAndroidSystem.load(from: fixture.root)
        XCTAssertEqual(verified.image.variant, "meomeo")
    }

    func testInstallerRejectsInvalidSourceWithoutTouchingExistingSystemOrUserdata() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        let userdata = destination.appendingPathComponent("userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: userdata, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("current-release.txt")
        try Data("old-release".utf8).write(to: marker, options: .atomic)
        try fixture.rewriteManifest { _ in fixture.manifest(productID: "sdk_phone64_arm64") }

        XCTAssertThrowsError(try ManagedAndroidSystemInstaller.install(from: fixture.root, to: destination))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "old-release")
        XCTAssertTrue(FileManager.default.fileExists(atPath: userdata.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    func testInstallerKeepsPreviousReleaseWhenReplacingManagedSystem() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("previous-release.txt")
        try Data("previous-release".utf8).write(to: marker, options: .atomic)

        let installed = try ManagedAndroidSystemInstaller.install(from: fixture.root, to: destination)
        XCTAssertEqual(installed.releaseID, "test-release-1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("system.json").path))
        let backup = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: fixture.parent,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).first(where: { $0.lastPathComponent.hasPrefix("MeoMeoAndroid.previous-") })
        )
        XCTAssertEqual(
            try String(contentsOf: backup.appendingPathComponent("previous-release.txt"), encoding: .utf8),
            "previous-release"
        )
    }

    func testInstallerInvalidatesAnOldPromotionSidecarWhenInstallingWithoutReceipt() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let oldReceipt = ManagedAndroidSystemInstaller.promotionReceiptURL(for: destination)
        try Data("stale receipt from the previous release".utf8).write(to: oldReceipt, options: [.atomic])

        let installed = try ManagedAndroidSystemInstaller.install(from: fixture.root, to: destination)

        XCTAssertFalse(installed.nativeIOSurfaceTransportVerified)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: oldReceipt.path),
            "A receipt for the replaced package must not stay active for a new package."
        )
        let backup = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: fixture.parent,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).first(where: {
                $0.lastPathComponent.hasPrefix("InstalledMeoMeo.previous-") &&
                $0.lastPathComponent.hasSuffix(".promotion.json")
            })
        )
        XCTAssertEqual(
            try String(contentsOf: backup, encoding: .utf8),
            "stale receipt from the previous release"
        )
    }

    func testInstallerInvalidatesAnOldInputTopologySidecarWhenInstallingWithoutReceipt() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let oldReceipt = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(for: destination)
        try Data("stale input receipt from the previous release".utf8).write(to: oldReceipt, options: .atomic)

        _ = try ManagedAndroidSystemInstaller.install(from: fixture.root, to: destination)

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: oldReceipt.path),
            "An input contract for the replaced package must not stay active for a new package."
        )
        let backup = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: fixture.parent,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).first(where: {
                $0.lastPathComponent.hasPrefix("InstalledMeoMeo.previous-") &&
                $0.lastPathComponent.hasSuffix(".input-topology.json")
            })
        )
        XCTAssertEqual(
            try String(contentsOf: backup, encoding: .utf8),
            "stale input receipt from the previous release"
        )
    }

    func testInstallerRejectsMissingExternalPromotionReceiptBeforeMovingExistingSystem() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("current-release.txt")
        try Data("old-release".utf8).write(to: marker, options: [.atomic])
        let missingReceipt = fixture.parent.appendingPathComponent("missing-promotion.json")

        XCTAssertThrowsError(
            try ManagedAndroidSystemInstaller.install(
                from: fixture.root,
                to: destination,
                acceptedPromotionReceipt: missingReceipt
            )
        ) { error in
            guard case ManagedHostPromotion.Error.runtimeProof = error else {
                return XCTFail("Expected missing external receipt rejection, got \(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "old-release")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    func testInstallerRejectsDanglingCanonicalPromotionSidecarBeforeMovingExistingSystem() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("current-release.txt")
        try Data("old-release".utf8).write(to: marker, options: [.atomic])
        let sidecar = ManagedAndroidSystemInstaller.promotionReceiptURL(for: destination)
        let missingTarget = fixture.parent.appendingPathComponent("receipt-target-does-not-exist.json")
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: missingTarget)

        XCTAssertThrowsError(try ManagedAndroidSystemInstaller.install(from: fixture.root, to: destination)) { error in
            let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            XCTAssertTrue(reason.contains("must not be redirected"), "Unexpected dangling-sidecar error: \(reason)")
        }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "old-release")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path) == false)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sidecar.path), missingTarget.path)
    }

    func testInstallerRollsBackPackageAndPromotionSidecarAfterPublicationFailure() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("current-release.txt")
        try Data("old-release".utf8).write(to: marker, options: [.atomic])
        let sidecar = ManagedAndroidSystemInstaller.promotionReceiptURL(for: destination)
        try Data("old accepted receipt".utf8).write(to: sidecar, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedAndroidSystemInstaller.installForTesting(
                from: fixture.root,
                to: destination,
                failurePoint: .afterPackageMove
            )
        ) { error in
            let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            XCTAssertTrue(reason.contains("publication failure"), "Unexpected injected failure: \(reason)")
        }

        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "old-release")
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), "old accepted receipt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        let remainingEntries = try FileManager.default.contentsOfDirectory(
            at: fixture.parent,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        XCTAssertFalse(
            remainingEntries.contains(where: { $0.lastPathComponent.hasPrefix("MeoMeoAndroid.previous-") })
        )
    }

    func testInstallerRollsBackAnOldInputTopologySidecarAfterPublicationFailure() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("current-release.txt")
        try Data("old-release".utf8).write(to: marker, options: .atomic)
        let sidecar = ManagedAndroidSystemInstaller.inputTopologyPromotionReceiptURL(for: destination)
        try Data("old accepted input receipt".utf8).write(to: sidecar, options: .atomic)

        XCTAssertThrowsError(
            try ManagedAndroidSystemInstaller.installForTesting(
                from: fixture.root,
                to: destination,
                failurePoint: .afterPackageMove
            )
        ) { error in
            let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            XCTAssertTrue(reason.contains("publication failure"), "Unexpected injected failure: \(reason)")
        }

        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "old-release")
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), "old accepted input receipt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    func testInstallerRejectsWrongManifestReceiptBeforeMovingExistingSystem() throws {
        let fixture = try ManagedSystemFixture()
        defer { fixture.remove() }

        let destination = fixture.parent.appendingPathComponent("InstalledMeoMeo", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("current-release.txt")
        try Data("old-release".utf8).write(to: marker, options: [.atomic])
        let receipt = fixture.parent.appendingPathComponent("wrong-manifest-promotion.json")
        let wrongDigest = String(repeating: "0", count: 64)
        let receiptObject: [String: Any] = [
            "schema": ManagedHostPromotion.schema,
            "baseManifestSHA256": wrongDigest,
            "iosurfaceCandidateManifestSHA256": wrongDigest,
            "angleCandidateManifestSHA256": wrongDigest,
            "composedCandidateManifestSHA256": wrongDigest,
            "edgeReviews": [],
            "runtime": [
                "proofPath": fixture.parent.appendingPathComponent("proof.json").path,
                "proofSHA256": wrongDigest,
                "manifestSHA256": wrongDigest,
                "requestedSeconds": 900.0,
                "workloadSeconds": 900.0,
                "displayTransport": "iosurface",
            ],
            "eligible": true,
        ]
        try JSONSerialization.data(withJSONObject: receiptObject, options: [.sortedKeys])
            .write(to: receipt, options: [.atomic])

        XCTAssertThrowsError(
            try ManagedAndroidSystemInstaller.install(
                from: fixture.root,
                to: destination,
                acceptedPromotionReceipt: receipt
            )
        ) { error in
            guard case ManagedHostPromotion.Error.identityMismatch(let field, _, _) = error else {
                return XCTFail("Expected exact manifest binding rejection, got \(error)")
            }
            XCTAssertEqual(field, "composed_candidate_manifest_sha256")
        }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "old-release")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }
}

/// Fixture-only package.  The four-byte Mach-O prefix below is intentionally
/// a test double; it is never shipped as an Android host engine and the test
/// does not claim that it is a runnable emulator.
private final class ManagedSystemFixture {
    let parent: URL
    let root: URL
    private(set) var engineSHA256 = ""
    private(set) var manifestSHA256 = ""
    private let encoder = JSONEncoder()

    init(googleBundleStatus: String = "PREBAKED_IN_GUEST") throws {
        let fileManager = FileManager.default
        parent = fileManager.temporaryDirectory
            .appendingPathComponent("meomeoplayer-managed-system-\(UUID().uuidString)", isDirectory: true)
        root = parent.appendingPathComponent("MeoMeoAndroid", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let directories = [
            "emulator",
            "platform-tools",
            "provenance",
            "provenance/guest",
            "system-images/android-36/meomeo/arm64-v8a",
        ]
        for path in directories {
            try fileManager.createDirectory(
                at: root.appendingPathComponent(path, isDirectory: true),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        // Fixture-only bytes: the loader checks the host binary format without
        // executing this file.  A production package contains the real
        // source-built ARM64 Mach-O emulator.
        let engine = Data([0xcf, 0xfa, 0xed, 0xfe] + Array(repeating: 0x41, count: 64))
        let adb = Data("fixture adb".utf8)
        try write(engine, at: "emulator/emulator", executable: true)
        try write(adb, at: "platform-tools/adb", executable: true)
        let engineHash = Self.sha256(engine)
        try writeJSON([
            "schema": ManagedAndroidSystem.guestProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "product_id": ManagedAndroidSystem.productID,
            "variant": ManagedAndroidSystem.variant,
            "abi": ManagedAndroidSystem.abi,
            "source_tag": "android-16.0.0_r4",
            "google_bundle_status": googleBundleStatus,
            "google_bundle_sha256": String(repeating: "c", count: 64),
            "root_service": "meomeorootd",
            "root_client": "su",
        ], at: "provenance/guest-source.json")
        try writeJSON([
            "schema": ManagedAndroidSystem.hostProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "source_schema": ManagedAndroidSystem.hostSourceSchema,
            "source_sha256": String(repeating: "b", count: 64),
            "engine_path": "emulator/emulator",
            "engine_sha256": engineHash,
        ], at: "provenance/host-source.json")
        try write(
            Data((
                "SystemImage.Abi=arm64-v8a\n"
                    + "SystemImage.TagId=meomeo\n"
                    + "AndroidVersion.ApiLevel=36.1\n"
                    + "AndroidVersion.ExtensionLevel=20\n"
                    + "Pkg.Path=system-images;android-36;meomeo;arm64-v8a\n"
            ).utf8),
            at: "system-images/android-36/meomeo/arm64-v8a/source.properties"
        )

        for path in [
            "kernel-ranchu",
            "kernel_cmdline.txt",
            "ramdisk.img",
            "vendor.img",
            "system.img",
            "userdata.img",
            "VerifiedBootParams.textproto",
            "advancedFeatures.ini",
            "encryptionkey.img",
            "build.prop",
            "NOTICE.txt",
        ] {
            let data: Data
            if path == "build.prop" {
                data = Data((
                    "ro.build.version.sdk=36\n"
                        + "ro.build.version.sdk_full=36.1\n"
                        + "ro.system.build.version.sdk=36\n"
                        + "ro.system.build.version.sdk_full=36.1\n"
                ).utf8)
            } else {
                data = Data(path.utf8)
            }
            try write(data, at: "system-images/android-36/meomeo/arm64-v8a/\(path)")
        }
        engineSHA256 = engineHash
        try writeManifest(manifest())
        manifestSHA256 = try Self.sha256File(root.appendingPathComponent(ManagedAndroidSystem.manifestFilename))
    }

    func manifest(
        productID: String = ManagedAndroidSystem.productID,
        files: [ManagedAndroidSystemFile]? = nil
    ) -> ManagedAndroidSystemManifest {
        let guest = entry(path: "provenance/guest-source.json")
        let host = entry(path: "provenance/host-source.json")
        return ManagedAndroidSystemManifest(
            releaseID: "test-release-1",
            productID: productID,
            guestSourceProvenance: .init(path: guest.path, sha256: guest.sha256),
            hostSourceProvenance: .init(path: host.path, sha256: host.sha256),
            files: files ?? inventory()
        )
    }

    /// Convert the fixture into the explicit Google-free release contract.
    /// The values are deterministic test evidence; the production builder
    /// must replace them with hashes obtained from its clean export.
    func convertToAOSPOnlyDistribution() throws {
        let guestURL = root.appendingPathComponent("provenance/guest-source.json")
        guard var guest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: guestURL)
        ) as? [String: Any] else {
            throw NSError(domain: "ManagedSystemFixture", code: 1)
        }

        let rawBuildProvenanceSHA256 = String(repeating: "d", count: 64)
        let sourceHashesSHA256 = String(repeating: "e", count: 64)
        let artifactHashesSHA256 = String(repeating: "f", count: 64)
        guest["google_bundle_status"] = ManagedAndroidSystem.aospOnlyGoogleBundleStatus
        guest["google_bundle_sha256"] = NSNull()
        guest["distribution_mode"] = ManagedAndroidSystem.aospOnlyDistributionMode
        guest["raw_build_provenance_sha256"] = rawBuildProvenanceSHA256
        guest["source_hashes_sha256"] = sourceHashesSHA256
        guest["artifact_hashes_sha256"] = artifactHashesSHA256
        guest["distribution_audit_path"] = ManagedAndroidSystem.aospOnlyAuditRelativePath

        let imageRoot = "system-images/android-36/meomeo/arm64-v8a/"
        let imagePayloadNames = [
            "kernel-ranchu",
            "kernel_cmdline.txt",
            "ramdisk.img",
            "vendor.img",
            "system.img",
            "userdata.img",
            "VerifiedBootParams.textproto",
            "advancedFeatures.ini",
            "encryptionkey.img",
            "build.prop",
            "NOTICE.txt",
        ]
        let guestImageFiles: [[String: Any]] = imagePayloadNames.map { name in
            let path = imageRoot + name
            return ["path": path, "sha256": entry(path: path).sha256]
        }
        let audit: [String: Any] = [
            "schema": ManagedAndroidSystem.aospOnlyDistributionAuditSchema,
            "status": "PASSED",
            "distribution_mode": ManagedAndroidSystem.aospOnlyDistributionMode,
            "google_bundle_status": ManagedAndroidSystem.aospOnlyGoogleBundleStatus,
            "google_bundle_sha256": NSNull(),
            "clean_source_checkout": true,
            "no_google_apks": true,
            "no_google_userdata": true,
            "no_userdata_accounts": true,
            "google_apk_count": 0,
            "userdata_account_count": 0,
            "google_package_names": [],
            "source_revision": "fixture-aosp-revision",
            "source_tree_sha256": String(repeating: "1", count: 64),
            "raw_build_provenance_sha256": rawBuildProvenanceSHA256,
            "source_hashes_sha256": sourceHashesSHA256,
            "artifact_hashes_sha256": artifactHashesSHA256,
            "guest_image_files": guestImageFiles,
        ]
        let auditURL = root.appendingPathComponent(ManagedAndroidSystem.aospOnlyAuditRelativePath)
        try writeJSONObject(audit, at: ManagedAndroidSystem.aospOnlyAuditRelativePath)
        guest["distribution_audit_sha256"] = try Self.sha256File(auditURL)
        try writeJSONObject(guest, at: "provenance/guest-source.json")
        try writeManifest(manifest())
    }

    func rewriteAOSPOnlyAudit(
        _ transform: ([String: Any]) throws -> [String: Any]
    ) throws {
        let auditPath = ManagedAndroidSystem.aospOnlyAuditRelativePath
        let auditURL = root.appendingPathComponent(auditPath)
        guard let object = try JSONSerialization.jsonObject(
            with: Data(contentsOf: auditURL)
        ) as? [String: Any] else {
            throw NSError(domain: "ManagedSystemFixture", code: 2)
        }
        try writeJSONObject(try transform(object), at: auditPath)

        let guestURL = root.appendingPathComponent("provenance/guest-source.json")
        guard var guest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: guestURL)
        ) as? [String: Any] else {
            throw NSError(domain: "ManagedSystemFixture", code: 3)
        }
        guest["distribution_audit_sha256"] = try Self.sha256File(auditURL)
        try writeJSONObject(guest, at: "provenance/guest-source.json")
        try writeManifest(manifest())
    }

    func inventory() -> [ManagedAndroidSystemFile] {
        let paths = [
            "emulator/emulator",
            "platform-tools/adb",
            "provenance/guest-source.json",
            "provenance/host-source.json",
            "system-images/android-36/meomeo/arm64-v8a/kernel-ranchu",
            "system-images/android-36/meomeo/arm64-v8a/kernel_cmdline.txt",
            "system-images/android-36/meomeo/arm64-v8a/ramdisk.img",
            "system-images/android-36/meomeo/arm64-v8a/vendor.img",
            "system-images/android-36/meomeo/arm64-v8a/system.img",
            "system-images/android-36/meomeo/arm64-v8a/userdata.img",
            "system-images/android-36/meomeo/arm64-v8a/VerifiedBootParams.textproto",
            "system-images/android-36/meomeo/arm64-v8a/advancedFeatures.ini",
            "system-images/android-36/meomeo/arm64-v8a/encryptionkey.img",
            "system-images/android-36/meomeo/arm64-v8a/build.prop",
            "system-images/android-36/meomeo/arm64-v8a/NOTICE.txt",
            "system-images/android-36/meomeo/arm64-v8a/source.properties",
        ]
        var result = paths.map { entry(path: $0) }
        let auditPath = root.appendingPathComponent(ManagedAndroidSystem.aospOnlyAuditRelativePath)
        if FileManager.default.fileExists(atPath: auditPath.path) {
            result.append(entry(path: ManagedAndroidSystem.aospOnlyAuditRelativePath))
        }
        return result
    }

    func inventoryIncludingSymlinks() -> [ManagedAndroidSystemFile] {
        var result = inventory()
        let fileManager = FileManager.default
        if let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: nil, options: []) {
            for case let url as URL in enumerator {
                guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else { continue }
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
                let canonicalURL = url.deletingLastPathComponent().resolvingSymlinksInPath()
                    .appendingPathComponent(url.lastPathComponent).standardizedFileURL
                let relative = String(canonicalURL.path.dropFirst(canonicalRoot.path.count + 1))
                let targetData = Data(destination.utf8)
                result.append(.init(
                    path: relative,
                    kind: .symlink,
                    size: UInt64(targetData.count),
                    sha256: Self.sha256(targetData),
                    target: destination
                ))
            }
        }
        // Include regular files added under fixture-only directories.
        if let data = try? Data(contentsOf: root.appendingPathComponent("lib/target.bin")) {
            result.append(.init(path: "lib/target.bin", size: UInt64(data.count), sha256: Self.sha256(data)))
        }
        return result.sorted { $0.path < $1.path }
    }

    func entry(path: String) -> ManagedAndroidSystemFile {
        let url = root.appendingPathComponent(path, isDirectory: false)
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
            let data = Data(destination.utf8)
            return .init(path: path, kind: .symlink, size: UInt64(data.count), sha256: Self.sha256(data), target: destination)
        }
        let data = (try? Data(contentsOf: url)) ?? Data()
        return .init(path: path, size: UInt64(data.count), sha256: Self.sha256(data))
    }

    func rewriteManifest(_ transform: (ManagedAndroidSystemManifest) throws -> ManagedAndroidSystemManifest) throws {
        let current = try JSONDecoder().decode(
            ManagedAndroidSystemManifest.self,
            from: Data(contentsOf: root.appendingPathComponent(ManagedAndroidSystem.manifestFilename))
        )
        try writeManifest(transform(current))
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }

    func rewriteImageAPIMetadata(sourceAPI: String, buildAPI: String) throws {
        try write(
            Data((
                "SystemImage.Abi=arm64-v8a\n"
                    + "SystemImage.TagId=meomeo\n"
                    + "AndroidVersion.ApiLevel=\(sourceAPI)\n"
                    + "AndroidVersion.ExtensionLevel=20\n"
                    + "Pkg.Path=system-images;android-36;meomeo;arm64-v8a\n"
            ).utf8),
            at: "system-images/android-36/meomeo/arm64-v8a/source.properties"
        )
        try write(
            Data((
                "ro.build.version.sdk=36\n"
                    + "ro.build.version.sdk_full=\(buildAPI)\n"
                    + "ro.system.build.version.sdk=36\n"
                    + "ro.system.build.version.sdk_full=\(buildAPI)\n"
            ).utf8),
            at: "system-images/android-36/meomeo/arm64-v8a/build.prop"
        )
        try writeManifest(manifest())
    }

    /// Add only the minimum synthetic provenance needed to exercise the
    /// loader's accepted native-transport path.  This fixture is deliberately
    /// not a production package and does not contain a production acceptance
    /// receipt or any real IOSurface backend.
    func addSyntheticIOSurfaceTransport(tamperBackendBinding: Bool = false) throws {
        let fileManager = FileManager.default
        let hostPath = "provenance/host/managed-host-provenance.json"
        let deltaPath = "provenance/host/iosurface-transport-delta-provenance.json"
        let backendPath = "emulator/lib64/libgfxstream_backend.dylib"
        try fileManager.createDirectory(
            at: root.appendingPathComponent("provenance/host", isDirectory: true),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.createDirectory(
            at: root.appendingPathComponent("emulator/lib64", isDirectory: true),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let backend = Data("synthetic IOSurface backend".utf8)
        try write(backend, at: backendPath)
        let backendSHA256 = Self.sha256(backend)
        let derivedBackendSHA256 = tamperBackendBinding
            ? String(repeating: "0", count: 64)
            : backendSHA256

        let layer: [String: Any] = [
            "schema": "meomeoplayer.managed-android-host-iosurface-reference.v1",
            "release_id": "test-release-1",
            "delta_provenance_path": deltaPath,
            "base_engine_lineage_preserved": true,
            "base_guest_preserved": true,
            "host_gpu_required": true,
            "zero_copy_candidate": true,
            "base_backend_path": backendPath,
            "base_backend_sha256": String(repeating: "a", count: 64),
            "derived_backend_path": backendPath,
            "derived_backend_sha256": derivedBackendSHA256,
            "production_rollout_accepted": true,
            "transport": [
                "name": "native-iosurface-mach-send-right",
                "descriptor": [
                    "zero_copy": true,
                    "gpu_resident": true,
                    "metal_surface_backed": true,
                    "cpu_readback": false,
                ],
            ],
        ]
        let host: [String: Any] = [
            "schema": ManagedAndroidSystem.hostProvenanceSchema,
            "product": ManagedAndroidSystem.product,
            "source_schema": ManagedAndroidSystem.hostSourceSchema,
            "source_sha256": String(repeating: "b", count: 64),
            "engine_path": "emulator/emulator",
            "engine_sha256": engineSHA256,
            "derived_iosurface_transport_layer": layer,
        ]
        try writeJSONObject(host, at: hostPath)
        let hostSHA256 = try Self.sha256File(root.appendingPathComponent(hostPath))
        let delta: [String: Any] = [
            "schema": "meomeoplayer.iosurface-transport-host-delta-provenance.v1",
            "release_id": "test-release-1",
            "backend_delta": [
                "path": backendPath,
                "base_sha256": String(repeating: "a", count: 64),
                "derived_sha256": backendSHA256,
            ],
            "derived_host_provenance": [
                "path": hostPath,
                "base_sha256": String(repeating: "c", count: 64),
                "derived_sha256": hostSHA256,
            ],
            "changed_paths": [
                ManagedAndroidSystem.manifestFilename,
                backendPath,
                deltaPath,
                hostPath,
            ],
        ]
        try writeJSONObject(delta, at: deltaPath)

        let guest = entry(path: "provenance/guest-source.json")
        let hostEntry = entry(path: hostPath)
        var files = inventory()
        files.append(entry(path: backendPath))
        files.append(hostEntry)
        files.append(entry(path: deltaPath))
        let syntheticManifest = ManagedAndroidSystemManifest(
            releaseID: "test-release-1",
            guestSourceProvenance: .init(path: guest.path, sha256: guest.sha256),
            hostSourceProvenance: .init(path: hostEntry.path, sha256: hostEntry.sha256),
            files: files.sorted { $0.path < $1.path }
        )
        try writeManifest(syntheticManifest)
    }

    private func write(_ data: Data, at path: String, executable: Bool = false) throws {
        let url = root.appendingPathComponent(path, isDirectory: false)
        try data.write(to: url, options: .atomic)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    private func writeManifest(_ manifest: ManagedAndroidSystemManifest) throws {
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: root.appendingPathComponent(ManagedAndroidSystem.manifestFilename), options: .atomic)
    }

    private func writeJSON(_ object: [String: String], at path: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try write(data, at: path)
    }

    private func writeJSONObject(_ object: [String: Any], at path: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try write(data, at: path)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256File(_ url: URL) throws -> String {
        sha256(try Data(contentsOf: url))
    }
}
