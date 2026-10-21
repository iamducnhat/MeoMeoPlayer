import CryptoKit
import Foundation
import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

final class AndroidEngineReceiptTests: XCTestCase {
    func testValidReceiptVerifiesAndKeepsOfficialSDKRootAndADB() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        let verified = try AndroidEngineReceiptVerifier.loadVerified(
            from: fixture.receiptURL,
            officialSDK: fixture.officialSDK
        )

        XCTAssertEqual(verified.engineURL, fixture.engineURL.standardizedFileURL)
        XCTAssertEqual(
            verified.archiveRoot.path,
            fixture.archiveRoot.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
        )
        XCTAssertEqual(verified.engineSHA256, fixture.engineHash)

        let runtimeSDK = verified.runtimeSDK(using: fixture.officialSDK)
        XCTAssertEqual(runtimeSDK.root, fixture.officialSDK.root)
        XCTAssertEqual(runtimeSDK.adb, fixture.officialSDK.adb)
        XCTAssertEqual(runtimeSDK.emulator, fixture.engineURL.standardizedFileURL)
        XCTAssertEqual(runtimeSDK.avdmanager, fixture.officialSDK.avdmanager)
        XCTAssertEqual(runtimeSDK.sdkmanager, fixture.officialSDK.sdkmanager)
    }

    func testEngineHashMismatchIsRejectedWithoutReadingAnUnboundedBlob() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        try fixture.writeReceipt(fixture.receipt(engineSHA256: String(repeating: "0", count: 64)))

        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.hashMismatch(let field, _, _) = error else {
                return XCTFail("Expected engine hash mismatch, got \(error)")
            }
            XCTAssertEqual(field, "engine_path")
        }
    }

    func testRelativeTraversalIsRejectedBeforeResolvingTheEngine() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        try fixture.writeReceipt(fixture.receipt(engineRelativePath: "../outside"))

        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.unsafePath(let field, _) = error else {
                return XCTFail("Expected unsafe relative path, got \(error)")
            }
            XCTAssertEqual(field, "engine_relative_path")
        }
    }

    func testAbsoluteEnginePathOutsideArtifactRootIsRejected() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        let outside = fixture.parent.appendingPathComponent("outside-engine", isDirectory: false)
        try fixture.writeReceipt(fixture.receipt(enginePath: outside.path))

        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.pathEscapesArchive(let field, _, _) = error else {
                return XCTFail("Expected artifact-root escape, got \(error)")
            }
            XCTAssertEqual(field, "engine_path")
        }
    }

    func testSymlinkEscapingArtifactRootIsRejected() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        let outside = fixture.parent.appendingPathComponent("outside-engine", isDirectory: false)
        try fixture.engineData.write(to: outside, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.path)
        try FileManager.default.removeItem(at: fixture.engineURL)
        try FileManager.default.createSymbolicLink(at: fixture.engineURL, withDestinationURL: outside)
        try fixture.writeReceipt(fixture.receipt(engineSHA256: fixture.engineHash))

        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.symlinkEscapesArchive(let field, _, _) = error else {
                return XCTFail("Expected symlink escape, got \(error)")
            }
            XCTAssertEqual(field, "engine_path")
        }
    }

    func testEngineInsideOfficialSDKIsRejectedEvenWhenItIsInsideTheReceiptRoot() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        let sdk = SDKInstallation(
            root: fixture.archiveRoot,
            emulator: fixture.parent.appendingPathComponent("official-sdk-emulator", isDirectory: false),
            adb: fixture.parent.appendingPathComponent("sdk/platform-tools/adb")
        )

        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: sdk)) { error in
            guard case AndroidEngineReceiptError.engineInsideSDK = error else {
                return XCTFail("Expected SDK-root rejection, got \(error)")
            }
        }
    }

    func testSourceProvenanceAndPinnedManifestHashesAreVerified() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        try fixture.writeReceipt(fixture.receipt(sourceProvenanceSHA256: String(repeating: "f", count: 64)))

        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.hashMismatch(let field, _, _) = error else {
                return XCTFail("Expected provenance hash mismatch, got \(error)")
            }
            XCTAssertEqual(field, "source_provenance_path")
        }

        try fixture.writeReceipt(fixture.receipt(pinnedManifestSHA256: String(repeating: "e", count: 64)))
        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.hashMismatch(let field, _, _) = error else {
                return XCTFail("Expected pinned-manifest hash mismatch, got \(error)")
            }
            XCTAssertEqual(field, "pinned_manifest_path")
        }
    }

    func testTopLevelAndNestedGameStoreIntegrityClaimsMustRemainFalse() throws {
        let fixture = try ReceiptFixture()
        defer { fixture.remove() }

        try fixture.writeReceipt(fixture.receipt(playIntegrity: true))
        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.prohibitedClaim("play_integrity") = error else {
                return XCTFail("Expected top-level integrity claim rejection, got \(error)")
            }
        }

        try fixture.writeReceipt(fixture.receipt(claims: .init(game: true)))
        XCTAssertThrowsError(try AndroidEngineReceiptVerifier.loadVerified(from: fixture.receiptURL, officialSDK: fixture.officialSDK)) { error in
            guard case AndroidEngineReceiptError.prohibitedClaim("claims.game") = error else {
                return XCTFail("Expected nested game claim rejection, got \(error)")
            }
        }
    }
}

private final class ReceiptFixture {
    let parent: URL
    let archiveRoot: URL
    let engineURL: URL
    let sourceURL: URL
    let pinnedURL: URL
    let receiptURL: URL
    let engineData: Data
    let engineHash: String
    let sourceHash: String
    let pinnedHash: String
    let officialSDK: SDKInstallation

    init() throws {
        let fileManager = FileManager.default
        parent = fileManager.temporaryDirectory
            .appendingPathComponent("meomeoplayer-engine-receipt-\(UUID().uuidString)", isDirectory: true)
        archiveRoot = parent.appendingPathComponent("archive", isDirectory: true)
        engineURL = archiveRoot.appendingPathComponent("emulator/emulator", isDirectory: false)
        sourceURL = archiveRoot.appendingPathComponent("provenance/source-provenance.json", isDirectory: false)
        pinnedURL = archiveRoot.appendingPathComponent("provenance/pinned-manifest.xml", isDirectory: false)
        receiptURL = parent.appendingPathComponent("android-engine-receipt.json", isDirectory: false)
        officialSDK = SDKInstallation(
            root: parent.appendingPathComponent("official-sdk", isDirectory: true),
            emulator: parent.appendingPathComponent("official-sdk/emulator/emulator", isDirectory: false),
            adb: parent.appendingPathComponent("official-sdk/platform-tools/adb", isDirectory: false)
        )
        engineData = Data([0xcf, 0xfa, 0xed, 0xfe] + Array(repeating: UInt8(0x41), count: 128 * 1024))
        try fileManager.createDirectory(at: archiveRoot.appendingPathComponent("emulator", isDirectory: true), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: sourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: officialSDK.root, withIntermediateDirectories: true)
        try engineData.write(to: engineURL, options: .atomic)
        try Data("source provenance".utf8).write(to: sourceURL, options: .atomic)
        try Data("pinned manifest".utf8).write(to: pinnedURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engineURL.path)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sourceURL.path)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinnedURL.path)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archiveRoot.path)
        engineHash = Self.sha256(engineData)
        sourceHash = Self.sha256(Data("source provenance".utf8))
        pinnedHash = Self.sha256(Data("pinned manifest".utf8))
        try writeReceipt(receipt())
    }

    func receipt(
        enginePath: String? = nil,
        engineRelativePath: String = "emulator/emulator",
        engineSHA256: String? = nil,
        sourceProvenanceSHA256: String? = nil,
        pinnedManifestSHA256: String? = nil,
        playIntegrity: Bool = false,
        claims: AndroidEngineReceiptClaims? = AndroidEngineReceiptClaims()
    ) -> AndroidEngineReceipt {
        AndroidEngineReceipt(
            archiveRoot: archiveRoot.path,
            enginePath: enginePath ?? engineURL.path,
            engineRelativePath: engineRelativePath,
            engineSHA256: engineSHA256 ?? engineHash,
            zipSHA256: String(repeating: "1", count: 64),
            archiveSHA256: String(repeating: "2", count: 64),
            archiveFilename: "engine.zip",
            archiveBytes: UInt64(engineData.count),
            sourceProvenancePath: sourceURL.path,
            sourceProvenanceSHA256: sourceProvenanceSHA256 ?? sourceHash,
            pinnedManifestPath: pinnedURL.path,
            pinnedManifestSHA256: pinnedManifestSHA256 ?? pinnedHash,
            buildProvenancePath: archiveRoot.appendingPathComponent("provenance/build-provenance.json").path,
            buildProvenanceSchema: "meomeoplayer.android-engine-build-provenance.v1",
            target: "darwin_aarch64",
            configuration: "release",
            sdkBinaryCopy: false,
            customGuestBuilt: false,
            gameCompatibility: false,
            playStore: false,
            playIntegrity: playIntegrity,
            claims: claims
        )
    }

    func writeReceipt(_ receipt: AndroidEngineReceipt) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(receipt).write(to: receiptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receiptURL.path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
