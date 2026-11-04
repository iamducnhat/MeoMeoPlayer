import Foundation
import Darwin

/// Manager-startup policy for the immutable Android package.
///
/// The bootstrap is intentionally a small policy wrapper around the
/// transactional installer. It never starts a VM, creates userdata, or
/// changes a per-instance device record. A child instance must not call it;
/// `AppModel` enforces that role boundary before reaching this helper.
public enum ManagedAndroidSystemBootstrap {
    public enum Result: Equatable, Sendable {
        case adopted(VerifiedManagedAndroidSystem)
        case preservedExisting(VerifiedManagedAndroidSystem)

        public var system: VerifiedManagedAndroidSystem {
            switch self {
            case .adopted(let system), .preservedExisting(let system):
                return system
            }
        }

        public var adopted: Bool {
            if case .adopted = self { return true }
            return false
        }
    }

    public enum Error: Swift.Error, LocalizedError, Equatable, Sendable {
        case bundledPackageMissing(URL)
        case bundledPackageInvalid(URL, String)
        case managerOnly

        public var errorDescription: String? {
            switch self {
            case .bundledPackageMissing(let url):
                return "The bundled MeoMeo Android system package is missing: \(url.path)"
            case .bundledPackageInvalid(let url, let reason):
                return "The bundled MeoMeo Android system package is invalid and was not installed: \(url.lastPathComponent) (\(reason))"
            case .managerOnly:
                return "Only the MeoMeoPlayer manager may adopt the bundled Android system."
            }
        }
    }

    /// Adopt a bundled AOSP-only package when the canonical package is absent.
    ///
    /// `ManagedAndroidSystemInstaller.installAOSPOnlyIfAbsent` performs the
    /// destination check under the publication lock. This means a manual
    /// installation or another manager that wins the race is preserved and
    /// revalidated instead of being silently replaced.
    public static func adoptIfNeeded(
        bundledPackage: URL,
        canonicalPackage: URL,
        roleIsManager: Bool
    ) throws -> Result {
        guard roleIsManager else { throw Error.managerOnly }

        let source = bundledPackage.standardizedFileURL
        do {
            let result = try ManagedAndroidSystemInstaller.installAOSPOnlyIfAbsent(
                from: source,
                to: canonicalPackage.standardizedFileURL
            )
            switch result {
            case .installed(let system):
                return .adopted(system)
            case .existing(let system):
                return .preservedExisting(system)
            }
        } catch let error as Error {
            throw error
        } catch {
            // The installer checks the canonical package under the publication
            // lock before touching the source. If the canonical package was
            // absent and the bundled resource is absent, report that specific
            // first-launch condition. An existing invalid canonical package
            // remains an attention-needed error even when the resource is
            // also missing.
            var sourceInfo = stat()
            let sourceEntryExists = lstat(source.path, &sourceInfo) == 0
            var canonicalInfo = stat()
            let canonicalEntryExists = lstat(canonicalPackage.standardizedFileURL.path, &canonicalInfo) == 0
            if !sourceEntryExists && !canonicalEntryExists {
                throw Error.bundledPackageMissing(source)
            }
            throw Error.bundledPackageInvalid(source, error.localizedDescription)
        }
    }
}
