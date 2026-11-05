import Foundation
import EmulatorCore
#if canImport(Darwin)
import Darwin
#endif

/// Copies a stopped Android instance, including its persistent AVD disks.
/// The disk copy is staged before a short DeviceStore publish transaction so
/// large guests never hold the device-catalog lock while they are copied.
public enum AndroidInstanceCloner {
    public enum CloneError: Error, LocalizedError, Equatable, Sendable {
        case invalidName
        case sourceNotStopped(UUID, String)
        case invalidSourceData(String)
        case unsupportedDiskChain(String)
        case copyFailed(String)
        case transactionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .invalidName:
                return "Enter a name for the cloned Android device."
            case let .sourceNotStopped(id, reason):
                return "Android device \(id.uuidString) cannot be cloned because its stopped state is uncertain: \(reason)"
            case let .invalidSourceData(reason):
                return "The Android device data could not be cloned safely: \(reason)"
            case let .unsupportedDiskChain(path):
                return "The Android disk image at \(path) has a backing file outside the AVD folder or an unsupported backing path. The source was left unchanged."
            case let .copyFailed(reason):
                return "Could not copy the Android device data: \(reason)"
            case let .transactionFailed(reason):
                return "Could not finish adding the cloned Android device: \(reason)"
            }
        }
    }

    private struct CloneJournal: Codable {
        let schemaVersion: Int
        let sourceID: UUID
        let cloneID: UUID
        let avdName: String
        let createdAt: Date
    }

    private struct DiskChain {
        let image: URL
        let backingFile: String?
    }

    /// This receipt binds existing guest userdata to the managed Android
    /// package. It is safe to carry across a clone because it contains only
    /// package/configuration identity, not a host process/session identity.
    /// Runtime session records, logs, ADB keys and port state remain excluded.
    private struct AppliedConfigurationReceipt: Decodable {
        let imagePackage: String
        let imageDirectory: URL
        let distributionIdentity: AndroidRuntimeDistributionIdentity?
    }

    /// Creates a clone with a new host UUID, AVD name, runtime directory, and
    /// child-app identity. Android userdata and the saved guest identity are
    /// copied, so accounts and installed apps remain present in both devices.
    /// Host session files, ADB keys, ports, locks, logs, caches, and snapshots
    /// are excluded; the clone starts from a cold boot.
    @discardableResult
    public static func clone(
        sourceID: UUID,
        name: String,
        storeBaseURL: URL,
        runtimeBaseDirectory: URL
    ) throws -> DeviceInstance {
        try clone(sourceID: sourceID, name: name, storeBaseURL: storeBaseURL, runtimeBaseDirectory: runtimeBaseDirectory, beforeCatalogPublish: nil)
    }

    /// Transaction hook used by focused tests to simulate a competing catalog
    /// update after the expensive copy and before the final short commit.
    internal static func clone(
        sourceID: UUID,
        name: String,
        storeBaseURL: URL,
        runtimeBaseDirectory: URL,
        beforeCatalogPublish: (() throws -> Void)?
    ) throws -> DeviceInstance {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              trimmedName.rangeOfCharacter(from: .newlines) == nil,
              !trimmedName.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw CloneError.invalidName
        }
        let store = DeviceStore(baseURL: storeBaseURL)
        let snapshot = try store.stoppedCloneSnapshot(sourceID: sourceID, name: trimmedName)
        let source = snapshot.source
        let clone = snapshot.clone
        let manager = FileManager.default
        let runtimeRoot = runtimeBaseDirectory.standardizedFileURL
        let instancesRoot = runtimeRoot.appendingPathComponent("instances", isDirectory: true)
        let sourceDirectory = instancesRoot.appendingPathComponent(sourceID.uuidString, isDirectory: true)
        let destinationDirectory = instancesRoot.appendingPathComponent(clone.id.uuidString, isDirectory: true)
        let stagingDirectory = instancesRoot.appendingPathComponent(".clone-\(clone.id.uuidString).staging", isDirectory: true)
        let journalDirectory = instancesRoot.appendingPathComponent(".clone-transactions", isDirectory: true)
        let journalURL = journalDirectory.appendingPathComponent("\(clone.id.uuidString).json")
        let sourceAVDName = Self.expectedAVDName(for: source.id)
        let destinationAVDName = Self.expectedAVDName(for: clone.id)
        let sourceRuntime = sourceDirectory.appendingPathComponent("runtime", isDirectory: true)
        let sourceAVDHome = sourceDirectory.appendingPathComponent("avd-home", isDirectory: true)
        let sourceAVD = sourceAVDHome.appendingPathComponent("\(sourceAVDName).avd", isDirectory: true)

        guard !manager.fileExists(atPath: destinationDirectory.path),
              !manager.fileExists(atPath: stagingDirectory.path) else {
            throw CloneError.transactionFailed("A destination with the generated clone ID already exists.")
        }
        try Self.requirePathComponentsAreNotSymlinks(destinationDirectory, stoppingAt: instancesRoot)
        try Self.requirePathComponentsAreNotSymlinks(stagingDirectory, stoppingAt: instancesRoot)
        guard source.avdName == sourceAVDName else {
            throw CloneError.invalidSourceData("the catalog AVD name does not match the source device UUID")
        }

        try Self.requireRealDirectoryOrAbsent(runtimeRoot, field: "Android runtime root")
        try Self.requireRealDirectoryOrAbsent(instancesRoot, field: "Android instances directory")
        try manager.createDirectory(at: instancesRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.requireRealDirectory(instancesRoot, field: "Android instances directory")

        // Resolve older interrupted clone transactions before allocating a new
        // staging directory. Recovery only removes uncommitted IDs after it
        // acquires that transaction's AVD lease.
        try Self.recoverIncompleteTransactions(
            store: store,
            instancesRoot: instancesRoot,
            journalDirectory: journalDirectory
        )

        // Validate the full UUID/runtime path, including the source instance
        // directory itself. Checking only its child would miss a symlink at
        // instances/<UUID> and could follow it outside the managed root.
        try Self.requirePathComponentsAreNotSymlinks(sourceRuntime, stoppingAt: instancesRoot)
        try manager.createDirectory(at: sourceRuntime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let sourceLeaseURL = sourceRuntime.appendingPathComponent("avd-\(sourceAVDName).launch.lock")
        try Self.requireNotSymlink(sourceLeaseURL, field: "source AVD lease")

        let sourceLease: AndroidRuntime.AVDLaunchLease
        do {
            sourceLease = try AndroidRuntime.AVDLaunchLease(url: sourceLeaseURL)
        } catch {
            throw CloneError.sourceNotStopped(sourceID, "another MeoMeoPlayer process owns the AVD launch lease")
        }
        defer { sourceLease.release() }

        try Self.rejectUncertainStoppedState(
            sourceID: sourceID,
            sourceRuntime: sourceRuntime,
            sourceAVDHome: sourceAVDHome,
            sourceAVD: sourceAVD,
            avdName: sourceAVDName,
            imagePackage: source.configuration.imagePackage,
            configurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration)
        )

        // Create the destination AVD lease inside staging before writing the
        // journal. Moving the staging directory to its final UUID keeps the
        // same flock inode reserved until the catalog record is committed.
        try manager.createDirectory(at: stagingDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stagedRuntime = stagingDirectory.appendingPathComponent("runtime", isDirectory: true)
        do {
            try manager.createDirectory(at: stagedRuntime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            try? manager.removeItem(at: stagingDirectory)
            throw CloneError.transactionFailed("Could not create the clone's runtime staging directory: \(error.localizedDescription)")
        }
        let destinationLeaseURL = stagedRuntime.appendingPathComponent("avd-\(destinationAVDName).launch.lock")
        let destinationLease: AndroidRuntime.AVDLaunchLease
        do {
            destinationLease = try AndroidRuntime.AVDLaunchLease(url: destinationLeaseURL)
        } catch {
            try? manager.removeItem(at: stagingDirectory)
            throw CloneError.transactionFailed("Could not reserve the clone's new AVD identity.")
        }

        var destinationPublished = false
        var catalogPublished = false
        defer {
            if !catalogPublished {
                if destinationPublished { try? manager.removeItem(at: destinationDirectory) }
                try? manager.removeItem(at: stagingDirectory)
                try? manager.removeItem(at: journalURL)
            }
            destinationLease.release()
        }

        do {
            try Self.copyAppliedConfigurationReceipt(
                from: sourceRuntime,
                to: stagedRuntime,
                sourceID: sourceID,
                cloneID: clone.id,
                sourceAVDName: sourceAVDName,
                sourceConfigurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration),
                destinationAVDName: destinationAVDName,
                destinationRuntime: destinationDirectory.appendingPathComponent("runtime", isDirectory: true)
            )
            try manager.createDirectory(at: journalDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.writeJournal(
                CloneJournal(schemaVersion: 1, sourceID: sourceID, cloneID: clone.id, avdName: destinationAVDName, createdAt: Date()),
                to: journalURL
            )

            if manager.fileExists(atPath: sourceAVD.path) {
                try Self.cloneAVD(
                    sourceAVD: sourceAVD,
                    destinationAVDHome: stagingDirectory.appendingPathComponent("avd-home", isDirectory: true),
                    finalAVDDirectory: destinationDirectory
                        .appendingPathComponent("avd-home", isDirectory: true)
                        .appendingPathComponent("\(destinationAVDName).avd", isDirectory: true),
                    sourceAVDName: sourceAVDName,
                    destinationAVDName: destinationAVDName,
                    displayName: clone.name
                )
            }

            // Re-check the lease and session fence after the disk copy. The
            // source lease prevents MeoMeoPlayer launches during the copy;
            // this metadata check also catches a stale host session record.
            try Self.rejectUncertainStoppedState(
                sourceID: sourceID,
                sourceRuntime: sourceRuntime,
                sourceAVDHome: sourceAVDHome,
                sourceAVD: sourceAVD,
                avdName: sourceAVDName,
                imagePackage: source.configuration.imagePackage,
                configurationFingerprint: try AndroidGuestDurabilityReceipt.configurationFingerprint(of: source.configuration)
            )

            try beforeCatalogPublish?()
            try manager.moveItem(at: stagingDirectory, to: destinationDirectory)
            destinationPublished = true
            do {
                _ = try store.publishStoppedClone(clone, source: source)
            } catch {
                throw CloneError.transactionFailed(error.localizedDescription)
            }
            catalogPublished = true
            // A leftover committed journal is safe: next clone observes the
            // catalog record and only removes the journal. Do not turn a
            // completed publish into a false failure if journal cleanup fails.
            try? manager.removeItem(at: journalURL)
            return clone
        } catch let error as CloneError {
            throw error
        } catch {
            throw CloneError.copyFailed(error.localizedDescription)
        }
    }

    private static func rejectUncertainStoppedState(
        sourceID: UUID,
        sourceRuntime: URL,
        sourceAVDHome: URL,
        sourceAVD: URL,
        avdName: String,
        imagePackage: String,
        configurationFingerprint: String
    ) throws {
        let manager = FileManager.default
        let sessionURL = sourceRuntime.appendingPathComponent("session.json")
        let pendingNetsimURL = sourceRuntime.appendingPathComponent("netsim-cleanup-pending.json")
        for marker in [sessionURL, pendingNetsimURL] {
            try requireNotSymlink(marker, field: "runtime activity marker")
            guard !manager.fileExists(atPath: marker.path) else {
                throw CloneError.sourceNotStopped(sourceID, "\(marker.lastPathComponent) remains from a running or incompletely stopped session")
            }
        }

        if pathEntryExists(sourceAVDHome) {
            try requireRealDirectory(sourceAVDHome, field: "source AVD home")
            let contents = try manager.contentsOfDirectory(at: sourceAVDHome, includingPropertiesForKeys: [.isDirectoryKey], options: [])
            for entry in contents {
                try requireNotSymlink(entry, field: "source AVD home entry")
                let kind = try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                let expectedAVD = "\(avdName).avd"
                let expectedINI = "\(avdName).ini"
                guard entry.lastPathComponent == expectedAVD || entry.lastPathComponent == expectedINI || entry.lastPathComponent.hasSuffix(".lock") else {
                    throw CloneError.invalidSourceData("the AVD home contains an unexpected entry named \(entry.lastPathComponent)")
                }
                if entry.lastPathComponent == expectedAVD, !kind {
                    throw CloneError.invalidSourceData("the source AVD path is not a directory")
                }
                if entry.lastPathComponent == expectedINI, kind {
                    throw CloneError.invalidSourceData("the source AVD metadata path is not a regular file")
                }
            }
        }
        if pathEntryExists(sourceAVD) {
            try validateAVDMetadata(sourceAVD, avdName: avdName)
            let durabilityReceipt = try readGuestDurabilityReceipt(
                sourceID: sourceID,
                sourceRuntime: sourceRuntime,
                expectedAVDName: avdName,
                expectedRuntimeDirectory: sourceRuntime,
                expectedConfigurationFingerprint: configurationFingerprint
            )
            let hasPersistentUserdata = try containsPersistentUserdata(in: sourceAVD)
            if imagePackage == ManagedAndroidSystem.packageID, hasPersistentUserdata {
                try validateManagedAppliedConfigurationReceipt(
                    sourceRuntime: sourceRuntime,
                    expectedImagePackage: imagePackage
                )
            }
            // A booted guest has version_num.cache. If it has no current
            // verified-stop record, its files may still contain unflushed
            // PackageManager or vold metadata and must not be cloned.
            if durabilityReceipt == nil,
               pathEntryExists(sourceAVD.appendingPathComponent("version_num.cache", isDirectory: false)) {
                throw CloneError.sourceNotStopped(
                    sourceID,
                    "this previously booted device predates verified stop receipts. Start the source Android device, then stop it with the current MeoMeoPlayer app to create a verified save receipt before cloning. No source or catalog data was changed."
                )
            }
        }
    }

    private static func validateAVDMetadata(_ avdDirectory: URL, avdName: String) throws {
        try requireRealDirectory(avdDirectory, field: "source AVD")
        let configURL = avdDirectory.appendingPathComponent("config.ini")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        let avdID = config.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "AvdId" else { return nil }
            return String(parts[1]).trimmingCharacters(in: .whitespaces)
        }.last
        guard avdID == avdName else {
            throw CloneError.invalidSourceData("config.ini does not match the device's UUID-bound AVD name")
        }
    }

    /// Copies the one runtime-side receipt needed to reopen persistent guest
    /// userdata under a managed distribution. Copying the source binding lets
    /// AndroidRuntime apply its normal distribution compatibility gate to the
    /// clone; this method does not synthesize or change that identity.
    private static func copyAppliedConfigurationReceipt(
        from sourceRuntime: URL,
        to destinationRuntime: URL,
        sourceID: UUID,
        cloneID: UUID,
        sourceAVDName: String,
        sourceConfigurationFingerprint: String,
        destinationAVDName: String,
        destinationRuntime finalRuntimeDirectory: URL
    ) throws {
        let manager = FileManager.default
        let source = sourceRuntime.appendingPathComponent("applied-config.json", isDirectory: false)
        if pathEntryExists(source) {
            let data = try readBoundedRegularReceipt(source, label: "source applied Android configuration")
            let receipt: AppliedConfigurationReceipt
            do {
                receipt = try JSONDecoder().decode(AppliedConfigurationReceipt.self, from: data)
            } catch {
                throw CloneError.invalidSourceData("the source applied Android configuration receipt is unreadable")
            }
            guard !receipt.imagePackage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  receipt.imageDirectory.isFileURL else {
                throw CloneError.invalidSourceData("the source applied Android configuration receipt has invalid image metadata")
            }
            if let binding = receipt.distributionIdentity {
                guard Self.isValidManagedBinding(binding) else {
                    throw CloneError.invalidSourceData("the source applied Android configuration receipt has an incomplete managed distribution binding")
                }
            }

            let destination = destinationRuntime.appendingPathComponent("applied-config.json", isDirectory: false)
            guard !pathEntryExists(destination) else {
                throw CloneError.transactionFailed("The clone staging directory already contains applied Android configuration metadata.")
            }
            do {
                try data.write(to: destination, options: [.atomic])
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            } catch {
                throw CloneError.copyFailed("Could not preserve the managed Android userdata binding: \(error.localizedDescription)")
            }
        }

        let sourceDurability = try readGuestDurabilityReceipt(
            sourceID: sourceID,
            sourceRuntime: sourceRuntime,
            expectedAVDName: sourceAVDName,
            expectedRuntimeDirectory: sourceRuntime,
            expectedConfigurationFingerprint: sourceConfigurationFingerprint
        )
        if let sourceDurability {
            let destination = destinationRuntime.appendingPathComponent(AndroidGuestDurabilityReceipt.filename, isDirectory: false)
            guard !pathEntryExists(destination) else {
                throw CloneError.transactionFailed("The clone staging directory already contains guest durability metadata.")
            }
            let inherited = sourceDurability.inheritedClone(
                to: cloneID,
                avdName: destinationAVDName,
                runtimeDirectory: finalRuntimeDirectory
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            do {
                try encoder.encode(inherited).write(to: destination, options: [.atomic])
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            } catch {
                throw CloneError.copyFailed("Could not preserve the verified guest disk snapshot receipt: \(error.localizedDescription)")
            }
        }
    }

    private static func readGuestDurabilityReceipt(
        sourceID: UUID,
        sourceRuntime: URL,
        expectedAVDName: String,
        expectedRuntimeDirectory: URL,
        expectedConfigurationFingerprint: String
    ) throws -> AndroidGuestDurabilityReceipt? {
        let source = sourceRuntime.appendingPathComponent(AndroidGuestDurabilityReceipt.filename, isDirectory: false)
        guard pathEntryExists(source) else { return nil }
        let data: Data
        do {
            data = try readBoundedRegularReceipt(source, label: "source guest durability")
            let receipt = try JSONDecoder().decode(AndroidGuestDurabilityReceipt.self, from: data)
            guard receipt.schemaVersion == 1,
                  receipt.deviceID == sourceID,
                  receipt.status == .verified,
                  receipt.sessionEpoch != nil || (receipt.inheritedFromDeviceID != nil && receipt.inheritedFromSessionEpoch != nil),
                  let guestBootID = receipt.guestBootID,
                  UUID(uuidString: guestBootID) != nil,
                  receipt.avdName == expectedAVDName,
                  receipt.runtimeDirectory?.standardizedFileURL.path == expectedRuntimeDirectory.standardizedFileURL.path,
                  receipt.configurationFingerprint == expectedConfigurationFingerprint else {
                throw CloneError.sourceNotStopped(
                    sourceID,
                    "the guest stop receipt is missing, stale, unverified, or no longer matches this device's AVD, runtime folder, or saved configuration. Start the source Android device, then stop it with the current MeoMeoPlayer app before cloning."
                )
            }
            return receipt
        } catch let error as CloneError {
            throw error
        } catch {
            throw CloneError.sourceNotStopped(sourceID, "the guest durability receipt is unreadable")
        }
    }

    private static func validateManagedAppliedConfigurationReceipt(
        sourceRuntime: URL,
        expectedImagePackage: String
    ) throws {
        let source = sourceRuntime.appendingPathComponent("applied-config.json", isDirectory: false)
        guard pathEntryExists(source) else {
            throw CloneError.invalidSourceData("managed Android userdata is missing its applied-configuration receipt")
        }
        let data = try readBoundedRegularReceipt(source, label: "source applied Android configuration")
        let receipt: AppliedConfigurationReceipt
        do {
            receipt = try JSONDecoder().decode(AppliedConfigurationReceipt.self, from: data)
        } catch {
            throw CloneError.invalidSourceData("managed Android userdata has an unreadable applied-configuration receipt")
        }
        guard receipt.imagePackage == expectedImagePackage,
              receipt.imageDirectory.isFileURL,
              let binding = receipt.distributionIdentity,
              Self.isValidManagedBinding(binding) else {
            throw CloneError.invalidSourceData("managed Android userdata is missing a valid applied-configuration distribution binding")
        }
    }

    private static func containsPersistentUserdata(in avdDirectory: URL) throws -> Bool {
        let candidates = ["userdata-qemu.img", "userdata-qemu.img.qcow2"]
        for name in candidates {
            let file = avdDirectory.appendingPathComponent(name, isDirectory: false)
            guard pathEntryExists(file) else { continue }
            try requireNotSymlink(file, field: "persistent Android userdata disk")
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber else {
                throw CloneError.invalidSourceData("persistent Android userdata disk is not a regular file")
            }
            if size.uint64Value > 0 { return true }
        }
        return false
    }

    private static func readBoundedRegularReceipt(_ url: URL, label: String) throws -> Data {
        try requireNotSymlink(url, field: label)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let fileSize = attributes[.size] as? NSNumber,
              fileSize.intValue > 0,
              fileSize.intValue <= 64 * 1024 else {
            throw CloneError.invalidSourceData("the \(label) receipt is not a bounded regular file")
        }
        do {
            return try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw CloneError.invalidSourceData("the \(label) receipt could not be read")
        }
    }

    private static func isValidManagedBinding(_ binding: AndroidRuntimeDistributionIdentity) -> Bool {
        !binding.releaseID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            binding.packageRoot?.isFileURL == true &&
            isSHA256(binding.manifestSHA256) &&
            isSHA256(binding.engineSHA256) &&
            isSHA256(binding.adbSHA256) &&
            isSHA256(binding.imageSHA256)
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 97 && scalar.value <= 102) || (scalar.value >= 65 && scalar.value <= 70)
        }
    }

    private static func cloneAVD(
        sourceAVD: URL,
        destinationAVDHome: URL,
        finalAVDDirectory: URL,
        sourceAVDName: String,
        destinationAVDName: String,
        displayName: String
    ) throws {
        let manager = FileManager.default
        try validateAVDMetadata(sourceAVD, avdName: sourceAVDName)
        try validateTreeContainsNoSymlinksOrSpecialFiles(sourceAVD)
        let sourceINI = sourceAVD.deletingLastPathComponent().appendingPathComponent("\(sourceAVDName).ini")
        try requireNotSymlink(sourceINI, field: "source AVD index")
        let target = try String(contentsOf: sourceINI, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> String? in
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "target" else { return nil }
                return String(parts[1]).trimmingCharacters(in: .whitespaces)
            }.last
        guard let target, target.range(of: #"^android-[0-9]+$"#, options: .regularExpression) != nil else {
            throw CloneError.invalidSourceData("the source AVD target could not be verified")
        }

        let backingChains = try retainedDiskBackingChains(in: sourceAVD)
        try manager.createDirectory(at: destinationAVDHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copiedSourceAVD = try cloneDirectory(sourceAVD, into: destinationAVDHome)
        let destinationAVD = destinationAVDHome.appendingPathComponent("\(destinationAVDName).avd", isDirectory: true)
        try manager.moveItem(at: copiedSourceAVD, to: destinationAVD)
        try removeTransientAVDContents(at: destinationAVD)

        for chain in backingChains {
            guard let backing = chain.backingFile else { continue }
            let sourceBackingURL = URL(fileURLWithPath: backing, relativeTo: chain.image.deletingLastPathComponent()).standardizedFileURL
            let relative = sourceBackingURL.path.replacingOccurrences(of: sourceAVD.standardizedFileURL.path + "/", with: "")
            let copiedImage = destinationAVD.appendingPathComponent(relative, isDirectory: false)
            guard manager.fileExists(atPath: copiedImage.path), !isSymlink(copiedImage) else {
                throw CloneError.unsupportedDiskChain(chain.image.path)
            }
            // Absolute paths are rejected in the source chain validator. The
            // relative path remains valid after the AVD directory is renamed.
        }

        let configURL = destinationAVD.appendingPathComponent("config.ini")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        let rewrittenConfig = rewriteConfig(config, avdName: destinationAVDName, displayName: displayName)
        try rewrittenConfig.write(to: configURL, atomically: true, encoding: .utf8)
        let destinationINI = destinationAVDHome.appendingPathComponent("\(destinationAVDName).ini")
        let ini = "avd.ini.encoding=UTF-8\npath=\(finalAVDDirectory.standardizedFileURL.path)\ntarget=\(target)\n"
        try ini.write(to: destinationINI, atomically: true, encoding: .utf8)
    }

    private static func rewriteConfig(_ config: String, avdName: String, displayName: String) -> String {
        var lines = config.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let replacements: [(String, String)] = [
            ("AvdId", avdName),
            ("avd.ini.displayname", displayName),
            ("fastboot.forceColdBoot", "yes"),
            ("fastboot.forceFastBoot", "no")
        ]
        for (key, value) in replacements {
            let prefix = key + "="
            var found = false
            lines = lines.compactMap { line in
                guard line.trimmingCharacters(in: .whitespaces).hasPrefix(prefix) else { return line }
                guard !found else { return nil }
                found = true
                return "\(key)=\(value)"
            }
            if !found { lines.append("\(key)=\(value)") }
        }
        while lines.last == "" { lines.removeLast() }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Returns every QCOW2 image's backing path and verifies the complete
    /// chain is relative to this AVD directory. A source-absolute backing path
    /// is rejected even when it currently points inside the source tree,
    /// because an unchanged QCOW header would continue writing against the
    /// original instance after cloning.
    private static func retainedDiskBackingChains(in avdDirectory: URL) throws -> [DiskChain] {
        let manager = FileManager.default
        let retainedFiles = try allRegularFiles(in: avdDirectory).filter { !isTransientDiskOrPath($0, root: avdDirectory) }
        var chains: [DiskChain] = []
        for image in retainedFiles where try isQCOW2(image) {
            var current = image
            var visited = Set<String>()
            while try isQCOW2(current) {
                guard visited.insert(current.standardizedFileURL.path).inserted else {
                    throw CloneError.unsupportedDiskChain(image.path)
                }
                let backing = try qcowBackingFilename(current)
                chains.append(DiskChain(image: current, backingFile: backing))
                guard let backing else { break }
                guard !backing.hasPrefix("/"),
                      URL(fileURLWithPath: backing).pathComponents.allSatisfy({ $0 != ".." }),
                      !backing.contains("\0") else {
                    throw CloneError.unsupportedDiskChain(current.path)
                }
                let candidate = URL(fileURLWithPath: backing, relativeTo: current.deletingLastPathComponent()).standardizedFileURL
                guard isWithin(candidate, root: avdDirectory.standardizedFileURL),
                      manager.fileExists(atPath: candidate.path),
                      !isSymlink(candidate),
                      try manager.attributesOfItem(atPath: candidate.path)[.type] as? FileAttributeType == .typeRegular,
                      !isTransientDiskOrPath(candidate, root: avdDirectory) else {
                    throw CloneError.unsupportedDiskChain(current.path)
                }
                current = candidate
            }
        }
        return chains
    }

    private static func qcowBackingFilename(_ image: URL) throws -> String? {
        let handle = try FileHandle(forReadingFrom: image)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 104) ?? Data()
        guard header.count >= 104,
              header.prefix(4) == Data([0x51, 0x46, 0x49, 0xfb]) else {
            throw CloneError.unsupportedDiskChain(image.path)
        }
        let version = readUInt32BE(header, at: 4)
        guard version == 2 || version == 3 else { throw CloneError.unsupportedDiskChain(image.path) }
        let backingOffset = readUInt64BE(header, at: 8)
        let backingSize = UInt64(readUInt32BE(header, at: 16))
        guard backingOffset <= UInt64(Int64.max), backingSize <= 1_048_576 else {
            throw CloneError.unsupportedDiskChain(image.path)
        }
        guard backingOffset > 0 || backingSize == 0 else { throw CloneError.unsupportedDiskChain(image.path) }
        guard backingOffset > 0 else { return nil }
        guard backingSize > 0, backingOffset <= UInt64(Int64.max) - backingSize else {
            throw CloneError.unsupportedDiskChain(image.path)
        }
        let fileSize = try FileManager.default.attributesOfItem(atPath: image.path)[.size] as? NSNumber
        guard let fileSize, backingOffset + backingSize <= fileSize.uint64Value else {
            throw CloneError.unsupportedDiskChain(image.path)
        }
        try handle.seek(toOffset: backingOffset)
        let bytes = try handle.read(upToCount: Int(backingSize)) ?? Data()
        guard bytes.count == Int(backingSize),
              !bytes.contains(0),
              let path = String(data: bytes, encoding: .utf8),
              !path.isEmpty else {
            throw CloneError.unsupportedDiskChain(image.path)
        }
        return path
    }

    private static func isQCOW2(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = try handle.read(upToCount: 4) ?? Data()
        if magic == Data([0x51, 0x46, 0x49, 0xfb]) { return true }
        // An image with a partial QCOW signature is damaged or truncated; do
        // not treat it as a raw file and silently omit its parent chain.
        if magic.count >= 2, magic.prefix(2) == Data([0x51, 0x46]) {
            throw CloneError.unsupportedDiskChain(url.path)
        }
        return false
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        data[offset..<offset + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    private static func cloneDirectory(_ source: URL, into destinationParent: URL) throws -> URL {
        let manager = FileManager.default
        let destination = destinationParent.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        try? manager.removeItem(at: destination)
        do {
            try runCopyProcess(arguments: ["-cR", source.path, destinationParent.path])
            guard manager.fileExists(atPath: destination.path) else {
                throw CloneError.copyFailed("APFS clone did not produce the AVD directory.")
            }
            return destination
        } catch {
            try? manager.removeItem(at: destination)
            try ensureIndependentCopyHasSpace(source: source, destination: destinationParent)
            do {
                try copyPersistentAVDTree(source, to: destination)
            } catch {
                try? manager.removeItem(at: destination)
                throw CloneError.copyFailed("APFS clone failed and the independent copy could not complete: \(error.localizedDescription)")
            }
            return destination
        }
    }

    private static func runCopyProcess(arguments: [String]) throws {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cp")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() }
        catch { throw CloneError.copyFailed(error.localizedDescription) }
        guard finished.wait(timeout: .now() + 600) == .success else {
            process.terminate()
            process.waitUntilExit()
            throw CloneError.copyFailed("The APFS clone operation exceeded its 10-minute limit.")
        }
        guard process.terminationStatus == 0 else {
            throw CloneError.copyFailed("cp -cR exited with status \(process.terminationStatus).")
        }
        #else
        throw CloneError.copyFailed("APFS clone is only available on macOS.")
        #endif
    }

    private static func ensureIndependentCopyHasSpace(source: URL, destination: URL) throws {
        let manager = FileManager.default
        let destinationAttributes = try manager.attributesOfFileSystem(forPath: destination.path)
        let available = (destinationAttributes[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
        guard available > 0 else { throw CloneError.copyFailed("Could not determine free space for a full independent copy.") }
        var allocated: UInt64 = 0
        let persistentFiles = try allRegularFiles(in: source).filter { !isTransientDiskOrPath($0, root: source) }
        for file in persistentFiles {
            let values = try file.resourceValues(forKeys: [.fileSizeKey])
            // Use logical size rather than allocated size: a sparse QCOW2
            // image can expand when the destination filesystem cannot retain
            // its sparse extents during an independent copy.
            let size = UInt64(max(0, values.fileSize ?? 0))
            let (sum, overflow) = allocated.addingReportingOverflow(size)
            guard !overflow else { throw CloneError.copyFailed("The persistent AVD data size exceeds the supported copy limit.") }
            allocated = sum
        }
        // Keep a 10% margin for file-system metadata, rounding overflow-safe.
        let (required, overflow) = allocated.addingReportingOverflow(allocated / 10)
        guard !overflow else { throw CloneError.copyFailed("The persistent AVD data size exceeds the supported copy limit.") }
        guard available >= required else {
            throw CloneError.copyFailed("The filesystem could not create APFS clones and has insufficient free space for an independent copy.")
        }
    }

    /// Copies only persistent AVD data when APFS cloning is unavailable.
    /// Quick-boot snapshots and transient emulator files can be very large,
    /// so copying them only to delete them afterwards wastes disk space and
    /// can make a valid clone fail on a nearly full volume.
    private static func copyPersistentAVDTree(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: false)
        guard let enumerator = manager.enumerator(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            throw CloneError.copyFailed("Could not enumerate persistent AVD data.")
        }

        let sourcePath = source.standardizedFileURL.path
        let entries = enumerator.allObjects.compactMap { $0 as? URL }
            .sorted { $0.path < $1.path }
        for entry in entries {
            let relativePath = String(entry.standardizedFileURL.path.dropFirst(sourcePath.count + 1))
            let relativeComponents = relativePath.split(separator: "/")
            guard !relativeComponents.isEmpty else { continue }
            let isTransient = relativeComponents.contains { component in
                let componentURL = URL(fileURLWithPath: String(component))
                return isTransientAVDEntry(componentURL)
            }
            if isTransient {
                continue
            }

            let target = destination.appendingPathComponent(relativePath)
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
            if values.isDirectory == true {
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.copyItem(at: entry, to: target)
            }
        }
    }

    private static func removeTransientAVDContents(at root: URL) throws {
        let manager = FileManager.default
        for entry in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) {
            if isTransientAVDEntry(entry) {
                try manager.removeItem(at: entry)
                continue
            }
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
            if values.isDirectory == true {
                try pruneTransientFilesRecursively(entry)
            }
        }
    }

    private static func pruneTransientFilesRecursively(_ directory: URL) throws {
        let manager = FileManager.default
        for entry in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
            if isTransientAVDEntry(entry) {
                try manager.removeItem(at: entry)
            } else if try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try pruneTransientFilesRecursively(entry)
            }
        }
    }

    private static func isTransientAVDEntry(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if name == "snapshots" || name == "multiinstance.lock" || name.hasSuffix(".lock") { return true }
        // `version_num.cache` is engine state, not disposable UI/runtime
        // metadata. On ARM64/API 36, drive-share treats its absence as a
        // system-version reset and recreates every QCOW overlay from its raw
        // backing image. Preserve it so a stopped clone keeps userdata.
        if ["hardware-qemu.ini", "emu-launch-params.txt", "netsim.ini", "tmpadbcmds", "read-snapshot.txt", "emulator-user.ini"].contains(name) {
            return true
        }
        return name == "cache.img" || name.hasPrefix("cache.img.")
    }

    private static func isTransientDiskOrPath(_ url: URL, root: URL) -> Bool {
        let relative = url.standardizedFileURL.path.replacingOccurrences(of: root.standardizedFileURL.path + "/", with: "")
        return relative.split(separator: "/").contains(where: { $0.lowercased() == "snapshots" }) || isTransientAVDEntry(url)
    }

    private static func allRegularFiles(in root: URL) throws -> [URL] {
        var result: [URL] = []
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { throw CloneError.invalidSourceData("could not enumerate the AVD directory") }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw CloneError.invalidSourceData("the AVD contains a symbolic link at \(url.lastPathComponent)")
            }
            if values.isDirectory == true { continue }
            let type = try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            guard type == .typeRegular else {
                throw CloneError.invalidSourceData("the AVD contains a non-regular file at \(url.lastPathComponent)")
            }
            result.append(url)
        }
        return result
    }

    private static func validateTreeContainsNoSymlinksOrSpecialFiles(_ root: URL) throws {
        _ = try allRegularFiles(in: root)
    }

    private static func requireRealDirectoryOrAbsent(_ url: URL, field: String) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try requireRealDirectory(url, field: field)
    }

    private static func requireRealDirectory(_ url: URL, field: String) throws {
        try requireNotSymlink(url, field: field)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CloneError.invalidSourceData("\(field) is not a real directory")
        }
    }

    private static func requireNotSymlink(_ url: URL, field: String) throws {
        guard pathEntryExists(url) else { return }
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink != true else {
            throw CloneError.invalidSourceData("\(field) is a symbolic link or cannot be inspected")
        }
    }

    private static func requirePathComponentsAreNotSymlinks(_ url: URL, stoppingAt root: URL) throws {
        let normalizedRoot = root.standardizedFileURL.path
        let normalizedURL = url.standardizedFileURL.path
        guard normalizedURL == normalizedRoot || normalizedURL.hasPrefix(normalizedRoot + "/") else {
            throw CloneError.invalidSourceData("a runtime path escaped the managed instances directory")
        }
        var current = root.standardizedFileURL
        let suffix = normalizedURL == normalizedRoot ? "" : String(normalizedURL.dropFirst(normalizedRoot.count + 1))
        for component in suffix.split(separator: "/") {
            current.appendPathComponent(String(component), isDirectory: true)
            if pathEntryExists(current) {
                try requireNotSymlink(current, field: "managed runtime path")
            }
        }
    }

    private static func pathEntryExists(_ url: URL) -> Bool {
#if canImport(Darwin)
        var value = stat()
        return Darwin.lstat(url.path, &value) == 0
#else
        return FileManager.default.fileExists(atPath: url.path)
#endif
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    private static func isWithin(_ url: URL, root: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    private static func expectedAVDName(for id: UUID) -> String {
        "orbit_" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func writeJournal(_ journal: CloneJournal, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(journal)
        try data.write(to: url, options: .atomic)
    }

    private static func recoverIncompleteTransactions(
        store: DeviceStore,
        instancesRoot: URL,
        journalDirectory: URL
    ) throws {
        let manager = FileManager.default
        guard pathEntryExists(journalDirectory) else { return }
        try requireRealDirectory(journalDirectory, field: "clone transaction journal")
        let journals = try manager.contentsOfDirectory(at: journalDirectory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        for url in journals where url.pathExtension == "json" {
            try requireNotSymlink(url, field: "clone transaction journal")
            let data = try Data(contentsOf: url)
            let journal = try JSONDecoder().decode(CloneJournal.self, from: data)
            guard journal.schemaVersion == 1,
                  url.lastPathComponent == "\(journal.cloneID.uuidString).json",
                  journal.avdName == expectedAVDName(for: journal.cloneID) else {
                throw CloneError.transactionFailed("An incomplete clone journal is malformed. It was preserved for recovery.")
            }

            let staging = instancesRoot.appendingPathComponent(".clone-\(journal.cloneID.uuidString).staging", isDirectory: true)
            let destination = instancesRoot.appendingPathComponent(journal.cloneID.uuidString, isDirectory: true)
            let lockDirectory = manager.fileExists(atPath: destination.path) ? destination : staging
            guard manager.fileExists(atPath: lockDirectory.path) else {
                try manager.removeItem(at: url)
                continue
            }
            try requirePathComponentsAreNotSymlinks(lockDirectory, stoppingAt: instancesRoot)
            try requireRealDirectory(lockDirectory, field: "clone recovery directory")
            let lockURL = lockDirectory.appendingPathComponent("runtime/avd-\(journal.avdName).launch.lock")
            try requirePathComponentsAreNotSymlinks(lockURL, stoppingAt: instancesRoot)
            let lease: AndroidRuntime.AVDLaunchLease
            do { lease = try AndroidRuntime.AVDLaunchLease(url: lockURL) }
            catch { continue } // The clone transaction still owns this lease.
            defer { lease.release() }

            let committed = try store.load().contains(where: { $0.id == journal.cloneID })
            if committed {
                guard manager.fileExists(atPath: destination.path) else {
                    throw CloneError.transactionFailed("A committed clone is missing its runtime data. Its recovery journal was preserved.")
                }
            } else {
                try? manager.removeItem(at: destination)
                try? manager.removeItem(at: staging)
            }
            try? manager.removeItem(at: url)
        }
    }
}
