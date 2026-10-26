import Foundation
import EmulatorCore
import Darwin

/// Install one verified system package. Device/userdata directories are never
/// part of this operation; the previous system is retained for rollback.
public enum ManagedAndroidSystemInstaller {
    // Kept internal so the package tests can exercise the transaction's
    // rollback path without relying on a filesystem race.  It is not part of
    // the manager/runtime API and is never selected by production callers.
    enum InstallFailurePoint: Equatable {
        case afterPackageMove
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

    /// Install one complete managed package, optionally publishing an external
    /// host-promotion receipt beside the destination package.
    ///
    /// Passing a receipt is an explicit acceptance boundary.  Both the source
    /// and the copied staging package are loaded with that exact receipt before
    /// the current installation is moved.  A `nil` receipt deliberately
    /// invalidates any previously active sibling receipt, so an older review
    /// can never silently authorize a newer package.
    public static func install(
        from source: URL,
        to destination: URL,
        acceptedPromotionReceipt: URL? = nil
    ) throws -> VerifiedManagedAndroidSystem {
        try install(
            from: source,
            to: destination,
            acceptedPromotionReceipt: acceptedPromotionReceipt,
            failurePoint: nil
        )
    }

    internal static func installForTesting(
        from source: URL,
        to destination: URL,
        acceptedPromotionReceipt: URL? = nil,
        failurePoint: InstallFailurePoint
    ) throws -> VerifiedManagedAndroidSystem {
        try install(
            from: source,
            to: destination,
            acceptedPromotionReceipt: acceptedPromotionReceipt,
            failurePoint: failurePoint
        )
    }

    private static func install(
        from source: URL,
        to destination: URL,
        acceptedPromotionReceipt: URL?,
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
        let verified: VerifiedManagedAndroidSystem
        if let sourceReceipt {
            // ManagedAndroidSystem.load performs the external-path, regular
            // file, size, schema, proof and exact-manifest checks.  Do this
            // before creating staging state or touching the current system.
            verified = try ManagedAndroidSystem.load(
                from: source,
                acceptedPromotionReceipt: sourceReceipt
            )
        } else {
            verified = try ManagedAndroidSystem.load(from: source)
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
        let token = UUID().uuidString
        let staging = parent.appendingPathComponent(".meomeo-install-\(token)", isDirectory: true)
        let previous = parent.appendingPathComponent("MeoMeoAndroid.previous-\(token).meomeosystem", isDirectory: true)
        let destinationReceipt = promotionReceiptURL(for: destination)
        let destinationInputReceipt = inputTopologyPromotionReceiptURL(for: destination)
        let stagingReceipt = parent.appendingPathComponent(".meomeo-install-\(token).promotion.json", isDirectory: false)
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
        var movedPrevious = false
        var movedPreviousReceipt = false
        var movedPreviousInputReceipt = false
        var installed = false
        var publishedReceipt = false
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
            let staged: VerifiedManagedAndroidSystem
            if let _ = sourceReceipt {
                staged = try ManagedAndroidSystem.load(
                    from: staging,
                    acceptedPromotionReceipt: stagingReceipt
                )
            } else {
                staged = try ManagedAndroidSystem.load(from: staging)
            }
            guard staged.manifest == verified.manifest else {
                throw OrbitError.message("The system package changed while it was being copied.")
            }
            if manager.fileExists(atPath: destination.path) {
                try manager.moveItem(at: destination, to: previous)
                movedPrevious = true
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
            } catch {
                if installed {
                    try? manager.moveItem(at: destination, to: staging)
                    installed = false
                    ownsStaging = true
                }
                if movedPreviousReceipt {
                    try? manager.moveItem(at: previousReceipt, to: destinationReceipt)
                    movedPreviousReceipt = false
                }
                if movedPreviousInputReceipt {
                    try? manager.moveItem(at: previousInputReceipt, to: destinationInputReceipt)
                    movedPreviousInputReceipt = false
                }
                if movedPrevious {
                    try? manager.moveItem(at: previous, to: destination)
                    movedPrevious = false
                }
                throw error
            }
            if let _ = sourceReceipt {
                return try ManagedAndroidSystem.load(
                    from: destination,
                    acceptedPromotionReceipt: destinationReceipt
                )
            }
            return try ManagedAndroidSystem.load(from: destination)
        } catch {
            if ownsStaging { try? manager.removeItem(at: staging) }
            if ownsStagingReceipt { try? manager.removeItem(at: stagingReceipt) }
            if installed {
                // Preserve a failed publication for diagnosis, restoring the
                // previous release instead of leaving it silently replaced.
                let failed = parent.appendingPathComponent("MeoMeoAndroid.failed-\(token).meomeosystem")
                try? manager.moveItem(at: destination, to: failed)
                installed = false
                if movedPrevious {
                    try? manager.moveItem(at: previous, to: destination)
                    movedPrevious = false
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
            if movedPreviousReceipt {
                try? manager.moveItem(at: previousReceipt, to: destinationReceipt)
                movedPreviousReceipt = false
            }
            if movedPreviousInputReceipt {
                try? manager.moveItem(at: previousInputReceipt, to: destinationInputReceipt)
                movedPreviousInputReceipt = false
            }
            throw error
        }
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
