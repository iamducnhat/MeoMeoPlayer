import Foundation
import EmulatorCore

/// Install one verified system package. Device/userdata directories are never
/// part of this operation; the previous system is retained for rollback.
public enum ManagedAndroidSystemInstaller {
    public static func install(from source: URL, to destination: URL) throws -> VerifiedManagedAndroidSystem {
        let source = source.standardizedFileURL
        let destination = destination.standardizedFileURL
        guard source != destination,
              !destination.path.hasPrefix(source.path + "/"),
              !source.path.hasPrefix(destination.path + "/") else {
            throw OrbitError.message("Choose a separate MeoMeo Android package to install.")
        }
        let verified = try ManagedAndroidSystem.load(from: source)
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        guard parent.resolvingSymlinksInPath().path == parent.path,
              !isSymlink(destination, manager: manager) else {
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
        var ownsStaging = false
        var movedPrevious = false
        var installed = false
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            ownsStaging = true
            for item in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                try manager.copyItem(at: item, to: staging.appendingPathComponent(item.lastPathComponent))
            }
            let staged = try ManagedAndroidSystem.load(from: staging)
            guard staged.manifest == verified.manifest else {
                throw OrbitError.message("The system package changed while it was being copied.")
            }
            if manager.fileExists(atPath: destination.path) {
                try manager.moveItem(at: destination, to: previous)
                movedPrevious = true
            }
            do {
                try manager.moveItem(at: staging, to: destination)
                ownsStaging = false
                installed = true
            } catch {
                if movedPrevious {
                    try manager.moveItem(at: previous, to: destination)
                    movedPrevious = false
                }
                throw error
            }
            return try ManagedAndroidSystem.load(from: destination)
        } catch {
            if ownsStaging { try? manager.removeItem(at: staging) }
            if installed {
                // Preserve a failed publication for diagnosis, restoring the
                // previous release instead of leaving it silently replaced.
                let failed = parent.appendingPathComponent("MeoMeoAndroid.failed-\(token).meomeosystem")
                try manager.moveItem(at: destination, to: failed)
                if movedPrevious { try manager.moveItem(at: previous, to: destination) }
            }
            throw error
        }
    }

    private static func isSymlink(_ url: URL, manager: FileManager) -> Bool {
        (try? manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }
}
