import Foundation
import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

final class AndroidInstanceClonerTests: XCTestCase {
    func testStoppedCloneCopiesPersistentDisksWithIndependentWritesAndFreshHostPaths() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let store = DeviceStore(baseURL: storeBase)
        var source = makeExternalSource(name: "Primary", identity: .generated(preset: .pixel5))
        source.configuration.memoryMB = 6144
        try store.save([source])

        let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
        let originalDisk = Data(repeating: 0x2A, count: 4096)
        try originalDisk.write(to: sourceAVD.appendingPathComponent("userdata-qemu.img"))
        try makeQCOW2(
            at: sourceAVD.appendingPathComponent("userdata-qemu.img.qcow2"),
            backingPath: "userdata-qemu.img"
        )
        try originalDisk.write(to: sourceAVD.appendingPathComponent("encryptionkey.img"))
        try makeQCOW2(
            at: sourceAVD.appendingPathComponent("encryptionkey.img.qcow2"),
            backingPath: "encryptionkey.img"
        )
        try Data("external storage".utf8).write(to: sourceAVD.appendingPathComponent("sdcard.img"))
        try Data("discard".utf8).write(to: sourceAVD.appendingPathComponent("hardware-qemu.ini"))
        try Data("discard".utf8).write(to: sourceAVD.appendingPathComponent("emu-launch-params.txt"))
        let versionCacheData = Data("system-image-version-36\n".utf8)
        let versionCacheURL = sourceAVD.appendingPathComponent("version_num.cache")
        try versionCacheData.write(to: versionCacheURL)
        let versionCacheDate = Date(timeIntervalSince1970: 1_700_000_000)
        try manager().setAttributes([.modificationDate: versionCacheDate], ofItemAtPath: versionCacheURL.path)
        try manager().createDirectory(
            at: sourceAVD.appendingPathComponent("snapshots", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("snapshot".utf8).write(to: sourceAVD.appendingPathComponent("snapshots/quickboot.img"))
        let sourceRuntime = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/runtime", isDirectory: true)
        try manager().createDirectory(at: sourceRuntime, withIntermediateDirectories: true)
        try writeDurabilityReceipt(
            AndroidGuestDurabilityReceipt(
                deviceID: source.id,
                sessionEpoch: UUID(),
                status: .verified,
                guestBootID: "62c3b5cb-d2c7-4a22-9c73-5ee5c5d4e0af",
                avdName: source.avdName,
                runtimeDirectory: sourceRuntime,
                configurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration)
            ),
            to: sourceRuntime
        )
        try Data("old diagnostic log".utf8).write(to: sourceRuntime.appendingPathComponent("emulator.log"))
        let sourceUserHome = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/user-home", isDirectory: true)
        try manager().createDirectory(at: sourceUserHome, withIntermediateDirectories: true)
        try Data("private adb key".utf8).write(to: sourceUserHome.appendingPathComponent("adbkey"))

        let clone = try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Primary Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )

        XCTAssertNotEqual(clone.id, source.id)
        XCTAssertEqual(clone.name, "Primary Copy")
        XCTAssertEqual(clone.identity, source.identity, "Copied userdata carries the same guest identity as the clone metadata.")
        XCTAssertEqual(clone.configuration.memoryMB, source.configuration.memoryMB)
        XCTAssertEqual(clone.avdName, "orbit_" + clone.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        XCTAssertEqual(try store.load().count, 2)

        let cloneAVD = runtimeBase
            .appendingPathComponent("instances/\(clone.id.uuidString)/avd-home/\(clone.avdName).avd", isDirectory: true)
        let config = try String(contentsOf: cloneAVD.appendingPathComponent("config.ini"), encoding: .utf8)
        XCTAssertTrue(config.contains("AvdId=\(clone.avdName)"))
        XCTAssertTrue(config.contains("avd.ini.displayname=Primary Copy"))
        XCTAssertTrue(config.contains("fastboot.forceColdBoot=yes"))
        XCTAssertTrue(config.contains("fastboot.forceFastBoot=no"))
        XCTAssertFalse(manager().fileExists(atPath: cloneAVD.appendingPathComponent("hardware-qemu.ini").path))
        XCTAssertFalse(manager().fileExists(atPath: cloneAVD.appendingPathComponent("emu-launch-params.txt").path))
        XCTAssertFalse(manager().fileExists(atPath: cloneAVD.appendingPathComponent("snapshots").path))
        let cloneVersionCacheURL = cloneAVD.appendingPathComponent("version_num.cache")
        XCTAssertEqual(try Data(contentsOf: cloneVersionCacheURL), versionCacheData)
        XCTAssertEqual(
            try manager().attributesOfItem(atPath: cloneVersionCacheURL.path)[.modificationDate] as? Date,
            versionCacheDate,
            "The emulator's system-image version cache must be preserved because resetting it can recreate persistent QCOW overlays."
        )
        XCTAssertTrue(manager().fileExists(atPath: cloneAVD.appendingPathComponent("encryptionkey.img.qcow2").path))
        XCTAssertTrue(manager().fileExists(atPath: cloneAVD.appendingPathComponent("sdcard.img").path))
        XCTAssertFalse(manager().fileExists(atPath: runtimeBase.appendingPathComponent("instances/\(clone.id.uuidString)/user-home/adbkey").path))
        XCTAssertFalse(manager().fileExists(atPath: runtimeBase.appendingPathComponent("instances/\(clone.id.uuidString)/runtime/emulator.log").path))
        let cloneDurabilityURL = runtimeBase.appendingPathComponent("instances/\(clone.id.uuidString)/runtime/\(AndroidGuestDurabilityReceipt.filename)")
        let inheritedReceipt = try JSONDecoder().decode(AndroidGuestDurabilityReceipt.self, from: Data(contentsOf: cloneDurabilityURL))
        XCTAssertEqual(inheritedReceipt.deviceID, clone.id)
        XCTAssertNil(inheritedReceipt.sessionEpoch, "A clone records inherited disk provenance rather than claiming its own guest stop.")
        XCTAssertEqual(inheritedReceipt.status, .verified)
        XCTAssertEqual(inheritedReceipt.inheritedFromDeviceID, source.id)
        XCTAssertEqual(inheritedReceipt.avdName, clone.avdName)
        XCTAssertEqual(inheritedReceipt.runtimeDirectory?.standardizedFileURL.path, runtimeBase.appendingPathComponent("instances/\(clone.id.uuidString)/runtime", isDirectory: true).standardizedFileURL.path)
        XCTAssertEqual(inheritedReceipt.configurationFingerprint, try AndroidGuestDurabilityReceipt.configurationFingerprint(of: clone.configuration))

        let cloneBaseDisk = cloneAVD.appendingPathComponent("userdata-qemu.img")
        let handle = try FileHandle(forWritingTo: cloneBaseDisk)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data([0x99]))
        try handle.close()
        XCTAssertEqual(try Data(contentsOf: sourceAVD.appendingPathComponent("userdata-qemu.img")), originalDisk)
        XCTAssertEqual(try Data(contentsOf: cloneBaseDisk).first, 0x99)
    }

    func testRunningSourceLeaseBlocksCloneBeforeAnyCatalogOrDestinationChange() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceRuntime = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/runtime", isDirectory: true)
        try manager().createDirectory(at: sourceRuntime, withIntermediateDirectories: true)
        let lease = try AndroidRuntime.AVDLaunchLease(
            url: sourceRuntime.appendingPathComponent("avd-\(source.avdName).launch.lock")
        )
        defer { lease.release() }

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )) { error in
            guard case let AndroidInstanceCloner.CloneError.sourceNotStopped(id, _) = error, id == source.id else {
                return XCTFail("Expected an active lease refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.id), [source.id])
        let entries = try manager().contentsOfDirectory(at: runtimeBase.appendingPathComponent("instances"), includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(entries.map(\.lastPathComponent)), [source.id.uuidString])
    }

    func testStaleSessionMarkerBlocksClone() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceRuntime = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/runtime", isDirectory: true)
        try manager().createDirectory(at: sourceRuntime, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: sourceRuntime.appendingPathComponent("session.json"))

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )) { error in
            guard case let AndroidInstanceCloner.CloneError.sourceNotStopped(id, _) = error, id == source.id else {
                return XCTFail("Expected stale session refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.id), [source.id])
    }

    func testExternalQCOWBackingPathIsRejectedAndSourceRemainsUnchanged() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
        try Data(repeating: 0, count: 4096).write(to: sourceAVD.appendingPathComponent("userdata-qemu.img"))
        try makeQCOW2(at: sourceAVD.appendingPathComponent("userdata-qemu.img.qcow2"), backingPath: "../shared/userdata.img")

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )) { error in
            guard case AndroidInstanceCloner.CloneError.unsupportedDiskChain = error else {
                return XCTFail("Expected an unsupported backing chain refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.id), [source.id])
        XCTAssertTrue(manager().fileExists(atPath: sourceAVD.appendingPathComponent("userdata-qemu.img").path))
        let entries = try manager().contentsOfDirectory(at: runtimeBase.appendingPathComponent("instances"), includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(entries.map(\.lastPathComponent).filter { $0 != ".clone-transactions" }), [source.id.uuidString])
        XCTAssertEqual(try manager().contentsOfDirectory(atPath: runtimeBase.appendingPathComponent("instances/.clone-transactions").path), [])
    }

    func testCatalogChangeDuringCopyRollsBackStagedClone() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
        try Data(repeating: 0x5A, count: 16 * 1024).write(to: sourceAVD.appendingPathComponent("userdata-qemu.img"))

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase,
            beforeCatalogPublish: {
                _ = try store.update(source.id) { $0.name = "Renamed during clone" }
            }
        )) { error in
            guard case AndroidInstanceCloner.CloneError.transactionFailed = error else {
                return XCTFail("Expected catalog transaction refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.name), ["Renamed during clone"])
        let entries = try manager().contentsOfDirectory(at: runtimeBase.appendingPathComponent("instances"), includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
        XCTAssertEqual(Set(entries.filter { $0 != ".clone-transactions" }), [source.id.uuidString])
        XCTAssertEqual(try manager().contentsOfDirectory(atPath: runtimeBase.appendingPathComponent("instances/.clone-transactions").path), [])
    }

    func testInterruptedCloneJournalRecoversUncommittedStagingDirectory() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])

        let abandonedCloneID = UUID()
        let abandonedAVDName = avdName(for: abandonedCloneID)
        let instancesRoot = runtimeBase.appendingPathComponent("instances", isDirectory: true)
        let staging = instancesRoot.appendingPathComponent(".clone-\(abandonedCloneID.uuidString).staging", isDirectory: true)
        let stagedRuntime = staging.appendingPathComponent("runtime", isDirectory: true)
        let lockURL = stagedRuntime.appendingPathComponent("avd-\(abandonedAVDName).launch.lock")
        let journalDirectory = instancesRoot.appendingPathComponent(".clone-transactions", isDirectory: true)
        let journalURL = journalDirectory.appendingPathComponent("\(abandonedCloneID.uuidString).json")
        try manager().createDirectory(at: stagedRuntime, withIntermediateDirectories: true)
        try manager().createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        try Data("partial clone".utf8).write(to: staging.appendingPathComponent("partial.bin"))
        try writeCloneJournal(sourceID: source.id, cloneID: abandonedCloneID, avdName: abandonedAVDName, to: journalURL)

        let clone = try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Recovered Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )

        XCTAssertNotEqual(clone.id, abandonedCloneID)
        XCTAssertFalse(manager().fileExists(atPath: staging.path))
        XCTAssertFalse(manager().fileExists(atPath: journalURL.path))
        XCTAssertTrue(manager().fileExists(atPath: runtimeBase.appendingPathComponent("instances/\(clone.id.uuidString)/runtime/avd-\(clone.avdName).launch.lock").path))
        XCTAssertEqual(Set(try store.load().map(\.id)), [source.id, clone.id])
        XCTAssertFalse(manager().fileExists(atPath: lockURL.path), "Recovery removes the stale lock together with its uncommitted staging directory.")
    }

    func testRecoveryLeavesCloneStagingWhenItsDestinationLeaseIsHeld() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])

        let activeCloneID = UUID()
        let activeAVDName = avdName(for: activeCloneID)
        let instancesRoot = runtimeBase.appendingPathComponent("instances", isDirectory: true)
        let staging = instancesRoot.appendingPathComponent(".clone-\(activeCloneID.uuidString).staging", isDirectory: true)
        let stagedRuntime = staging.appendingPathComponent("runtime", isDirectory: true)
        let lockURL = stagedRuntime.appendingPathComponent("avd-\(activeAVDName).launch.lock")
        let journalDirectory = instancesRoot.appendingPathComponent(".clone-transactions", isDirectory: true)
        let journalURL = journalDirectory.appendingPathComponent("\(activeCloneID.uuidString).json")
        try manager().createDirectory(at: stagedRuntime, withIntermediateDirectories: true)
        try manager().createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        try Data("active partial clone".utf8).write(to: staging.appendingPathComponent("partial.bin"))
        try writeCloneJournal(sourceID: source.id, cloneID: activeCloneID, avdName: activeAVDName, to: journalURL)
        let activeLease = try AndroidRuntime.AVDLaunchLease(url: lockURL)
        defer { activeLease.release() }

        let clone = try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Independent Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )

        XCTAssertTrue(manager().fileExists(atPath: staging.appendingPathComponent("partial.bin").path))
        XCTAssertTrue(manager().fileExists(atPath: journalURL.path))
        XCTAssertNotEqual(clone.id, activeCloneID)
        XCTAssertEqual(Set(try store.load().map(\.id)), [source.id, clone.id])
    }

    func testBootedSourceWithoutVerifiedDurabilityReceiptCannotBeCloned() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
        try Data("system-image-version-36\n".utf8).write(to: sourceAVD.appendingPathComponent("version_num.cache"))

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )) { error in
            guard case let AndroidInstanceCloner.CloneError.sourceNotStopped(id, reason) = error,
                  id == source.id,
                  reason.contains("Start the source Android device") else {
                return XCTFail("Expected an unverified guest stop refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.id), [source.id])
    }

    func testUnverifiedStopReceiptCannotPublishClone() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
        try Data("system-image-version-36\n".utf8).write(to: sourceAVD.appendingPathComponent("version_num.cache"))
        let sourceRuntime = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/runtime", isDirectory: true)
        try manager().createDirectory(at: sourceRuntime, withIntermediateDirectories: true)
        try writeDurabilityReceipt(
            AndroidGuestDurabilityReceipt(
                deviceID: source.id,
                sessionEpoch: UUID(),
                status: .unverified,
                guestBootID: "62c3b5cb-d2c7-4a22-9c73-5ee5c5d4e0af",
                avdName: source.avdName,
                runtimeDirectory: sourceRuntime,
                configurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration)
            ),
            to: sourceRuntime
        )

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )) { error in
            guard case let AndroidInstanceCloner.CloneError.sourceNotStopped(id, reason) = error,
                  id == source.id,
                  reason.contains("unverified") else {
                return XCTFail("Expected unverified guest stop refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.id), [source.id])
        let entries = try manager().contentsOfDirectory(at: runtimeBase.appendingPathComponent("instances"), includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(entries.map(\.lastPathComponent).filter { $0 != ".clone-transactions" }), [source.id.uuidString])
    }

    func testVerifiedReceiptBoundToChangedConfigurationCannotPublishClone() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = makeExternalSource()
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
        try Data("system-image-version-36\n".utf8).write(to: sourceAVD.appendingPathComponent("version_num.cache"))
        let sourceRuntime = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/runtime", isDirectory: true)
        try manager().createDirectory(at: sourceRuntime, withIntermediateDirectories: true)
        try writeDurabilityReceipt(
            AndroidGuestDurabilityReceipt(
                deviceID: source.id,
                sessionEpoch: UUID(),
                status: .verified,
                guestBootID: "62c3b5cb-d2c7-4a22-9c73-5ee5c5d4e0af",
                avdName: source.avdName,
                runtimeDirectory: sourceRuntime,
                configurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration)
            ),
            to: sourceRuntime
        )
        _ = try store.update(source.id) { $0.configuration.displayDPI += 10 }

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )) { error in
            guard case let AndroidInstanceCloner.CloneError.sourceNotStopped(id, reason) = error,
                  id == source.id,
                  reason.contains("saved configuration") else {
                return XCTFail("Expected changed configuration binding refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.id), [source.id])
        let entries = try manager().contentsOfDirectory(at: runtimeBase.appendingPathComponent("instances"), includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(entries.map(\.lastPathComponent).filter { $0 != ".clone-transactions" }), [source.id.uuidString])
    }

    func testVerifiedReceiptBoundToDifferentRuntimeAndAVDCannotPublishClone() throws {
        for mismatchedBinding in ["runtime", "avd"] {
            let root = try makeTemporaryDirectory()
            let storeBase = root.appendingPathComponent("Store", isDirectory: true)
            let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
            let source = makeExternalSource()
            let store = DeviceStore(baseURL: storeBase)
            try store.save([source])
            let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
            try Data("system-image-version-36\n".utf8).write(to: sourceAVD.appendingPathComponent("version_num.cache"))
            let sourceRuntime = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/runtime", isDirectory: true)
            try manager().createDirectory(at: sourceRuntime, withIntermediateDirectories: true)
            let receiptRuntime = mismatchedBinding == "runtime"
                ? runtimeBase.appendingPathComponent("instances/other/runtime", isDirectory: true)
                : sourceRuntime
            let receiptAVDName = mismatchedBinding == "avd" ? "wrong-avd-name" : source.avdName
            try writeDurabilityReceipt(
                AndroidGuestDurabilityReceipt(
                    deviceID: source.id,
                    sessionEpoch: UUID(),
                    status: .verified,
                    guestBootID: "62c3b5cb-d2c7-4a22-9c73-5ee5c5d4e0af",
                    avdName: receiptAVDName,
                    runtimeDirectory: receiptRuntime,
                    configurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration)
                ),
                to: sourceRuntime
            )

            XCTAssertThrowsError(try AndroidInstanceCloner.clone(
                sourceID: source.id,
                name: "Copy",
                storeBaseURL: storeBase,
                runtimeBaseDirectory: runtimeBase
            ), "A verified receipt with a changed \(mismatchedBinding) binding must be refused.") { error in
                guard case let AndroidInstanceCloner.CloneError.sourceNotStopped(id, reason) = error,
                      id == source.id,
                      reason.contains("AVD, runtime folder") else {
                    return XCTFail("Expected \(mismatchedBinding) binding refusal, got \(error)")
                }
            }
            XCTAssertEqual(try store.load().map(\.id), [source.id])
            let entries = try manager().contentsOfDirectory(at: runtimeBase.appendingPathComponent("instances"), includingPropertiesForKeys: nil)
            XCTAssertEqual(Set(entries.map(\.lastPathComponent).filter { $0 != ".clone-transactions" }), [source.id.uuidString])
        }
    }

    func testManagedPersistentUserdataWithoutAppliedConfigurationReceiptFailsBeforePublish() throws {
        let root = try makeTemporaryDirectory()
        let storeBase = root.appendingPathComponent("Store", isDirectory: true)
        let runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        let source = DeviceInstance(name: "Managed")
        let store = DeviceStore(baseURL: storeBase)
        try store.save([source])
        let sourceAVD = try makeAVD(source, runtimeBase: runtimeBase)
        try Data(repeating: 0x5A, count: 4096).write(to: sourceAVD.appendingPathComponent("userdata-qemu.img"))
        try Data("system-image-version-36\n".utf8).write(to: sourceAVD.appendingPathComponent("version_num.cache"))
        let sourceRuntime = runtimeBase.appendingPathComponent("instances/\(source.id.uuidString)/runtime", isDirectory: true)
        try manager().createDirectory(at: sourceRuntime, withIntermediateDirectories: true)
        try writeDurabilityReceipt(
            AndroidGuestDurabilityReceipt(
                deviceID: source.id,
                sessionEpoch: UUID(),
                status: .verified,
                guestBootID: "62c3b5cb-d2c7-4a22-9c73-5ee5c5d4e0af",
                avdName: source.avdName,
                runtimeDirectory: sourceRuntime,
                configurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration)
            ),
            to: sourceRuntime
        )

        XCTAssertThrowsError(try AndroidInstanceCloner.clone(
            sourceID: source.id,
            name: "Copy",
            storeBaseURL: storeBase,
            runtimeBaseDirectory: runtimeBase
        )) { error in
            guard case AndroidInstanceCloner.CloneError.invalidSourceData(let reason) = error,
                  reason.contains("missing its applied-configuration receipt") else {
                return XCTFail("Expected missing managed userdata binding refusal, got \(error)")
            }
        }
        XCTAssertEqual(try store.load().map(\.id), [source.id], "The clone must fail before any catalog publish.")
        let entries = try manager().contentsOfDirectory(at: runtimeBase.appendingPathComponent("instances"), includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(entries.map(\.lastPathComponent).filter { $0 != ".clone-transactions" }), [source.id.uuidString])
    }

    private func makeAVD(_ device: DeviceInstance, runtimeBase: URL) throws -> URL {
        let avdHome = runtimeBase.appendingPathComponent("instances/\(device.id.uuidString)/avd-home", isDirectory: true)
        let avd = avdHome.appendingPathComponent("\(device.avdName).avd", isDirectory: true)
        try manager().createDirectory(at: avd, withIntermediateDirectories: true)
        let config = "AvdId=\(device.avdName)\navd.ini.displayname=\(device.name)\nfastboot.forceColdBoot=no\nfastboot.forceFastBoot=yes\nimage.sysdir.1=system-images/android-36/meomeo/arm64-v8a/\n"
        try config.write(to: avd.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        let index = "avd.ini.encoding=UTF-8\npath=\(avd.path)\ntarget=android-36\n"
        try index.write(to: avdHome.appendingPathComponent("\(device.avdName).ini"), atomically: true, encoding: .utf8)
        return avd
    }

    private func makeExternalSource(
        name: String = "Primary",
        identity: DeviceIdentity = .init()
    ) -> DeviceInstance {
        var source = DeviceInstance(name: name, identity: identity)
        source.configuration.imagePackage = "system-images;android-36;google_apis;arm64-v8a"
        return source
    }

    private func writeDurabilityReceipt(_ receipt: AndroidGuestDurabilityReceipt, to runtimeDirectory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(receipt).write(
            to: runtimeDirectory.appendingPathComponent(AndroidGuestDurabilityReceipt.filename),
            options: [.atomic]
        )
    }

    private func makeQCOW2(at url: URL, backingPath: String) throws {
        var header = Data(repeating: 0, count: 104)
        header.replaceSubrange(0..<4, with: [0x51, 0x46, 0x49, 0xfb])
        writeUInt32BE(3, to: &header, at: 4)
        writeUInt64BE(104, to: &header, at: 8)
        let filename = Data(backingPath.utf8)
        writeUInt32BE(UInt32(filename.count), to: &header, at: 16)
        header.append(filename)
        try header.write(to: url)
    }

    private func writeUInt32BE(_ value: UInt32, to data: inout Data, at offset: Int) {
        for index in 0..<4 {
            data[offset + index] = UInt8((value >> UInt32((3 - index) * 8)) & 0xff)
        }
    }

    private func writeUInt64BE(_ value: UInt64, to data: inout Data, at offset: Int) {
        for index in 0..<8 {
            data[offset + index] = UInt8((value >> UInt64((7 - index) * 8)) & 0xff)
        }
    }

    private func avdName(for id: UUID) -> String {
        "orbit_" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func writeCloneJournal(sourceID: UUID, cloneID: UUID, avdName: String, to url: URL) throws {
        let document: [String: Any] = [
            "schemaVersion": 1,
            "sourceID": sourceID.uuidString,
            "cloneID": cloneID.uuidString,
            "avdName": avdName,
            "createdAt": Date().timeIntervalSinceReferenceDate
        ]
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        try data.write(to: url, options: [.atomic])
    }

    private func manager() -> FileManager { .default }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidInstanceCloneTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
