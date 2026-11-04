import Foundation
import EmulatorCore
import Darwin
import CryptoKit

/// Install one verified system package. Device/userdata directories are never
/// part of this operation; the previous system is retained for rollback.
public enum ManagedAndroidSystemInstaller {
    /// Result of a manager-only first-launch bootstrap. The installer returns
    /// the package that won the destination race so callers can refresh their
    /// state without ever overwriting a package that appeared concurrently.
    public enum AbsentInstallationResult: Equatable, Sendable {
        case installed(VerifiedManagedAndroidSystem)
        case existing(VerifiedManagedAndroidSystem)

        public var system: VerifiedManagedAndroidSystem {
            switch self {
            case .installed(let system), .existing(let system):
                return system
            }
        }

        public var installed: Bool {
            if case .installed = self { return true }
            return false
        }
    }

    // Kept internal so the package tests can exercise the transaction's
    // rollback path without relying on a filesystem race.  It is not part of
    // the manager/runtime API and is never selected by production callers.
    enum InstallFailurePoint: Equatable {
        case afterPackageMove
        case afterInputReceiptMove
        case afterPreviousPackageMove
    }

    private struct InputTopologyReceiptImport {
        let object: [String: Any]
        let evidenceURL: URL
        let evidenceSHA256: String
        let review: ManagedInputTopologyPromotion.Review
    }

    /// The promotion receipt is deliberately a sibling of the managed package.
    /// It is never copied into `MeoMeoAndroid.meomeosystem`, because a package
    /// must not be able to make itself production-ready by adding a file to its
    /// own inventory.  The path is stable for a package role, so the manager
    /// can discover it without persisting a second path in instance userdata.
    public static func promotionReceiptURL(for systemPackageURL: URL) -> URL {
        let package = systemPackageURL.standardizedFileURL
        let name = package.deletingPathExtension().lastPathComponent
        return package.deletingLastPathComponent()
            .appendingPathComponent("\(name).promotion.json", isDirectory: false)
    }

    /// External mixed-input capability receipt. It is kept separate from the
    /// graphics promotion receipt so a package can carry independent host
    /// capabilities without overloading one schema or changing the package
    /// inventory.
    public static func inputTopologyPromotionReceiptURL(for systemPackageURL: URL) -> URL {
        let package = systemPackageURL.standardizedFileURL
        let name = package.deletingPathExtension().lastPathComponent
        return package.deletingLastPathComponent()
            .appendingPathComponent("\(name).input-topology.json", isDirectory: false)
    }

    /// Install one complete managed package, optionally publishing external
    /// host-promotion receipts beside the destination package.
    ///
    /// Passing a receipt is an explicit acceptance boundary.  Both the source
    /// and the copied staging package are loaded with that exact receipt before
    /// the current installation is moved.  A `nil` receipt deliberately
    /// invalidates any previously active sibling receipt, so an older review
    /// can never silently authorize a newer package.
    public static func install(
        from source: URL,
        to destination: URL,
        acceptedPromotionReceipt: URL? = nil,
        acceptedInputTopologyReceipt: URL? = nil
    ) throws -> VerifiedManagedAndroidSystem {
        try withInstallationLock(for: destination) {
            try installUnlocked(
                from: source,
                to: destination,
                acceptedPromotionReceipt: acceptedPromotionReceipt,
                acceptedInputTopologyReceipt: acceptedInputTopologyReceipt,
                failurePoint: nil
            )
        }
    }

    /// Adopt the bundled AOSP-only package only when the canonical destination
    /// is absent. The destination is checked again while holding the same
    /// filesystem lock used by manual installation, so a second manager or a
    /// user-selected package wins a creation race. An existing invalid
    /// package is returned as an error and is never replaced automatically.
    public static func installAOSPOnlyIfAbsent(
        from source: URL,
        to destination: URL
    ) throws -> AbsentInstallationResult {
        try withInstallationLock(for: destination) {
            let destination = destination.standardizedFileURL
            if pathState(destination) != .absent {
                guard !isSymlink(destination) else {
                    throw OrbitError.message("The existing MeoMeo Android system is redirected by a symbolic link and needs attention.")
                }
                do {
                    return .existing(try ManagedAndroidSystem.loadInstalled(from: destination))
                } catch {
                    throw OrbitError.message(
                        "The existing MeoMeo Android system needs attention and was not replaced automatically: \(error.localizedDescription)"
                    )
                }
            }

            let bundled = try ManagedAndroidSystem.load(from: source.standardizedFileURL)
            guard bundled.distributionMode == .aospOnly else {
                throw OrbitError.message(
                    "The bundled MeoMeo Android system is not an AOSP-only distribution; automatic first-launch adoption was refused."
                )
            }
            return .installed(try installUnlocked(
                from: source,
                to: destination,
                acceptedPromotionReceipt: nil,
                acceptedInputTopologyReceipt: nil,
                failurePoint: nil
            ))
        }
    }

    internal static func installForTesting(
        from source: URL,
        to destination: URL,
        acceptedPromotionReceipt: URL? = nil,
        acceptedInputTopologyReceipt: URL? = nil,
        failurePoint: InstallFailurePoint
    ) throws -> VerifiedManagedAndroidSystem {
        try withInstallationLock(for: destination) {
            try installUnlocked(
                from: source,
                to: destination,
                acceptedPromotionReceipt: acceptedPromotionReceipt,
                acceptedInputTopologyReceipt: acceptedInputTopologyReceipt,
                failurePoint: failurePoint
            )
        }
    }

    private static func installUnlocked(
        from source: URL,
        to destination: URL,
        acceptedPromotionReceipt: URL?,
        acceptedInputTopologyReceipt: URL?,
        failurePoint: InstallFailurePoint?
    ) throws -> VerifiedManagedAndroidSystem {
        let source = source.standardizedFileURL
        let destination = destination.standardizedFileURL
        guard source != destination,
              !destination.path.hasPrefix(source.path + "/"),
              !source.path.hasPrefix(destination.path + "/") else {
            throw OrbitError.message("Choose a separate MeoMeo Android package to install.")
        }
        let sourceReceipt = acceptedPromotionReceipt?.standardizedFileURL
        let sourceInputReceipt = acceptedInputTopologyReceipt?.standardizedFileURL
        let graphicsVerified: VerifiedManagedAndroidSystem
        if let sourceReceipt {
            // ManagedAndroidSystem.load performs the external-path, regular
            // file, size, schema, proof and exact-manifest checks.  Do this
            // before creating staging state or touching the current system.
            graphicsVerified = try ManagedAndroidSystem.load(
                from: source,
                acceptedPromotionReceipt: sourceReceipt
            )
        } else {
            graphicsVerified = try ManagedAndroidSystem.load(from: source)
        }
        let sourceInputImport: InputTopologyReceiptImport?
        if let sourceInputReceipt {
            sourceInputImport = try prepareInputTopologyReceipt(
                at: sourceInputReceipt,
                for: graphicsVerified
            )
        } else {
            sourceInputImport = nil
        }
        let verified: VerifiedManagedAndroidSystem
        if let sourceInputImport {
            verified = graphicsVerified.applyingInputDeviceContract(sourceInputImport.review.contract)
        } else {
            verified = graphicsVerified
        }
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        guard parent.resolvingSymlinksInPath().path == parent.path,
              !isSymlink(destination) else {
            throw OrbitError.message("The system installation location must not be redirected by a symbolic link.")
        }
        var requiredBytes: UInt64 = 2 * 1024 * 1024 * 1024
        for file in verified.manifest.files {
            let addition = requiredBytes.addingReportingOverflow(file.size)
            guard !addition.overflow else { throw OrbitError.message("The system package is too large.") }
            requiredBytes = addition.partialValue
        }
        let free = (try manager.attributesOfFileSystem(forPath: parent.path)[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
        guard free >= requiredBytes else {
            throw OrbitError.message("There is not enough free disk space to install MeoMeo Android while preserving the current system.")
        }
        let rebasedInputReceiptData: Data?
        if let sourceInputImport {
            let durableEvidenceURL = try importInputTopologyEvidence(
                from: sourceInputImport.evidenceURL,
                sha256: sourceInputImport.evidenceSHA256,
                dataDirectory: dataDirectory(for: destination)
            )
            rebasedInputReceiptData = try rebasedInputTopologyReceiptData(
                sourceInputImport.object,
                evidencePath: durableEvidenceURL.path
            )
        } else {
            rebasedInputReceiptData = nil
        }
        let token = UUID().uuidString
        let staging = parent.appendingPathComponent(".meomeo-install-\(token)", isDirectory: true)
        let previous = parent.appendingPathComponent("MeoMeoAndroid.previous-\(token).meomeosystem", isDirectory: true)
        let destinationReceipt = promotionReceiptURL(for: destination)
        let destinationInputReceipt = inputTopologyPromotionReceiptURL(for: destination)
        let stagingReceipt = parent.appendingPathComponent(".meomeo-install-\(token).promotion.json", isDirectory: false)
        let stagingInputReceipt = parent.appendingPathComponent(".meomeo-install-\(token).input-topology.json", isDirectory: false)
        let previousReceipt = siblingReceiptURL(
            for: destinationReceipt,
            role: "previous",
            token: token
        )
        let failedReceipt = siblingReceiptURL(
            for: destinationReceipt,
            role: "failed",
            token: token
        )
        let previousInputReceipt = siblingReceiptURL(
            for: destinationInputReceipt,
            role: "previous",
            token: token,
            suffix: ".input-topology.json"
        )
        let failedInputReceipt = siblingReceiptURL(
            for: destinationInputReceipt,
            role: "failed",
            token: token,
            suffix: ".input-topology.json"
        )

        // A sidecar is part of the installation transaction.  Refuse a
        // redirected sidecar before moving the package, while allowing an old
        // regular receipt to be moved to a tokenized rollback location and
        // thereby making it inactive.
        switch pathState(destinationReceipt) {
        case .absent:
            break
        case .inaccessible:
            throw OrbitError.message("The system promotion receipt location is not accessible.")
        case .present:
            if isSymlink(destinationReceipt) {
                throw OrbitError.message("The system promotion receipt must not be redirected by a symbolic link.")
            }
        }
        switch pathState(destinationInputReceipt) {
        case .absent:
            break
        case .inaccessible:
            throw OrbitError.message("The system input-topology receipt location is not accessible.")
        case .present:
            if isSymlink(destinationInputReceipt) {
                throw OrbitError.message("The system input-topology receipt must not be redirected by a symbolic link.")
            }
        }

        var ownsStaging = false
        var ownsStagingReceipt = false
        var ownsStagingInputReceipt = false
        var movedPrevious = false
        var movedPreviousReceipt = false
        var movedPreviousInputReceipt = false
        var installed = false
        var publishedReceipt = false
        var publishedInputReceipt = false
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            ownsStaging = true
            for item in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                try manager.copyItem(at: item, to: staging.appendingPathComponent(item.lastPathComponent))
            }
            if let sourceReceipt {
                // Copy the exact external receipt to a temporary sibling and
                // validate the copied bytes against the copied package.  The
                // canonical sidecar is not published until the package move
                // succeeds.
                try manager.copyItem(at: sourceReceipt, to: stagingReceipt)
                ownsStagingReceipt = true
            }
            if let rebasedInputReceiptData {
                // Keep the input receipt external to the copied package while
                // validating its rebased evidence path against the staging
                // package. Only evidence_path differs from the accepted source
                // receipt; the durable evidence itself is hash-addressed.
                try rebasedInputReceiptData.write(to: stagingInputReceipt, options: [.atomic])
                ownsStagingInputReceipt = true
            }
            let staged: VerifiedManagedAndroidSystem
            let stagedGraphics: VerifiedManagedAndroidSystem
            if let _ = sourceReceipt {
                stagedGraphics = try ManagedAndroidSystem.load(
                    from: staging,
                    acceptedPromotionReceipt: stagingReceipt
                )
            } else {
                stagedGraphics = try ManagedAndroidSystem.load(from: staging)
            }
            if rebasedInputReceiptData != nil {
                guard let review = try ManagedInputTopologyPromotion.loadAcceptedReview(
                    at: stagingInputReceipt,
                    for: stagedGraphics
                ) else {
                    throw OrbitError.message("The staged input-topology receipt uses an unsupported schema.")
                }
                staged = stagedGraphics.applyingInputDeviceContract(review.contract)
            } else {
                staged = stagedGraphics
            }
            guard staged.manifest == verified.manifest else {
                throw OrbitError.message("The system package changed while it was being copied.")
            }
            guard staged.inputDeviceContract == verified.inputDeviceContract else {
                throw OrbitError.message("The system input-topology receipt changed while it was being copied.")
            }
            if manager.fileExists(atPath: destination.path) {
                try manager.moveItem(at: destination, to: previous)
                movedPrevious = true
            }
            if failurePoint == .afterPreviousPackageMove {
                throw OrbitError.message("Test-only managed system failure before sidecar publication.")
            }
            switch pathState(destinationReceipt) {
            case .absent:
                break
            case .inaccessible:
                throw OrbitError.message("The system promotion receipt location is not accessible.")
            case .present:
                try manager.moveItem(at: destinationReceipt, to: previousReceipt)
                movedPreviousReceipt = true
            }
            switch pathState(destinationInputReceipt) {
            case .absent:
                break
            case .inaccessible:
                throw OrbitError.message("The system input-topology receipt location is not accessible.")
            case .present:
                try manager.moveItem(at: destinationInputReceipt, to: previousInputReceipt)
                movedPreviousInputReceipt = true
            }
            do {
                try manager.moveItem(at: staging, to: destination)
                ownsStaging = false
                installed = true
                if failurePoint == .afterPackageMove {
                    throw OrbitError.message("Test-only managed system publication failure.")
                }
                if sourceReceipt != nil {
                    try manager.moveItem(at: stagingReceipt, to: destinationReceipt)
                    ownsStagingReceipt = false
                    publishedReceipt = true
                }
                if rebasedInputReceiptData != nil {
                    try manager.moveItem(at: stagingInputReceipt, to: destinationInputReceipt)
                    ownsStagingInputReceipt = false
                    publishedInputReceipt = true
                    if failurePoint == .afterInputReceiptMove {
                        throw OrbitError.message("Test-only input-topology receipt publication failure.")
                    }
                }
            } catch {
                if publishedReceipt {
                    if (try? manager.moveItem(at: destinationReceipt, to: failedReceipt)) == nil {
                        try? manager.removeItem(at: destinationReceipt)
                    }
                    publishedReceipt = false
                }
                if publishedInputReceipt {
                    if (try? manager.moveItem(at: destinationInputReceipt, to: failedInputReceipt)) == nil {
                        try? manager.removeItem(at: destinationInputReceipt)
                    }
                    publishedInputReceipt = false
                }
                if installed {
                    do {
                        try manager.moveItem(at: destination, to: staging)
                        installed = false
                        ownsStaging = true
                    } catch {
                        throw OrbitError.message(
                            "Managed system rollback could not stage the failed package: \(error.localizedDescription)"
                        )
                    }
                }
                if movedPreviousReceipt {
                    do {
                        try manager.moveItem(at: previousReceipt, to: destinationReceipt)
                        movedPreviousReceipt = false
                    } catch {
                        throw OrbitError.message(
                            "Managed system rollback could not restore the previous graphics receipt: \(error.localizedDescription)"
                        )
                    }
                }
                if movedPreviousInputReceipt {
                    do {
                        try manager.moveItem(at: previousInputReceipt, to: destinationInputReceipt)
                        movedPreviousInputReceipt = false
                    } catch {
                        throw OrbitError.message(
                            "Managed system rollback could not restore the previous input-topology receipt: \(error.localizedDescription)"
                        )
                    }
                }
                if movedPrevious {
                    do {
                        try manager.moveItem(at: previous, to: destination)
                        movedPrevious = false
                    } catch {
                        throw OrbitError.message(
                            "Managed system rollback could not restore the previous package: \(error.localizedDescription)"
                        )
                    }
                }
                throw error
            }
            let installedSystem = try ManagedAndroidSystem.loadInstalled(from: destination)
            guard installedSystem.inputDeviceContract == verified.inputDeviceContract else {
                throw OrbitError.message("The installed input-topology receipt did not bind to the accepted contract.")
            }
            return installedSystem
        } catch {
            if ownsStaging { try? manager.removeItem(at: staging) }
            if ownsStagingReceipt { try? manager.removeItem(at: stagingReceipt) }
            if ownsStagingInputReceipt { try? manager.removeItem(at: stagingInputReceipt) }
            if installed {
                // Preserve a failed publication for diagnosis, restoring the
                // previous release instead of leaving it silently replaced.
                let failed = parent.appendingPathComponent("MeoMeoAndroid.failed-\(token).meomeosystem")
                if (try? manager.moveItem(at: destination, to: failed)) != nil {
                    installed = false
                }
            }
            if publishedReceipt {
                // A failed install must not leave a receipt active for the
                // restored package.  Preserve it when possible for diagnosis.
                if (try? manager.moveItem(at: destinationReceipt, to: failedReceipt)) == nil {
                    try? manager.removeItem(at: destinationReceipt)
                }
                publishedReceipt = false
            }
            if publishedInputReceipt {
                // A failed install must not leave an input contract active for
                // the restored package. Preserve it for diagnosis when possible.
                if (try? manager.moveItem(at: destinationInputReceipt, to: failedInputReceipt)) == nil {
                    try? manager.removeItem(at: destinationInputReceipt)
                }
                publishedInputReceipt = false
            }
            if movedPreviousReceipt {
                do {
                    try manager.moveItem(at: previousReceipt, to: destinationReceipt)
                    movedPreviousReceipt = false
                } catch {
                    throw OrbitError.message(
                        "Managed system rollback could not restore the previous graphics receipt: \(error.localizedDescription)"
                    )
                }
            }
            if movedPreviousInputReceipt {
                do {
                    try manager.moveItem(at: previousInputReceipt, to: destinationInputReceipt)
                    movedPreviousInputReceipt = false
                } catch {
                    throw OrbitError.message(
                        "Managed system rollback could not restore the previous input-topology receipt: \(error.localizedDescription)"
                    )
                }
            }
            if movedPrevious {
                do {
                    try manager.moveItem(at: previous, to: destination)
                    movedPrevious = false
                } catch {
                    throw OrbitError.message(
                        "Managed system rollback could not restore the previous package: \(error.localizedDescription)"
                    )
                }
            }
            throw error
        }
    }

    /// Serialize all package publications across manager processes. `flock`
    /// is deliberately used instead of a marker-file lifetime protocol: the
    /// kernel releases the lock when a process exits, so a crashed manager
    /// cannot strand first-launch adoption behind a stale lock file.
    private static func withInstallationLock<Value>(
        for destination: URL,
        _ body: () throws -> Value
    ) throws -> Value {
        let destination = destination.standardizedFileURL
        let parent = destination.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.path else {
            throw OrbitError.message("The system installation location must not be redirected by a symbolic link.")
        }
        let lockURL = parent.appendingPathComponent(".MeoMeoAndroid.install.lock", isDirectory: false)
        if pathState(lockURL) == .present, isSymlink(lockURL) {
            throw OrbitError.message("The managed Android installation lock must not be redirected by a symbolic link.")
        }
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw OrbitError.message("Could not open the managed Android installation lock.")
        }
        defer { close(descriptor) }
        var lockInfo = stat()
        guard fstat(descriptor, &lockInfo) == 0,
              (lockInfo.st_mode & S_IFMT) == S_IFREG else {
            throw OrbitError.message("The managed Android installation lock must be a regular file.")
        }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw OrbitError.message("Could not acquire the managed Android installation lock.")
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try body()
    }

    private static func prepareInputTopologyReceipt(
        at url: URL,
        for candidate: VerifiedManagedAndroidSystem
    ) throws -> InputTopologyReceiptImport {
        let receiptURL = url.standardizedFileURL
        guard !isSymlink(receiptURL), isRegularFile(receiptURL) else {
            throw ManagedInputTopologyPromotion.Error.receiptNotRegular(receiptURL)
        }
        let receiptData = try boundedData(
            at: receiptURL,
            maximum: ManagedInputTopologyPromotion.maximumReceiptBytes,
            tooLarge: .receiptTooLarge(receiptURL)
        )
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(
                with: receiptData,
                options: [.fragmentsAllowed]
            ) as? [String: Any] else {
                throw ManagedInputTopologyPromotion.Error.invalidJSON(
                    receiptURL,
                    "top-level value is not an object"
                )
            }
            object = value
        } catch let error as ManagedInputTopologyPromotion.Error {
            throw error
        } catch {
            throw ManagedInputTopologyPromotion.Error.invalidJSON(receiptURL, error.localizedDescription)
        }
        guard let rawEvidencePath = object["evidence_path"] as? String, !rawEvidencePath.isEmpty else {
            throw ManagedInputTopologyPromotion.Error.invalidField(
                "evidence_path",
                "expected a non-empty path"
            )
        }
        let evidenceURL = try resolveInputEvidenceURL(
            rawEvidencePath,
            relativeTo: receiptURL
        )
        let normalizedReceiptData = try rebasedInputTopologyReceiptData(
            object,
            evidencePath: evidenceURL.path
        )
        guard let review = try ManagedInputTopologyPromotion.loadAcceptedReview(
            data: normalizedReceiptData,
            at: receiptURL,
            for: candidate
        ) else {
            throw OrbitError.message("The supplied input-topology receipt uses an unsupported schema.")
        }
        return InputTopologyReceiptImport(
            object: object,
            evidenceURL: evidenceURL,
            evidenceSHA256: review.evidenceSHA256.lowercased(),
            review: review
        )
    }

    private static func resolveInputEvidenceURL(
        _ path: String,
        relativeTo receiptURL: URL
    ) throws -> URL {
        guard !path.contains("\0") else {
            throw ManagedInputTopologyPromotion.Error.invalidField(
                "evidence_path",
                "must not contain a NUL character"
            )
        }
        let receiptDirectory = receiptURL.deletingLastPathComponent().standardizedFileURL
        let evidenceURL: URL
        if path.hasPrefix("/") {
            evidenceURL = URL(fileURLWithPath: path).standardizedFileURL
        } else {
            guard !path.contains("/"), !path.contains("\\"), path != ".", path != ".." else {
                throw ManagedInputTopologyPromotion.Error.invalidField(
                    "evidence_path",
                    "relative evidence must be a same-directory basename"
                )
            }
            evidenceURL = receiptDirectory.appendingPathComponent(path, isDirectory: false).standardizedFileURL
            guard evidenceURL.deletingLastPathComponent().standardizedFileURL.path == receiptDirectory.path else {
                throw ManagedInputTopologyPromotion.Error.invalidField(
                    "evidence_path",
                    "relative evidence must remain beside the receipt"
                )
            }
        }
        guard !isSymlink(evidenceURL), isRegularFile(evidenceURL) else {
            throw ManagedInputTopologyPromotion.Error.evidenceNotRegular(evidenceURL)
        }
        guard evidenceURL.resolvingSymlinksInPath().standardizedFileURL.path == evidenceURL.path else {
            throw ManagedInputTopologyPromotion.Error.evidenceNotRegular(evidenceURL)
        }
        return evidenceURL
    }

    private static func rebasedInputTopologyReceiptData(
        _ object: [String: Any],
        evidencePath: String
    ) throws -> Data {
        var rebased = object
        rebased["evidence_path"] = evidencePath
        do {
            return try JSONSerialization.data(withJSONObject: rebased, options: [.sortedKeys])
        } catch {
            throw OrbitError.message("The input-topology receipt could not be serialized after evidence import: \(error.localizedDescription)")
        }
    }

    private static func importInputTopologyEvidence(
        from source: URL,
        sha256 expectedSHA256: String,
        dataDirectory: URL
    ) throws -> URL {
        let manager = FileManager.default
        let normalizedExpectedSHA256 = expectedSHA256.lowercased()
        let sourceData = try boundedData(
            at: source,
            maximum: ManagedInputTopologyPromotion.maximumEvidenceBytes,
            tooLarge: .evidenceTooLarge(source)
        )
        let sourceSHA256 = sha256(sourceData)
        guard sourceSHA256 == normalizedExpectedSHA256 else {
            throw ManagedInputTopologyPromotion.Error.evidenceHashMismatch(
                expected: normalizedExpectedSHA256,
                actual: sourceSHA256
            )
        }

        guard !isSymlink(dataDirectory) else {
            throw OrbitError.message("The managed data directory must not be redirected by a symbolic link.")
        }
        let evidenceDirectory = dataDirectory.appendingPathComponent("InputTopologyEvidence", isDirectory: true)
        if pathState(evidenceDirectory) == .present, isSymlink(evidenceDirectory) {
            throw OrbitError.message("The input-topology evidence directory must not be redirected by a symbolic link.")
        }
        try manager.createDirectory(
            at: evidenceDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard !isSymlink(evidenceDirectory), isDirectory(evidenceDirectory) else {
            throw OrbitError.message("The input-topology evidence directory is not a real directory.")
        }
        let destination = evidenceDirectory.appendingPathComponent(
            "\(normalizedExpectedSHA256).json",
            isDirectory: false
        )
        var copied = false
        switch pathState(destination) {
        case .absent:
            do {
                try manager.copyItem(at: source, to: destination)
                copied = true
            } catch {
                // A concurrent importer may have created the same immutable
                // hash-addressed file. Revalidate it instead of replacing it.
                guard pathState(destination) == .present else { throw error }
            }
        case .inaccessible:
            throw OrbitError.message("The input-topology evidence destination is not accessible.")
        case .present:
            break
        }
        do {
            guard !isSymlink(destination), isRegularFile(destination) else {
                throw ManagedInputTopologyPromotion.Error.evidenceNotRegular(destination)
            }
            let destinationData = try boundedData(
                at: destination,
                maximum: ManagedInputTopologyPromotion.maximumEvidenceBytes,
                tooLarge: .evidenceTooLarge(destination)
            )
            let destinationSHA256 = sha256(destinationData)
            guard destinationSHA256 == normalizedExpectedSHA256 else {
                throw ManagedInputTopologyPromotion.Error.evidenceHashMismatch(
                    expected: normalizedExpectedSHA256,
                    actual: destinationSHA256
                )
            }
            if copied {
                try manager.setAttributes([.posixPermissions: NSNumber(value: 0o400)], ofItemAtPath: destination.path)
            }
        } catch {
            if copied { try? manager.removeItem(at: destination) }
            throw error
        }
        return destination
    }

    private static func boundedData(
        at url: URL,
        maximum: UInt64,
        tooLarge: ManagedInputTopologyPromotion.Error
    ) throws -> Data {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            throw ManagedInputTopologyPromotion.Error.unreadable(url, "could not inspect file size")
        }
        guard size.uint64Value <= maximum else { throw tooLarge }
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard UInt64(data.count) <= maximum else { throw tooLarge }
            return data
        } catch let error as ManagedInputTopologyPromotion.Error {
            throw error
        } catch {
            throw ManagedInputTopologyPromotion.Error.unreadable(url, error.localizedDescription)
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func dataDirectory(for destination: URL) -> URL {
        let systemsDirectory = destination.deletingLastPathComponent().standardizedFileURL
        if systemsDirectory.lastPathComponent == "Systems" {
            return systemsDirectory.deletingLastPathComponent().standardizedFileURL
        }
        return systemsDirectory
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeDirectory
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeRegular
    }

    private static func siblingReceiptURL(
        for receipt: URL,
        role: String,
        token: String,
        suffix: String = ".promotion.json"
    ) -> URL {
        let filename = receipt.lastPathComponent
        let stem = filename.hasSuffix(suffix)
            ? String(filename.dropLast(suffix.count))
            : receipt.deletingPathExtension().lastPathComponent
        return receipt.deletingLastPathComponent()
            .appendingPathComponent("\(stem).\(role)-\(token)\(suffix)", isDirectory: false)
    }

    private enum PathState {
        case absent
        case present
        case inaccessible
    }

    private static func pathState(_ url: URL) -> PathState {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            return .present
        }
        return errno == ENOENT ? .absent : .inaccessible
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }
}
