import CryptoKit
import XCTest
import EmulatorCore
@testable import EmulatorPlatform

final class ManagedGuestUpgradeAdoptionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("managed-guest-upgrade-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testReceiptRequiresFullContentHashAndStoppedSource() throws {
        let receipt = try writeReceipt(contentHashMode: "control-files-and-metadata")
        XCTAssertThrowsError(try ManagedGuestUpgradeValidationReceipt.load(from: receipt)) { error in
            guard case ManagedGuestUpgradeAdoptionError.invalidReceipt(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("content-hashed"))
        }
    }

    func testReceiptRejectsMetadataOnlyUserdataProof() throws {
        let receipt = try writeReceipt(userDataContentHashMode: "metadata-only")
        XCTAssertThrowsError(try ManagedGuestUpgradeValidationReceipt.load(from: receipt)) { error in
            guard case ManagedGuestUpgradeAdoptionError.invalidReceipt(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("userdata proof"))
        }
    }

    func testReceiptRejectsExternalBackingReference() throws {
        let receipt = try writeReceipt(externalBacking: true)
        XCTAssertThrowsError(try ManagedGuestUpgradeValidationReceipt.load(from: receipt)) { error in
            guard case ManagedGuestUpgradeAdoptionError.qcowChainInvalid(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("external"))
        }
    }

    func testReceiptBindsPathsAndCandidateManifest() throws {
        let receiptURL = try writeReceipt()
        let receipt = try ManagedGuestUpgradeValidationReceipt.load(from: receiptURL)
        XCTAssertEqual(receipt.sourceInstanceURL.path, root.appendingPathComponent("backup").path)
        XCTAssertEqual(receipt.currentSystemURL.path, root.appendingPathComponent("base.meomeosystem").path)
        XCTAssertEqual(receipt.candidateSystemURL.path, root.appendingPathComponent("candidate.meomeosystem").path)
        XCTAssertEqual(receipt.candidateManifestSHA256, String(repeating: "b", count: 64))
        XCTAssertTrue(receipt.candidateBootPassed)
        XCTAssertTrue(receipt.candidateUserDataWasNotCopied)
        let receiptBytes = try Data(contentsOf: receiptURL)
        let receiptDigest = SHA256.hash(data: receiptBytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(receipt.receiptSHA256, receiptDigest)
        XCTAssertEqual(receipt.sourceBackingChains.chains.first?.entries.first?.backingRelativePath, "userdata-qemu.img")
    }

    func testReceiptRejectsMissingTypedOfflineProcessReferences() throws {
        let receipt = try writeReceipt(omitProcessReferences: true)
        XCTAssertThrowsError(try ManagedGuestUpgradeValidationReceipt.load(from: receipt)) { error in
            guard case ManagedGuestUpgradeAdoptionError.invalidReceipt(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("process_references"))
        }
    }

    func testReceiptRequiresHomeRootAndGoogleSignerSet() throws {
        let receipt = try writeReceipt(omitHomeSigner: true)
        XCTAssertThrowsError(try ManagedGuestUpgradeValidationReceipt.load(from: receipt)) { error in
            guard case ManagedGuestUpgradeAdoptionError.compatibilityProofFailed(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Home"))
        }
    }

    func testReceiptRequiresExactUserdataAndBackingFileSet() throws {
        let receipt = try writeReceipt(omitUserdataOverlay: true)
        XCTAssertThrowsError(try ManagedGuestUpgradeValidationReceipt.load(from: receipt)) { error in
            guard case ManagedGuestUpgradeAdoptionError.qcowChainInvalid(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("exactly cover"))
        }
    }

    func testReceiptAcceptsUpdatedRuntimeStoreSignerDistinctFromBakedBundle() throws {
        let receiptURL = try writeReceipt(updatedStoreCertificate: true)
        let receipt = try ManagedGuestUpgradeValidationReceipt.load(from: receiptURL)
        XCTAssertEqual(
            receipt.baselineRuntime.packages["com.android.vending"]?.baseCertificateSHA256,
            String(repeating: "d", count: 64)
        )
        XCTAssertEqual(receipt.compatibility.gmsSHA256, String(repeating: "a", count: 64))
    }

    func testReceiptAcceptsAuditContinuityRecordsWithoutBasePath() throws {
        let receiptURL = try writeReceipt(omitContinuityBasePath: true)
        let receipt = try ManagedGuestUpgradeValidationReceipt.load(from: receiptURL)
        XCTAssertEqual(
            receipt.baselineRuntime.packages["com.android.vending"]?.basePath,
            "/data/app/example/base.apk"
        )
    }

    func testFullTreeDigestChangesWhenBackupChanges() throws {
        let backup = root.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let state = backup.appendingPathComponent("avd-home/state.txt")
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("before".utf8).write(to: state)
        let before = try ManagedGuestUpgradeAdoptionBackend.fullTreeDigest(of: backup)
        try Data("after".utf8).write(to: state)
        let after = try ManagedGuestUpgradeAdoptionBackend.fullTreeDigest(of: backup)
        XCTAssertNotEqual(before, after)
    }

    func testSourceTreeVerificationAcceptsSeparateOfflineBackupAndRejectsMutation() throws {
        let canonical = root.appendingPathComponent("canonical-source", isDirectory: true)
        let backup = root.appendingPathComponent("offline-backup", isDirectory: true)
        let avdRelativePath = "avd-home/orbit.avd"
        let canonicalAVD = canonical.appendingPathComponent(avdRelativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: canonicalAVD, withIntermediateDirectories: true)
        let overlay = canonicalAVD.appendingPathComponent("userdata-qemu.img.qcow2")
        let backing = canonicalAVD.appendingPathComponent("userdata-qemu.img")
        try Data("overlay-state".utf8).write(to: overlay)
        try Data("backing-state".utf8).write(to: backing)
        try FileManager.default.copyItem(at: canonical, to: backup)

        let receiptURL = try writeReceipt()
        var report = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL), options: []) as? [String: Any]
        )
        let treeEntries = try ManagedGuestUpgradeAdoptionBackend.treeEntries(of: canonical)
        let entryObjects: [[String: Any]] = treeEntries.map { entry in
            var object: [String: Any] = ["path": entry.path, "kind": entry.kind]
            if let size = entry.size { object["size"] = size }
            if let blocks = entry.blocks { object["blocks"] = blocks }
            if let sha256 = entry.sha256 { object["sha256"] = sha256 }
            if let target = entry.target { object["target"] = target }
            return object
        }
        let sourceTreeDigest = try ManagedGuestUpgradeAdoptionBackend.fullTreeDigest(of: canonical)
        let overlaySHA256 = try ManagedGuestUpgradeAdoptionBackend.sha256File(overlay)
        let backingSHA256 = try ManagedGuestUpgradeAdoptionBackend.sha256File(backing)

        var request = try XCTUnwrap(report["request"] as? [String: Any])
        request["instance"] = canonical.path
        report["request"] = request

        var sourceReceipts = try XCTUnwrap(report["source_receipts_before"] as? [String: Any])
        var instanceReceipt = try XCTUnwrap(sourceReceipts["instance"] as? [String: Any])
        var tree = try XCTUnwrap(instanceReceipt["tree"] as? [String: Any])
        tree["root"] = canonical.path
        tree["entry_count"] = entryObjects.count
        tree["content_hash_mode"] = "all"
        tree["entries_sha256"] = sourceTreeDigest
        tree["entries"] = entryObjects
        instanceReceipt["tree"] = tree
        sourceReceipts["instance"] = instanceReceipt
        report["source_receipts_before"] = sourceReceipts

        var userData = try XCTUnwrap(report["source_userdata_receipt_before"] as? [String: Any])
        userData["avd"] = canonicalAVD.path
        userData["content_hash_mode"] = "all"
        userData["files"] = [
            ["relative_path": overlay.lastPathComponent, "sha256": overlaySHA256],
            ["relative_path": backing.lastPathComponent, "sha256": backingSHA256]
        ]
        report["source_userdata_receipt_before"] = userData

        let chain = [
            [
                "path": overlay.path,
                "format": "qcow2",
                "backing_relative_path": backing.lastPathComponent,
                "backing_path": backing.path,
                "backing_filename_is_absolute": false,
                "backing_external": false,
                "backing_format": "qcow2"
            ],
            [
                "path": backing.path,
                "format": "qcow2",
                "backing_path": NSNull(),
                "backing_filename_is_absolute": false
            ]
        ] as [[String: Any]]
        var primaryBacking = try XCTUnwrap(report["source_backing_chain_before"] as? [String: Any])
        primaryBacking["avd"] = canonicalAVD.path
        primaryBacking["images"] = [["image": overlay.path, "chain": chain]]
        report["source_backing_chain_before"] = primaryBacking
        var auxiliaryBacking = try XCTUnwrap(report["source_auxiliary_backing_chain_before"] as? [String: Any])
        auxiliaryBacking["avd"] = canonicalAVD.path
        report["source_auxiliary_backing_chain_before"] = auxiliaryBacking

        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: receiptURL)
        let receipt = try ManagedGuestUpgradeValidationReceipt.load(from: receiptURL)
        XCTAssertEqual(receipt.sourceInstanceURL.standardizedFileURL.path, canonical.standardizedFileURL.path)
        XCTAssertNotEqual(receipt.sourceInstanceURL.standardizedFileURL.path, backup.standardizedFileURL.path)
        XCTAssertNoThrow(try ManagedGuestUpgradeAdoptionBackend.verifySourceTree(receipt, at: backup))

        try Data("changed-state".utf8).write(to: backup.appendingPathComponent(avdRelativePath, isDirectory: true).appendingPathComponent(overlay.lastPathComponent))
        XCTAssertThrowsError(try ManagedGuestUpgradeAdoptionBackend.verifySourceTree(receipt, at: backup)) { error in
            guard case ManagedGuestUpgradeAdoptionError.sourceChanged = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testFullTreeDigestUsesPythonCompatibleUnescapedPathSeparators() throws {
        let backup = root.appendingPathComponent("backup", isDirectory: true)
        let state = backup.appendingPathComponent("avd-home/nested/state.txt")
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("before".utf8).write(to: state)

        let entries = try ManagedGuestUpgradeAdoptionBackend.treeEntries(of: backup)
        let entry = try XCTUnwrap(entries.first)
        let blocks = try XCTUnwrap(entry.blocks)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entry.path, "avd-home/nested/state.txt")
        XCTAssertEqual(entry.kind, "regular")
        XCTAssertEqual(entry.size, 6)
        XCTAssertEqual(entry.sha256, "6db7d803e74f1ffa7d8f5adc0bf95b3e15bf4c8373fffadf546227cc6c6742cb")

        // This is the Python helper's compact, sorted-key representation.  Do
        // not derive it through Swift's JSONEncoder: the regression must catch
        // JSONEncoder's default slash escaping.  APFS block allocation can
        // vary, so only that observed numeric field is interpolated.
        let canonical = Data(
            "[{\"blocks\":\(blocks),\"kind\":\"regular\",\"path\":\"avd-home/nested/state.txt\",\"sha256\":\"6db7d803e74f1ffa7d8f5adc0bf95b3e15bf4c8373fffadf546227cc6c6742cb\",\"size\":6}]".utf8
        )
        let expected = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        let digest = try ManagedGuestUpgradeAdoptionBackend.fullTreeDigest(of: backup)

        XCTAssertEqual(digest, expected)
        XCTAssertNotNil(canonical.range(of: Data(#""path":"avd-home/nested/state.txt""#.utf8)))
        XCTAssertNil(canonical.range(of: Data(#"\/"#.utf8)))
    }

    func testStagedTransactionPersistsTheExternalInstallBinding() throws {
        let instanceID = UUID()
        let transaction = ManagedGuestUpgradeStagedTransaction(
            transactionID: UUID(),
            instanceID: instanceID,
            receiptURL: root.appendingPathComponent("validation.json"),
            receiptSHA256: String(repeating: "d", count: 64),
            sourceBackupURL: root.appendingPathComponent("backup", isDirectory: true),
            canonicalInstanceURL: root.appendingPathComponent("instance", isDirectory: true),
            preinstallBaseSystemURL: root.appendingPathComponent("Systems/MeoMeoAndroid.meomeosystem", isDirectory: true),
            candidateSourceSystemURL: root.appendingPathComponent("incoming/candidate.meomeosystem", isDirectory: true),
            installedCandidateSystemURL: root.appendingPathComponent("Systems/MeoMeoAndroid.meomeosystem", isDirectory: true),
            stagedInstanceURL: root.appendingPathComponent("transactions/staged", isDirectory: true),
            rollbackInstanceURL: root.appendingPathComponent("transactions/rollback", isDirectory: true),
            journalURL: root.appendingPathComponent("transactions/journal.json"),
            sourceTreeDigest: String(repeating: "a", count: 64),
            baseManifestSHA256: String(repeating: "b", count: 64),
            candidateManifestSHA256: String(repeating: "c", count: 64)
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(transaction)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: encoded, options: []) as? [String: Any]
        )
        XCTAssertEqual(object["schema"] as? String, ManagedGuestUpgradeStagedTransaction.schema)
        XCTAssertEqual(object["instance_id"] as? String, instanceID.uuidString)
        XCTAssertEqual(object["receipt_sha256"] as? String, transaction.receiptSHA256)
        XCTAssertEqual(
            object["candidate_source_system_url"] as? String,
            transaction.candidateSourceSystemURL.absoluteString
        )
        XCTAssertEqual(
            object["installed_candidate_system_url"] as? String,
            transaction.installedCandidateSystemURL.absoluteString
        )

        let restored = try JSONDecoder().decode(ManagedGuestUpgradeStagedTransaction.self, from: encoded)
        XCTAssertEqual(restored, transaction)
        XCTAssertEqual(restored.preinstallBaseSystemURL, restored.installedCandidateSystemURL)
        XCTAssertNotEqual(restored.candidateSourceSystemURL, restored.installedCandidateSystemURL)
    }

    func testStagedTransactionRejectsUnknownDescriptorSchema() throws {
        let object: [String: Any] = [
            "schema": "meomeoplayer.managed-guest-upgrade-transaction.v0"
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        XCTAssertThrowsError(try JSONDecoder().decode(ManagedGuestUpgradeStagedTransaction.self, from: data))
    }

    func testPublishedHardwareConfigurationBindsFinalAVDAndPackagePaths() throws {
        let instance = root.appendingPathComponent("instance", isDirectory: true)
        let avd = instance.appendingPathComponent("avd-home/orbit.avd", isDirectory: true)
        let package = root.appendingPathComponent("candidate.meomeosystem", isDirectory: true)
        let image = package.appendingPathComponent("system-images/android-36/meomeo/arm64-v8a", isDirectory: true)
        try FileManager.default.createDirectory(at: avd, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        for file in [
            avd.appendingPathComponent("userdata-qemu.img"),
            avd.appendingPathComponent("cache.img"),
            avd.appendingPathComponent("encryptionkey.img"),
            image.appendingPathComponent("kernel-ranchu"),
            image.appendingPathComponent("ramdisk.img"),
            image.appendingPathComponent("system.img"),
            image.appendingPathComponent("vendor.img")
        ] {
            try Data().write(to: file)
        }
        let hardware = """
        disk.dataPartition.path = \(avd.appendingPathComponent("userdata-qemu.img").path)
        disk.cachePartition.path = \(avd.appendingPathComponent("cache.img").path)
        disk.encryptionKeyPartition.path = \(avd.appendingPathComponent("encryptionkey.img").path)
        android.sdk.root = \(package.path)
        android.avd.home = \(avd.deletingLastPathComponent().path)
        kernel.path = \(image.appendingPathComponent("kernel-ranchu").path)
        disk.ramdisk.path = \(image.appendingPathComponent("ramdisk.img").path)
        disk.systemPartition.initPath = \(image.appendingPathComponent("system.img").path)
        disk.vendorPartition.initPath = \(image.appendingPathComponent("vendor.img").path)
        """
        try hardware.write(to: avd.appendingPathComponent("hardware-qemu.ini"), atomically: true, encoding: .utf8)
        let provenance = ManagedAndroidProvenance(path: "guest.json", sha256: String(repeating: "a", count: 64))
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "2026.10.17",
            guestSourceProvenance: provenance,
            hostSourceProvenance: provenance,
            files: []
        )
        let candidate = VerifiedManagedAndroidSystem(
            releaseID: manifest.releaseID,
            sdk: SDKInstallation(root: package, emulator: package.appendingPathComponent("emulator"), adb: package.appendingPathComponent("adb")),
            image: AndroidSystemImage(package: ManagedAndroidSystem.packageID, apiLevel: 36, variant: "userdebug", abi: "arm64-v8a", directory: image),
            root: package,
            engineSHA256: String(repeating: "b", count: 64),
            manifestSHA256: String(repeating: "c", count: 64),
            manifest: manifest
        )
        XCTAssertNoThrow(try ManagedGuestUpgradeAdoptionBackend.validatePublishedHardwareConfiguration(instance: instance, candidate: candidate))
        try hardware.replacingOccurrences(of: package.path, with: root.appendingPathComponent("stale-candidate.meomeosystem").path)
            .write(to: avd.appendingPathComponent("hardware-qemu.ini"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ManagedGuestUpgradeAdoptionBackend.validatePublishedHardwareConfiguration(instance: instance, candidate: candidate)) { error in
            guard case ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testValidatedCandidateQEMUIsPackageBoundAndRejectsInventoryDrift() throws {
        let package = root.appendingPathComponent("candidate.meomeosystem", isDirectory: true)
        let emulatorDirectory = package.appendingPathComponent("emulator", isDirectory: true)
        try FileManager.default.createDirectory(at: emulatorDirectory, withIntermediateDirectories: true)
        let emulator = emulatorDirectory.appendingPathComponent("emulator")
        let qemu = emulatorDirectory.appendingPathComponent("qemu-img")
        try Data("emulator".utf8).write(to: emulator)
        try Data("candidate-qemu".utf8).write(to: qemu)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: emulator.path)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: qemu.path)
        let qemuSHA256 = try ManagedGuestUpgradeAdoptionBackend.sha256File(qemu)
        let provenance = ManagedAndroidProvenance(path: "guest.json", sha256: String(repeating: "a", count: 64))
        let manifest = ManagedAndroidSystemManifest(
            releaseID: "2026.10.17",
            guestSourceProvenance: provenance,
            hostSourceProvenance: provenance,
            files: [ManagedAndroidSystemFile(
                path: "emulator/qemu-img",
                size: UInt64((try Data(contentsOf: qemu)).count),
                sha256: qemuSHA256
            )]
        )
        let candidate = VerifiedManagedAndroidSystem(
            releaseID: manifest.releaseID,
            sdk: SDKInstallation(root: package, emulator: emulator, adb: package.appendingPathComponent("platform-tools/adb")),
            image: AndroidSystemImage(
                package: ManagedAndroidSystem.packageID,
                apiLevel: 36,
                variant: "meomeo",
                abi: "arm64-v8a",
                directory: package.appendingPathComponent("system-images/android-36/meomeo/arm64-v8a", isDirectory: true)
            ),
            root: package,
            engineSHA256: qemuSHA256,
            manifestSHA256: String(repeating: "b", count: 64),
            manifest: manifest
        )

        XCTAssertEqual(
            try ManagedGuestUpgradeAdoptionBackend.validatedQEMUImageURL(for: candidate).path,
            qemu.standardizedFileURL.path
        )
        let unrelatedHostQEMU = root.appendingPathComponent("host-qemu-img")
        try Data("host-qemu".utf8).write(to: unrelatedHostQEMU)
        let externallyBoundCandidate = VerifiedManagedAndroidSystem(
            releaseID: candidate.releaseID,
            sdk: SDKInstallation(
                root: package,
                emulator: unrelatedHostQEMU,
                adb: package.appendingPathComponent("platform-tools/adb")
            ),
            image: candidate.image,
            root: candidate.root,
            engineSHA256: candidate.engineSHA256,
            manifestSHA256: candidate.manifestSHA256,
            manifest: candidate.manifest
        )
        XCTAssertThrowsError(
            try ManagedGuestUpgradeAdoptionBackend.validatedQEMUImageURL(for: externallyBoundCandidate)
        ) { error in
            guard case ManagedGuestUpgradeAdoptionError.qcowChainInvalid(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("not bound"))
        }
        XCTAssertNotEqual(
            try ManagedGuestUpgradeAdoptionBackend.validatedQEMUImageURL(for: candidate).path,
            unrelatedHostQEMU.path
        )

        try Data("changed-qemu".utf8).write(to: qemu)
        XCTAssertThrowsError(try ManagedGuestUpgradeAdoptionBackend.validatedQEMUImageURL(for: candidate)) { error in
            guard case ManagedGuestUpgradeAdoptionError.qcowChainInvalid(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("hash"))
        }
    }

    func testPrivateTransactionJournalRequiresExactRegularPath() throws {
        let transactionRoot = root.appendingPathComponent("transaction", isDirectory: true)
        try FileManager.default.createDirectory(at: transactionRoot, withIntermediateDirectories: true)
        let journal = transactionRoot.appendingPathComponent("rollback-journal.json")
        try Data("journal".utf8).write(to: journal)

        XCTAssertEqual(
            try ManagedGuestUpgradeAdoptionBackend.validatePrivateTransactionJournalPath(
                journal,
                transactionRoot: transactionRoot
            ).path,
            journal.standardizedFileURL.path
        )

        let alias = transactionRoot.appendingPathComponent("journal-alias.json")
        try Data("journal".utf8).write(to: alias)
        XCTAssertThrowsError(
            try ManagedGuestUpgradeAdoptionBackend.validatePrivateTransactionJournalPath(
                alias,
                transactionRoot: transactionRoot
            )
        ) { error in
            guard case ManagedGuestUpgradeAdoptionError.invalidTransaction = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: alias)
        XCTAssertThrowsError(
            try ManagedGuestUpgradeAdoptionBackend.validatePrivateTransactionJournalPath(
                journal,
                transactionRoot: transactionRoot
            )
        ) { error in
            guard case ManagedGuestUpgradeAdoptionError.invalidTransaction = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    @MainActor
    func testRecoveryRestoresCanonicalWhenCrashHappenedBetweenInstanceMoves() throws {
        let runtimeBase = root.appendingPathComponent("MeoMeoPlayer/Runtime", isDirectory: true)
        let instance = DeviceInstance()
        let transactionID = UUID()
        let transactionRoot = runtimeBase
            .appendingPathComponent("guest-upgrade/transactions", isDirectory: true)
            .appendingPathComponent(transactionID.uuidString, isDirectory: true)
        let canonical = runtimeBase.appendingPathComponent("instances/\(instance.id.uuidString)", isDirectory: true)
        let staged = transactionRoot.appendingPathComponent("staged-instance", isDirectory: true)
        let rollback = transactionRoot.appendingPathComponent("rollback-instance", isDirectory: true)
        let journalURL = transactionRoot.appendingPathComponent("rollback-journal.json")
        let canonicalSystem = root.appendingPathComponent("MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rollback, withIntermediateDirectories: true)
        let receiptURL = root.appendingPathComponent("receipt.json")
        let receiptSHA = String(repeating: "d", count: 64)
        let journal = ManagedGuestUpgradeRollbackJournal(
            transactionID: transactionID,
            instanceID: instance.id,
            state: "publishing",
            sourceBackupURL: root.appendingPathComponent("backup", isDirectory: true),
            canonicalInstanceURL: canonical,
            preinstallBaseSystemURL: canonicalSystem,
            candidateSourceSystemURL: root.appendingPathComponent("candidate.meomeosystem", isDirectory: true),
            installedCandidateSystemURL: canonicalSystem,
            stagedInstanceURL: staged,
            rollbackInstanceURL: rollback,
            receiptURL: receiptURL,
            receiptSHA256: receiptSHA,
            sourceTreeDigest: String(repeating: "a", count: 64),
            candidateManifestSHA256: String(repeating: "b", count: 64)
        )
        try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)
        let transaction = ManagedGuestUpgradeStagedTransaction(
            transactionID: transactionID,
            instanceID: instance.id,
            receiptURL: receiptURL,
            receiptSHA256: receiptSHA,
            sourceBackupURL: journal.sourceBackupURL,
            canonicalInstanceURL: canonical,
            preinstallBaseSystemURL: canonicalSystem,
            candidateSourceSystemURL: journal.candidateSourceSystemURL,
            installedCandidateSystemURL: canonicalSystem,
            stagedInstanceURL: staged,
            rollbackInstanceURL: rollback,
            journalURL: journalURL,
            sourceTreeDigest: journal.sourceTreeDigest,
            baseManifestSHA256: String(repeating: "c", count: 64),
            candidateManifestSHA256: journal.candidateManifestSHA256
        )
        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        XCTAssertEqual(runtime.unresolvedManagedGuestUpgradeTransactions.count, 1)
        let recovered = try runtime.recoverManagedGuestUpgrade(instance: instance, transaction: transaction)
        XCTAssertEqual(recovered.status, "rolled_back")
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonical.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollback.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertTrue(runtime.unresolvedManagedGuestUpgradeTransactions.isEmpty)
    }

    @MainActor
    func testRecoveryRestoresOldInstanceAfterFailedPublishedCandidateWasRetained() throws {
        let runtimeBase = root.appendingPathComponent("MeoMeoPlayer/Runtime", isDirectory: true)
        let instance = DeviceInstance()
        let transactionID = UUID()
        let transactionRoot = runtimeBase
            .appendingPathComponent("guest-upgrade/transactions", isDirectory: true)
            .appendingPathComponent(transactionID.uuidString, isDirectory: true)
        let canonical = runtimeBase.appendingPathComponent("instances/\(instance.id.uuidString)", isDirectory: true)
        let staged = transactionRoot.appendingPathComponent("staged-instance", isDirectory: true)
        let rollback = transactionRoot.appendingPathComponent("rollback-instance", isDirectory: true)
        let failed = transactionRoot.appendingPathComponent("failed-published-instance", isDirectory: true)
        let journalURL = transactionRoot.appendingPathComponent("rollback-journal.json")
        let canonicalSystem = root.appendingPathComponent("MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem", isDirectory: true)
        let receiptURL = root.appendingPathComponent("receipt.json")
        let receiptSHA = String(repeating: "d", count: 64)
        try FileManager.default.createDirectory(at: rollback, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true)
        try Data("old-canonical".utf8).write(to: rollback.appendingPathComponent("state.txt"))
        try Data("failed-candidate".utf8).write(to: failed.appendingPathComponent("state.txt"))

        let journal = ManagedGuestUpgradeRollbackJournal(
            transactionID: transactionID,
            instanceID: instance.id,
            state: "published",
            sourceBackupURL: root.appendingPathComponent("backup", isDirectory: true),
            canonicalInstanceURL: canonical,
            preinstallBaseSystemURL: canonicalSystem,
            candidateSourceSystemURL: root.appendingPathComponent("candidate.meomeosystem", isDirectory: true),
            installedCandidateSystemURL: canonicalSystem,
            stagedInstanceURL: staged,
            rollbackInstanceURL: rollback,
            receiptURL: receiptURL,
            receiptSHA256: receiptSHA,
            sourceTreeDigest: String(repeating: "a", count: 64),
            candidateManifestSHA256: String(repeating: "b", count: 64)
        )
        try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)
        let transaction = ManagedGuestUpgradeStagedTransaction(
            transactionID: transactionID,
            instanceID: instance.id,
            receiptURL: receiptURL,
            receiptSHA256: receiptSHA,
            sourceBackupURL: journal.sourceBackupURL,
            canonicalInstanceURL: canonical,
            preinstallBaseSystemURL: canonicalSystem,
            candidateSourceSystemURL: journal.candidateSourceSystemURL,
            installedCandidateSystemURL: canonicalSystem,
            stagedInstanceURL: staged,
            rollbackInstanceURL: rollback,
            journalURL: journalURL,
            sourceTreeDigest: journal.sourceTreeDigest,
            baseManifestSHA256: String(repeating: "c", count: 64),
            candidateManifestSHA256: journal.candidateManifestSHA256
        )

        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let recovered = try runtime.recoverManagedGuestUpgrade(instance: instance, transaction: transaction)

        XCTAssertEqual(recovered.status, "rolled_back")
        XCTAssertEqual(try String(contentsOf: canonical.appendingPathComponent("state.txt"), encoding: .utf8), "old-canonical")
        XCTAssertEqual(try String(contentsOf: failed.appendingPathComponent("state.txt"), encoding: .utf8), "failed-candidate")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollback.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    @MainActor
    func testRecoveryMarksPreFirstMoveLayoutStagedWithoutMovingEitherInstance() throws {
        let runtimeBase = root.appendingPathComponent("MeoMeoPlayer/Runtime", isDirectory: true)
        let instance = DeviceInstance()
        let transactionID = UUID()
        let transactionRoot = runtimeBase
            .appendingPathComponent("guest-upgrade/transactions", isDirectory: true)
            .appendingPathComponent(transactionID.uuidString, isDirectory: true)
        let canonical = runtimeBase.appendingPathComponent("instances/\(instance.id.uuidString)", isDirectory: true)
        let staged = transactionRoot.appendingPathComponent("staged-instance", isDirectory: true)
        let rollback = transactionRoot.appendingPathComponent("rollback-instance", isDirectory: true)
        let journalURL = transactionRoot.appendingPathComponent("rollback-journal.json")
        let canonicalSystem = root.appendingPathComponent("MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem", isDirectory: true)
        let receiptURL = root.appendingPathComponent("receipt.json")
        let receiptSHA = String(repeating: "d", count: 64)
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("canonical-before-first-move".utf8).write(to: canonical.appendingPathComponent("state.txt"))
        try Data("staged-candidate".utf8).write(to: staged.appendingPathComponent("state.txt"))
        let journal = ManagedGuestUpgradeRollbackJournal(
            transactionID: transactionID,
            instanceID: instance.id,
            state: "publishing",
            sourceBackupURL: root.appendingPathComponent("backup", isDirectory: true),
            canonicalInstanceURL: canonical,
            preinstallBaseSystemURL: canonicalSystem,
            candidateSourceSystemURL: root.appendingPathComponent("candidate.meomeosystem", isDirectory: true),
            installedCandidateSystemURL: canonicalSystem,
            stagedInstanceURL: staged,
            rollbackInstanceURL: rollback,
            receiptURL: receiptURL,
            receiptSHA256: receiptSHA,
            sourceTreeDigest: String(repeating: "a", count: 64),
            candidateManifestSHA256: String(repeating: "b", count: 64)
        )
        try ManagedGuestUpgradeAdoptionBackend.writeJSON(journal, to: journalURL)
        let transaction = ManagedGuestUpgradeStagedTransaction(
            transactionID: transactionID,
            instanceID: instance.id,
            receiptURL: receiptURL,
            receiptSHA256: receiptSHA,
            sourceBackupURL: journal.sourceBackupURL,
            canonicalInstanceURL: canonical,
            preinstallBaseSystemURL: canonicalSystem,
            candidateSourceSystemURL: journal.candidateSourceSystemURL,
            installedCandidateSystemURL: canonicalSystem,
            stagedInstanceURL: staged,
            rollbackInstanceURL: rollback,
            journalURL: journalURL,
            sourceTreeDigest: journal.sourceTreeDigest,
            baseManifestSHA256: String(repeating: "c", count: 64),
            candidateManifestSHA256: journal.candidateManifestSHA256
        )

        let runtime = AndroidRuntime(baseDirectory: runtimeBase)
        let recovered = try runtime.recoverManagedGuestUpgrade(instance: instance, transaction: transaction)

        XCTAssertEqual(recovered.status, "staged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonical.appendingPathComponent("state.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.appendingPathComponent("state.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollback.path))
        let canonicalState = try String(contentsOf: canonical.appendingPathComponent("state.txt"), encoding: .utf8)
        let stagedState = try String(contentsOf: staged.appendingPathComponent("state.txt"), encoding: .utf8)
        XCTAssertEqual(canonicalState, "canonical-before-first-move")
        XCTAssertEqual(stagedState, "staged-candidate")
        let persisted = try JSONDecoder().decode(ManagedGuestUpgradeRollbackJournal.self, from: Data(contentsOf: journalURL))
        XCTAssertEqual(persisted.state, "staged")
        XCTAssertTrue(runtime.unresolvedManagedGuestUpgradeTransactions.isEmpty)
    }

    func testPackageRollbackPathIsPrivateAndRejectsSymlinks() throws {
        let transactionID = UUID()
        let transactionRoot = root.appendingPathComponent("transactions/\(transactionID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: transactionRoot, withIntermediateDirectories: true)
        let expected = transactionRoot.appendingPathComponent(
            "failed-candidate-\(transactionID.uuidString).meomeosystem",
            isDirectory: true
        )
        XCTAssertEqual(
            try ManagedGuestUpgradeAdoptionBackend.validatePrivatePackageRollbackPath(
                expected,
                transactionRoot: transactionRoot,
                transactionID: transactionID
            ),
            expected.standardizedFileURL
        )

        let escaped = root.appendingPathComponent("escaped.meomeosystem", isDirectory: true)
        XCTAssertThrowsError(
            try ManagedGuestUpgradeAdoptionBackend.validatePrivatePackageRollbackPath(
                escaped,
                transactionRoot: transactionRoot,
                transactionID: transactionID
            )
        )

        try FileManager.default.createSymbolicLink(at: expected, withDestinationURL: escaped)
        XCTAssertThrowsError(
            try ManagedGuestUpgradeAdoptionBackend.validatePrivatePackageRollbackPath(
                expected,
                transactionRoot: transactionRoot,
                transactionID: transactionID
            )
        ) { error in
            guard case ManagedGuestUpgradeAdoptionError.invalidTransaction(let message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("private transaction"))
        }
    }

    private func writeReceipt(
        contentHashMode: String = "all",
        externalBacking: Bool = false,
        userDataContentHashMode: String = "all",
        updatedStoreCertificate: Bool = false,
        omitContinuityBasePath: Bool = false,
        omitProcessReferences: Bool = false,
        omitHomeSigner: Bool = false,
        omitUserdataOverlay: Bool = false
    ) throws -> URL {
        let backup = root.appendingPathComponent("backup", isDirectory: true)
        let base = root.appendingPathComponent("base.meomeosystem", isDirectory: true)
        let candidate = root.appendingPathComponent("candidate.meomeosystem", isDirectory: true)
        let avd = backup.appendingPathComponent("avd-home/orbit.avd", isDirectory: true)
        for directory in [backup, base, candidate, avd] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let digest = String(repeating: "a", count: 64)
        let storeCertificate = updatedStoreCertificate ? String(repeating: "d", count: 64) : digest
        let treeEntry: [String: Any] = [
            "path": "avd-home/state.txt", "kind": "regular", "size": 6,
            "blocks": 8, "sha256": digest
        ]
        let baselinePackages: [String: Any] = [
            "com.android.vending": baselinePackage(digest: digest, version: 85354840, certificate: storeCertificate),
            "com.google.android.gms": baselinePackage(digest: digest, version: 264032035),
            "com.google.android.gsf": baselinePackage(digest: digest, version: 36)
        ]
        let baseline = root.appendingPathComponent("baseline.json")
        let baselineBytes = Data("baseline evidence fixture".utf8)
        try baselineBytes.write(to: baseline)
        let baselineDigest = SHA256.hash(data: baselineBytes).map { String(format: "%02x", $0) }.joined()
        let continuityPackages: [String: Any] = baselinePackages.mapValues { value in
            var result = value as! [String: Any]
            result["package"] = result["package"]
            result["passed"] = true
            if omitContinuityBasePath {
                result.removeValue(forKey: "base_path")
            }
            return result
        }
        var offlineInstance: [String: Any] = ["checked": true]
        if !omitProcessReferences {
            offlineInstance["process_references"] = []
        }
        var signerExpected: [String: Any] = [
            "dev.meomeoplayer.home": digest,
            "dev.meomeoplayer.root": digest,
            "com.android.vending": storeCertificate,
            "com.google.android.gms": digest,
            "com.google.android.gsf": digest
        ]
        var signerActual = signerExpected
        if omitHomeSigner {
            signerExpected.removeValue(forKey: "dev.meomeoplayer.home")
            signerActual.removeValue(forKey: "dev.meomeoplayer.home")
        }
        let report: [String: Any] = [
            "schema": ManagedGuestUpgradeValidationReceipt.schema,
            "status": "passed",
            "request": [
                "instance": backup.path,
                "base_system": base.path,
                "candidate_system": candidate.path,
                "baseline_runtime_evidence": baseline.path
            ],
            "policy": [
                "installed": false, "production_cutover": false,
                "canonical_mutation_forbidden": true,
                "candidate_userdata_copy_forbidden": true,
                "source_userdata_mutation_forbidden": true,
                "userdata_backing_external_ref_forbidden": true,
                "runtime_baseline_continuity_required": true
            ],
            "offline_instance": offlineInstance,
            "source_receipts_before": [
                "instance": [
                    "tree": [
                        "root": backup.path, "entry_count": 1,
                        "content_hash_mode": contentHashMode,
                        "entries_sha256": digest, "entries": [treeEntry]
                    ]
                ]
            ],
            "staged_guest": [
                "base_manifest_sha256": digest,
                "candidate_manifest_sha256": String(repeating: "b", count: 64),
                "candidate_userdata_copy_forbidden": true,
                "skipped_candidate_paths": ["system-images/android-36/meomeo/arm64-v8a/userdata.img"],
                "candidate_vendor_sha256": digest,
                "staged_vendor_sha256": digest,
                "staged_userdata_sha256": digest,
                "staged_userdata_source": "protected-host-seed-only"
            ],
            "offline": [
                "family": [
                    "product": "MeoMeoPlayer", "product_id": "meomeo_arm64",
                    "variant": "userdebug", "abi": "arm64-v8a", "api_level": 36
                ],
                "source": [
                    "source_tag": "android-16.0.0_r1",
                    "manifest_commit": "1111111111111111111111111111111111111111",
                    "goldfish_commit": "2222222222222222222222222222222222222222"
                ],
                "kernel_sha256": digest, "ramdisk_sha256": digest,
                "vendor": [
                    "base_sha256": digest, "candidate_sha256": digest, "same": true
                ],
                "userdata": [
                    "base_sha256": digest,
                    "candidate_sha256": String(repeating: "c", count: 64),
                    "policy": "candidate-present-but-never-copied",
                    "candidate_copy_forbidden": true
                ],
                "gms": [
                    "bundle_source_sha256": digest, "base_guest_sha256": digest,
                    "candidate_guest_sha256": digest,
                    "roles": [
                        "play_store": ["package": "com.android.vending", "apk": "play.apk", "sha256": digest, "signer_cert_sha256": digest],
                        "gms_core": ["package": "com.google.android.gms", "apk": "gms.apk", "sha256": digest, "signer_cert_sha256": digest],
                        "gsf": ["package": "com.google.android.gsf", "apk": "gsf.apk", "sha256": digest, "signer_cert_sha256": digest]
                    ]
                ],
                "root_protocol": [
                    "root": root.path,
                    "version": 1,
                    "source_only": true,
                    "files_sha256": [
                        "protocol/meomeo_root_protocol.h": digest,
                        "rootd/meomeorootd.cpp": digest,
                        "su/meomeo-su.cpp": digest,
                        "root-shell/meomeo-root-shell.cpp": digest
                    ]
                ],
                "protected_host_guest_match": true
            ],
            "runtime": [
                "verdict": ["passed": true],
                "source_userdata_not_copied": true,
                "signer_expected": signerExpected,
                "signers": signerActual,
                "baseline_runtime_continuity": [
                    "schema": "meomeoplayer.runtime-app-baseline.v1",
                    "path": baseline.path,
                    "sha256": baselineDigest,
                    "baseline_boot_id": "2637e04d-29cd-4c98-90a0-9d452dddc1f4",
                    "baseline_serial": "emulator-5554",
                    "packages": continuityPackages,
                    "passed": true
                ]
            ],
            "baseline_runtime_evidence": [
                "schema": "meomeoplayer.runtime-app-baseline.v1",
                "path": baseline.path,
                "sha256": baselineDigest,
                "boot_id": "2637e04d-29cd-4c98-90a0-9d452dddc1f4",
                "serial": "emulator-5554",
                "packages": baselinePackages
            ],
            "source_userdata_receipt_before": [
                "avd": avd.path, "content_hash_mode": userDataContentHashMode,
                "files": omitUserdataOverlay
                    ? [["relative_path": "userdata-qemu.img", "sha256": digest]]
                    : [
                        ["relative_path": "userdata-qemu.img.qcow2", "sha256": digest],
                        ["relative_path": "userdata-qemu.img", "sha256": digest]
                    ]
            ],
            "source_backing_chain_before": [
                "avd": avd.path,
                "images": [[
                    "image": avd.appendingPathComponent("userdata-qemu.img.qcow2").path,
                    "chain": [[
                        "path": avd.appendingPathComponent("userdata-qemu.img.qcow2").path,
                        "format": "qcow2",
                        "backing_relative_path": "userdata-qemu.img",
                        "backing_path": avd.appendingPathComponent("userdata-qemu.img").path,
                        "backing_filename_is_absolute": false,
                        "backing_external": externalBacking,
                        "backing_format": "qcow2"
                    ], [
                        "path": avd.appendingPathComponent("userdata-qemu.img").path,
                        "format": "qcow2",
                        "backing_path": NSNull(),
                        "backing_filename_is_absolute": false
                    ]]
                ]]
            ],
            "source_auxiliary_backing_chain_before": [
                "avd": avd.path,
                "images": [],
                "image_count": 0
            ]
        ]
        let url = root.appendingPathComponent("validation-report.json")
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        try data.write(to: url)
        return url
    }

    private func baselinePackage(digest: String, version: Int, certificate: String? = nil) -> [String: Any] {
        let path = "/data/app/example/base.apk"
        return [
            "version_code": version,
            "paths": [path],
            "apk_sha256": [path: digest],
            "base_path": path,
            "base_certificate_sha256": certificate ?? digest,
            "base_v3_verified": true
        ]
    }
}
